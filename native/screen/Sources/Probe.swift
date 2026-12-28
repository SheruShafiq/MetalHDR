#if METALHDR_DEBUG
import AppKit
import QuartzCore
import ScreenCaptureKit
import ImageIO
import Metal

// Debug builds only: tries a compositor (backdrop) filter over a small test ramp and
// measures, from an HDR screenshot, what it did to the pixels beneath.
//   {"cmd":"probe","filters":[{"type":"edrGain","set":{"inputAmount":2}}],"edr":true,"hold":0.4}
enum Probe {
    // Each row runs from black to its colour; a flat row is that colour all along (to change the picture's average).
    static let stdRows: [(String, SIMD3<Double>, Bool)] = [("grey", SIMD3(1, 1, 1), false), ("red", SIMD3(1, 0, 0), false), ("green", SIMD3(0, 1, 0), false), ("blue", SIMD3(0, 0, 1), false), ("orange", SIMD3(1, 0.5, 0.1), false)]
    static var rows = stdRows
    static let size = CGSize(width: 512, height: 60), origin = CGPoint(x: 60, y: 140)

    static func window(_ frame: CGRect, level: Int) -> NSWindow {
        let w = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        w.level = NSWindow.Level(rawValue: level)
        w.isOpaque = false; w.backgroundColor = .clear; w.hasShadow = false; w.ignoresMouseEvents = true
        w.isReleasedWhenClosed = false
        w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        return w
    }

    static func ramp() -> CGImage {
        let w = 256, h = rows.count
        var px = [UInt8](repeating: 255, count: w * h * 4)
        for (j, row) in rows.enumerated() { for i in 0..<w {
            let o = (j * w + i) * 4
            let k = row.2 ? 255.0 : Double(i)
            px[o] = UInt8((k * row.1.x).rounded()); px[o + 1] = UInt8((k * row.1.y).rounded()); px[o + 2] = UInt8((k * row.1.z).rounded())
        } }
        let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        return ctx.makeImage()!
    }

