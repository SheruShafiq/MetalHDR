import AppKit

// The player's settings, as a floating panel with one page per subject. Changes apply live.
final class SettingsPanel: NSObject {
    let panel: NSPanel
    private var refreshers: [() -> Void] = []
    private let readout = NSTextField(wrappingLabelWithString: "")
    let tabs = NSTabView()

    override init() {
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 420, height: 460), styleMask: [.titled, .closable, .utilityWindow], backing: .buffered, defer: false)
        panel.title = "Player Settings"
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        super.init()
        build()
        NotificationCenter.default.addObserver(forName: SettingsStore.changed, object: nil, queue: .main) { [weak self] _ in self?.refresh() }
    }

    func show() { refresh(); if !panel.isVisible { panel.center() }; panel.makeKeyAndOrderFront(nil) }

    private var s: Settings {
        get { SettingsStore.shared.value }
        set { SettingsStore.shared.value = newValue }
    }

    private func build() {
        var grid = NSGridView()
        func page(_ title: String, _ fill: () -> Void) {
            grid = NSGridView()
            grid.rowSpacing = 9; grid.columnSpacing = 12
            fill()
            grid.column(at: 0).xPlacement = .trailing
            grid.rowAlignment = .firstBaseline
            grid.translatesAutoresizingMaskIntoConstraints = false
            let v = NSView()
            v.addSubview(grid)
            NSLayoutConstraint.activate([grid.topAnchor.constraint(equalTo: v.topAnchor, constant: 16), grid.centerXAnchor.constraint(equalTo: v.centerXAnchor),
                                         grid.bottomAnchor.constraint(lessThanOrEqualTo: v.bottomAnchor, constant: -12), grid.leadingAnchor.constraint(greaterThanOrEqualTo: v.leadingAnchor, constant: 14)])
            let i = NSTabViewItem(identifier: title); i.label = title; i.view = v
            tabs.addTabViewItem(i)
        }
        func wide(_ v: NSView) { grid.addRow(with: [NSGridCell.emptyContentView, v]) }
        func note(_ t: String) {
            let l = NSTextField(wrappingLabelWithString: t); l.font = .systemFont(ofSize: 11); l.textColor = .secondaryLabelColor
            l.preferredMaxLayoutWidth = 270; l.widthAnchor.constraint(lessThanOrEqualToConstant: 270).isActive = true
            wide(l)
        }
        func row(_ label: String, _ v: NSView) { grid.addRow(with: [NSTextField(labelWithString: label), v]) }
        func check(_ title: String, _ kp: WritableKeyPath<Settings, Bool>) -> NSButton {
            let b = NSButton(checkboxWithTitle: title, target: nil, action: nil)
            b.target = self; b.action = #selector(changed(_:))
            let set: (NSButton) -> Void = { [weak self] b in self?.s[keyPath: kp] = b.state == .on }
            handlers[ObjectIdentifier(b)] = { set(b) }
            refreshers.append { [weak self] in b.state = (self?.s[keyPath: kp] ?? false) ? .on : .off }
            return b
        }
        func slider(_ kp: WritableKeyPath<Settings, Double>, _ lo: Double, _ hi: Double, _ step: Double, _ unit: String = "") -> NSView {
            let sl = NSSlider(value: lo, minValue: lo, maxValue: hi, target: self, action: #selector(changed(_:)))
            sl.isContinuous = true
            sl.widthAnchor.constraint(equalToConstant: 200).isActive = true
            let val = NSTextField(labelWithString: "")
            val.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            val.widthAnchor.constraint(equalToConstant: 64).isActive = true
            handlers[ObjectIdentifier(sl)] = { [weak self] in self?.s[keyPath: kp] = (sl.doubleValue / step).rounded() * step }
            refreshers.append { [weak self] in
                guard let v = self?.s[keyPath: kp] else { return }
                sl.doubleValue = v
                val.stringValue = "\(v == v.rounded() ? String(Int(v)) : String(format: "%.1f", v))\(unit)"
            }
            sliders[ObjectIdentifier(sl)] = sl
            return NSStackView(views: [sl, val])
        }
        func popup<T: Equatable>(_ kp: WritableKeyPath<Settings, T>, _ items: [(String, T)]) -> NSPopUpButton {
            let p = NSPopUpButton(frame: .zero, pullsDown: false)
            p.addItems(withTitles: items.map(\.0))
            p.target = self; p.action = #selector(changed(_:))
            handlers[ObjectIdentifier(p)] = { [weak self] in self?.s[keyPath: kp] = items[max(0, p.indexOfSelectedItem)].1 }
            refreshers.append { [weak self] in
                guard let v = self?.s[keyPath: kp] else { return }
                p.selectItem(at: items.firstIndex { $0.1 == v } ?? 0)
            }
            return p
        }

        page("Picture") {
            row("HDR videos", popup(\.hdrVideo, [("Video's own HDR", "native"), ("MetalHDR", "metalhdr"), ("SDR", "sdr")]))
            row("SDR videos", check("Expand to HDR with MetalHDR", \.hdr))
            row("Peak brightness", slider(\.peakNits, 400, 1600, 50, " nits"))
            row("Middle grey", slider(\.midGreyNits, 10, 200, 1, " nits"))
            row("Contrast", slider(\.contrast, -50, 50, 1))
            row("Saturation", slider(\.saturation, -50, 50, 1))
            row("Colorful highlights", slider(\.colorfulHighlights, 0, 100, 1))
            row("Wide color", slider(\.wideColor, 0, 100, 1))
            row("Specular pop", slider(\.specularPop, 0, 100, 1))
            wide(check("Deband", \.deband))
            note("The sliders shape MetalHDR's picture. A video's own HDR is shown as it was made.")
        }
        page("Subtitles") {
            row("Size", slider(\.subSize, 50, 200, 5, " %"))
            row("Height", slider(\.subPosition, 0, 40, 1, " %"))
            row("Brightness", slider(\.subBrightness, 30, 100, 5, " %"))
            row("Style", popup(\.subStyle, [("Outline", "outline"), ("Dark box", "box")]))
            note("Height counts from the bottom of the picture. Blu-ray subtitles are pictures: only their brightness can be changed.")
        }
        page("Upscaling") {
            row("Super resolution", popup(\.vsr, [("Auto", -1), ("Off", 0), ("1", 1), ("2", 2), ("3", 3), ("4 (strongest)", 4)]))
            row("Upscaler", popup(\.upscaler, [("Neural (ArtCNN)", "neural"), ("Classic (FSR 1-style)", "classic"), ("Apple (brightness only)", "apple")]))
            row("Network runs on", popup(\.neuralUnits, [("Neural Engine", "ane"), ("GPU", "gpu")]))
            note("Used when the video is shown larger than it is, with MetalHDR's or the SDR picture.")
        }
        page("Display") {
            wide(check("Follow macOS brightness", \.brightnessAuto))
            let br = slider(\.brightness, 0, 100, 1, " %")
            row("Mac brightness", br)
            brightnessRow = br
            row("Display", popup(\.display, [("MacBook Pro XDR (2023+)", "xdr"), ("MacBook Pro XDR (2021–22)", "xdr2021"), ("Other Mac display", "other"), ("Custom", "custom")]))
            row("View", popup(\.view, [("Normal", "normal"), ("Split (left = original)", "split"), ("EDR test", "edr-test")]))
            wide(check("Stats overlay", \.showHud))
            wide(check("All processing on", \.enabled))
            note("Off shows every video as macOS would.")
        }

        readout.font = .systemFont(ofSize: 11)
        readout.textColor = .secondaryLabelColor
        readout.preferredMaxLayoutWidth = 400
        let reset = NSButton(title: "Reset to defaults", target: self, action: #selector(resetAll))
        let stack = NSStackView(views: [tabs, readout, reset])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 16, bottom: 14, right: 16)
        tabs.widthAnchor.constraint(equalToConstant: 428).isActive = true
        tabs.heightAnchor.constraint(equalToConstant: 400).isActive = true
        panel.contentView = stack
        refresh()
        panel.setContentSize(NSSize(width: 460, height: stack.fittingSize.height))
    }

    private var handlers: [ObjectIdentifier: () -> Void] = [:]
    private var sliders: [ObjectIdentifier: NSSlider] = [:]
    private var brightnessRow: NSView?

    @objc private func changed(_ sender: NSControl) { handlers[ObjectIdentifier(sender)]?() }
    @objc private func resetAll() { s = Settings() }

    private func refresh() {
        refreshers.forEach { $0() }
        // The manual brightness slider only matters when macOS's isn't followed.
        (brightnessRow as? NSStackView)?.views.forEach { ($0 as? NSControl)?.isEnabled = !s.brightnessAuto }
        let screen = NSScreen.main
        let id = (screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.intValue ?? -1
        let d = Displays.read().first { ($0["id"] as? Int) == id }
        let c = lookFor(s, LiveDisplay(linear: d?["linear"] as? Double, edrPotential: d?["edrPotential"] as? Double))
        readout.stringValue = "SDR white ≈ \(Int(c.sdrWhite)) nits\(s.brightnessAuto && d?["linear"] != nil ? " (from macOS)" : ""); highlights up to \(Int(c.peakNits)) nits."
    }
}
