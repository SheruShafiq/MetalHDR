import Foundation
import IOKit

// Backlight boost. The other route for a full-screen game: draw nothing over it at all, so
// macOS keeps handing its frames straight to the display, and raise the built-in panel's
// backlight limit instead. The whole SDR picture gets brighter by one factor; black stays
// black (the panel dims its zones), white goes up. No curve, no colour change, no cost.
//
// The limit is two numbers on the panel's framebuffer entry in the IO registry, in 16.16
// fixed-point nits: BLNitsCap (the most the backlight may reach for ordinary content) and
// IOMFBBrightnessLevel (what it is driven at). macOS writes them itself whenever brightness
// or HDR headroom changes. While HDR is on screen the cap sits at the panel's peak; about 15
// seconds after the HDR has gone macOS ramps it down to SDR white times the small headroom it
// keeps for itself. Only then is there room, so this waits for the cap to come down and hold
// still, writes a higher one, and writes again after macOS takes it back (a brightness key).
// It asks for a multiple of macOS's own value, so the brightness keys keep working.
//
// Measured on a MacBook Pro M5 Pro, macOS 27.2: at rest the cap is 600 (720 when something on
// screen asks for a little headroom), a write of 1000 read back as 1000 and held, and the
// screen was visibly brighter. The idea and the property names are
// from the overbright project (github.com/nickxma/overbright).
final class Backlight {
    static let shared = Backlight()
    static let hardMax = 1000.0   // nits; what the panel is rated to hold over the whole screen
    static let gain = 1000.0 / 600   // times macOS's own limit: SDR white at full brightness (600 nits) lands on 1000

    enum Action: Equatable { case wait, write(Double), stop }
    // What to do on one tick. cap: the limit as read; ours: the limit we last wrote (nil if none);
    // stillFor: seconds since macOS last changed anything; settle: how long it must hold still.
    static func step(cap: Double, ours: Double?, stillFor: Double, settle: Double, peak: Double) -> Action {
        guard peak >= hardMax else { return .stop }               // not an XDR panel
        if let ours, abs(cap - ours) <= 2 { return .wait }        // still what we wrote
        let target = min(cap * gain, hardMax)
        if target < cap + 20 { return .wait }                     // HDR is on screen (the cap is at the peak), or nothing to gain
        return stillFor >= settle ? .write(target) : .wait        // macOS is still ramping
    }

    private let q = DispatchQueue(label: "metalhdr.backlight", qos: .userInitiated)
    private var entry: io_registry_entry_t = 0
    private var timer: DispatchSourceTimer?
    private var ours: Double?, saved: Double?
    private var seen = (0.0, 0.0), stillSince = 0.0, wroteAt = 0.0, settle = 0.25, refused = 0
    private var _state = "off"
    private let lock = NSLock()
    var state: String { lock.withLock { _state } }
    private func set(_ s: String) { lock.withLock { _state = s } }

    private static let savedKey = "backlightSaved"   // [macOS's own cap, what we wrote], kept until it is put back