    static func value(_ v: Any) -> Any {
        if let d = v as? [String: Any] {
            if let m = d["matrix"] as? [Double], m.count == 20 {
                var f = m.map { Float($0) }
                return NSValue(bytes: &f, objCType: "{CAColorMatrix=ffffffffffffffffffff}")
            }
            if let c = d["color"] as? [Double], c.count >= 3 {
                return CGColor(colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!, components: [c[0], c[1], c[2], c.count > 3 ? c[3] : 1])!
            }
            // A 1-D colour map: n RGB(A) float stops -> a wide image.
            if let s = d["map"] as? [[Double]] {
                var px = s.flatMap { [Float($0[0]), Float($0[1]), Float($0[2]), 1] }
                let ctx = CGContext(data: &px, width: s.count, height: 1, bitsPerComponent: 32, bytesPerRow: s.count * 16, space: CGColorSpace(name: d["space"] as? String == "srgb" ? CGColorSpace.extendedSRGB : CGColorSpace.extendedLinearSRGB)!,
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
                return ctx.makeImage()!
            }
        }
        return v
    }

    @MainActor static func capture() async throws -> (px: [Float], w: Int, h: Int, scale: Double, screenH: Double) {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let main = CGMainDisplayID()
        guard let d = content.displays.first(where: { $0.displayID == main }) ?? content.displays.first else { throw AppError("no display") }
        let cfg = SCStreamConfiguration(preset: .captureHDRScreenshotLocalDisplay)
        let mode = CGDisplayCopyDisplayMode(d.displayID)
        cfg.width = mode?.pixelWidth ?? d.width * 2
        cfg.height = mode?.pixelHeight ?? d.height * 2
        cfg.showsCursor = false
        let img = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(display: d, excludingWindows: []), configuration: cfg)
        let w = img.width, h = img.height
        var px = [Float](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 32, bytesPerRow: w * 16, space: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { throw AppError("no context") }
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        return (px, w, h, Double(w) / Double(d.width), Double(d.height))
    }

    // RGB at 9 points along each row of the ramp.
    static var points = 9
    static func sample(_ c: (px: [Float], w: Int, h: Int, scale: Double, screenH: Double)) -> [String: [[Double]]] {
        var out: [String: [[Double]]] = [:]
        let rowH = size.height / Double(rows.count)
        for (j, row) in rows.enumerated() {
            var vals: [[Double]] = []
            for k in 0..<points {
                let level = (Double(k) * 255 / Double(points - 1)).rounded()
                let x = Int(((origin.x + (level + 0.5) * size.width / 256) * c.scale).rounded(.down))
                let yTop = c.screenH - (origin.y + size.height) + (Double(j) + 0.5) * rowH
                let y = Int((yTop * c.scale).rounded(.down))
                guard x >= 0, y >= 0, x < c.w, y < c.h else { continue }
                let i = (y * c.w + x) * 4
                vals.append([Double(c.px[i]), Double(c.px[i + 1]), Double(c.px[i + 2])].map { ($0 * 10000).rounded() / 10000 })
            }
            out[row.0] = vals
        }
        return out
    }

    static var forceDirectUntil = 0.0   // the zero-delay mode as if an app filled the screen
    static var forceSettings = Settings()
    static var forceBoost = false       // ... in its backlight-boost form
    static func makeLayer(_ r: [String: Any], _ notes: inout [String]) -> CALayer {
        if r["direct"] as? Bool == true, let l = DirectLook.makeLayer() {   // the app's own zero-delay layer
            var st = Store.shared.data.defaults
            if let j = r["settings"], let d = try? JSONSerialization.data(withJSONObject: j), let t = try? JSONDecoder().decode(Settings.self, from: d) { st = t }
            let f = DisplaySession.profile(st, LiveDisplay(linear: nil, edrPotential: 16))
            DirectLook.apply(f, to: l)
            notes.append("look peak \(f.peak) paperWhite \(f.paperWhite) gain \(DirectLook.gain(f))")
            return l
        }
        if r["directColor"] as? Bool == true, let l = DirectLook.makeColorLayer() {   // the app's own second zero-delay layer
            var st = Store.shared.data.defaults
            if let j = r["settings"], let d = try? JSONSerialization.data(withJSONObject: j), let t = try? JSONDecoder().decode(Settings.self, from: d) { st = t }
            let f = DisplaySession.profile(st, LiveDisplay(linear: nil, edrPotential: 16))
            DirectLook.applyColor(f, to: l)
            notes.append("saturation \(DirectLook.saturation(f)) limit \(f.areaLimit) needed \(DirectLook.needsColor(f))")
            return l
        }
        var layer: CALayer = CALayer()
        if r["metal"] as? Bool == true {   // an EDR Metal layer; "present": a clear drawable once, else nothing ever drawn
            let m = CAMetalLayer()
            m.device = ScreenGPU.shared.device; m.pixelFormat = .rgba16Float
            m.colorspace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
            m.wantsExtendedDynamicRangeContent = true; m.isOpaque = false
            m.drawableSize = CGSize(width: 16, height: 16)
            if r["present"] as? Bool == true, let d = m.nextDrawable(), let cmd = ScreenGPU.shared.queue.makeCommandBuffer() {
                let rp = MTLRenderPassDescriptor()
                rp.colorAttachments[0].texture = d.texture; rp.colorAttachments[0].loadAction = .clear
                let v = r["value"] as? Double ?? 0, al = r["alpha"] as? Double ?? 0
                rp.colorAttachments[0].clearColor = MTLClearColor(red: v, green: v, blue: v, alpha: al); rp.colorAttachments[0].storeAction = .store
                cmd.makeRenderCommandEncoder(descriptor: rp)?.endEncoding()
                cmd.present(d); cmd.commit()
            }
            if let o = r["opacity"] as? Double { m.opacity = Float(o) }
            return m
        }
        if r["plain"] as? Bool != true, let cls = NSClassFromString("CABackdropLayer") as? CALayer.Type {
            layer = cls.init()
            layer.setValue(true, forKey: "windowServerAware")
            if let s = r["backdrop"] as? [String: Any] { for (k, val) in s { layer.setValue(val, forKey: k) } }
        }
        if let c = r["background"] as? [Double], c.count == 4 { layer.backgroundColor = CGColor(colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!, components: c.map { CGFloat($0) }) }
        if let cf = r["compositing"] as? String { layer.compositingFilter = cf }
        if r["edr"] as? Bool == true { layer.setValue(true, forKey: "wantsExtendedDynamicRangeContent") }
        var filters: [Any] = []
        if let cls = NSClassFromString("CAFilter") as? NSObject.Type {
            for f in r["filters"] as? [[String: Any]] ?? [] {
                guard let t = f["type"] as? String, let o = cls.perform(NSSelectorFromString("filterWithType:"), with: t)?.takeUnretainedValue() as? NSObject else { notes.append("no filter \(f)"); continue }
                o.perform(NSSelectorFromString("setDefaults"))
                for (k, val) in f["set"] as? [String: Any] ?? [:] { o.setValue(value(val), forKey: k) }
                filters.append(o)
            }
        }
        if !filters.isEmpty { layer.filters = filters }
        if let o = r["opacity"] as? Double { layer.opacity = Float(o) }
        return layer
    }

    @MainActor static func run(_ r: [String: Any]) async throws -> [String: Any] {
        guard let screen = NSScreen.main else { throw AppError("no screen") }
        let frame = CGRect(origin: CGPoint(x: screen.frame.minX + origin.x, y: screen.frame.minY + origin.y), size: size)
        let hold = r["hold"] as? Double ?? 0.4
        points = r["n"] as? Int ?? 9
        rows = stdRows
        if let rr = r["rows"] as? [[String: Any]] {
            rows = rr.compactMap { d in
                guard let c = d["rgb"] as? [Double], c.count == 3 else { return nil }
                return (d["name"] as? String ?? "row", SIMD3(c[0], c[1], c[2]), d["flat"] as? Bool ?? false)
            }
        }
        let base = Int(CGWindowLevelForKey(.statusWindow)) + 2
        let rampW = window(frame, level: base)
        let iv = NSView(frame: CGRect(origin: .zero, size: size))
        let il = CALayer(); il.contents = ramp(); il.magnificationFilter = .nearest; il.contentsGravity = .resize; il.frame = iv.bounds
        iv.layer = il; iv.wantsLayer = true
        rampW.contentView = iv
        rampW.orderFrontRegardless()
        var wins = [rampW]
        defer { wins.forEach { $0.orderOut(nil) } }
        try await Task.sleep(nanoseconds: UInt64(hold * 1e9))
        let before = sample(try await capture())

        // Several filter stacks in one go: {"batch":[{"name":…,"layers":[…]}, …]} -> "results":[{name, after}, …]
        if let batch = r["batch"] as? [[String: Any]] {
            var results: [[String: Any]] = []
            for item in batch {
                var notes: [String] = []
                var mine: [NSWindow] = []
                for (n, spec) in (item["layers"] as? [[String: Any]] ?? [item]).enumerated() {
                    let fw = window(frame, level: base + 1 + n)
                    let v = NSView(frame: CGRect(origin: .zero, size: size))
                    let layer = makeLayer(spec, &notes)
                    layer.frame = v.bounds
                    v.layer = layer; v.wantsLayer = true
                    fw.contentView = v
                    fw.orderFrontRegardless()
                    mine.append(fw); wins.append(fw)
                }
                try await Task.sleep(nanoseconds: UInt64((item["settle"] as? Double ?? r["settle"] as? Double ?? hold) * 1e9))
                let after = sample(try await capture())
                mine.forEach { $0.orderOut(nil) }
                results.append(["name": item["name"] as? String ?? "", "after": after, "notes": notes])
            }
            return ["ok": true, "edrNow": Double(screen.maximumExtendedDynamicRangeColorComponentValue), "before": before, "results": results]
        }
        var notes: [String] = []
        let specs = r["layers"] as? [[String: Any]] ?? [r]
        var kind = ""
        for (n, spec) in specs.enumerated() {
            let fw = window(frame, level: base + 1 + n)
            let v = NSView(frame: CGRect(origin: .zero, size: size))
            let layer = makeLayer(spec, &notes)
            layer.frame = v.bounds
            v.layer = layer; v.wantsLayer = true
            fw.contentView = v
            fw.orderFrontRegardless()
            wins.append(fw)
            kind += String(describing: type(of: layer)) + " "
        }
        // Optional: a small real HDR layer next to the ramp, to open the display's headroom.
        if let t = r["trigger"] as? Double {
            let tw = window(CGRect(x: frame.maxX + 4, y: frame.minY, width: 8, height: 8), level: base + 1)
            let tv = NSView(frame: CGRect(x: 0, y: 0, width: 8, height: 8))
            let tl = CALayer(); tl.frame = tv.bounds
            tl.setValue(true, forKey: "wantsExtendedDynamicRangeContent")
            tl.backgroundColor = CGColor(colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!, components: [t, t, t, 1])
            tv.layer = tl; tv.wantsLayer = true
            tw.contentView = tv
            tw.orderFrontRegardless()
            wins.append(tw)
        }
        try await Task.sleep(nanoseconds: UInt64((r["settle"] as? Double ?? hold) * 1e9))
        let edr = screen.maximumExtendedDynamicRangeColorComponentValue
        let cap = try await capture()
        let after = sample(cap)
        if let path = r["dump"] as? String {   // the bottom-left 700 x 320 points, clipped to SDR
            let cw = Int(700 * cap.scale), ch = Int(320 * cap.scale)
            var b = [UInt8](repeating: 255, count: cw * ch * 4)
            for y in 0..<ch { for x in 0..<cw {
                let i = ((cap.h - ch + y) * cap.w + x) * 4
                for k in 0..<3 { b[(y * cw + x) * 4 + k] = UInt8(max(0, min(1, pow(Double(cap.px[i + k]), 1 / 2.2))) * 255) }
            } }
            if let ctx = CGContext(data: &b, width: cw, height: ch, bitsPerComponent: 8, bytesPerRow: cw * 4, space: CGColorSpace(name: CGColorSpace.displayP3)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
               let img = ctx.makeImage(), let dst = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, "public.png" as CFString, 1, nil) {
                CGImageDestinationAddImage(dst, img, nil); CGImageDestinationFinalize(dst)
            }
            notes.append("capture \(cap.w)x\(cap.h) scale \(cap.scale) screenH \(cap.screenH) frame \(frame) ramp visible \(rampW.isVisible) on \(String(describing: rampW.screen?.frame))")
        }
        return ["ok": true, "edrNow": Double(edr), "before": before, "after": after, "notes": notes, "layer": kind]
    }

    // What a full-screen compositor filter costs a game: a synthetic GPU load runs flat out while
    // the whole screen is redrawn every refresh (an invisible, fully transparent animated layer),
    // first alone, then with the given layer(s) over the whole screen. ms per load frame for each.
    @MainActor static func cost(_ r: [String: Any]) async throws -> [String: Any] {
        guard let screen = NSScreen.main else { throw AppError("no screen") }
        let seconds = r["seconds"] as? Double ?? 3
        let gpu = ScreenGPU.shared, dev = gpu.device
        let base = Int(CGWindowLevelForKey(.statusWindow)) + 2
        let aw = window(screen.frame, level: base)
        let av = NSView(frame: CGRect(origin: .zero, size: screen.frame.size))
        let ml = CAMetalLayer()
        ml.device = dev; ml.pixelFormat = .bgra8Unorm; ml.isOpaque = false; ml.framebufferOnly = true
        ml.contentsScale = screen.backingScaleFactor; ml.frame = av.bounds
        ml.drawableSize = CGSize(width: screen.frame.width * screen.backingScaleFactor, height: screen.frame.height * screen.backingScaleFactor)
        av.layer = ml; av.wantsLayer = true
        aw.contentView = av
        aw.orderFrontRegardless()
        var wins = [aw]
        defer { wins.forEach { $0.orderOut(nil) } }
        final class Flag: @unchecked Sendable { var stop = false; var presented = 0; var loadFrames = 0 }
        let flag = Flag()
        let q = dev.makeCommandQueue()!
        Thread.detachNewThread {
            while !flag.stop {
                autoreleasepool {
                    guard let d = ml.nextDrawable(), let cmd = q.makeCommandBuffer() else { return }
                    let rp = MTLRenderPassDescriptor()
                    rp.colorAttachments[0].texture = d.texture; rp.colorAttachments[0].loadAction = .clear
                    rp.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0); rp.colorAttachments[0].storeAction = .store
                    cmd.makeRenderCommandEncoder(descriptor: rp)?.endEncoding()
                    cmd.present(d); cmd.commit(); flag.presented += 1
                }
            }
        }
        // The load: Bench's "game" shader into a display-size texture, as fast as it goes.
        func makePipe() throws -> MTLRenderPipelineState {
            let lib = try dev.makeLibrary(source: Bench.gameShader, options: nil)
            let pd = MTLRenderPipelineDescriptor()
            pd.vertexFunction = lib.makeFunction(name: "gvs"); pd.fragmentFunction = lib.makeFunction(name: "gfs"); pd.colorAttachments[0].pixelFormat = .rgba16Float
            return try dev.makeRenderPipelineState(descriptor: pd)
        }
        let pipe = try makePipe()
        let W = Int(ml.drawableSize.width), H = Int(ml.drawableSize.height)
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: W, height: H, mipmapped: false)
        td.usage = [.renderTarget, .shaderRead]; td.storageMode = .private
        let src = dev.makeTexture(descriptor: td)!, dst = dev.makeTexture(descriptor: td)!
        let lq = dev.makeCommandQueue()!
        func load(_ secs: Double) async -> (ms: Double, fps: Double) {
            await withCheckedContinuation { (k: CheckedContinuation<(ms: Double, fps: Double), Never>) in
                Thread.detachNewThread {
                    let t0 = CACurrentMediaTime(); var n = 0; let p0 = flag.presented
                    while CACurrentMediaTime() - t0 < secs {
                        autoreleasepool {
                            let cmd = lq.makeCommandBuffer()!
                            let rp = MTLRenderPassDescriptor()
                            rp.colorAttachments[0].texture = dst; rp.colorAttachments[0].loadAction = .dontCare; rp.colorAttachments[0].storeAction = .store
                            let e = cmd.makeRenderCommandEncoder(descriptor: rp)!
                            var kk = Float(n) * 0.01
                            e.setRenderPipelineState(pipe); e.setFragmentTexture(src, index: 0); e.setFragmentBytes(&kk, length: 4, index: 0)
                            e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3); e.endEncoding()
                            cmd.commit(); cmd.waitUntilCompleted(); n += 1
                        }
                    }
                    let dt = CACurrentMediaTime() - t0
                    k.resume(returning: (dt / Double(max(n, 1)) * 1000, Double(flag.presented - p0) / dt))
                }
            }
        }
        _ = await load(0.5)
        var out: [String: Any] = ["ok": true]
        let a = await load(seconds)
        out["alone"] = ["msPerFrame": a.ms, "screenFps": a.fps]
        var notes: [String] = []
        for (n, spec) in (r["layers"] as? [[String: Any]] ?? []).enumerated() {
            let fw = window(screen.frame, level: base + 1 + n)
            let v = NSView(frame: CGRect(origin: .zero, size: screen.frame.size))
            let layer = makeLayer(spec, &notes)
            layer.frame = v.bounds
            v.layer = layer; v.wantsLayer = true
            fw.contentView = v
            fw.orderFrontRegardless()
            wins.append(fw)
        }
        try await Task.sleep(nanoseconds: 400_000_000)
        let b = await load(seconds)
        out["withLayers"] = ["msPerFrame": b.ms, "screenFps": b.fps]
        out["addedMs"] = b.ms - a.ms
        out["notes"] = notes
        flag.stop = true
        return out
    }
}

