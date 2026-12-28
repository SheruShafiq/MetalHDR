import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import Metal
import UniformTypeIdentifiers

// Offscreen rendering, for tests and benchmarks (no window):
//   --render <file> [--at <seconds>] [--size WxH] [--settings '<json>']
//           [--png out.png]          the result, linear P3 scaled by 1/--exposure (default 1), clipped, sRGB-encoded P3 PNG
//           [--signal-png out.png]   the processed SDR signal (forces HDR off, wide colour 0): for PSNR against a reference
//           [--raw out.f16]          the result as raw RGBA half floats (width*height*4)
//           [--frames N]             render N times and report GPU time
// Prints JSON with what ran, the curve, GPU time and some pixel values.
enum RenderCLI {
    static func fail(_ m: String) -> Int32 { FileHandle.standardError.write(Data("error: \(m)\n".utf8)); return 1 }

    static func run(_ a: [String]) -> Int32 {
        func arg(_ k: String) -> String? { a.firstIndex(of: k).flatMap { $0 + 1 < a.count ? a[$0 + 1] : nil } }
        guard let path = arg("--render") else { return fail("--render <file>") }
        let at = Double(arg("--at") ?? "") ?? 0
        var settings = Settings()
        if let j = arg("--settings") {
            guard let d = j.data(using: .utf8), let s = try? JSONDecoder().decode(Settings.self, from: d) else { return fail("bad --settings JSON") }
            settings = s
        }
        let signalOut = arg("--signal-png")
        if signalOut != nil { settings.hdr = false; settings.wideColor = 0; settings.view = "normal" }
        let live = LiveDisplay(linear: Double(arg("--linear") ?? ""), edrPotential: Double(arg("--edr") ?? "") ?? 16)

        // --warm N: run the N frames before it through the pipeline first (temporal models need history).
        let warm = max(0, Int(arg("--warm") ?? "") ?? 0)
        let frames = decodeFrames(path, at: at, count: warm + 1)
        guard let (frame, pts) = frames.last else { return fail("can't decode a frame of \(path) at \(at) s") }
        let sw = CVPixelBufferGetWidth(frame), sh = CVPixelBufferGetHeight(frame)
        var ow = sw, oh = sh
        if let sz = arg("--size") {
            let p = sz.split(separator: "x").compactMap { Int($0) }
            if p.count == 2 { ow = p[0]; oh = p[1] }
        }
        let r: Renderer
        do { r = try Renderer() } catch { return fail("Metal: \(error)") }
        r.neural.waitForLoad = true
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: ow, height: oh, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = .shared
        guard let target = r.device.makeTexture(descriptor: d) else { return fail("texture") }

        for (f, t) in frames.dropLast() {
            guard let cmd = r.queue.makeCommandBuffer() else { return fail("command buffer") }
            r.encode(frame: f, pts: t, target: target, settings: settings, live: live, cmd: cmd)
            cmd.commit(); cmd.waitUntilCompleted()
        }
        let n = max(1, Int(arg("--frames") ?? "") ?? 1)
        var gpu: [Double] = []
        for _ in 0..<n {
            guard let cmd = r.queue.makeCommandBuffer() else { return fail("command buffer") }
            r.encode(frame: frame, pts: pts, target: target, settings: settings, live: live, cmd: cmd)
            cmd.commit()
            cmd.waitUntilCompleted()
            if let e = cmd.error { return fail("GPU: \(e)") }
            gpu.append((cmd.gpuEndTime - cmd.gpuStartTime) * 1000)
        }

        var px = [Float16](repeating: 0, count: ow * oh * 4)
        target.getBytes(&px, bytesPerRow: ow * 8, from: MTLRegionMake2D(0, 0, ow, oh), mipmapLevel: 0)
        let f = px.map { Float($0) }
        if let o = arg("--raw") { try? Data(bytes: px, count: px.count * 2).write(to: URL(fileURLWithPath: o)) }
        if let o = arg("--png") { writePNG(f, ow, oh, URL(fileURLWithPath: o), exposure: Float(arg("--exposure") ?? "") ?? 1, signal: false) }
        if let o = signalOut { writePNG(f, ow, oh, URL(fileURLWithPath: o), exposure: 1, signal: true) }

        let st = r.stats
        func pix(_ x: Int, _ y: Int) -> [Double] { let i = (y * ow + x) * 4; return [Double(f[i]), Double(f[i + 1]), Double(f[i + 2])] }
        var maxV = 0.0, sum = 0.0
        for i in stride(from: 0, to: f.count, by: 4) { let m = Double(max(f[i], f[i + 1], f[i + 2])); maxV = max(maxV, m); sum += Double(f[i + 1]) }
        let sorted = gpu.dropFirst(min(3, gpu.count - 1)).sorted()
        let c = st.curve
        let out: [String: Any] = [
            "source": [sw, sh], "output": [ow, oh], "pts": pts.seconds,
            "pixelFormat": fourcc(CVPixelBufferGetPixelFormatType(frame)),
            "level": st.level, "upscaler": st.upscaler, "appleError": st.appleError ?? NSNull(),
            "appleSupported": AppleScaler.supported,
            "neuralMs": st.neuralMs, "neuralError": st.neuralError ?? NSNull(),
            "gpuMs": sorted.isEmpty ? 0 : sorted[sorted.count / 2],
            "curve": c.map { ["sdrWhite": $0.sdrWhite, "peakNits": $0.peakNits, "gamma": Double($0.look.gamma), "paperWhite": Double($0.look.paperWhite), "pRel": Double($0.look.pRel), "peak": Double($0.look.peak),
                               "toe": Double($0.look.toe), "black": Double($0.look.black), "saturation": Double($0.look.saturation)] } ?? NSNull(),
            "center": pix(ow / 2, oh / 2), "max": maxV, "meanG": sum / Double(ow * oh),
        ]
        print(jsonString(out))
        return 0
    }

