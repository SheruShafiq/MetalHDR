import Foundation

// Port of extension/settings.js: same controls, same defaults, same curve.
struct Settings: Codable, Equatable {
    var enabled = true
    var hdr = true
    var peakNits = 1000.0        // 400..1600
    var midGreyNits = 50.0       // 10..100
    var contrast = 0.0           // -50..50
    var saturation = 0.0         // -50..50
    var brightnessAuto = true    // follow macOS brightness (read directly here)
    var brightness = 60.0        // manual: where the macOS slider is, 0..100
    var display = "xdr"
    var customSdrMax = 600.0
    var colorfulHighlights = 35.0
    var wideColor = 30.0
    var specularPop = 30.0
    var deband = true
    var vsr = -1                 // -1 auto, 0 off, 1...4
    var upscaler = "neural"      // 'neural' (ArtCNN, Core ML) | 'classic' (FSR 1-style) | 'apple' (VideoToolbox super resolution on brightness); the first two fall back to classic
    var neuralUnits = "ane"      // where the network runs: 'ane' (Neural Engine) | 'gpu'
    var view = "normal"          // normal | split | edr-test
    var showHud = false

    static let key = "metalhdr-settings"
    static func load() -> Settings {
        guard let d = UserDefaults.standard.data(forKey: key), let s = try? JSONDecoder().decode(Settings.self, from: d) else { return Settings() }
        return s
    }
    func save() { if let d = try? JSONEncoder().encode(self) { UserDefaults.standard.set(d, forKey: Settings.key) } }

    // Keys missing from stored / given JSON keep their defaults.
    init() {}
    init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func get<T: Decodable>(_ k: CodingKeys, _ v: inout T) { if let x = try? c.decode(T.self, forKey: k) { v = x } }
        get(.enabled, &enabled); get(.hdr, &hdr); get(.peakNits, &peakNits); get(.midGreyNits, &midGreyNits)
        get(.contrast, &contrast); get(.saturation, &saturation); get(.brightnessAuto, &brightnessAuto); get(.brightness, &brightness)
        get(.display, &display); get(.customSdrMax, &customSdrMax); get(.colorfulHighlights, &colorfulHighlights)
        get(.wideColor, &wideColor); get(.specularPop, &specularPop); get(.deband, &deband); get(.vsr, &vsr)
        get(.upscaler, &upscaler); get(.neuralUnits, &neuralUnits); get(.view, &view); get(.showHud, &showHud)
    }
}

struct VsrLevel {
    let deblock: Float, sharpen: Float
    let appleDeblock: Float, appleSharpen: Float
    // Neural (as the extension): model, how much of its detail to add, and the deblock / sharpen around it.
    var model: String? = nil, nnGain: Float = 0, nnDeblock: Float = 0, nnSharpen: Float = 0
}

// Classic parameters are the extension's. With Apple's scaler (trained on
// compressed video, so it cleans up by itself) the deblock before it is light
// and the sharpening after it gentle.
let vsrLevels: [VsrLevel] = [
    VsrLevel(deblock: 0, sharpen: 0, appleDeblock: 0, appleSharpen: 0),
    VsrLevel(deblock: 0, sharpen: 0.25, appleDeblock: 0, appleSharpen: 0, model: "artcnn_c4f16", nnGain: 0.85, nnDeblock: 0, nnSharpen: 0),
    VsrLevel(deblock: 0.012, sharpen: 0.4, appleDeblock: 0, appleSharpen: 0.1, model: "artcnn_c4f16", nnGain: 1, nnDeblock: 0.01, nnSharpen: 0.1),
    VsrLevel(deblock: 0.022, sharpen: 0.55, appleDeblock: 0.008, appleSharpen: 0.2, model: "artcnn_c4f16_dn", nnGain: 1, nnDeblock: 0.012, nnSharpen: 0.3),
    VsrLevel(deblock: 0.035, sharpen: 0.7, appleDeblock: 0.015, appleSharpen: 0.25, model: "artcnn_c4f16_ds", nnGain: 1, nnDeblock: 0.02, nnSharpen: 0.15),
]

func vsrLevel(_ setting: Int, srcHeight: Int) -> Int {
    if setting >= 0 { return min(setting, 4) }
    if srcHeight <= 480 { return 4 }
    if srcHeight <= 720 { return 3 }
    if srcHeight <= 1080 { return 2 }
    return 1
}

let upscaleMin = 1.1   // upscale when shown at least this much larger
let appleMin = 1.3     // Apple's scaler from this ratio up
let neuralMin = 1.3    // the network (always 2x) from this ratio up; below, 2x then shrinking is wasted work
let neuralMaxPixels = 1920 * 1088

struct DisplayModel { let label: String; let sdrMax: Double?; let peakNits: Double? }
let displayModels: [String: DisplayModel] = [
    "xdr": DisplayModel(label: "MacBook Pro XDR (2023 or later)", sdrMax: 600, peakNits: 1600),
    "xdr2021": DisplayModel(label: "MacBook Pro XDR (2021–2022)", sdrMax: 500, peakNits: 1600),
    "other": DisplayModel(label: "Other Mac display", sdrMax: 500, peakNits: nil),
    "custom": DisplayModel(label: "Custom…", sdrMax: nil, peakNits: nil),
]

// What macOS reports for the screen the window is on.
struct LiveDisplay { var linear: Double?; var edrPotential: Double? }

struct CurveParams { var sdrWhite, peakNits, gamma, paperWhite, pRel, peak, saturation, colorMix: Double }

func sdrWhiteNits(_ s: Settings, _ live: LiveDisplay?) -> Double {
    let d = displayModels[s.display] ?? displayModels["xdr"]!
    let mx = d.sdrMax ?? s.customSdrMax, mn = 2.0
    if s.brightnessAuto, let l = live?.linear, l.isFinite { return max(mn, mx * l) }
    let b = min(max(s.brightness / 100, 0), 1)
    return mn + (mx - mn) * pow(b, 2.2)
}

func curveParams(_ s: Settings, _ live: LiveDisplay?) -> CurveParams {
    let gamma = 2.0 + (s.contrast / 25) * 0.2
    let sdrWhite = sdrWhiteNits(s, live)
    let panelPeak = (displayModels[s.display] ?? displayModels["xdr"]!).peakNits
    let peakNits = panelPeak.map { min(s.peakNits, $0) } ?? s.peakNits
    var peak = peakNits / sdrWhite
    if let p = live?.edrPotential, p > 1 { peak = min(peak, p) }
    let mid = s.midGreyNits / sdrWhite
    let yMid = pow(0.5, gamma)
    func L(_ y: Double, _ P: Double) -> Double { let om = 1 - y; return 2 * y / ((om * om + 4 * y / (P * P)).squareRoot() + om) }
    func f(_ w: Double) -> Double { w * L(yMid, max(peak / w, 1.0001)) }
    var lo = 1e-4, hi = max(peak, 1e-3)
    if f(hi) <= mid { lo = hi } else {
        for _ in 0..<50 { let m = (lo + hi) / 2; if f(m) < mid { lo = m } else { hi = m } }
    }
    let w = lo
    return CurveParams(sdrWhite: sdrWhite, peakNits: peak * sdrWhite, gamma: gamma, paperWhite: w, pRel: max(peak / w, 1.0001),
                       peak: peak, saturation: 1 + (s.saturation + 25) / 150, colorMix: s.colorfulHighlights / 100)
}
