import AppKit

// Per-app settings: pick "Default" or an app, turn HDR on for it, and give it
// its own sliders (otherwise it follows Default). Changes apply live.
// As a floating panel (Control-Option-H) it shows above full-screen games without
// taking focus from them, and any change is saved as that app's own settings.
final class SettingsWindow: NSObject {
    let window: NSWindow
    let floating: Bool
    private let target = NSPopUpButton(frame: .zero, pullsDown: false)
    private let enabled = NSButton(checkboxWithTitle: "HDR on for this app", target: nil, action: nil)
    private let own = NSButton(checkboxWithTitle: "Own settings (otherwise uses Default)", target: nil, action: nil)
    private let readout = NSTextField(wrappingLabelWithString: "")
    private var targets: [(title: String, bundle: String?)] = []
    private var bundle: String? = nil              // nil = Default
    private var handlers: [ObjectIdentifier: () -> Void] = [:]
    private var refreshers: [() -> Void] = []
    private var profileControls: [NSControl] = []

    init(forPicture: Bool = false, floating: Bool = false) {
        self.floating = floating
        let rect = NSRect(x: 0, y: 0, width: 460, height: 640)
        if floating {
            let p = NSPanel(contentRect: rect, styleMask: [.titled, .closable, .nonactivatingPanel, .utilityWindow, .hudWindow], backing: .buffered, defer: false)
            p.isFloatingPanel = true
            p.becomesKeyOnlyIfNeeded = true   // sliders and checkboxes work without taking the keyboard from the game
            p.hidesOnDeactivate = false
            // Above everything a game can use (the overlay leaves it untouched, see buildMask).
            p.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.maximumWindow)))
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            p.title = "MetalHDR · ⌃⌥H to hide"
            window = p
        } else {
            window = NSWindow(contentRect: rect, styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
            window.title = "MetalHDR"
        }
        window.isReleasedWhenClosed = false
        super.init()
        build()
        NotificationCenter.default.addObserver(forName: Store.changed, object: nil, queue: .main) { [weak self] _ in self?.refresh() }
        if forPicture { reloadTargets(select: nil); refresh() }
    }

    func show(app: NSRunningApplication?) {
        reloadTargets(select: app?.metalHDRKey)
        refresh()
        if floating {
            if !window.isVisible, let sc = NSScreen.main {   // top right, out of the middle of the game
                let f = sc.visibleFrame
                window.setFrameTopLeftPoint(NSPoint(x: f.maxX - window.frame.width - 20, y: f.maxY - 20))
            }
            window.orderFrontRegardless()
        } else {
            window.center()
            window.makeKeyAndOrderFront(nil)
        }
    }

    // Settings being edited: the app's own, else Default. The floating panel always
    // edits the app's own (made from Default on the first change).
    private var s: Settings {
        get { Store.shared.settings(bundle) }
        set {
            var d = Store.shared.data
            if let b = bundle, floating || d.apps[b]?.custom != nil {
                var p = d.apps[b] ?? AppProfile(enabled: Store.shared.isEnabled(b), custom: nil, name: targets.first { $0.bundle == b }?.title)
                p.custom = newValue
                d.apps[b] = p
            } else { d.defaults = newValue }
            Store.shared.data = d
        }
    }
    // Display settings always edit Default.
    private var g: Settings {
        get { Store.shared.data.defaults }
        set { Store.shared.data.defaults = newValue }
    }

    private func reloadTargets(select: String?) {
        let d = Store.shared.data
        var list: [(String, String?)] = [("Default (apps without their own settings)", nil)]
        var seen = Set<String>()
        for (b, p) in d.apps.sorted(by: { ($0.value.name ?? $0.key) < ($1.value.name ?? $1.key) }) { list.append((p.name ?? b, b)); seen.insert(b) }
        for a in NSWorkspace.shared.runningApplications where a.activationPolicy == .regular && a.processIdentifier != getpid() {
            guard let b = a.metalHDRKey, !seen.contains(b), !systemBundles.contains(b) else { continue }
            list.append((a.localizedName ?? b, b)); seen.insert(b)
        }
        targets = list
        target.removeAllItems()
        target.addItems(withTitles: list.map(\.0))
        let i = list.firstIndex { $0.1 == select && select != nil } ?? 0
        target.selectItem(at: i)
        bundle = list[i].1
    }

    private func build() {
        let grid = NSGridView()
        grid.rowSpacing = 8; grid.columnSpacing = 10
        func row(_ label: String, _ v: NSView) { grid.addRow(with: [NSTextField(labelWithString: label), v]) }
        func header(_ t: String) {
            let l = NSTextField(labelWithString: t); l.font = .boldSystemFont(ofSize: 12)
            grid.addRow(with: [l, NSGridCell.emptyContentView]).topPadding = 8
        }
        func check(_ title: String, _ kp: WritableKeyPath<Settings, Bool>, global: Bool = false) -> NSButton {
            let b = NSButton(checkboxWithTitle: title, target: self, action: #selector(changed(_:)))
            handlers[ObjectIdentifier(b)] = { [weak self] in
                guard let self else { return }
                if global { self.g[keyPath: kp] = b.state == .on } else { self.s[keyPath: kp] = b.state == .on }
            }
            refreshers.append { [weak self] in guard let self else { return }; b.state = (global ? self.g : self.s)[keyPath: kp] ? .on : .off }
            if !global { profileControls.append(b) }
            return b
        }
        func slider(_ kp: WritableKeyPath<Settings, Double>, _ lo: Double, _ hi: Double, _ step: Double, _ unit: String = "", global: Bool = false) -> NSView {
            let sl = NSSlider(value: lo, minValue: lo, maxValue: hi, target: self, action: #selector(changed(_:)))
            sl.isContinuous = true
            sl.widthAnchor.constraint(equalToConstant: 200).isActive = true
            let val = NSTextField(labelWithString: "")
            val.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            val.widthAnchor.constraint(equalToConstant: 64).isActive = true
            handlers[ObjectIdentifier(sl)] = { [weak self] in
                guard let self else { return }
                let v = (sl.doubleValue / step).rounded() * step
                if global { self.g[keyPath: kp] = v } else { self.s[keyPath: kp] = v }
            }
            refreshers.append { [weak self] in
                guard let self else { return }
                let v = (global ? self.g : self.s)[keyPath: kp]
                sl.doubleValue = v
                val.stringValue = "\(v == v.rounded() ? String(Int(v)) : String(format: "%.1f", v))\(unit)"
            }
            if !global { profileControls.append(sl) }
            return NSStackView(views: [sl, val])
        }
        func popup(_ kp: WritableKeyPath<Settings, String>, _ items: [(String, String)]) -> NSPopUpButton {
            let p = NSPopUpButton(frame: .zero, pullsDown: false)
            p.addItems(withTitles: items.map(\.0))
            p.target = self; p.action = #selector(changed(_:))
            handlers[ObjectIdentifier(p)] = { [weak self] in self?.g[keyPath: kp] = items[max(0, p.indexOfSelectedItem)].1 }
            refreshers.append { [weak self] in guard let self else { return }; p.selectItem(at: items.firstIndex { $0.1 == self.g[keyPath: kp] } ?? 0) }
            return p
        }

        target.target = self; target.action = #selector(targetChanged)
        row("Settings for", target)
        enabled.target = self; enabled.action = #selector(enabledChanged)
        own.target = self; own.action = #selector(ownChanged)
        grid.addRow(with: [NSGridCell.emptyContentView, enabled])
        grid.addRow(with: [NSGridCell.emptyContentView, own])
        header("HDR")
        grid.addRow(with: [NSGridCell.emptyContentView, check("SDR → HDR", \.hdr)])
        row("Peak brightness", slider(\.peakNits, 400, 1600, 50, " nits"))
        row("Middle grey", slider(\.midGreyNits, 10, 200, 1, " nits"))
        row("Contrast", slider(\.contrast, -50, 50, 1))
        row("Saturation", slider(\.saturation, -50, 50, 1))
        row("Colorful highlights", slider(\.colorfulHighlights, 0, 100, 1))
        row("Wide color", slider(\.wideColor, 0, 100, 1))
        row("Specular pop", slider(\.specularPop, 0, 100, 1))
        grid.addRow(with: [NSGridCell.emptyContentView, check("Deband", \.deband)])
        header("Display (all apps)")
        grid.addRow(with: [NSGridCell.emptyContentView, check("Follow macOS brightness", \.brightnessAuto, global: true)])
        row("Mac brightness", slider(\.brightness, 0, 100, 1, " %", global: true))
        row("Display", popup(\.display, [("MacBook Pro XDR (2023+)", "xdr"), ("MacBook Pro XDR (2021–22)", "xdr2021"), ("Other Mac display", "other"), ("Custom", "custom")]))

        readout.font = .systemFont(ofSize: 11)
        readout.textColor = .secondaryLabelColor
        let reset = NSButton(title: "Reset these settings", target: self, action: #selector(resetAll))
        let stack = NSStackView(views: [grid, readout, reset])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 18, bottom: 16, right: 18)
        grid.column(at: 0).xPlacement = .trailing
        stack.setHuggingPriority(.required, for: .vertical)
        window.contentView = stack
    }

    @objc private func changed(_ c: NSControl) { handlers[ObjectIdentifier(c)]?() }
    @objc private func targetChanged() { bundle = targets[max(0, target.indexOfSelectedItem)].bundle; refresh() }
    @objc private func enabledChanged() {
        if let b = bundle { Store.shared.setEnabled(b, enabled.state == .on, name: targets.first { $0.bundle == b }?.title) }
        else { Store.shared.data.defaultEnabled = enabled.state == .on }
    }
    @objc private func ownChanged() {
        guard let b = bundle else { return }
        var d = Store.shared.data
        var p = d.apps[b] ?? AppProfile(enabled: false, custom: nil, name: targets.first { $0.bundle == b }?.title)
        p.custom = own.state == .on ? d.defaults : nil
        d.apps[b] = p
        Store.shared.data = d
    }
    @objc private func resetAll() {
        var d = Store.shared.data
        if let b = bundle, var p = d.apps[b], p.custom != nil { p.custom = StoreData.initialDefaults; d.apps[b] = p }
        else { let keep = d.defaults; d.defaults = StoreData.initialDefaults
            d.defaults.brightnessAuto = keep.brightnessAuto; d.defaults.brightness = keep.brightness; d.defaults.display = keep.display }
        Store.shared.data = d
    }

    private func refresh() {
        let d = Store.shared.data
        if let b = bundle {
            enabled.title = "HDR on for \(targets.first { $0.bundle == b }?.title ?? b)"
            enabled.state = Store.shared.isEnabled(b) ? .on : .off
            own.isHidden = false
            own.state = d.apps[b]?.custom != nil ? .on : .off
        } else {
            enabled.title = "HDR on for apps without their own setting"
            enabled.state = d.defaultEnabled ? .on : .off
            own.isHidden = true
        }
        let editable = floating || bundle == nil || d.apps[bundle!]?.custom != nil
        profileControls.forEach { $0.isEnabled = editable }
        refreshers.forEach { $0() }
        let ds = Displays.read().first { ($0["builtin"] as? Bool) == true } ?? Displays.read().first
        let c = lookFor(s, LiveDisplay(linear: ds?["linear"] as? Double, edrPotential: ds?["edrPotential"] as? Double))
        readout.stringValue = "HDR follows your screen's brightness; the nits above are for full brightness.\nRight now SDR white ≈ \(Int(c.sdrWhite)) nits and HDR white ≈ \(Int(c.peakNits)) nits.\n"
            + (editable ? "" : "This app uses Default's settings; tick “Own settings” to change them for it alone.\n")
            + (floating && bundle != nil && d.apps[bundle!]?.custom == nil ? "Changes here are saved for this app alone.\n" : "")
            + "Already-HDR content (HDR video, HDR photos) is left untouched."
        if let v = window.contentView {   // fit the rows shown, keeping the title bar in place
            v.layoutSubtreeIfNeeded()
            let size = NSSize(width: 460, height: v.fittingSize.height), old = window.frame
            if abs(v.frame.height - size.height) > 0.5 {
                var f = window.frameRect(forContentRect: NSRect(origin: .zero, size: size))
                f.origin = NSPoint(x: old.minX, y: old.maxY - f.height)
                window.setFrame(f, display: true)
            }
        }
    }
}
