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
    var direct: Bool?   // zero delay while this app fills the screen (Direct.swift); experimental, off unless chosen
    var boost: Bool?    // backlight boost while this app fills the screen (Backlight.swift); one or the other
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
        // Saved before 0.9.4: the HDR sliders meant something else then (they crushed shadows and
        // made colours glow), so everyone starts again from the new look.
        if defaults.lookVersion < 3 { defaults.resetLook() }
        for (k, p) in apps where (p.custom?.lookVersion ?? 3) < 3 { apps[k]?.custom?.resetLook() }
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
        if let d = UserDefaults.standard.data(forKey: Store.key), let s = try? JSONDecoder().decode(StoreData.self, from: d) {
            _data = s
            // The 0.9.4 look resets the HDR sliders: keep a copy of what they were.
            if !String(decoding: d, as: UTF8.self).contains("\"lookVersion\":3") {
                let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/MetalHDR", isDirectory: true)
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try? d.write(to: dir.appendingPathComponent("settings-before-0.9.4.json"))
                if let n = try? JSONEncoder().encode(s) { UserDefaults.standard.set(n, forKey: Store.key) }
            }
        } else { _data = StoreData() }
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

    func isDirect(_ bundle: String?, data d: StoreData? = nil) -> Bool {
        guard let b = bundle else { return false }
        return (d ?? data).apps[b]?.direct ?? false
    }

    func setDirect(_ bundle: String, _ on: Bool, name: String?) {
        var d = data
        var p = d.apps[bundle] ?? AppProfile(enabled: d.defaultEnabled, custom: nil, name: name)
        p.direct = on ? true : nil
        if on { p.boost = nil }
        if let name { p.name = name }
        d.apps[bundle] = p
        data = d
    }

    func isBoost(_ bundle: String?, data d: StoreData? = nil) -> Bool {
        guard let b = bundle else { return false }
        return (d ?? data).apps[b]?.boost ?? false
    }

    func setBoost(_ bundle: String, _ on: Bool, name: String?) {
        var d = data
        var p = d.apps[bundle] ?? AppProfile(enabled: d.defaultEnabled, custom: nil, name: name)
        p.boost = on ? true : nil
        if on { p.direct = nil }
        if let name { p.name = name }
        d.apps[bundle] = p
        data = d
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

extension NSRunningApplication {
    // What an app's settings are kept under: its bundle ID or, for apps without one
    // (Windows games under CrossOver or Wine), its program name, e.g. "exe:DBXV2.exe",
    // which stays the same from one launch to the next.
    var metalHDRKey: String? {
        if let b = bundleIdentifier { return b }
        if let n = localizedName ?? executableURL?.lastPathComponent, !n.isEmpty { return "exe:" + n }
        return nil
    }
}

// Apps that are never processed: the system's own UI.
let systemBundles: Set<String> = [
    "com.apple.dock", "com.apple.controlcenter", "com.apple.notificationcenterui", "com.apple.WindowManager",
    "com.apple.Spotlight", "com.apple.loginwindow", "com.apple.screencaptureui", "com.apple.systemuiserver",
    "com.apple.TextInputMenuAgent", "com.apple.wallpaper.agent", "com.apple.WindowServer",
]