// Brightness of the whole screen, many times a second, written to a file: shows a flash that one still screenshot misses.
//   {"cmd":"probe","flash":true,"seconds":6,"path":"/x.txt"}   returns at once; lines are "ms mean max fractionAboveSDR"
enum FlashLog {
    @MainActor static func run(_ r: [String: Any]) async throws -> [String: Any] {
        let secs = r["seconds"] as? Double ?? 5
        let path = r["path"] as? String ?? NSTemporaryDirectory() + "metalhdr-flash.txt"
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let main = CGMainDisplayID()
        guard let d = content.displays.first(where: { $0.displayID == main }) ?? content.displays.first else { throw AppError("no display") }
        let cfg = SCStreamConfiguration(preset: .captureHDRScreenshotLocalDisplay)
        var w = 192, h = 124
        if let a = r["region"] as? [Double], a.count == 4 {   // points, from the top left: measure only this part
            cfg.sourceRect = CGRect(x: a[0], y: a[1], width: a[2], height: a[3])
            w = 128; h = max(8, Int(128 * a[3] / a[2]))
        }
        cfg.width = w; cfg.height = h
        cfg.showsCursor = false
        let filter = SCContentFilter(display: d, excludingWindows: [])
        Task.detached { [w, h] in
            let t0 = CACurrentMediaTime()
            var lines: [String] = []
            var px = [Float](repeating: 0, count: w * h * 4)
            while CACurrentMediaTime() - t0 < secs {
                guard let img = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg) else { continue }
                let t = (CACurrentMediaTime() - t0) * 1000
                guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 32, bytesPerRow: w * 16, space: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { break }
                ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
                var sum = 0.0, mx = 0.0, over = 0
                for i in 0..<(w * h) {
                    let l = 0.2290 * Double(px[i * 4]) + 0.6917 * Double(px[i * 4 + 1]) + 0.0793 * Double(px[i * 4 + 2])
                    sum += l; if l > mx { mx = l }; if l > 1.02 { over += 1 }
                }
                lines.append(String(format: "%.0f %.4f %.3f %.4f", t, sum / Double(w * h), mx, Double(over) / Double(w * h)))
            }
            try? lines.joined(separator: "\n").write(toFile: path, atomically: true, encoding: .utf8)
        }
        return ["ok": true, "path": path]
    }
}
// Frame pacing of what is on screen: a tiny capture of the display; the display time of every new picture, and marks.
// File lines: "F ms" (a new picture shown at ms) and "M ms label".
enum PaceLog {
    final class Out: NSObject, SCStreamOutput, SCStreamDelegate {
        var lines: [String] = []
        let lock = NSLock()
        let t0 = CACurrentMediaTime()
        func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
            guard type == .screen, let att = (CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
                  let raw = att[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete, let t = att[.displayTime] as? UInt64 else { return }
            lock.withLock { lines.append(String(format: "F %.3f", (DisplaySession.seconds(t) - t0) * 1000)) }
        }
        func mark(_ s: String) { lock.withLock { lines.append(String(format: "M %.3f %@", (CACurrentMediaTime() - t0) * 1000, s)) } }
    }
    static var out: Out?
    static var stream: SCStream?
    @MainActor static func start() async throws {
        if stream != nil { await stop(nil) }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let d = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else { throw AppError("no display") }
        let cfg = SCStreamConfiguration()
        cfg.width = 192; cfg.height = 124
        let hz = CGDisplayCopyDisplayMode(d.displayID)?.refreshRate ?? 120
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(hz > 0 ? hz : 120))
        cfg.queueDepth = 8; cfg.showsCursor = false; cfg.capturesAudio = false
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        let o = Out()
        let s = SCStream(filter: SCContentFilter(display: d, excludingWindows: []), configuration: cfg, delegate: o)
        try s.addStreamOutput(o, type: .screen, sampleHandlerQueue: DispatchQueue(label: "metalhdr.pace", qos: .userInteractive))
        try await s.startCapture()
        out = o; stream = s
    }
    static func mark(_ s: String) { out?.mark(s) }
    @MainActor static func stop(_ path: String?) async {
        if let s = stream { try? await s.stopCapture() }
        if let path, let o = out { try? o.lock.withLock({ o.lines.joined(separator: "\n") }).write(toFile: path, atomically: true, encoding: .utf8) }
        stream = nil; out = nil
    }

