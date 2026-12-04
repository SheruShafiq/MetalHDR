import AppKit
import CoreMedia
import CoreVideo
import Metal
import QuartzCore
import ScreenCaptureKit

struct MaskRect { var r: SIMD4<Float>; var idx: UInt32; var radius: Float; var pad = SIMD2<Float>(0, 0) }
struct ScrProfile {
    var gamma: Float, paperWhite: Float, pRel: Float, peak: Float
    var saturation: Float, colorMix: Float, wideColor: Float, specPop: Float
    var deband: Float, toe: Float = 0, black: Float = 0, c: Float = 0
}
struct ScrU { var size: SIMD2<Float>; var debandThr: Float; var debandRadius: Float; var showMask: Float; var a: Float = 0, b: Float = 0, c: Float = 0 }
struct ScrIn { var linearInput: Float; var a: Float = 0, b: Float = 0, c: Float = 0 }

// GPU state shared by every display.
final class ScreenGPU {
    static let shared = try! ScreenGPU()
    let device: MTLDevice
    let queue: MTLCommandQueue
    let pSig, pLum, pMask, pFinal: MTLRenderPipelineState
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
        pSig = try pipe("vs", "scr_sig", .rgba16Float)
        pLum = try pipe("vs", "lum", .r16Float)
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
    private var stream: SCStream?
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
        window.title = "MetalHDR overlay"
        let v = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
        v.wantsLayer = true
        metalLayer.device = gpu.device
        metalLayer.pixelFormat = .rgba16Float
        metalLayer.colorspace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
        metalLayer.wantsExtendedDynamicRangeContent = true
        metalLayer.isOpaque = false
        metalLayer.framebufferOnly = true
        metalLayer.contentsScale = screen.backingScaleFactor
        metalLayer.frame = v.bounds
        v.layer = metalLayer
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
        setStat(["format": fourcc(cfg.pixelFormat), "colorSpace": cfg.colorSpaceName as String])
    }

    func stop() async {
        if let s = stream { try? await s.stopCapture() }
        stream = nil
        await MainActor.run { self.window.orderOut(nil) }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Log.write("display \(displayID): capture stopped: \(error.localizedDescription)")
        setStat(["error": error.localizedDescription])
        DispatchQueue.main.async { NotificationCenter.default.post(name: Engine.streamFailed, object: self) }
    }

    private func setStat(_ kv: [String: Any]) { statLock.withLock { for (k, v) in kv { _stats[k] = v } } }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sb.isValid,
              let att = (CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              let raw = att[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let pb = CMSampleBufferGetImageBuffer(sb) else { return }
        frames += 1
        render(pb)
    }

    // Redraw with the last frame (settings / window changes without new pixels).
    private var lastPB: CVPixelBuffer?
    func refresh() { queue.async { if let pb = self.lastPB { self.render(pb) } } }

    private let pipeline = ScreenPipeline()

    private func render(_ pb: CVPixelBuffer) {
        lastPB = pb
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

        guard let drawable = metalLayer.nextDrawable(), let cmd = gpu.queue.makeCommandBuffer() else { return }
        pipeline.encode(cap: capT, linear: linear, rects: rects, profiles: profiles, active: onCount > 0, showMask: showMask, target: drawable.texture, cmd: cmd)
        cmd.addCompletedHandler { [weak self] c in
            guard let self else { return }
            self.gpuMs = self.gpuMs * 0.9 + (c.gpuEndTime - c.gpuStartTime) * 1000 * 0.1
        }
        cmd.present(drawable)
        cmd.commit()
        drawn += 1
        let now = CACurrentMediaTime()
        if now - lastFpsT >= 1 {
            fps = Double(drawn) / (now - lastFpsT); drawn = 0; lastFpsT = now
        }
        setStat(["size": [w, h], "fps": (fps * 10).rounded() / 10, "frames": frames, "gpuMs": (gpuMs * 100).rounded() / 100,
                 "maskMs": (maskMs * 100).rounded() / 100, "windowsOn": onCount, "captureFormat": fourcc(pf), "linear": linear])
    }

    // Window rectangles back to front, each with its app's profile slot (0 = off),
    // and the profiles (slot 0 unused).
    private var bundleCache: [pid_t: String] = [:]
    private func bundle(_ pid: pid_t) -> String {
        if let c = bundleCache[pid] { return c }
        let b = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "pid:\(pid)"
        bundleCache[pid] = b
        return b
    }

    static let baseLevel = Int(CGWindowLevelForKey(.mainMenuWindow)) - 1
    private var level = baseLevel, raisedFor: pid_t = 0

    // Some full-screen games and streams (SDL apps such as Moonlight, for one) put their
    // window above the menu bar, so above our overlay too. While such a window of an app
    // with HDR on covers the display, the overlay goes right above it. Only for the app in
    // front (or the one it's already raised for), so other tools' see-through windows don't count.
    static func overlayLevel(_ list: [[String: Any]], display: CGRect, apps: Set<pid_t>, on: (pid_t) -> Bool) -> (level: Int, pid: pid_t) {
        for info in list {   // front to back
            guard let layer = info[kCGWindowLayer as String] as? Int, layer >= baseLevel,
                  layer <= Int(CGShieldingWindowLevel()),
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t, apps.contains(pid),
                  let bd = info[kCGWindowBounds as String] as? NSDictionary, let b = CGRect(dictionaryRepresentation: bd),
                  (info[kCGWindowAlpha as String] as? Double ?? 1) > 0.01 else { continue }
            let r = b.intersection(display)
            if !r.isNull, r.width >= display.width - 1, r.height >= display.height * 0.9, on(pid) { return (layer + 1, pid) }
        }
        return (baseLevel, 0)
    }

    private func buildMask(w: Int, h: Int) -> ([MaskRect], [ScrProfile], Int) {
        let d = Store.shared.data
        var profiles = [ScrProfile(gamma: 2.2, paperWhite: 1, pRel: 1, peak: 1, saturation: 1, colorMix: 0, wideColor: 0, specPop: 0, deband: 0)]
        guard d.master else { return ([], profiles, 0) }
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return ([], profiles, 0) }
        let want = DisplaySession.overlayLevel(list, display: pointBounds, apps: [Engine.shared.frontPID, raisedFor]) { pid in
            let b = bundle(pid)
            return pid != getpid() && !systemBundles.contains(b) && Store.shared.isEnabled(b, data: d)
        }
        raisedFor = want.pid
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

    func profile(_ s: Settings) -> ScrProfile { DisplaySession.profile(s, live) }
    static func profile(_ s: Settings, _ live: LiveDisplay?) -> ScrProfile {
        let c = screenCurve(s, live)
        guard s.hdr else { return ScrProfile(gamma: 1, paperWhite: 1, pRel: 1, peak: 1, saturation: 1, colorMix: 0, wideColor: 0, specPop: 0, deband: 0) }
        return ScrProfile(gamma: Float(c.gamma), paperWhite: Float(c.paperWhite), pRel: Float(c.pRel), peak: Float(c.peak),
                          saturation: Float(c.saturation), colorMix: Float(c.colorMix), wideColor: Float(s.wideColor / 100),
                          specPop: Float(s.specularPop / 100), deband: s.deband ? 1 : 0,
                          toe: Float(0.214 * pow(0.0035 / 0.214, c.gamma)), black: Float(srgbToLinear(16 / 255 * max(s.contrast, 0) / 50)))
    }
}

