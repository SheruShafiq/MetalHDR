import AppKit
import Foundation

// Per-app HDR settings. Every app uses the default settings unless it has its
// own; HDR is off for apps unless turned on (white pages and UIs pushed to
// 1000 nits would be painful), or the default is switched on.
// Display settings (follow macOS brightness, display model) are global: they
// describe the screen, not the app.
struct AppProfile: Codable, Equatable {
    var enabled: Bool
    var custom: Settings?
    var name: String?
}

struct StoreData: Codable, Equatable {
    var master = true
    var defaultEnabled = false
    var defaults = StoreData.initialDefaults
    var apps: [String: AppProfile] = [:]
    var cornerRadius = 16.0   // points; window corner rounding for the mask

    static var initialDefaults: Settings {
        var s = Settings()
        s.vsr = 0
        s.upscaler = "classic"
        s.peakNits = 1600; s.midGreyNits = 130   // nits at full brightness (600-nit white): greys as in SDR, whites to the panel's peak
        s.wideColor = 50   // saturated colours reach into Display P3; muted ones and skin barely change
        return s
    }

    init() {}
    init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let v = try? c.decode(Bool.self, forKey: .master) { master = v }
        if let v = try? c.decode(Bool.self, forKey: .defaultEnabled) { defaultEnabled = v }
        if let v = try? c.decode(Settings.self, forKey: .defaults) { defaults = v }
        if let v = try? c.decode([String: AppProfile].self, forKey: .apps) { apps = v }
        if let v = try? c.decode(Double.self, forKey: .cornerRadius) { cornerRadius = v }
    }
}

final class Store {
    static let shared = Store()
    static let changed = Notification.Name("MetalHDRStoreChanged")
    private static let key = "metalhdr-screen"
    private let lock = NSLock()
    private var _data: StoreData

    private init() {
        if let d = UserDefaults.standard.data(forKey: Store.key), let s = try? JSONDecoder().decode(StoreData.self, from: d) { _data = s } else { _data = StoreData() }
    }

    var data: StoreData {
        get { lock.withLock { _data } }
        set {
            let changed = lock.withLock { () -> Bool in
                guard newValue != _data else { return false }
                _data = newValue
                return true
            }
            guard changed else { return }
            if let d = try? JSONEncoder().encode(newValue) { UserDefaults.standard.set(d, forKey: Store.key) }
            DispatchQueue.main.async { NotificationCenter.default.post(name: Store.changed, object: nil) }
        }
    }

    func isEnabled(_ bundle: String?, data d: StoreData? = nil) -> Bool {
        let d = d ?? data
        guard let b = bundle else { return d.defaultEnabled }
        return d.apps[b]?.enabled ?? d.defaultEnabled
    }

    // The settings an app renders with (display settings always the global ones).
    func settings(_ bundle: String?, data d: StoreData? = nil) -> Settings {
        let d = d ?? data
        guard let b = bundle, var s = d.apps[b]?.custom else { return d.defaults }
        s.brightnessAuto = d.defaults.brightnessAuto; s.brightness = d.defaults.brightness
        s.display = d.defaults.display; s.customSdrMax = d.defaults.customSdrMax
        return s
    }

    func setEnabled(_ bundle: String, _ on: Bool, name: String?) {
        var d = data
        var p = d.apps[bundle] ?? AppProfile(enabled: on, custom: nil, name: name)
        p.enabled = on
        if let name { p.name = name }
        d.apps[bundle] = p
        data = d
    }
}

// Apps that are never processed: the system's own UI.
let systemBundles: Set<String> = [
    "com.apple.dock", "com.apple.controlcenter", "com.apple.notificationcenterui", "com.apple.WindowManager",
    "com.apple.Spotlight", "com.apple.loginwindow", "com.apple.screencaptureui", "com.apple.systemuiserver",
    "com.apple.TextInputMenuAgent", "com.apple.wallpaper.agent", "com.apple.WindowServer",
]
