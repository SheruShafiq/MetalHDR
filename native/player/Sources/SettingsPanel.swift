import AppKit

// The extension's popup controls, as a floating panel. Changes apply live.
final class SettingsPanel: NSObject {
    let panel: NSPanel
    private var refreshers: [() -> Void] = []
    private let readout = NSTextField(wrappingLabelWithString: "")

    override init() {
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 420, height: 600), styleMask: [.titled, .closable, .utilityWindow, .hudWindow], backing: .buffered, defer: false)
        panel.title = "MetalHDR"
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        super.init()
        build()
        NotificationCenter.default.addObserver(forName: SettingsStore.changed, object: nil, queue: .main) { [weak self] _ in self?.refresh() }
    }

    func show() { refresh(); panel.center(); panel.makeKeyAndOrderFront(nil) }

    private var s: Settings {
        get { SettingsStore.shared.value }
        set { SettingsStore.shared.value = newValue }
    }

    private func build() {
        let grid = NSGridView()
        grid.rowSpacing = 8
        grid.columnSpacing = 10
        func row(_ label: String, _ v: NSView) { grid.addRow(with: [NSTextField(labelWithString: label), v]) }
        func header(_ t: String) {
            let l = NSTextField(labelWithString: t); l.font = .boldSystemFont(ofSize: 12)
            let r = grid.addRow(with: [l, NSGridCell.emptyContentView]); r.topPadding = 8
        }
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

        grid.addRow(with: [check("MetalHDR on", \.enabled), NSGridCell.emptyContentView])
        header("HDR")
        grid.addRow(with: [check("HDR (SDR → HDR)", \.hdr), NSGridCell.emptyContentView])
        row("Peak brightness", slider(\.peakNits, 400, 1600, 50, " nits"))
        row("Middle grey", slider(\.midGreyNits, 10, 100, 1, " nits"))
        row("Contrast", slider(\.contrast, -50, 50, 1))
        row("Saturation", slider(\.saturation, -50, 50, 1))
        header("Extras")
        grid.addRow(with: [check("Follow macOS brightness", \.brightnessAuto), NSGridCell.emptyContentView])
        let br = slider(\.brightness, 0, 100, 1, " %")
        row("Mac brightness", br)
        brightnessRow = br
        row("Display", popup(\.display, [("MacBook Pro XDR (2023+)", "xdr"), ("MacBook Pro XDR (2021–22)", "xdr2021"), ("Other Mac display", "other"), ("Custom", "custom")]))
        row("Colorful highlights", slider(\.colorfulHighlights, 0, 100, 1))
        row("Wide color", slider(\.wideColor, 0, 100, 1))
        row("Specular pop", slider(\.specularPop, 0, 100, 1))
        grid.addRow(with: [check("Deband", \.deband), NSGridCell.emptyContentView])
        header("Super resolution")
        row("Quality", popup(\.vsr, [("Auto", -1), ("Off", 0), ("1", 1), ("2", 2), ("3", 3), ("4", 4)]))
        row("Upscaler", popup(\.upscaler, [("Neural (ArtCNN)", "neural"), ("Classic (FSR 1-style)", "classic"), ("Apple (VideoToolbox, brightness only)", "apple")]))
        row("Network runs on", popup(\.neuralUnits, [("Neural Engine", "ane"), ("GPU", "gpu")]))
        header("View")
        row("Mode", popup(\.view, [("Normal", "normal"), ("Split (left = original)", "split"), ("EDR test", "edr-test")]))
        grid.addRow(with: [check("Stats overlay", \.showHud), NSGridCell.emptyContentView])

        readout.font = .systemFont(ofSize: 11)
        readout.textColor = .secondaryLabelColor
        let reset = NSButton(title: "Reset to defaults", target: self, action: #selector(resetAll))
        let stack = NSStackView(views: [grid, readout, reset])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 18, bottom: 16, right: 18)
        grid.column(at: 0).xPlacement = .trailing
        panel.contentView = stack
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
        let c = curveParams(s, LiveDisplay(linear: d?["linear"] as? Double, edrPotential: d?["edrPotential"] as? Double))
        readout.stringValue = "SDR white ≈ \(Int(c.sdrWhite)) nits\(s.brightnessAuto && d?["linear"] != nil ? " (from macOS)" : ""); highlights up to \(Int(c.peakNits)) nits.\nKeys: H HDR · S split · V super resolution · U upscaler · I stats · F full screen"
    }
}