// HDR follows the screen's brightness: the nits settings are what you get with the
// screen at full brightness, and scale down with it, so dimming the screen dims HDR
// equally. (The player keeps absolute nits.)
func fullWhiteNits(_ s: Settings) -> Double { (displayModels[s.display] ?? displayModels["xdr"]!).sdrMax ?? s.customSdrMax }
func srgbToLinear(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
// The curve, on linear SDR light x (1 = SDR white), in shader terms:
//   x' = x, parted around 50% grey by gamma        contrast (1 = as in SDR); the darkest go to 0
//   out = paperWhite toe(x') + (peak - paperWhite) x' ^ pRel
// paperWhite is solved so that 50% grey lands on the middle grey setting. With the stock
// settings it's 1 to within a few percent, so shadows look as they do in SDR.
// The toe darkens only near-black (under about 4 nits at full brightness).
func screenCurve(_ s: Settings, _ live: LiveDisplay?) -> CurveParams {
    var t = s
    let k = sdrWhiteNits(s, live) / fullWhiteNits(s)
    if let p = (displayModels[s.display] ?? displayModels["xdr"]!).peakNits { t.peakNits = min(t.peakNits, p) }   // before scaling
    t.peakNits *= k
    t.midGreyNits *= k
    var c = curveParams(t, live)
    let boost = 3.5
    c.gamma = 1 + s.contrast / (s.contrast > 0 ? 80 : 250)
    let x = srgbToLinear(0.5), xb = pow(x, boost)
    c.paperWhite = min(max((t.midGreyNits / c.sdrWhite - c.peak * xb) / (x - xb), 0.01), c.peak)
    c.pRel = boost
    return c
}

func fourcc(_ v: OSType) -> String {
    let s = String(format: "%c%c%c%c", (v >> 24) & 255, (v >> 16) & 255, (v >> 8) & 255, v & 255)
    return s.allSatisfy { $0.isASCII && !$0.isWhitespace || $0 == " " } ? s : String(v)
}

// The GPU passes for one display (SIG -> LUM -> MASK -> FINAL), separate from
// capture so tests can run it on synthetic frames.
final class ScreenPipeline {
    private let gpu = ScreenGPU.shared
    private var sigTex, lumTex, maskTex: MTLTexture?

    private func tex(_ t: inout MTLTexture?, _ w: Int, _ h: Int, _ f: MTLPixelFormat) -> MTLTexture {
        if let t, t.width == w, t.height == h { return t }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: f, width: w, height: h, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]; d.storageMode = .private
        t = gpu.device.makeTexture(descriptor: d)
        return t!
    }

    func encode(cap: MTLTexture, linear: Bool, rects: [MaskRect], profiles: [ScrProfile], active: Bool, showMask: Bool, target: MTLTexture, cmd: MTLCommandBuffer) {
        let w = cap.width, h = cap.height
        let sig = tex(&sigTex, w, h, .rgba16Float)
        let lumT = tex(&lumTex, (w + 15) / 16, (h + 15) / 16, .r16Float)
        let mask = tex(&maskTex, w, h, .r8Uint)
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
        if active {
            var si = ScrIn(linearInput: linear ? 1 : 0)
            pass(sig, gpu.pSig) { e in
                e.setFragmentTexture(cap, index: 0)
                e.setFragmentBytes(&si, length: MemoryLayout<ScrIn>.stride, index: 0)
                e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            }
            if profiles.contains(where: { $0.specPop > 0 }) {
                pass(lumT, gpu.pLum) { e in e.setFragmentTexture(sig, index: 0); e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3) }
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
        var u = ScrU(size: SIMD2(Float(w), Float(h)), debandThr: 3.0 / 255.0, debandRadius: Float(max(4, 16 * Double(h) / 1080)), showMask: showMask ? 1 : 0)
        var profs = profiles
        pass(target, gpu.pFinal, clear: true) { e in
            if !active && !showMask { return }
            e.setFragmentTexture(sig, index: 0); e.setFragmentTexture(lumT, index: 1); e.setFragmentTexture(mask, index: 2)
            e.setFragmentBytes(&u, length: MemoryLayout<ScrU>.stride, index: 0)
            e.setFragmentBytes(&profs, length: MemoryLayout<ScrProfile>.stride * profs.count, index: 1)
            e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }
    }
}
