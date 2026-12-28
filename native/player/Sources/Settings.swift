import Foundation

// Port of extension/settings.js: same controls, same defaults, same curve.
struct Settings: Codable, Equatable {
    var enabled = true
    var hdr = true
    var peakNits = 1600.0        // 400..1600, at full screen brightness
    var midGreyNits = 160.0      // 10..200, at full screen brightness (130 = greys as in SDR; 160 lifts them a little, as HDR whites make them look darker)
    var contrast = 0.0           // -50..50
    var saturation = 0.0         // -50..50
    var brightnessAuto = true    // follow macOS brightness (read directly here)
    var brightness = 60.0        // manual: where the macOS slider is, 0..100
    var display = "xdr"
    var customSdrMax = 600.0
    var colorfulHighlights = 25.0
    var wideColor = 40.0
    var specularPop = 30.0
    var deband = true
    var vsr = -1                 // -1 auto, 0 off, 1...4
    var upscaler = "neural"      // 'neural' (ArtCNN, Core ML) | 'classic' (FSR 1-style) | 'apple' (VideoToolbox super resolution on brightness); the first two fall back to classic
    var neuralUnits = "ane"      // where the network runs: 'ane' (Neural Engine) | 'gpu'
    var hdrVideo = "native"      // player: how HDR10 / HLG / Dolby Vision films are shown: 'native' (the film's own HDR) | 'metalhdr' | 'sdr'
    var subSize = 100.0          // subtitles (player): 50...200 %
    var subPosition = 6.0        // height above the picture's bottom edge, %
    var subBrightness = 90.0     // % of SDR white
    var subStyle = "outline"     // outline | box
    var view = "normal"          // normal | split | edr-test
    var showHud = false
    var lookVersion = 3          // see load()

    static let key = "metalhdr-settings"
    static func load() -> Settings {
        guard let d = UserDefaults.standard.data(forKey: key), var s = try? JSONDecoder().decode(Settings.self, from: d) else { return Settings() }
        // Saved before 0.9.4: the HDR sliders meant something else then.
        if ((try? JSONSerialization.jsonObject(with: d) as? [String: Any])?["lookVersion"] as? Int ?? 0) < 3 { s.resetLook() }
        return s
    }
    // The HDR look back to the defaults (display settings and the rest kept).
    mutating func resetLook() {
        let n = Settings()
        peakNits = n.peakNits; midGreyNits = n.midGreyNits; contrast = n.contrast; saturation = n.saturation
        colorfulHighlights = n.colorfulHighlights; wideColor = n.wideColor; specularPop = n.specularPop; lookVersion = n.lookVersion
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
        get(.upscaler, &upscaler); get(.neuralUnits, &neuralUnits); get(.view, &view); get(.hdrVideo, &hdrVideo)
        get(.subSize, &subSize); get(.subPosition, &subPosition); get(.subBrightness, &subBrightness); get(.subStyle, &subStyle)
        get(.showHud, &showHud); get(.lookVersion, &lookVersion)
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

func sdrWhiteNits(_ s: Settings, _ live: LiveDisplay?) -> Double {
    let d = displayModels[s.display] ?? displayModels["xdr"]!
    let mx = d.sdrMax ?? s.customSdrMax, mn = 2.0
    if s.brightnessAuto, let l = live?.linear, l.isFinite { return max(mn, mx * l) }
    let b = min(max(s.brightness / 100, 0), 1)
    return mn + (mx - mn) * pow(b, 2.2)
}

// The settings for the shared look on this display: the nits are what you get at full
// screen brightness and scale down with it, so dimming the screen dims HDR equally
// (as in the app and the extension, settings.js metalHdrLook).
struct LookOnDisplay { var look: Look; var sdrWhite, peakNits, peak, midGrey: Double }
func fullWhiteNits(_ s: Settings) -> Double { (displayModels[s.display] ?? displayModels["xdr"]!).sdrMax ?? s.customSdrMax }
func lookFor(_ s: Settings, _ live: LiveDisplay?) -> LookOnDisplay {
    let d = displayModels[s.display] ?? displayModels["xdr"]!
    let full = fullWhiteNits(s), sdrWhite = sdrWhiteNits(s, live)
    var peak = (d.peakNits.map { min(s.peakNits, $0) } ?? s.peakNits) / full
    if let p = live?.edrPotential, p > 1 { peak = min(peak, p) }
    let mid = s.midGreyNits / full
    return LookOnDisplay(look: makeLook(s, peak: peak, midGrey: mid), sdrWhite: sdrWhite, peakNits: peak * sdrWhite, peak: peak, midGrey: mid)
}

// The parameters of look() (Shaders.swift), the shared picture. peak and midGrey are
// relative to SDR white. Contrast 0 keeps SDR's shadows (only near-black stays black).
struct Look: Equatable {
    var gamma: Float = 1, paperWhite: Float = 1, pRel: Float = 1, peak: Float = 1
    var saturation: Float = 1, colorMix: Float = 0, wideColor: Float = 0, specPop: Float = 0
    var toe: Float = 0, black: Float = 0, areaLimit: Float = 0, deband: Float = 0
    static let off = Look()   // identity: SDR as it is
}
func srgbToLinear(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
// 0.9.4: at the top of their range these used to push saturated colours to full HDR
// brightness and far into P3 (neon); now 100 is still a clear effect, not a glow.
let lookColorMixMax = 0.4, lookWideMax = 0.5
let lookAreaLimit: Float = 0.55   // how much less boost a big bright area gets
func makeLook(_ s: Settings, peak: Double, midGrey: Double) -> Look {
    guard s.hdr else { return .off }
    let c = s.contrast, boost = 3.5
    let gamma = 1 + c / (c > 0 ? 250 : 400)   // gentle both ways: +50 deepens shadows without losing them
    let x = srgbToLinear(0.5), xb = pow(x, boost)
    let pw = min(max((midGrey - peak * xb) / (x - xb), 0.01), peak)
    return Look(gamma: Float(gamma), paperWhite: Float(pw), pRel: Float(boost), peak: Float(peak),
                saturation: Float(s.saturation >= 0 ? 1 + s.saturation / 200 : 1 + s.saturation / 50), colorMix: Float(s.colorfulHighlights / 100 * lookColorMixMax),
                wideColor: Float(s.wideColor / 100 * lookWideMax), specPop: Float(s.specularPop / 100),
                toe: Float(0.214 * pow(0.0008 / 0.214, gamma)), black: Float(srgbToLinear(2 / 255 * max(c, 0) / 50)),
                areaLimit: lookAreaLimit, deband: s.deband ? 1 : 0)
}
