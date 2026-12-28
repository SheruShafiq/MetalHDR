import AppKit
import QuartzCore

// Zero-delay HDR. macOS's compositor (the WindowServer) can filter what lies beneath a
// window, the mechanism behind blur and vibrancy, and its filters keep values above SDR
// white. So one layer over a full-screen app does the look in the very pass that draws
// the screen:
//   gain map = a cubic of the brightness of the pixels beneath   filters: colorMatrix, curves
//   screen   = the pixels beneath x the gain map                 compositingFilter: multiply
// Every channel gets the same gain, so hue is kept, as in look(). No screen capture, no
// copy of the picture, no delay, and none of our own GPU passes.
//
// A second layer above it filters the finished picture (Saturation and Wide color as one
// colour matrix, and the bright-screen limit as the compositor's own average-brightness
// limiter). What neither can do, so this mode leaves it out: deband, Specular pop, sparing
// skin tones, and telling HDR pixels from SDR ones.
//
// CABackdropLayer and CAFilter are private classes; they are looked up by name, and the
// mode is simply not offered when they're missing. Checked on macOS 27.2 (by capturing
// the screen): greys land within a few percent of look(), white on the peak.
enum DirectLook {
    static func enc(_ x: Double) -> Double { x <= 0.0031308 ? x * 12.92 : 1.055 * pow(x, 1 / 2.4) - 0.055 }
    static func lin(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }

    // look()'s curve for a grey: linear SDR 0...1 -> linear, 1 = SDR white. Without the toe
    // (it only matters below 1% grey) and the parts listed above.
    static func tone(_ y0: Double, _ f: Look) -> Double {
        let m = 0.2140411, g = Double(f.gamma), black = Double(f.black), pw = Double(f.paperWhite)
        var y = min(max(y0, 0), 1)
        y = y < m ? m * pow(max(y - black, 0) / (m - black), g) : 1 - (1 - m) * pow((1 - y) / (1 - m), g)
        return pw * y + max(Double(f.peak) - pw, 0) * pow(y, Double(f.pRel))
    }

    // The gain over the encoded brightness t, as the four control values of a cubic Bezier
    // (what the compositor's "curves" filter takes): a least-squares fit of
    // enc(tone(lin(t))) / t, with white exactly on the peak.
    static func gain(_ f: Look) -> [Double] {
        func basis(_ t: Double) -> [Double] { [(1 - t) * (1 - t) * (1 - t), 3 * (1 - t) * (1 - t) * t, 3 * (1 - t) * t * t, t * t * t] }
        let p3 = enc(tone(1, f))
        var a = [[Double]](repeating: [Double](repeating: 0, count: 4), count: 3)   // normal equations, augmented
        for i in 6..<255 {
            let t = Double(i) / 255, b = basis(t), want = enc(tone(lin(t), f)) / t - p3 * b[3]
            for r in 0..<3 { for c in 0..<3 { a[r][c] += b[r] * b[c] }; a[r][3] += b[r] * want }
        }
        for i in 0..<3 {   // Gauss-Jordan
            let p = (i..<3).max { abs(a[$0][i]) < abs(a[$1][i]) }!
            a.swapAt(i, p)
            guard abs(a[i][i]) > 1e-12 else { return [1, 1, 1, 1] }
            for r in 0..<3 where r != i { let k = a[r][i] / a[i][i]; for c in 0..<4 { a[r][c] -= k * a[i][c] } }
        }
        return [max(a[0][3] / a[0][0], 0), max(a[1][3] / a[1][1], 0), max(a[2][3] / a[2][2], 0), p3]
    }
    static func eval(_ p: [Double], _ t: Double) -> Double {
        let u = 1 - t
        return u * u * u * p[0] + 3 * u * u * t * p[1] + 3 * u * t * t * p[2] + t * t * t * p[3]
    }
    // What this mode shows for a grey (linear in, linear out): for tests and the docs.
    static func shown(_ y: Double, _ f: Look) -> Double { let t = enc(y); return lin(t * eval(gain(f), t)) }

    // What drives the gain: mostly brightness; Colorful highlights mixes in each channel's
    // own value, so strong colours get more of the boost (as look() does with its max channel).
    static func matrix(_ f: Look) -> [Float] {
        let k = min(max(f.colorMix, 0), 1), w: [Float] = [0.2126, 0.7152, 0.0722]
        var m = [Float](repeating: 0, count: 20)
        for r in 0..<3 { for c in 0..<3 { m[r * 5 + c] = (1 - k) * w[c] + (r == c ? k : 0) } }
        m[18] = 1
        return m
    }

