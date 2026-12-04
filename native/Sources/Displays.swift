import AppKit
import CoreGraphics

// What the extension needs to know about each display:
//   brightness  macOS brightness slider position (0-1)
//   linear      the same as a fraction of the panel's brightest SDR white
//               (DisplayServices' own perceptual -> linear mapping)
//   edrNow      current EDR headroom (only > 1 while EDR content is on screen)
//   edrPotential the most headroom this display can ever give
// Frames are in points, origin at the top-left of the primary display (the
// same space as window.screenX / screenY in Chrome).
enum Displays {
    private typealias GetF = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private static let ds = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY)
    private static func fn(_ name: String) -> GetF? {
        guard let h = ds, let s = dlsym(h, name) else { return nil }
        return unsafeBitCast(s, to: GetF.self)
    }
    private static let getBrightness = fn("DisplayServicesGetBrightness")
    private static let getLinear = fn("DisplayServicesGetLinearBrightness")

    static func read() -> [[String: Any]] {
        // Tests pin the values so results don't depend on the real slider.
        if let fake = ProcessInfo.processInfo.environment["METALHDR_FAKE_DISPLAYS"],
           let a = try? JSONSerialization.jsonObject(with: Data(fake.utf8)) as? [[String: Any]] {
            return a
        }
        let screens = NSScreen.screens
        guard let primary = screens.first else { return [] }
        let top = primary.frame.maxY
        return screens.map { s in
            let id = (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
            let f = s.frame
            var d: [String: Any] = [
                "id": Int(id), "name": s.localizedName, "builtin": CGDisplayIsBuiltin(id) != 0,
                "x": f.minX, "y": top - f.maxY, "w": f.width, "h": f.height,
                "edrNow": r3(s.maximumExtendedDynamicRangeColorComponentValue),
                "edrPotential": r3(s.maximumPotentialExtendedDynamicRangeColorComponentValue),
            ]
            var v: Float = 0
            if let g = getBrightness, g(id, &v) == 0, v.isFinite, v >= 0, v <= 1 { d["brightness"] = r3(Double(v)) }
            if let g = getLinear, g(id, &v) == 0, v.isFinite, v >= 0, v <= 1 { d["linear"] = r3(Double(v)) }
            return d
        }
    }

    private static func r3(_ x: CGFloat) -> Double { (Double(x) * 1000).rounded() / 1000 }
    private static func r3(_ x: Double) -> Double { (x * 1000).rounded() / 1000 }
}
