import AppKit
import CoreGraphics
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

struct AppError: LocalizedError {
    let message: String
    init(_ m: String) { message = m }
    var errorDescription: String? { message }
}
typealias PlayerError = AppError   // the shared shader/settings code names it so

// Runs a DisplaySession for every HDR-capable display while HDR is on and an
// app with HDR on is running (so screen capture, and macOS's recording
// indicator, are only active when needed).
final class Engine {
    static let shared = Engine()
    static let streamFailed = Notification.Name("MetalHDRStreamFailed")
    static let stateChanged = Notification.Name("MetalHDRStateChanged")

    private(set) var sessions: [CGDirectDisplayID: DisplaySession] = [:]
    private(set) var running = false
    private(set) var lastError: String?
#if METALHDR_DEBUG
    var frontPID: pid_t = 0   // the app in front (a test can name another: {"cmd":"probe","front":pid})
#else
    private(set) var frontPID: pid_t = 0   // the app in front
#endif
    private var starting = false
    private var liveTimer: Timer?
    var showMask = false { didSet { sessions.values.forEach { $0.showMask = showMask; $0.refresh() } } }

    var hasPermission: Bool { CGPreflightScreenCaptureAccess() }

    func setup() {
        let nc = NotificationCenter.default, ws = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: Store.changed, object: nil, queue: .main) { [weak self] _ in self?.update(); self?.sessions.values.forEach { $0.refresh() } }
        // Also posted when EDR headroom changes (which our own overlay causes), so only
        // restart when the displays themselves (which, where, what resolution) change.
        lastLayout = Engine.layout()
        nc.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            let l = Engine.layout()
            if l != self.lastLayout { self.lastLayout = l; Log.write("displays changed"); self.restart() }
        }
        nc.addObserver(forName: Engine.streamFailed, object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self?.restart() }
        }
        for n in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification, NSWorkspace.didWakeNotification] {
            ws.addObserver(forName: n, object: nil, queue: .main) { [weak self] note in
                if n == NSWorkspace.didWakeNotification { self?.restart() } else { self?.update() }
            }
        }
        frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        ws.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let a = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self?.frontPID = a.processIdentifier
            self?.sessions.values.forEach { $0.refresh() }
        }
        liveTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.readLive() }
        update()
    }

    private var lastLayout = ""
    static func layout() -> String {
        NSScreen.screens.map { sc in
            let id = (sc.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
            let m = CGDisplayCopyDisplayMode(id)
            return "\(id):\(sc.frame):\(m?.pixelWidth ?? 0)x\(m?.pixelHeight ?? 0)@\(m?.refreshRate ?? 0)"
        }.joined(separator: ";")
    }

    // Whether capture should run now.
    var wanted: Bool {
        let d = Store.shared.data
        guard d.master else { return false }
        if d.defaultEnabled { return true }
        let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.metalHDRKey))
        return d.apps.contains { $0.value.enabled && running.contains($0.key) }
    }

    func update() {
        if wanted, !running { start() } else if !wanted, running { stop() }
        NotificationCenter.default.post(name: Engine.stateChanged, object: nil)
    }

    func restart() {
        guard running else { update(); return }
        stop { self.update() }
    }

    func requestPermission() {
        if !CGPreflightScreenCaptureAccess() { _ = CGRequestScreenCaptureAccess() }
    }

    private func start() {
        guard !starting else { return }
        guard hasPermission else {
            lastError = "MetalHDR needs Screen Recording permission (System Settings → Privacy & Security → Screen & System Audio Recording)."
            requestPermission()
            NotificationCenter.default.post(name: Engine.stateChanged, object: nil)
            return
        }
        starting = true
        Task { @MainActor in
            defer { self.starting = false; NotificationCenter.default.post(name: Engine.stateChanged, object: nil) }
            var made: [CGDirectDisplayID: DisplaySession] = [:]
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                let displays = Displays.read()
                for d in content.displays {
                    // Only displays with HDR headroom (the XDR panel, HDR monitors).
                    let info = displays.first { ($0["id"] as? Int) == Int(d.displayID) }
                    let potential = info?["edrPotential"] as? Double ?? 1
                    guard potential > 1.01,
                          let screen = NSScreen.screens.first(where: { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == d.displayID }) else { continue }
                    let s = DisplaySession(display: d, screen: screen)
                    s.showMask = showMask
                    s.live = LiveDisplay(linear: info?["linear"] as? Double, edrPotential: potential)
                    made[d.displayID] = s   // now, so a failure below still removes its window
                    // The overlay window must exist before the filter that leaves it out.
                    s.window.orderFrontRegardless()
                    let fresh = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                    try await s.start(content: fresh, display: d)
                }
                sessions = made
                running = !made.isEmpty   // none while the screen sleeps or the lid is closed: readLive tries again
                let e = made.isEmpty ? "No HDR display found." : nil
                if running || lastError != e { Log.write("capture running on \(made.count) display(s)") }
                lastError = e
            } catch {
                lastError = error.localizedDescription
                Log.write("capture failed: \(error.localizedDescription)")
                for s in made.values { await s.stop() }
                sessions = [:]
                running = false
            }
        }
    }

    private func stop(then: (() -> Void)? = nil) {
        let old = sessions
        sessions = [:]
        running = false
        Task { @MainActor in
            for s in old.values { await s.stop() }
            Log.write("capture stopped")
            NotificationCenter.default.post(name: Engine.stateChanged, object: nil)
            then?()
        }
    }

    private var lastLive: [CGDirectDisplayID: (Double?, Double?)] = [:]
    private var lastRetry = Date.distantPast
    private func readLive() {
        // Couldn't start (no permission yet, screen asleep, …): try again every few seconds.
        if !running {
            if lastError != nil, !starting, Date().timeIntervalSince(lastRetry) > 3, wanted, hasPermission, CGDisplayIsAsleep(CGMainDisplayID()) == 0 {
                lastRetry = Date()
                update()
            }
            return
        }
        let ds = Displays.read()
        for (id, s) in sessions {
            let info = ds.first { ($0["id"] as? Int) == Int(id) }
            let l = LiveDisplay(linear: info?["linear"] as? Double, edrPotential: info?["edrPotential"] as? Double)
            if lastLive[id]?.0 != l.linear || lastLive[id]?.1 != l.edrPotential {
                lastLive[id] = (l.linear, l.edrPotential)
                s.live = l
                s.refresh()
            }
        }
    }

    func status() -> [String: Any] {
        let d = Store.shared.data
        return [
            "running": running, "wanted": wanted, "permission": hasPermission, "error": lastError ?? NSNull(),
            "master": d.master, "defaultEnabled": d.defaultEnabled,
            "appsSet": Array(Store.shared.data.apps.keys).sorted(), "appsOn": d.apps.filter { $0.value.enabled }.map(\.key).sorted(),
            "displays": sessions.map { (id, s) -> [String: Any] in var st = s.stats; st["id"] = Int(id); return st },
        ]
    }

