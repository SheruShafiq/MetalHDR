import Foundation
import Metal
import QuartzCore

// MetalHDR --self-test: runs the GPU pipeline on synthetic captures (no
// screen capture, no window, no permission) and checks the rules:
//   * pixels of an app with HDR on get the RTX curve (50% grey -> middle grey nits,
//     white -> peak), in both capture formats (HDR half-float, 8-bit sRGB)
//   * a window of an app with HDR off in front of it stays untouched (alpha 0)
//   * outside rounded window corners stays untouched
//   * pixels already above SDR white (HDR video) stay untouched
//   * nothing outside windows is touched
// and times the pipeline at the display's full resolution. Prints JSON.
enum SelfTest {
    static func run() -> Int32 {
        let gpu = ScreenGPU.shared
        var checks: [[String: Any]] = []
        var failed = 0
        func check(_ ok: Bool, _ what: String, _ detail: Any = "") {
            checks.append(["ok": ok, "check": what, "detail": "\(detail)"])
            if !ok { failed += 1 }
        }
        var s = StoreData.initialDefaults
        s.brightnessAuto = true
        let live = LiveDisplay(linear: 0.5, edrPotential: 16)
        let c = screenCurve(s, live)
        let prof = DisplaySession.profile(s, live)
        var noSpec = s; noSpec.specularPop = 0; noSpec.deband = false
        let profFlat = DisplaySession.profile(noSpec, live)
        let off = ScrProfile(gamma: 2.2, paperWhite: 1, pRel: 1, peak: 1, saturation: 1, colorMix: 0, wideColor: 0, specPop: 0, deband: 0)

        let W = 800, H = 500
        // Capture: four columns of flat colour so neighbourhood effects (deband, spec pop) stay out of it.
        //   x <  200: 50% sRGB grey; 200..400: white; 400..600: HDR white (2.0); >= 600: white
        func capture(linear: Bool) -> MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: linear ? .rgba16Float : .bgra8Unorm, width: W, height: H, mipmapped: false)
            d.usage = [.shaderRead]
            let t = gpu.device.makeTexture(descriptor: d)!
            let grey = 0.5, greyLin = pow((grey + 0.055) / 1.055, 2.4)
            if linear {
                var px = [Float16](repeating: 0, count: W * H * 4)
                for y in 0..<H { for x in 0..<W {
                    let v: Double = x < 200 ? greyLin : (x >= 400 && x < 600) ? 2.0 : 1.0
                    let i = (y * W + x) * 4
                    px[i] = Float16(v); px[i + 1] = Float16(v); px[i + 2] = Float16(v); px[i + 3] = 1
                } }
                t.replace(region: MTLRegionMake2D(0, 0, W, H), mipmapLevel: 0, withBytes: px, bytesPerRow: W * 8)
            } else {
                var px = [UInt8](repeating: 0, count: W * H * 4)
                for y in 0..<H { for x in 0..<W {
                    let v: UInt8 = x < 200 ? 128 : 255
                    let i = (y * W + x) * 4
                    px[i] = v; px[i + 1] = v; px[i + 2] = v; px[i + 3] = 255
                } }
                t.replace(region: MTLRegionMake2D(0, 0, W, H), mipmapLevel: 0, withBytes: px, bytesPerRow: W * 4)
            }
            return t
        }
        // Window A (HDR on): 20..780 x 20..480, corner radius 40. Window B (HDR off) in front: 100..300 x 300..480.
        let rects = [
            MaskRect(r: SIMD4(20, 20, 780, 480), idx: 1, radius: 40),
            MaskRect(r: SIMD4(100, 300, 300, 480), idx: 0, radius: 0),
        ]
        func render(_ cap: MTLTexture, linear: Bool, profile: ScrProfile) -> (Int, Int) -> [Float] {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: W, height: H, mipmapped: false)
            d.usage = [.renderTarget, .shaderRead]; d.storageMode = .shared
            let out = gpu.device.makeTexture(descriptor: d)!
            let cmd = gpu.queue.makeCommandBuffer()!
            ScreenPipeline().encode(cap: cap, linear: linear, rects: rects, profiles: [off, profile], active: true, showMask: false, target: out, cmd: cmd)
            cmd.commit(); cmd.waitUntilCompleted()
            var px = [Float16](repeating: 0, count: W * H * 4)
            out.getBytes(&px, bytesPerRow: W * 8, from: MTLRegionMake2D(0, 0, W, H), mipmapLevel: 0)
            return { x, y in let i = (y * W + x) * 4; return [Float(px[i]), Float(px[i + 1]), Float(px[i + 2]), Float(px[i + 3])] }
        }
        let mid = s.midGreyNits / fullWhiteNits(s)
        for linear in [true, false] {
            let name = linear ? "HDR capture" : "8-bit capture"
            let at = render(capture(linear: linear), linear: linear, profile: profFlat)
            let grey = at(150, 100), white = at(300, 100), hdr = at(500, 100), white2 = at(700, 100)
            check(abs(Double(grey[1]) - mid) / mid < 0.03 && grey[3] == 1, "\(name): 50% grey → middle grey (\(String(format: "%.3f", mid)))", grey)
            check(abs(Double(white[1]) - c.peak) / c.peak < 0.03, "\(name): white → peak (\(Int(c.peakNits)) nits = \(String(format: "%.2f", c.peak)))", white)
            check(abs(Double(white2[1]) - c.peak) / c.peak < 0.03, "\(name): white elsewhere in the window → peak", white2)
            if linear { check(hdr[3] == 0, "\(name): already-HDR pixels (2.0) left alone", hdr) }
            check(at(200, 400)[3] == 0, "\(name): window of an app with HDR off in front stays untouched", at(200, 400))
            check(at(10, 10)[3] == 0 && at(790, 250)[3] == 0, "\(name): outside windows untouched")
            check(at(24, 24)[3] == 0 && at(60, 60)[3] == 1, "\(name): rounded corner: outside the arc untouched, inside processed", [at(24, 24), at(60, 60)])
        }
        // Spec pop / deband on: flat areas must not change (no neighbourhood artefacts).
        let at2 = render(capture(linear: true), linear: true, profile: prof)
        check(abs(Double(at2(300, 100)[1]) - c.peak) / c.peak < 0.03, "with Specular pop and Deband: flat white still → peak", at2(300, 100))

        // Dimming or brightening the screen must not change the picture relative to SDR white.
        for linear in [0.01, 0.1, 1.0] {
            let at = render(capture(linear: true), linear: true, profile: DisplaySession.profile(noSpec, LiveDisplay(linear: linear, edrPotential: 16)))
            let g = Double(at(150, 100)[1]), w = Double(at(300, 100)[1]), want = s.peakNits / fullWhiteNits(s)
            check(abs(g - mid) / mid < 0.03 && abs(w - want) / want < 0.03, "SDR white at \(linear * 600) nits: same grey and white relative to it", [g, w])
        }

        // Speed at the display's resolution.
        var timing: [String: Any] = [:]
        if let mode = CGDisplayCopyDisplayMode(CGMainDisplayID()) {
            let w = mode.pixelWidth, h = mode.pixelHeight
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: w, height: h, mipmapped: false)
            d.usage = [.renderTarget, .shaderRead]; d.storageMode = .private
            let cap = gpu.device.makeTexture(descriptor: d)!, out = gpu.device.makeTexture(descriptor: d)!
            let full = [MaskRect(r: SIMD4(0, 0, Float(w), Float(h)), idx: 1, radius: 0)]
            let p = ScreenPipeline()
            var ms: [Double] = []
            for _ in 0..<30 {
                let cmd = gpu.queue.makeCommandBuffer()!
                p.encode(cap: cap, linear: true, rects: full, profiles: [off, prof], active: true, showMask: false, target: out, cmd: cmd)
                cmd.commit(); cmd.waitUntilCompleted()
                ms.append((cmd.gpuEndTime - cmd.gpuStartTime) * 1000)
            }
            ms = Array(ms.dropFirst(5)).sorted()
            timing = ["size": [w, h], "gpuMsMedian": (ms[ms.count / 2] * 100).rounded() / 100, "refreshHz": mode.refreshRate]
        }
        // Window list read (what the mask is built from, per frame; no permission needed for bounds).
        let t0 = CACurrentMediaTime()
        for _ in 0..<20 { _ = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) }
        timing["windowListMs"] = ((CACurrentMediaTime() - t0) / 20 * 1000 * 100).rounded() / 100

        print(jsonString(["ok": failed == 0, "failed": failed, "checks": checks, "timing": timing]))
        return failed == 0 ? 0 : 1
    }
}
