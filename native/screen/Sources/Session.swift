import AppKit
import CoreMedia
import CoreVideo
import Metal
import QuartzCore
import ScreenCaptureKit

struct MaskRect { var r: SIMD4<Float>; var idx: UInt32; var radius: Float; var pad = SIMD2<Float>(0, 0) }
typealias ScrProfile = Look
struct ScrU { var size: SIMD2<Float>; var debandThr: Float; var debandRadius: Float; var showMask: Float; var linearInput: Float = 0, b: Float = 0, c: Float = 0 }

// GPU state shared by every display.
final class ScreenGPU {
    static let shared = try! ScreenGPU()
    let device: MTLDevice
    let queue: MTLCommandQueue
    let pLum, pDown, pMask, pFinal: MTLRenderPipelineState
    var cache: CVMetalTextureCache?

    init() throws {
        guard let d = MTLCreateSystemDefaultDevice(), let q = d.makeCommandQueue() else { throw PlayerError("no Metal device") }
        device = d; queue = q
        let lib = try d.makeLibrary(source: metalShaderSource + screenShaderSource, options: nil)
        func pipe(_ v: String, _ f: String, _ fmt: MTLPixelFormat, blend: Bool = false) throws -> MTLRenderPipelineState {
            let p = MTLRenderPipelineDescriptor()
            p.vertexFunction = lib.makeFunction(name: v)
            p.fragmentFunction = lib.makeFunction(name: f)
            p.colorAttachments[0].pixelFormat = fmt
            return try d.makeRenderPipelineState(descriptor: p)
        }
        pLum = try pipe("vs", "scr_lum", .r16Float)
        pDown = try pipe("vs", "lum_down", .r32Float)
        pMask = try pipe("mask_vs", "mask_fs", .r8Uint)
        pFinal = try pipe("vs", "scr_final", .rgba16Float)
        CVMetalTextureCacheCreate(nil, nil, d, nil, &cache)
    }
}

// One display: a ScreenCaptureKit stream of it (without our overlay), and a
// click-through overlay window above every app window that shows the
// processed pixels where an app with HDR on is visible, and is transparent
// everywhere else.
final class DisplaySession: NSObject, SCStreamOutput, SCStreamDelegate {
    let displayID: CGDirectDisplayID
    let window: NSWindow
    let metalLayer = CAMetalLayer()
    // Zero delay (Direct.swift): a layer in the same window that filters what's beneath it. One window on
    // purpose: switching routes shows one layer and hides the other in a single step. Two windows trading
    // places were animated by macOS, and the fading one showed its filter as a picture: a white flash.
    private let directLayer = DirectLook.makeLayer()
    private let colorLayer = DirectLook.makeColorLayer()   // above it: saturation and the bright-screen limit
    private var filter: SCContentFilter?
    private var stopped = false
    private var stream: SCStream?
    private var hdrConfig: SCStreamConfiguration?
    private let queue: DispatchQueue
    private let gpu = ScreenGPU.shared
    private(set) var pixelSize = (0, 0)
    private var pointBounds = CGRect.zero

    // Status (read from the control channel / menu).
    private let statLock = NSLock()
    private var _stats: [String: Any] = [:]
    var stats: [String: Any] { statLock.withLock { _stats } }
    private var frames = 0, drawn = 0, lastFpsT = CACurrentMediaTime(), fps = 0.0
    private var gpuMs = 0.0, maskMs = 0.0
    var showMask = false
    var live = LiveDisplay(linear: nil, edrPotential: nil)

