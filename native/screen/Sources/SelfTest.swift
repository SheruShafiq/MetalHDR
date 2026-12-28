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
        let c = lookFor(s, live)
        // The curve alone, without the bright-area limit (tested on its own below).
        func flat(_ t: Settings, _ l: LiveDisplay? = nil) -> Look { var f = DisplaySession.profile(t, l ?? live); f.areaLimit = 0; return f }
        let prof = flat(s)
        var noSpec = s; noSpec.specularPop = 0; noSpec.deband = false
        let profFlat = flat(noSpec)
        let off = Look.off

        let W = 800, H = 500
        // Capture: four columns of flat colour so neighbourhood effects (deband, spec pop) stay out of it.
        //   x <  200: 50% sRGB grey; 200..400: white; 400..600: HDR white (2.0); >= 600: white
        func capture(linear: Bool, grey: Double = 0.5, rgb: [UInt8]? = nil) -> MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: linear ? .rgba16Float : .bgra8Unorm, width: W, height: H, mipmapped: false)
            d.usage = [.shaderRead]
            let t = gpu.device.makeTexture(descriptor: d)!
            let greyLin = grey <= 0.04045 ? grey / 12.92 : pow((grey + 0.055) / 1.055, 2.4)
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
                    let v: UInt8 = x < 200 ? UInt8((grey * 255).rounded()) : 255
                    let i = (y * W + x) * 4
                    px[i] = rgb?[2] ?? v; px[i + 1] = rgb?[1] ?? v; px[i + 2] = rgb?[0] ?? v; px[i + 3] = 255
                } }
                t.replace(region: MTLRegionMake2D(0, 0, W, H), mipmapLevel: 0, withBytes: px, bytesPerRow: W * 4)
            }
            return t
        }
        func capture8(_ f: (Int, Int) -> UInt8) -> MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: W, height: H, mipmapped: false)
            d.usage = [.shaderRead]
            let t = gpu.device.makeTexture(descriptor: d)!
            var px = [UInt8](repeating: 255, count: W * H * 4)
            for y in 0..<H { for x in 0..<W { let v = f(x, y), i = (y * W + x) * 4; px[i] = v; px[i + 1] = v; px[i + 2] = v } }
            t.replace(region: MTLRegionMake2D(0, 0, W, H), mipmapLevel: 0, withBytes: px, bytesPerRow: W * 4)
            return t
        }
        // Window A (HDR on): 20..780 x 20..480, corner radius 40. Window B (HDR off) in front: 100..300 x 300..480.
        let rects = [
            MaskRect(r: SIMD4(20, 20, 780, 480), idx: 1, radius: 40),
            MaskRect(r: SIMD4(100, 300, 300, 480), idx: 0, radius: 0),
        ]
        func render(_ cap: MTLTexture, linear: Bool, profile: ScrProfile, opaque: Bool = false) -> (Int, Int) -> [Float] {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: W, height: H, mipmapped: false)
            d.usage = [.renderTarget, .shaderRead]; d.storageMode = .shared
            let out = gpu.device.makeTexture(descriptor: d)!
            let cmd = gpu.queue.makeCommandBuffer()!
            ScreenPipeline().encode(cap: cap, linear: linear, rects: rects, profiles: [off, profile], active: true, showMask: false, opaque: opaque, target: out, cmd: cmd)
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
            // Solid overlay (game mode): outside the processed windows the capture is copied as it is.
            let so = render(capture(linear: linear), linear: linear, profile: profFlat, opaque: true)
            let want: Float = 0.215   // the corner is outside every window, in the 50% grey column
            check(so(10, 10)[3] == 1 && abs(so(10, 10)[1] - want) < 0.005 && abs(so(150, 100)[1] - at(150, 100)[1]) < 0.001,
                  "\(name): solid overlay copies untouched pixels as they are, processes the rest the same", [so(10, 10), so(150, 100)])
            check(at(24, 24)[3] == 0 && at(60, 60)[3] == 1, "\(name): rounded corner: outside the arc untouched, inside processed", [at(24, 24), at(60, 60)])
        }
        // Spec pop / deband on: flat areas must not change (no neighbourhood artefacts).
        let at2 = render(capture(linear: true), linear: true, profile: prof)
        check(abs(Double(at2(300, 100)[1]) - c.peak) / c.peak < 0.03, "with Specular pop and Deband: flat white still → peak", at2(300, 100))

        // Shadows a little brighter than SDR (HDR whites make them look darker), never darker; highlights rise steadily to the peak.
        for linear in [true, false] {
            var last = 0.0, rising = true, shadows: [String] = [], ok = true
            for i in 1...20 {
                let grey = (Double(i) / 20 * 255).rounded() / 255
                let sdr = grey <= 0.04045 ? grey / 12.92 : pow((grey + 0.055) / 1.055, 2.4)
                let v = Double(render(capture(linear: linear, grey: grey), linear: linear, profile: profFlat)(150, 100)[1])
                rising = rising && v > last; last = v
                if grey >= 0.1, grey < 0.45 { ok = ok && v / sdr > 1.0 && v / sdr < 1.3; shadows.append(String(format: "%.2f", v / sdr)) }
            }
            check(ok, "\(linear ? "HDR" : "8-bit") capture: shadows a little brighter than SDR, never darker", shadows)
            let black = render(capture(linear: linear, grey: 0), linear: linear, profile: profFlat)(150, 100)
            let near = Double(render(capture(linear: linear, grey: 5 / 255), linear: linear, profile: profFlat)(150, 100)[1]) * 600
            let nearSDR = 5.0 / 255 / 12.92 * 600
            check(black[1] == 0 && near > nearSDR * 0.5 && near < nearSDR * 1.3, "\(linear ? "HDR" : "8-bit") capture: black stays 0, near-black stays near-black (not crushed, not lifted)", [near, nearSDR])
            check(rising, "\(linear ? "HDR" : "8-bit") capture: brighter in, brighter out")
        }

        // A small highlight in a dark scene reaches the peak; a big white area stays comfortable.
        let real = DisplaySession.profile(noSpec, live)
        let spot = render(capture8 { x, y in abs(x - 500) < 4 && abs(y - 200) < 4 ? 255 : 20 }, linear: false, profile: real)(500, 200)
        let page = render(capture8 { _, _ in 255 }, linear: false, profile: real)(500, 200)
        check(Double(spot[1]) > c.peak * 0.97, "small highlight on dark: peak (\(Int(c.peakNits)) nits)", Double(spot[1]) * 600)
        check(Double(page[1]) * 600 > 850 && Double(page[1]) * 600 < 1150, "white page: about 1000 nits, not the peak", Double(page[1]) * 600)

        // Colours keep their hue at any setting (an orange must not turn red), and stay within the peak.
        func hue(_ c: [Double]) -> Double {   // Oklab hue in degrees, of linear BT.709
            let l = cbrt(0.4122214708 * c[0] + 0.5363325363 * c[1] + 0.0514459929 * c[2])
            let m = cbrt(0.2119034982 * c[0] + 0.6806995451 * c[1] + 0.1073969566 * c[2])
            let n = cbrt(0.0883024619 * c[0] + 0.2817188376 * c[1] + 0.6299787005 * c[2])
            return atan2(0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * n, 1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * n) * 180 / .pi
        }
        var maxed = noSpec; maxed.contrast = 50; maxed.saturation = 50; maxed.wideColor = 100; maxed.midGreyNits = 200
        let colours: [(String, [UInt8])] = [("brown-orange", [150, 85, 35]), ("orange", [230, 140, 40]), ("dark brown", [70, 42, 22]), ("skin", [224, 172, 140]), ("yellow", [235, 215, 60]),
                                            ("grass", [80, 140, 50]), ("sky", [110, 170, 230]), ("purple", [130, 70, 170]), ("red", [200, 40, 35]), ("pure orange", [255, 128, 0])]
        for (name, base) in [("stock", noSpec), ("everything at max", maxed)] {
            for mix in [0.0, 35, 100] {
                var t = base; t.colorfulHighlights = mix
                let pr = flat(t)
                var shifts: [String] = [], worst = 0.0, top = 0.0
                for (n, rgb) in colours {
                    let o = render(capture(linear: false, rgb: rgb), linear: false, profile: pr)(150, 100).map(Double.init)
                    let src = rgb.map { v -> Double in let e = Double(v) / 255; return e <= 0.04045 ? e / 12.92 : pow((e + 0.055) / 1.055, 2.4) }
                    let out = [1.22494 * o[0] - 0.2249401 * o[1], -0.0420568 * o[0] + 1.0420569 * o[1], -0.0196377 * o[0] - 0.078636 * o[1] + 1.0982736 * o[2]]
                    var d = hue(out) - hue(src); if d > 180 { d -= 360 }; if d < -180 { d += 360 }
                    worst = max(worst, abs(d)); top = max(top, o[0], o[1], o[2])
                    shifts.append(String(format: "%@ %+.1f°", n, d))
                }
                check(worst < 3 && top <= c.peak * 1.01, "\(name), colorful highlights \(Int(mix)): hues kept, nothing above the peak", shifts + [String(format: "brightest %.2f of %.2f", top, c.peak)])
            }
        }
        // Contrast parts light from dark around middle grey: darks drop without being lost, lights rise.
        var high = noSpec; high.contrast = 50
        let tones = [8, 16, 26, 51, 90, 128, 180, 220, 255].map { code -> (Int, Double, Double) in
            let cap = capture(linear: false, grey: Double(code) / 255)
            return (code, Double(render(cap, linear: false, profile: profFlat)(150, 100)[1]) * 600, Double(render(cap, linear: false, profile: flat(high))(150, 100)[1]) * 600)
        }
        check(tones[0].2 > 0 && tones[0].2 < tones[0].1 && tones[3].2 < tones[3].1 * 0.85 && abs(tones[5].2 / tones[5].1 - 1) < 0.05 && tones[6].2 > tones[6].1 * 1.1,
              "Contrast at max: darks darker but not crushed, middle grey kept, lights lighter", tones.map { String(format: "%d: %.2f → %.2f nits", $0.0, $0.1, $0.2) })

        // Dimming or brightening the screen must not change the picture relative to SDR white.
        for linear in [0.01, 0.1, 1.0] {
            let at = render(capture(linear: true), linear: true, profile: flat(noSpec, LiveDisplay(linear: linear, edrPotential: 16)))
            let g = Double(at(150, 100)[1]), w = Double(at(300, 100)[1]), want = s.peakNits / fullWhiteNits(s)
            check(abs(g - mid) / mid < 0.03 && abs(w - want) / want < 0.03, "SDR white at \(linear * 600) nits: same grey and white relative to it", [g, w])
        }

        // The overlay goes above a full-screen window that covers the menu bar (Moonlight), and only then.
        let disp = CGRect(x: 0, y: 0, width: 1728, height: 1117), base = DisplaySession.baseLevel, shield = Int(CGShieldingWindowLevel())
        func win(_ pid: pid_t, _ layer: Int, _ r: CGRect) -> [String: Any] {
            [kCGWindowLayer as String: layer, kCGWindowOwnerPID as String: pid, kCGWindowBounds as String: r.dictionaryRepresentation, kCGWindowAlpha as String: 1.0]
        }
        func level(_ w: [[String: Any]], front: pid_t = 7, on: Bool = true) -> Int { DisplaySession.overlayLevel(w, display: disp, apps: [front, 0], on: { _ in on }).level }
        check(level([win(7, shield, disp)]) == shield + 1, "full-screen window above the menu bar: overlay goes above it", level([win(7, shield, disp)]))
        let wineTop = Int(CGWindowLevelForKey(.cursorWindow))   // Wine's exclusive full screen (CrossOver games)
        check(level([win(7, wineTop, disp), win(7, shield, disp)]) == wineTop + 1, "Wine full-screen window at the cursor's level: overlay above it", level([win(7, wineTop, disp)]))
        check(level([win(7, 0, disp)]) == base, "normal full-screen window: overlay stays below the menu bar")
        check(level([win(7, shield, disp)], on: false) == base, "app with HDR off: overlay stays")
        check(level([win(8, shield, disp)]) == base, "another app's window over the screen: overlay stays")
        check(level([win(7, 101, CGRect(x: 100, y: 30, width: 300, height: 500))]) == base, "open menu: overlay stays")
        // Zero delay needs a window of the app in front over the whole display.
        check(DisplaySession.fills([win(8, 25, CGRect(x: 0, y: 0, width: 400, height: 80)), win(7, wineTop, disp)], pid: 7, display: disp), "zero delay: a game filling the display counts, with a small window of another app over it")
        check(!DisplaySession.fills([win(7, 0, CGRect(x: 0, y: 33, width: 1728, height: 1084))], pid: 7, display: disp), "zero delay: a maximized window below the menu bar doesn't count")
        check(!DisplaySession.fills([win(8, 0, disp)], pid: 7, display: disp), "zero delay: another app's full-screen window doesn't count")
        check(DisplaySession.largest([win(7, 27, CGRect(x: 300, y: 200, width: 900, height: 600)), win(7, 0, CGRect(x: 0, y: 0, width: 40, height: 20)), win(8, 0, disp)], pid: 7) == "largest window 900x600 at level 27",
              "zero delay: the log names the game's largest window when it leaves")
        check(DisplaySession.largest([win(8, 0, disp)], pid: 7) == "no window on screen", "zero delay: the log says when the game has no window")
        check(DisplaySession.directSettle(afterStay: 2) > DisplaySession.directSettle(afterStay: 60) && DisplaySession.directSettle(afterStay: 60) >= 0.5,
              "zero delay: waits longer to come back after a short stay, and never comes on the moment a window fills the screen")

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
        // Zero delay (Direct.swift): the compositor's gain curve against look()'s own curve.
        for (name, t) in [("default look", s), ("peak 1000", { var t = s; t.peakNits = 1000; return t }()), ("middle grey 200", { var t = s; t.midGreyNits = 200; return t }())] {
            let f = flat(t), p = DirectLook.gain(f)
            var worst = 0.0, rising = true, last = 0.0
            for i in 8...255 {
                let y = DirectLook.lin(Double(i) / 255), got = DirectLook.shown(y, f)
                worst = max(worst, abs(got / DirectLook.tone(y, f) - 1))
                if got < last { rising = false }
                last = got
            }
            check(worst < 0.1 && rising, "zero delay, \(name): within 10% of the look's curve, always rising", "worst \((worst * 1000).rounded() / 10)%, curve \(p.map { ($0 * 1000).rounded() / 1000 })")
            check(abs(DirectLook.shown(1, f) - Double(f.peak)) < 0.01, "zero delay, \(name): white lands on the peak", DirectLook.shown(1, f))
        }
        do {   // the gain map of a grey is grey, and its rows add up to 1 (no colour cast, no extra gain)
            var f = flat(s); f.colorMix = 0.3
            let m = DirectLook.matrix(f)
            check((0..<3).allSatisfy { r in abs(m[r * 5] + m[r * 5 + 1] + m[r * 5 + 2] - 1) < 1e-5 } && m[18] == 1, "zero delay: the gain map's colour mix keeps greys grey")
        }
        do {   // the second layer: saturation as a colour matrix, and the bright-screen limit
            var f = flat(s)
            let m = DirectLook.saturationMatrix(1.3)
            check((0..<3).allSatisfy { r in abs(m[r * 5] + m[r * 5 + 1] + m[r * 5 + 2] - 1) < 1e-5 } && m[0] > 1 && m[1] < 0, "zero delay: more saturation keeps greys grey and pushes colours apart")
            f.saturation = 1; f.wideColor = 0
            let plain = DirectLook.saturation(f)
            f.wideColor = 0.5
            let wide = DirectLook.saturation(f)
            f.saturation = 0
            check(plain > 1 && plain < 1.15 && wide > plain && wide < 1.3 && DirectLook.saturation(f) == 0, "zero delay: Saturation and Wide color become one modest colour gain; Saturation at its lowest is grey", "plain \(plain), wide \(wide)")
            check(DirectLook.limited(0.6, 0.55) == 0.6 && abs(DirectLook.limited(2.6, 0.55) - 1.72) < 0.01, "zero delay: the bright-screen limit leaves a normal picture alone and dims a white screen")
            var off = Look.off
            check(!DirectLook.needsColor(off), "zero delay: with the look off there is no second layer")
            off.peak = 2; off.areaLimit = 0.55
            check(DirectLook.needsColor(off), "zero delay: an HDR look gets the second layer for its bright-screen limit")
        }
        do {   // which route an app that fills the screen gets
            typealias D = DisplaySession
            check(D.form(enabled: false, boost: true, direct: true) == .aside, "full screen: an app with HDR off is left alone, whatever else is ticked")
            check(D.form(enabled: true, boost: false, direct: true) == .filter && D.form(enabled: true, boost: true, direct: false) == .boost, "full screen: zero delay and backlight boost as chosen")
            check(D.form(enabled: true, boost: false, direct: false) == nil, "full screen: otherwise the normal route")
            check([nil, 0, 0.5].allSatisfy { D.route(.filter, still: $0, wait: 0.6) == .waiting && D.route(.boost, still: $0, wait: 0.6) == .waiting },
                  "zero delay: a zero delay or boost app in front never gets the capture route, whatever its window does")
            check(D.route(.filter, still: 0.7, wait: 0.6) == .filter && D.route(.boost, still: 0.7, wait: 0.6) == .boost, "zero delay: comes on once the window has held still")
            check(D.route(.aside, still: nil, wait: 0.6) == nil && D.route(.aside, still: 1, wait: 0.6) == .aside, "standing aside: only while the app fills the screen")
            check(D.route(nil, still: nil, wait: 0.6) == nil && D.route(nil, still: 60, wait: 0.6) == nil, "other apps keep the normal route")
            check(D.passesOver("com.apple.UserNotificationCenter") && D.passesOver("com.apple.Spotlight") && !D.passesOver("com.apple.loginwindow") && !D.passesOver("net.whatsapp.WhatsApp"),
                  "zero delay: a system alert or Spotlight over the game doesn't end it; the lock screen or another app does")
        }
        do {   // backlight boost: when to write, and how much
            typealias B = Backlight
            check(B.step(cap: 720, ours: nil, stillFor: 1, settle: 0.25, peak: 1600) == .write(1000), "backlight boost: with macOS's own limit at rest, asks for 1000 nits and no more")
            check(B.step(cap: 600, ours: nil, stillFor: 1, settle: 0.25, peak: 1600) == .write(1000), "backlight boost: SDR white at full brightness lands on 1000 nits")
            if case .write(let t) = B.step(cap: 360, ours: nil, stillFor: 1, settle: 0.25, peak: 1600) { check(abs(t - 600) < 0.01, "backlight boost: follows the brightness keys (a dimmer screen gets a lower limit)", t) }
            else { check(false, "backlight boost: follows the brightness keys (a dimmer screen gets a lower limit)") }
            check(B.step(cap: 1600, ours: nil, stillFor: 60, settle: 0.25, peak: 1600) == .wait && B.step(cap: 990, ours: nil, stillFor: 60, settle: 0.25, peak: 1600) == .wait,
                  "backlight boost: waits while HDR holds the limit up, and never lowers it")
            check(B.step(cap: 900, ours: nil, stillFor: 0.1, settle: 0.25, peak: 1600) == .wait, "backlight boost: doesn't write while macOS is still ramping")
            check(B.step(cap: 1000, ours: 1000, stillFor: 60, settle: 0.25, peak: 1600) == .wait, "backlight boost: leaves its own limit alone")
            check(B.step(cap: 720, ours: 1000, stillFor: 1, settle: 0.25, peak: 1600) == .write(1000), "backlight boost: writes again after macOS took the limit back")
            check(B.step(cap: 400, ours: nil, stillFor: 60, settle: 0.25, peak: 500) == .stop, "backlight boost: not on a panel without the peak for it")
        }
        // Window list read (what the mask is built from, per frame; no permission needed for bounds).
        let t0 = CACurrentMediaTime()
        for _ in 0..<20 { _ = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) }
        timing["windowListMs"] = ((CACurrentMediaTime() - t0) / 20 * 1000 * 100).rounded() / 100

        print(jsonString(["ok": failed == 0, "failed": failed, "checks": checks, "timing": timing]))
        return failed == 0 ? 0 : 1
    }
}