    private init() {
        for cls in ["IOMobileFramebufferShim", "IOMobileFramebuffer"] where entry == 0 {
            var it: io_iterator_t = 0
            guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(cls), &it) == KERN_SUCCESS else { continue }
            while case let e = IOIteratorNext(it), e != 0 {
                if entry == 0, (Self.nits(e, "IOMFBBrightnessLevel") ?? 0) > 2, Self.nits(e, "BLNitsCap") != nil,
                   (Self.nits(e, "limit_max_physical_brightness") ?? 0) >= Self.hardMax { entry = e } else { IOObjectRelease(e) }
            }
            IOObjectRelease(it)
        }
    }

    // A built-in panel that has the two numbers and a peak of 1000 nits or more.
    var available: Bool { entry != 0 }

    private static func nits(_ e: io_registry_entry_t, _ k: String) -> Double? {
        (IORegistryEntryCreateCFProperty(e, k as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber).map { Double($0.int64Value) / 65536 }
    }
    @discardableResult private func put(_ k: String, _ v: Double) -> Bool {
        IORegistryEntrySetCFProperty(entry, k as CFString, NSNumber(value: Int64((v * 65536).rounded()))) == KERN_SUCCESS
    }
    private func read() -> (level: Double, cap: Double)? {
        guard let l = Self.nits(entry, "IOMFBBrightnessLevel"), let c = Self.nits(entry, "BLNitsCap") else { return nil }
        return (l, c)
    }

    func begin() {
        guard available else { return }
        q.async { [self] in
            guard timer == nil else { return }
            ours = nil; saved = nil; settle = 0.25; refused = 0; stillSince = CFAbsoluteTimeGetCurrent(); seen = (0, 0)
            set("waiting")
            let t = DispatchSource.makeTimerSource(queue: q)
            t.schedule(deadline: .now(), repeating: 0.05, leeway: .milliseconds(5))
            t.setEventHandler { [weak self] in self?.tick() }
            t.resume()
            timer = t
        }
    }

    private func tick() {
        guard let now = read() else { return }
        let t = CFAbsoluteTimeGetCurrent()
        if now != seen {
            // macOS took the limit back soon after our write: give it longer next time.
            if let ours, abs(now.cap - ours) > 2 {
                if t - wroteAt < 2 { settle = min(settle * 2, 4) }
                self.ours = nil
                set("waiting")
            }
            seen = now; stillSince = t
        }
        let peak = Self.nits(entry, "limit_max_physical_brightness") ?? 0
        switch Self.step(cap: now.cap, ours: ours, stillFor: t - stillSince, settle: settle, peak: peak) {
        case .wait: break
        case .stop: finish()
        case .write(let target):
            // The cap first, so the level is never above it.
            let ok = put("BLNitsCap", target) && put("IOMFBBrightnessLevel", target)
            guard ok, let back = read(), abs(back.cap - target) <= 2 else {
                refused += 1
                stillSince = t
                if refused >= 3 { Log.write("backlight boost: macOS didn't take the new limit; leaving it alone"); set("refused"); finish() }
                return
            }
            saved = now.cap   // macOS's own: a write only happens when the limit in force isn't ours
            UserDefaults.standard.set([now.cap, target], forKey: Self.savedKey)
            Log.write(String(format: "backlight boost: limit %.0f → %.0f nits", now.cap, target))
            ours = target; wroteAt = t; seen = back; stillSince = t; refused = 0
            set(String(format: "%.0f nits", target))
        }
    }

    private func finish() { timer?.cancel(); timer = nil }

    // Put macOS's own limit back, if the one in force is still ours. Waits until it is done.
    func end() {
        guard available else { return }
        q.sync { [self] in
            finish()
            if let ours, let saved, let now = read(), abs(now.cap - ours) <= 2 {
                put("IOMFBBrightnessLevel", min(now.level, saved))   // the level first: never above the cap
                put("BLNitsCap", saved)
                Log.write(String(format: "backlight boost: limit back to %.0f nits", saved))
            }
            ours = nil; saved = nil
            UserDefaults.standard.removeObject(forKey: Self.savedKey)
            set("off")
        }
    }

    // At launch: if the last run ended without putting the limit back, and it is still in force, do it now.
    func recover() {
        guard available, let a = UserDefaults.standard.array(forKey: Self.savedKey) as? [Double], a.count == 2 else { return }
        q.sync { [self] in
            if let now = read(), abs(now.cap - a[1]) <= 2, a[0] < a[1] {
                put("IOMFBBrightnessLevel", min(now.level, a[0]))
                put("BLNitsCap", a[0])
                Log.write(String(format: "backlight boost: the last run left the limit at %.0f nits; put back to %.0f", a[1], a[0]))
            }
            UserDefaults.standard.removeObject(forKey: Self.savedKey)
        }
    }
}