    static func fourcc(_ v: OSType) -> String { String(format: "%c%c%c%c", (v >> 24) & 255, (v >> 16) & 255, (v >> 8) & 255, v & 255) }

    // First frame at or after `at`, as YCbCr (what the player gets from AVPlayer: 8-bit, or 10-bit for HDR).
    static func decodeFrames(_ path: String, at: Double, count: Int) -> [(CVPixelBuffer, CMTime)] {
        let asset = AVURLAsset(url: URL(fileURLWithPath: path))
        let sem = DispatchSemaphore(value: 0)
        var track: AVAssetTrack?, hdr = false
        Task {
            track = try? await asset.loadTracks(withMediaType: .video).first
            hdr = PlaybackEngine.hdrKind((try? await track?.load(.formatDescriptions)) ?? []) != nil
            sem.signal()
        }
        sem.wait()
        guard let track, let reader = try? AVAssetReader(asset: asset) else { return [] }
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: hdr ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ])
        out.alwaysCopiesSampleData = false
        reader.add(out)
        reader.timeRange = CMTimeRange(start: CMTime(seconds: max(0, at - 1 - Double(count) / 24), preferredTimescale: 600), duration: .positiveInfinity)
        guard reader.startReading() else { return [] }
        var got: [(CVPixelBuffer, CMTime)] = []
        while let sb = out.copyNextSampleBuffer() {
            guard let pb = CMSampleBufferGetImageBuffer(sb) else { continue }
            let t = CMSampleBufferGetPresentationTimeStamp(sb)
            got.append((pb, t))
            if got.count > count { got.removeFirst() }
            if t.seconds >= at - 0.001 { break }
        }
        reader.cancelReading()
        return got
    }

    static func writePNG(_ f: [Float], _ w: Int, _ h: Int, _ url: URL, exposure: Float, signal: Bool) {
        // P3 linear -> Rec.709 linear (inverse of toP3), for the signal output.
        let inv: [Float] = [1.2249401, -0.2249404, 0.0, -0.0420569, 1.0420571, 0.0, -0.0196376, -0.0786361, 1.0982735]
        func oetf709(_ l: Float) -> Float { l < 0.018 ? 4.5 * l : 1.099 * pow(l, 0.45) - 0.099 }
        func srgb(_ l: Float) -> Float { l <= 0.0031308 ? 12.92 * l : 1.055 * pow(l, 1 / 2.4) - 0.055 }
        var bytes = [UInt8](repeating: 255, count: w * h * 4)
        for i in 0..<(w * h) {
            var r = f[i * 4], g = f[i * 4 + 1], b = f[i * 4 + 2]
            if signal {
                let r7 = inv[0] * r + inv[1] * g + inv[2] * b, g7 = inv[3] * r + inv[4] * g + inv[5] * b, b7 = inv[6] * r + inv[7] * g + inv[8] * b
                r = oetf709(max(0, r7)); g = oetf709(max(0, g7)); b = oetf709(max(0, b7))
            } else {
                r = srgb(min(1, max(0, r / exposure))); g = srgb(min(1, max(0, g / exposure))); b = srgb(min(1, max(0, b / exposure)))
            }
            bytes[i * 4] = UInt8(min(255, max(0, (r * 255).rounded())))
            bytes[i * 4 + 1] = UInt8(min(255, max(0, (g * 255).rounded())))
            bytes[i * 4 + 2] = UInt8(min(255, max(0, (b * 255).rounded())))
        }
        let cs = signal ? CGColorSpace(name: CGColorSpace.itur_709)! : CGColorSpace(name: CGColorSpace.displayP3)!
        guard let prov = CGDataProvider(data: Data(bytes) as CFData),
              let img = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: cs,
                                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: prov, decode: nil,
                                shouldInterpolate: false, intent: .defaultIntent),
              let dst = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dst, img, nil)
        CGImageDestinationFinalize(dst)
    }
}