    // In a live full-screen game with zero delay on: alternate what the zero-delay layer shows and record the pacing.
    //   {"cmd":"probe","ab":[{"name":"none"},{"name":"normal"},{"name":"x","layers":[…]}],"seconds":3,"cycles":8,"path":"/x.txt"}
    // "none" hides the layer (plain SDR), "normal" is the app's own look, anything with "layers" is a test stack.
    @MainActor static func ab(_ r: [String: Any]) async throws -> [String: Any] {
        guard let s = Engine.shared.sessions.values.first else { throw AppError("not running") }
        let phases = r["ab"] as? [[String: Any]] ?? []
        let secs = r["seconds"] as? Double ?? 3, cycles = r["cycles"] as? Int ?? 5
        let path = r["path"] as? String ?? NSTemporaryDirectory() + "metalhdr-ab.txt"
        guard s.isDirect else { throw AppError("zero delay isn't on") }
        try await start()
        try await Task.sleep(nanoseconds: 500_000_000)
        var note = "done"
        outer: for c in 0..<cycles {
            for p in phases {
                guard s.isDirect else { note = "zero delay left during cycle \(c)"; break outer }
                let name = p["name"] as? String ?? "?"
                s.debugShow(name == "none" ? .none : name == "normal" ? .normal : .test(p["layers"] as? [[String: Any]] ?? []))
                mark(name)
                try await Task.sleep(nanoseconds: UInt64(secs * 1e9))
                mark("#\(name) edr=\(NSScreen.main?.maximumExtendedDynamicRangeColorComponentValue ?? 0)")
            }
        }
        mark("end")
        s.debugShow(.normal)
        await stop(path)
        return ["ok": true, "path": path, "note": note]
    }
}
#endif