#if METALHDR_DEBUG
    // What's on screen now, overlay included, as HDR (debug
    // builds only): writes an OpenEXR file and returns pixel stats.
    func snapshot(path: String, region: CGRect?) async throws -> [String: Any] {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let d = content.displays.first(where: { sessions[$0.displayID] != nil }) ?? content.displays.first else { throw AppError("no display") }
        let cfg = SCStreamConfiguration(preset: .captureHDRScreenshotLocalDisplay)
        let mode = CGDisplayCopyDisplayMode(d.displayID)
        cfg.width = mode?.pixelWidth ?? d.width * 2
        cfg.height = mode?.pixelHeight ?? d.height * 2
        cfg.showsCursor = false
        let img = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(display: d, excludingWindows: []), configuration: cfg)
        if let dst = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, UTType.exr.identifier as CFString, 1, nil) {
            CGImageDestinationAddImage(dst, img, nil)
            CGImageDestinationFinalize(dst)
        }
        // Stats in extended linear Display P3 (1.0 = SDR white).
        let w = img.width, h = img.height
        var px = [Float](repeating: 0, count: w * h * 4)
        let cs = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
        guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 32, bytesPerRow: w * 16, space: cs,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { throw AppError("no context") }
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        // The region is in fractions of the picture (0...1). One that misses the picture measures nothing (it used to stop the app).
        let whole = CGRect(x: 0, y: 0, width: w, height: h)
        let asked = region.map { CGRect(x: $0.minX * Double(w), y: $0.minY * Double(h), width: $0.width * Double(w), height: $0.height * Double(h)).integral } ?? whole
        let hit = asked.intersection(whole)
        let r = hit.isNull ? CGRect.zero : hit
        var mx: Float = 0, sum: Float = 0, n = 0, above = 0
        for y in Int(r.minY)..<Int(r.maxY) {
            for x in Int(r.minX)..<Int(r.maxX) {
                let i = (y * w + x) * 4
                let m = max(px[i], px[i + 1], px[i + 2])
                mx = max(mx, m); sum += px[i + 1]; n += 1
                if m > 1.05 { above += 1 }
            }
        }
        return ["path": path, "size": [w, h], "max": mx, "meanG": n > 0 ? sum / Float(n) : 0, "fractionAboveSDR": n > 0 ? Double(above) / Double(n) : 0]
    }
#endif
}