    init(display: SCDisplay, screen: NSScreen) {
        displayID = display.displayID
        queue = DispatchQueue(label: "metalhdr.display.\(display.displayID)", qos: .userInteractive)
        window = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false, screen: screen)
        super.init()
        // Below the menu bar (menus and the menu bar stay real), above app windows, floating panels and the Dock.
        // Raised above a full-screen game that covers the menu bar (see overlayLevel).
        window.level = NSWindow.Level(rawValue: DisplaySession.baseLevel)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none   // appears and goes in one step: macOS would zoom and fade it
        window.title = "MetalHDR overlay"
        let v = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
        metalLayer.device = gpu.device
        metalLayer.pixelFormat = .rgba16Float
        metalLayer.colorspace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
        metalLayer.wantsExtendedDynamicRangeContent = true
        metalLayer.isOpaque = false
        metalLayer.framebufferOnly = true
        // Two drawables, not three: a third lets finished frames queue for the compositor,
        // which showed as 1-2 refreshes of extra delay.
        if let n = ProcessInfo.processInfo.environment["METALHDR_DRAWABLES"].flatMap(Int.init) { metalLayer.maximumDrawableCount = n } else { metalLayer.maximumDrawableCount = 2 }
        metalLayer.contentsScale = screen.backingScaleFactor
        metalLayer.frame = v.bounds
        if let l = directLayer {
            let root = CALayer()
            root.frame = v.bounds
            l.frame = v.bounds
            l.isHidden = true
            root.addSublayer(metalLayer)
            root.addSublayer(l)
            if let c = colorLayer { c.frame = v.bounds; c.isHidden = true; root.addSublayer(c) }
            v.layer = root
        } else {
            v.layer = metalLayer
        }
        v.wantsLayer = true
        window.contentView = v
        pointBounds = CGDisplayBounds(display.displayID)
    }

    @MainActor func start(content: SCShareableContent, display: SCDisplay) async throws {
        window.orderFrontRegardless()
        // Leave our overlay out of the picture, or we would process our own output
        // (a feedback loop that grows halos). A freshly shown window takes a moment to
        // appear in ScreenCaptureKit's list, so wait for it; failing that, leave out all
        // of MetalHDR's windows; failing that, don't start.
        let wid = CGWindowID(window.windowNumber)
        overlayNumber = Int(wid)
        var filter: SCContentFilter? = nil
        var how = ""
        for attempt in 0..<40 {
            let c = attempt == 0 ? content : try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            let ours = c.windows.filter { $0.windowID == wid || ($0.title == "MetalHDR overlay" && $0.owningApplication?.processID == getpid()) }
            if ours.contains(where: { $0.windowID == wid }) {
                filter = SCContentFilter(display: display, excludingWindows: ours)
                how = "overlay window \(wid) (after \(attempt * 50) ms)"
                break
            }
            if attempt == 39, let me = c.applications.first(where: { $0.processID == getpid() }) {
                filter = SCContentFilter(display: display, excludingApplications: [me], exceptingWindows: [])
                how = "all MetalHDR windows"
            }
            if attempt < 39 { try await Task.sleep(nanoseconds: 50_000_000) }
        }
        guard let filter else { throw AppError("couldn't leave MetalHDR's overlay out of the screen capture") }
        Log.write("display \(display.displayID): capture leaves out \(how)")
        // HDR capture (values above SDR white survive), as linear half floats: the
        // preset's own choice is 10-bit PQ YCbCr ('xf44'), which would need decoding.
        let cfg = SCStreamConfiguration(preset: .captureHDRStreamLocalDisplay)
        if ProcessInfo.processInfo.environment["METALHDR_CAPTURE"] != "preset" {
            cfg.pixelFormat = kCVPixelFormatType_64RGBAHalf
            cfg.colorSpaceName = CGColorSpace.extendedLinearDisplayP3
        }
        let mode = CGDisplayCopyDisplayMode(display.displayID)
        let pw = mode?.pixelWidth ?? display.width * 2, ph = mode?.pixelHeight ?? display.height * 2
        cfg.width = pw
        cfg.height = ph
        let hz = mode?.refreshRate ?? 0
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(hz > 0 ? hz : 120))
        cfg.queueDepth = 4
        cfg.showsCursor = false          // the real cursor is drawn above us
        cfg.capturesAudio = false
        if #available(macOS 14.0, *) { cfg.ignoreShadowsDisplay = false }
        Log.write("display \(display.displayID): capture \(pw)x\(ph) @\(Int(hz)) Hz, format \(fourcc(cfg.pixelFormat)), colour \(cfg.colorSpaceName as String), range \(cfg.captureDynamicRange.rawValue)")
        pixelSize = (pw, ph)
        metalLayer.drawableSize = CGSize(width: pw, height: ph)
        let s = SCStream(filter: filter, configuration: cfg, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await s.startCapture()
        stream = s
        hdrConfig = cfg
        self.filter = filter
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: 0.2, leeway: .milliseconds(20))
        t.setEventHandler { [weak self] in self?.directTick() }
        t.resume()
        directTimer = t
        setStat(["format": fourcc(cfg.pixelFormat), "colorSpace": cfg.colorSpaceName as String])
    }

    func stop() async {
        let s: SCStream? = queue.sync {
            stopped = true
            directTimer?.cancel(); directTimer = nil
            if form == .boost { Backlight.shared.end() }
            form = .filter
            direct = false; fillSince = 0; heldPID = 0
            let s = stream; stream = nil
            return s
        }
        if let s { try? await s.stopCapture() }
        await MainActor.run {
            self.window.orderOut(nil)
            self.showLayers(direct: false)
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        guard stream === self.stream else { return }   // one we stopped ourselves (zero delay pauses the capture)
        Log.write("display \(displayID): capture stopped: \(error.localizedDescription)")
        setStat(["error": error.localizedDescription])
        DispatchQueue.main.async { NotificationCenter.default.post(name: Engine.streamFailed, object: self) }
    }

    private func setStat(_ kv: [String: Any]) { statLock.withLock { for (k, v) in kv { _stats[k] = v } } }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sb.isValid,
              let att = (CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              let raw = att[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let pb = CMSampleBufferGetImageBuffer(sb), !direct else { return }
        frames += 1
        // When the frame was on screen (mach time), to measure the delay we add.
        if let t = att[.displayTime] as? UInt64 { shownAt[ObjectIdentifier(pb)] = Self.seconds(t) }
        if shownAt.count > 16 { shownAt.removeAll() }
        render(pb)
    }

    // Redraw with the last frame (settings / window changes without new pixels).
    private var lastPB: CVPixelBuffer?
    func refresh() { queue.async { self.directTick(); if !self.direct, let pb = self.lastPB { self.render(pb) } } }

    private let pipeline = ScreenPipeline()

    // At most one frame on the GPU: a game keeps the GPU busy, and queueing frames
    // behind it would add delay and take more of its time. The newest capture waits
    // instead and replaces older ones.
    private var inFlight = false, pending: CVPixelBuffer?, shownEmpty = false
    // Delay: a frame on screen -> our processed copy of it on screen (ms, smoothed), and how
    // much of that is ScreenCaptureKit handing it over.
    private var shownAt: [ObjectIdentifier: Double] = [:]
    private var delayMs = 0.0, captureMs = 0.0
    static func seconds(_ mach: UInt64) -> Double {
        var tb = mach_timebase_info_data_t(); mach_timebase_info(&tb)
        return Double(mach) * Double(tb.numer) / Double(tb.denom) / 1e9
    }

    private func render(_ pb: CVPixelBuffer) {
        lastPB = pb
        if inFlight { pending = pb; return }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        let pf = CVPixelBufferGetPixelFormatType(pb)
        let (mtlFmt, linear): (MTLPixelFormat, Bool)
        switch pf {
        case kCVPixelFormatType_64RGBAHalf: (mtlFmt, linear) = (.rgba16Float, true)
        case kCVPixelFormatType_32BGRA: (mtlFmt, linear) = (.bgra8Unorm, false)
        case kCVPixelFormatType_ARGB2101010LEPacked: (mtlFmt, linear) = (.bgr10a2Unorm, false)
        default:
            setStat(["error": "unsupported capture format \(fourcc(pf))"]); return
        }
        var cvt: CVMetalTexture?
        guard let cache = gpu.cache, CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, mtlFmt, w, h, 0, &cvt) == kCVReturnSuccess,
              let cv = cvt, let capT = CVMetalTextureGetTexture(cv) else { setStat(["error": "can't map the capture"]); return }

        // Which app owns each visible pixel.
        let t0 = CACurrentMediaTime()
        let (rects, profiles, onCount) = buildMask(w: w, h: h)
        maskMs = maskMs * 0.9 + (CACurrentMediaTime() - t0) * 1000 * 0.1

        // Nothing to show, and the overlay is already empty: nothing to do.
        let empty = onCount == 0 && !showMask
        if empty && shownEmpty { return }
        guard let drawable = metalLayer.nextDrawable(), let cmd = gpu.queue.makeCommandBuffer() else { return }
        pipeline.encode(cap: capT, linear: linear, rects: rects, profiles: profiles, active: onCount > 0, showMask: showMask, opaque: solid, target: drawable.texture, cmd: cmd)
        shownEmpty = empty
        inFlight = true
        cmd.addCompletedHandler { [weak self] c in
            guard let self else { return }
            self.queue.async {
                self.gpuMs = self.gpuMs * 0.9 + (c.gpuEndTime - c.gpuStartTime) * 1000 * 0.1
                self.inFlight = false
                if let next = self.pending { self.pending = nil; self.render(next) }
            }
        }
        if let t0 = shownAt.removeValue(forKey: ObjectIdentifier(pb)) {
            let got = Self.seconds(mach_absolute_time())
            captureMs = captureMs * 0.9 + (got - t0) * 1000 * 0.1
            drawable.addPresentedHandler { [weak self] d in
                guard let self, d.presentedTime > 0 else { return }   // presentedTime is CACurrentMediaTime (mach) seconds
                self.queue.async { self.delayMs = self.delayMs * 0.9 + (d.presentedTime - t0) * 1000 * 0.1 }
            }
        }
        cmd.present(drawable)
        cmd.commit()
        drawn += 1
        let now = CACurrentMediaTime()
        if now - lastFpsT >= 1 {
            fps = Double(drawn) / (now - lastFpsT); drawn = 0; lastFpsT = now
        }
        setStat(["size": [w, h], "fps": (fps * 10).rounded() / 10, "frames": frames, "gpuMs": (gpuMs * 100).rounded() / 100,
                 "maskMs": (maskMs * 100).rounded() / 100, "delayMs": (delayMs * 10).rounded() / 10, "gameMode": gameMode, "captureMs": (captureMs * 10).rounded() / 10, "windowsOn": onCount, "captureFormat": fourcc(pf), "linear": linear])
    }

    // Window rectangles back to front, each with its app's profile slot (0 = off),
    // and the profiles (slot 0 unused).
    private var bundleCache: [pid_t: String] = [:]
    private func bundle(_ pid: pid_t) -> String {
        if let c = bundleCache[pid] { return c }
        let b = NSRunningApplication(processIdentifier: pid)?.metalHDRKey ?? "pid:\(pid)"
        bundleCache[pid] = b
        return b
    }

    static let baseLevel = Int(CGWindowLevelForKey(.mainMenuWindow)) - 1
    private var level = baseLevel, raisedFor: pid_t = 0
    private var overlayNumber = 0

    // Game mode: while one app with HDR on fills the display (a full-screen game), there's
    // nothing else on screen to protect, so (1) the capture is 8-bit instead of 16-bit (half
    // the memory traffic; already-HDR detection isn't needed) and (2) the overlay is solid:
    // it redraws the whole screen, so the compositor doesn't blend it over the game.
    // Switched after it has held for a moment, as switching costs a frame or two.
    private var gameMode = false, gameSince = 0.0, solid = false
    private func setGameMode(_ want: Bool) {
        let now = CACurrentMediaTime()
        if want == gameMode { gameSince = now; return }
        if now - gameSince < (want ? 1.0 : 0.25) { return }
        gameMode = want; gameSince = now
        let env = ProcessInfo.processInfo.environment
        Log.write("display \(displayID): game mode \(want ? "on" : "off")")
        if env["METALHDR_GAME_SOLID"] != "0" {
            solid = want
            DispatchQueue.main.async { [window, metalLayer] in window.isOpaque = want; metalLayer.isOpaque = want }
        }
        if env["METALHDR_GAME_8BIT"] != "0", let base = hdrConfig, let s = stream {
            let c = SCStreamConfiguration(preset: .captureHDRStreamLocalDisplay)
            c.width = base.width; c.height = base.height; c.minimumFrameInterval = base.minimumFrameInterval
            c.queueDepth = base.queueDepth; c.showsCursor = false; c.capturesAudio = false; c.ignoreShadowsDisplay = base.ignoreShadowsDisplay
            if want {
                c.captureDynamicRange = .SDR
                c.pixelFormat = kCVPixelFormatType_32BGRA
                c.colorSpaceName = CGColorSpace.sRGB
            } else {
                c.pixelFormat = base.pixelFormat
                c.colorSpaceName = base.colorSpaceName
            }
            s.updateConfiguration(c) { e in if let e { Log.write("capture format change failed: \(e.localizedDescription)") } }
        }
    }

    // Some full-screen games and streams (SDL apps such as Moonlight, for one) put their
    // window above the menu bar, so above our overlay too. While such a window of an app
    // with HDR on covers the display, the overlay goes right above it. Only for the app in
    // front (or the one it's already raised for), so other tools' see-through windows don't count.
    static func overlayLevel(_ list: [[String: Any]], display: CGRect, apps: Set<pid_t>, on: (pid_t) -> Bool) -> (level: Int, pid: pid_t) {
        for info in list {   // front to back
            guard let layer = info[kCGWindowLayer as String] as? Int, layer >= baseLevel,
                  layer < Int(CGWindowLevelForKey(.maximumWindow)),   // Wine games go up to the cursor's level
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t, apps.contains(pid),
                  let bd = info[kCGWindowBounds as String] as? NSDictionary, let b = CGRect(dictionaryRepresentation: bd),
                  (info[kCGWindowAlpha as String] as? Double ?? 1) > 0.01 else { continue }
            let r = b.intersection(display)
            if !r.isNull, r.width >= display.width - 1, r.height >= display.height * 0.9, on(pid) { return (layer + 1, pid) }
        }
        return (baseLevel, 0)
    }

    // Whether a visible window of this app covers the whole display.
    static func fills(_ list: [[String: Any]], pid: pid_t, display: CGRect) -> Bool {
        list.contains { info in
            guard info[kCGWindowOwnerPID as String] as? pid_t == pid, let layer = info[kCGWindowLayer as String] as? Int, layer >= 0,
                  (info[kCGWindowAlpha as String] as? Double ?? 1) > 0.01,
                  let bd = info[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: bd) else { return false }
            let x = r.intersection(display)
            return !x.isNull && x.width >= display.width - 1 && x.height >= display.height - 1
        }
    }

    private func wantedLevel(_ list: [[String: Any]], _ d: StoreData) -> (level: Int, pid: pid_t) {
        DisplaySession.overlayLevel(list, display: pointBounds, apps: [Engine.shared.frontPID, raisedFor]) { pid in
            let b = bundle(pid)
            return pid != getpid() && !systemBundles.contains(b) && Store.shared.isEnabled(b, data: d)
        }
    }

    // ---------------------------------------------------------------- zero delay (Direct.swift)
    // While the app in front has HDR and "Zero delay" on and a window that fills this display, the look runs
    // as a filter in the compositor instead: the capture is paused (not a frame is copied or
    // processed, and macOS's recording indicator goes out) and our Metal layer is hidden.
    // Checked five times a second, and at once when another app comes to the front.
    private var direct = false, directLook = Look.off   // direct: the capture is paused, form says for what
    // What takes the capture route's place:
    //   filter   zero delay: the look as a compositor filter (Direct.swift)
    //   boost    nothing drawn, the backlight limit raised (Backlight.swift)
    //   aside    nothing drawn, nothing done: HDR is off for the app, or it makes HDR itself. Even an
    //            empty overlay above a full-screen game costs it frames, so ours is hidden.
    //   waiting  nothing drawn: a zero delay or boost app is in front, but its window doesn't fill the
    //            screen, or hasn't for long enough. Such an app never gets the capture route and its delay.
    enum Form: Equatable { case filter, boost, aside, waiting }
    static func form(enabled: Bool, boost: Bool, direct: Bool) -> Form? {
        !enabled ? .aside : boost ? .boost : direct ? .filter : nil
    }
    // The route for the app in front: chosen is form(...), still how long its window has filled the
    // screen without a break (nil = it doesn't). nil = the capture route.
    static func route(_ chosen: Form?, still: Double?, wait: Double) -> Form? {
        guard let chosen else { return nil }
        if let still, still >= wait { return chosen }
        return chosen == .aside ? nil : .waiting   // other apps' windows can have HDR beside an app without it
    }
    private var form = Form.filter
    private var fillSince = 0.0, fillPID: pid_t = 0   // since when which app has filled the screen (0 = none does)
    private var directOnAt = 0.0
    private var directWait = DisplaySession.directSettle
    private var directTimer: DispatchSourceTimer?
    private var heldPID: pid_t = 0   // the game zero delay or boost is on for
    // A game changes its window when it starts, plays its intro or switches modes. Zero delay comes on once the
    // window has held still this long, and waits longer after it had to leave soon after coming on, so the
    // picture doesn't flicker with every change. It always leaves at once: over a desktop the filter is wrong.
    static let directSettle = 0.6, directSettleAfterLeaving = 2.0, directShortStay = 10.0
    static func directSettle(afterStay stay: Double) -> Double { stay < directShortStay ? directSettleAfterLeaving : directSettle }
    // Parts of macOS that take the front for a moment (a system alert, Spotlight, Control Center) while the
    // game still fills the screen: it stays the app that counts. Not the lock screen.
    static func passesOver(_ bundle: String) -> Bool {
        bundle != "com.apple.loginwindow" && (systemBundles.contains(bundle) || bundle == "com.apple.UserNotificationCenter")
    }

    private func directTick() {
        guard !stopped else { return }
        let d = Store.shared.data, now = CACurrentMediaTime()
        var chosen: Form? = nil, still: Double? = nil, look = Look.off, why = "MetalHDR is off", wait = directWait
        var front = Engine.shared.frontPID, b = bundle(front)
        let canBoost = CGDisplayIsBuiltin(displayID) != 0 && Backlight.shared.available
        var fills = false
        if d.master, !showMask {
            let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
            if direct, heldPID != 0, front != heldPID, Self.passesOver(b), Self.fills(list, pid: heldPID, display: pointBounds) {
                front = heldPID; b = bundle(front)
            }
            if front == getpid() { why = "MetalHDR came to the front" }
            else if systemBundles.contains(b) { why = "\(b) came to the front" }
            else {
                chosen = Self.form(enabled: Store.shared.isEnabled(b, data: d), boost: Store.shared.isBoost(b, data: d) && canBoost,
                                   direct: Store.shared.isDirect(b, data: d) && directLayer != nil)
                fills = Self.fills(list, pid: front, display: pointBounds)
                look = profile(Store.shared.settings(b, data: d))
                why = chosen == nil || front != heldPID ? "\(b) came to the front" : "\(b) no longer fills the screen (\(Self.largest(list, pid: front)))"
                if direct, chosen != nil {   // stay above the game (buildMask does this while capturing)
                    let lv = wantedLevel(list, d)
                    raisedFor = lv.pid
                    if lv.level != level {
                        level = lv.level
                        Log.write("display \(displayID): overlay at window level \(lv.level)" + (lv.pid != 0 ? ", above \(bundle(lv.pid))" : ""))
                        DispatchQueue.main.async { [window] in window.level = NSWindow.Level(rawValue: lv.level) }
                    }
                }
            }
        }
#if METALHDR_DEBUG
        if d.master, directLayer != nil, CACurrentMediaTime() < Probe.forceDirectUntil { fills = true; look = profile(Probe.forceSettings); wait = 0.4; chosen = Probe.forceBoost && canBoost ? .boost : .filter }
        else if direct, Probe.forceDirectUntil > 0, !fills { why = "the test ended" }
#endif
        if !fills { fillSince = 0; fillPID = 0 }
        else {
            if fillSince == 0 || fillPID != front { fillSince = now; fillPID = front }
            still = now - fillSince
        }
        let to = Self.route(chosen, still: still, wait: wait)
        if to != (direct ? form : nil) {
            if direct, form == .filter || form == .boost { directWait = Self.directSettle(afterStay: now - directOnAt) }
            if to == .filter || to == .boost { directOnAt = now }
            setRoute(to, look, why)
        } else if direct, form == .filter, look != directLook {
            directLook = look
            DispatchQueue.main.async { [self] in
                DirectLook.apply(look, to: directLayer)
                DirectLook.applyColor(look, to: colorLayer)
                colorLayer?.isHidden = !(direct && form == .filter && DirectLook.needsColor(look))
            }
        }
        heldPID = to == nil ? 0 : front
    }

    // The biggest visible window of an app, for the log: tells why zero delay left.
    static func largest(_ list: [[String: Any]], pid: pid_t) -> String {
        var best = CGRect.zero, layer = 0
        for info in list where info[kCGWindowOwnerPID as String] as? pid_t == pid {
            guard let bd = info[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: bd), r.width * r.height > best.width * best.height else { continue }
            best = r; layer = info[kCGWindowLayer as String] as? Int ?? 0
        }
        return best.isEmpty ? "no window on screen" : "largest window \(Int(best.width))x\(Int(best.height)) at level \(layer)"
    }

#if METALHDR_DEBUG
    // Debug: what the zero-delay layer shows while a test runs (Probe.swift).
    enum DebugShow { case normal, none, test([[String: Any]]) }
    var isDirect: Bool { queue.sync { direct } }
    private var debugLayers: [CALayer] = []
    @MainActor func debugShow(_ what: DebugShow) {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        debugLayers.forEach { $0.removeFromSuperlayer() }; debugLayers = []
        switch what {
        case .normal: directLayer?.isHidden = !isDirect || form != .filter; colorLayer?.isHidden = !(isDirect && form == .filter && DirectLook.needsColor(directLook))
        case .none: directLayer?.isHidden = true; colorLayer?.isHidden = true
        case .test(let specs):
            directLayer?.isHidden = true; colorLayer?.isHidden = true
            var notes: [String] = []
            for spec in specs {
                let l = Probe.makeLayer(spec, &notes)
                l.frame = window.contentView?.bounds ?? .zero
                if let f = spec["frame"] as? [Double], f.count == 4 { l.frame = CGRect(x: f[0], y: f[1], width: f[2], height: f[3]) }
                window.contentView?.layer?.addSublayer(l)
                debugLayers.append(l)
            }
        }
        CATransaction.commit(); CATransaction.flush()
    }
#endif

    // One step, no animation: the two layers never show together (the filter over our own HDR picture
    // would boost it twice) and neither is ever seen half-way.
    @MainActor private func showLayers(direct on: Bool, filter: Bool = true) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metalLayer.isHidden = on && (directLayer != nil || !filter)
        directLayer?.isHidden = !(on && filter)
        colorLayer?.isHidden = !(on && filter && DirectLook.needsColor(directLook))
        CATransaction.commit()
        CATransaction.flush()
    }

    // An empty frame in the Metal layer, so no old picture shows when it is next seen.
    private func presentEmpty() {
        guard let drawable = metalLayer.nextDrawable(), let cmd = gpu.queue.makeCommandBuffer() else { return }
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = drawable.texture
        rp.colorAttachments[0].loadAction = .clear
        rp.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        rp.colorAttachments[0].storeAction = .store
        cmd.makeRenderCommandEncoder(descriptor: rp)?.endEncoding()
        cmd.present(drawable); cmd.commit()
        shownEmpty = true
    }

    // Switches between the capture route (nil) and what takes its place. Between two of those the capture stays paused.
    private func setRoute(_ to: Form?, _ look: Look, _ why: String) {
        let from: Form? = direct ? form : nil
        if from == .boost { Backlight.shared.end() }
        let names: [Form: String] = [.filter: "zero delay", .boost: "backlight boost", .aside: "standing aside", .waiting: "waiting"]
        let left = from == nil || from == .waiting ? "" : "\(names[from!]!) off: \(why)"
        switch to {
        case nil: Log.write("display \(displayID): " + (left.isEmpty ? "waiting off: \(why)" : left))
        case .waiting: Log.write("display \(displayID): " + (left.isEmpty ? "" : left + "; ") + "waiting for the game to fill the screen (nothing drawn, capture paused)")
        case let f?:
            if !left.isEmpty { Log.write("display \(displayID): \(names[from!]!) off: the mode was changed") }
            Log.write("display \(displayID): \(names[f]!) on (" + (f == .filter ? "compositor filter" : "nothing drawn") + ", capture paused)")
        }
        direct = to != nil; directLook = look; form = to ?? .filter
        setStat(["direct": direct, "boost": to == .boost, "aside": to == .aside, "waiting": to == .waiting])
        if let to {
            if let s = stream {
                stream = nil
                s.stopCapture { e in if let e { Log.write("pausing the capture: \(e.localizedDescription)") } }
            }
            pending = nil; lastPB = nil
            gameMode = false; solid = false; gameSince = CACurrentMediaTime()
            if from == nil { presentEmpty() }
            DispatchQueue.main.async { [self] in
                window.isOpaque = false; metalLayer.isOpaque = false
                if to == .filter {
                    DirectLook.apply(look, to: directLayer)
                    DirectLook.applyColor(look, to: colorLayer)
                }
                showLayers(direct: true, filter: to == .filter)
                if to == .boost { Backlight.shared.begin() }
                NotificationCenter.default.post(name: Engine.stateChanged, object: nil)
            }
        } else {
            presentEmpty()
            DispatchQueue.main.async { [self] in
                showLayers(direct: false)
                NotificationCenter.default.post(name: Engine.stateChanged, object: nil)
            }
            if stream == nil, let filter, let cfg = hdrConfig {
                let s = SCStream(filter: filter, configuration: cfg, delegate: self)
                do {
                    try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
                    stream = s
                    s.startCapture { [weak self] e in
                        guard let self, let e else { return }
                        Log.write("display \(self.displayID): capture didn't come back: \(e.localizedDescription)")
                        DispatchQueue.main.async { NotificationCenter.default.post(name: Engine.streamFailed, object: self) }
                    }
                } catch {
                    Log.write("display \(displayID): capture didn't come back: \(error.localizedDescription)")
                    DispatchQueue.main.async { NotificationCenter.default.post(name: Engine.streamFailed, object: self) }
                }
            }
        }
    }

    private func buildMask(w: Int, h: Int) -> ([MaskRect], [ScrProfile], Int) {
        let d = Store.shared.data
        var profiles = [Look.off]
        guard d.master else { return ([], profiles, 0) }
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return ([], profiles, 0) }
        let want = wantedLevel(list, d)
        raisedFor = want.pid
        // Game mode: the front-most window under the overlay (ours, the menu bar and see-through
        // ones aside) fills the display and belongs to the app in front, which has HDR on.
        var game = false
        for info in list {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer >= 0, layer < level,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != getpid(),
                  info[kCGWindowOwnerName as String] as? String != "Window Server",
                  (info[kCGWindowAlpha as String] as? Double ?? 1) > 0.01,
                  let bd = info[kCGWindowBounds as String] as? NSDictionary, let b = CGRect(dictionaryRepresentation: bd) else { continue }
            let r = b.intersection(pointBounds)
            if r.isNull || r.width < 1 || r.height < 1 { continue }
            let b2 = bundle(pid)
            game = pid == Engine.shared.frontPID && r.width >= pointBounds.width - 1 && r.height >= pointBounds.height - 1
                && !systemBundles.contains(b2) && Store.shared.isEnabled(b2, data: d)
            break
        }
        setGameMode(game && d.master && !showMask)
        if want.level != level {
            level = want.level
            Log.write("display \(displayID): overlay at window level \(want.level)" + (want.pid != 0 ? ", above \(bundle(want.pid))" : ""))
            DispatchQueue.main.async { [window] in window.level = NSWindow.Level(rawValue: want.level) }
        }
        let sx = Float(w) / Float(pointBounds.width), sy = Float(h) / Float(pointBounds.height)
        let radius = Float(d.cornerRadius) * sx
        var slots: [String: UInt32] = [:]
        var rects: [MaskRect] = []
        var on = 0
        let me = getpid()
        for info in list.reversed() {   // the list is front to back
            // Our own windows (the settings panel over a game, the settings window) are never
            // processed, whatever their level; the overlay itself isn't in the picture.
            if info[kCGWindowOwnerPID as String] as? pid_t == me, info[kCGWindowNumber as String] as? Int != overlayNumber,
               let bd = info[kCGWindowBounds as String] as? NSDictionary, let b = CGRect(dictionaryRepresentation: bd) {
                let r = b.intersection(pointBounds)
                if !r.isNull, r.width >= 1, r.height >= 1 {
                    rects.append(MaskRect(r: SIMD4(Float(r.minX - pointBounds.minX) * sx, Float(r.minY - pointBounds.minY) * sy,
                                                   Float(r.maxX - pointBounds.minX) * sx, Float(r.maxY - pointBounds.minY) * sy), idx: 0, radius: 0))
                }
                continue
            }
            guard let layer = info[kCGWindowLayer as String] as? Int, layer >= 0, layer < level,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                  let bd = info[kCGWindowBounds as String] as? NSDictionary, let b = CGRect(dictionaryRepresentation: bd),
                  (info[kCGWindowAlpha as String] as? Double ?? 1) > 0.01 else { continue }
            let r = b.intersection(pointBounds)
            if r.isNull || r.width < 1 || r.height < 1 { continue }
            if pid == me { continue }
            let bundle = self.bundle(pid)
            var idx: UInt32 = 0
            // The menu bar belongs to the Window Server, which has no bundle.
            if info[kCGWindowOwnerName as String] as? String != "Window Server", !systemBundles.contains(bundle), Store.shared.isEnabled(bundle, data: d) {
                if let s = slots[bundle] { idx = s } else if profiles.count < 32 {
                    profiles.append(profile(Store.shared.settings(bundle, data: d)))
                    idx = UInt32(profiles.count - 1)
                    slots[bundle] = idx
                }
                on += 1
            }
            let x0 = Float(r.minX - pointBounds.minX) * sx, y0 = Float(r.minY - pointBounds.minY) * sy
            let x1 = Float(r.maxX - pointBounds.minX) * sx, y1 = Float(r.maxY - pointBounds.minY) * sy
            // Full-screen windows and windows the size of the display have no rounded corners.
            let fills = r.width >= pointBounds.width - 1 && r.height >= pointBounds.height - 1
            rects.append(MaskRect(r: SIMD4(x0, y0, x1, y1), idx: idx, radius: fills || layer != 0 ? 0 : radius))
        }
        if bundleCache.count > 500 { bundleCache.removeAll() }
        return (on > 0 ? rects : [], profiles, on)
    }

    func profile(_ s: Settings) -> Look { DisplaySession.profile(s, live) }
    static func profile(_ s: Settings, _ live: LiveDisplay?) -> Look { lookFor(s, live).look }
}