    // Saturation and Wide color as one number for a colour matrix (1 = as it is). look() works per
    // pixel in Oklab: muted colours gain about 14%, saturated ones up to 30% x Wide color, skin less.
    // A matrix treats every colour alike, so this is the middle of that.
    static func saturation(_ f: Look) -> Double { max(0, Double(f.saturation) * (1.07 + 0.15 * Double(f.wideColor))) }
    static func saturationMatrix(_ s: Double) -> [Float] {
        let w = [0.2126, 0.7152, 0.0722]
        var m = [Float](repeating: 0, count: 20)
        for r in 0..<3 { for c in 0..<3 { m[r * 5 + c] = Float((1 - s) * w[c] + (r == c ? s : 0)) } }
        m[18] = 1
        return m
    }
    // What the compositor's limiter does to a picture whose average brightness is avg (1 = SDR
    // white) with strength k: nothing up to SDR white, above it the whole picture is dimmed so
    // that the average loses k of its excess. Measured on macOS 27.2; for tests and the docs.
    static func limited(_ avg: Double, _ k: Double) -> Double { avg <= 1 ? avg : avg - k * (avg - 1) }

    static var available: Bool { NSClassFromString("CABackdropLayer") is CALayer.Type && filter("curves") != nil && filter("colorMatrix") != nil }

    private static func filter(_ type: String) -> NSObject? {
        guard let cls = NSClassFromString("CAFilter") as? NSObject.Type, cls.responds(to: NSSelectorFromString("filterWithType:")) else { return nil }
        return cls.perform(NSSelectorFromString("filterWithType:"), with: type)?.takeUnretainedValue() as? NSObject
    }

    static func makeLayer() -> CALayer? {
        guard available, let cls = NSClassFromString("CABackdropLayer") as? CALayer.Type else { return nil }
        let l = cls.init()
        l.setValue(true, forKey: "windowServerAware")
        l.compositingFilter = "multiplyBlendMode"
        l.wantsExtendedDynamicRangeContent = true
        return l
    }

    // The second layer: a plain filter over the finished picture, drawn in place of what's beneath it.
    static func makeColorLayer() -> CALayer? {
        guard available, let cls = NSClassFromString("CABackdropLayer") as? CALayer.Type else { return nil }
        let l = cls.init()
        l.setValue(true, forKey: "windowServerAware")
        l.wantsExtendedDynamicRangeContent = true
        return l
    }
    // Whether the look needs the second layer at all (it is one more copy of the screen).
    static func needsColor(_ f: Look) -> Bool { f != .off && (abs(saturation(f) - 1) > 0.005 || (f.areaLimit > 0 && f.peak > 1)) }
    static func applyColor(_ f: Look, to layer: CALayer?) {
        guard let layer else { return }
        var fs: [Any] = []
        let s = saturation(f)
        if abs(s - 1) > 0.005, let m = filter("colorMatrix") {
            var mv = saturationMatrix(s)
            m.setValue(NSValue(bytes: &mv, objCType: "{CAColorMatrix=ffffffffffffffffffff}"), forKey: "inputColorMatrix")
            fs.append(m)
        }
        if f.areaLimit > 0, f.peak > 1, let l = filter("limitAveragePixelLuminance") {
            l.setValue(1.0, forKey: "inputAmount")
            l.setValue(Double(f.areaLimit), forKey: "inputScale")
            fs.append(l)
        }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        layer.filters = fs
        CATransaction.commit()
    }

    static func apply(_ f: Look, to layer: CALayer?) {
        guard let layer, let m = filter("colorMatrix"), let c = filter("curves") else { return }
        var mv = matrix(f)
        m.setValue(NSValue(bytes: &mv, objCType: "{CAColorMatrix=ffffffffffffffffffff}"), forKey: "inputColorMatrix")
        let p = gain(f).map { NSNumber(value: $0) }
        for k in ["inputRedValues", "inputGreenValues", "inputBlueValues"] { c.setValue(p, forKey: k) }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        layer.filters = [m, c]
        CATransaction.commit()
    }
}