func fourcc(_ v: OSType) -> String {
    let s = String(format: "%c%c%c%c", (v >> 24) & 255, (v >> 16) & 255, (v >> 8) & 255, v & 255)
    return s.allSatisfy { $0.isASCII && !$0.isWhitespace || $0 == " " } ? s : String(v)
}

// The GPU passes for one display (SIG -> LUM -> MASK -> FINAL), separate from
// capture so tests can run it on synthetic frames.
final class ScreenPipeline {
    private let gpu = ScreenGPU.shared
    private var lumTex, blockTex, meanTex, maskTex: MTLTexture?

    private func tex(_ t: inout MTLTexture?, _ w: Int, _ h: Int, _ f: MTLPixelFormat) -> MTLTexture {
        if let t, t.width == w, t.height == h { return t }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: f, width: w, height: h, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]; d.storageMode = .private
        t = gpu.device.makeTexture(descriptor: d)
        return t!
    }

    func encode(cap: MTLTexture, linear: Bool, rects: [MaskRect], profiles: [ScrProfile], active: Bool, showMask: Bool, opaque: Bool = false, target: MTLTexture, cmd: MTLCommandBuffer) {
        let w = cap.width, h = cap.height
        let lumT = tex(&lumTex, (w + 15) / 16, (h + 15) / 16, .r16Float)
        let mask = tex(&maskTex, w, h, .r8Uint)
        let block = tex(&blockTex, (lumT.width + 15) / 16, (lumT.height + 15) / 16, .r32Float), mean = tex(&meanTex, 1, 1, .r32Float)
        func pass(_ target: MTLTexture, _ p: MTLRenderPipelineState, clear: Bool = false, _ body: (MTLRenderCommandEncoder) -> Void) {
            let rp = MTLRenderPassDescriptor()
            rp.colorAttachments[0].texture = target
            rp.colorAttachments[0].loadAction = clear ? .clear : .dontCare
            rp.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
            rp.colorAttachments[0].storeAction = .store
            guard let e = cmd.makeRenderCommandEncoder(descriptor: rp) else { return }
            e.setRenderPipelineState(p)
            body(e)
            e.endEncoding()
        }
        var li: Float = linear ? 1 : 0
        if active {
            pass(lumT, gpu.pLum) { e in
                e.setFragmentTexture(cap, index: 0)
                e.setFragmentBytes(&li, length: 4, index: 0)
                e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            }
            for (src, dst, b) in [(lumT, block, SIMD2<UInt32>(16, 16)), (block, mean, SIMD2<UInt32>(UInt32(block.width), UInt32(block.height)))] {
                var bb = b
                pass(dst, gpu.pDown) { e in
                    e.setFragmentTexture(src, index: 0)
                    e.setFragmentBytes(&bb, length: 8, index: 0)
                    e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                }
            }
        }
        pass(mask, gpu.pMask, clear: true) { e in
            guard !rects.isEmpty else { return }
            var size = SIMD2<Float>(Float(w), Float(h))
            rects.withUnsafeBytes { b in
                if b.count <= 4096 { e.setVertexBytes(b.baseAddress!, length: b.count, index: 0) }
                else { e.setVertexBuffer(gpu.device.makeBuffer(bytes: b.baseAddress!, length: b.count), offset: 0, index: 0) }
            }
            e.setVertexBytes(&size, length: MemoryLayout<SIMD2<Float>>.stride, index: 1)
            e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: rects.count)
        }
        var u = ScrU(size: SIMD2(Float(w), Float(h)), debandThr: 3.0 / 255.0, debandRadius: Float(max(4, 16 * Double(h) / 1080)), showMask: showMask ? 1 : 0, linearInput: li, b: opaque ? 1 : 0)
        var profs = profiles
        pass(target, gpu.pFinal, clear: true) { e in
            if !active && !showMask && !opaque { return }
            e.setFragmentTexture(cap, index: 0); e.setFragmentTexture(lumT, index: 1); e.setFragmentTexture(mask, index: 2); e.setFragmentTexture(mean, index: 3)
            e.setFragmentBytes(&u, length: MemoryLayout<ScrU>.stride, index: 0)
            e.setFragmentBytes(&profs, length: MemoryLayout<ScrProfile>.stride * profs.count, index: 1)
            e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }
    }
}
