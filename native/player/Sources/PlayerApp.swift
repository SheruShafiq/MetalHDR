import AppKit
import AVFoundation
import Metal
import QuartzCore

// MetalHDR Player: windows, controls, menus and the settings panel.
// One PlaybackEngine per window; settings are global (SettingsStore).

final class SettingsStore {
    static let shared = SettingsStore()
    static let changed = Notification.Name("MetalHDRSettingsChanged")
    var value = Settings.load() {
        didSet { if value != oldValue { value.save(); NotificationCenter.default.post(name: SettingsStore.changed, object: nil) } }
    }
}

enum PlayerApp {
    static let delegate = AppDelegate()
    static func run() -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        app.delegate = delegate
        app.run()
        exit(0)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var windows: [PlayerWindowController] = []
    var settingsPanel: SettingsPanel?
    private var gotFiles = false

    func applicationDidFinishLaunching(_ n: Notification) {
        NSApp.mainMenu = buildMenu()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            if !self.gotFiles && self.windows.isEmpty { self.newWindow(files: []) }
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    func application(_ app: NSApplication, open urls: [URL]) {
        gotFiles = true
        let paths = urls.filter(\.isFileURL).map(\.path)
        guard !paths.isEmpty else { return }
        if let w = windows.first(where: { $0.isEmpty }) { w.open(paths) } else { newWindow(files: paths) }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { true }
    func applicationWillTerminate(_ n: Notification) { windows.forEach { $0.engine?.savePosition() } }

    @discardableResult
    func newWindow(files: [String]) -> PlayerWindowController? {
        guard let w = PlayerWindowController(player: ()) else { return nil }
        windows.append(w)
        w.onClose = { [weak self, weak w] in self?.windows.removeAll { $0 === w } }
        w.showWindow(nil)
        if !files.isEmpty { w.open(files) }
        return w
    }

    @objc func openDocument(_ sender: Any?) {
        let p = NSOpenPanel()
        p.allowsMultipleSelection = true
        p.canChooseDirectories = false
        p.message = "Choose videos to play"
        guard p.runModal() == .OK else { return }
        let paths = p.urls.map(\.path)
        if let w = (NSApp.keyWindow?.windowController as? PlayerWindowController) ?? windows.first(where: { $0.isEmpty }) { w.open(paths) } else { newWindow(files: paths) }
    }
    @objc func newPlayerWindow(_ sender: Any?) { newWindow(files: []) }
    @objc func showSettings(_ sender: Any?) {
        if settingsPanel == nil { settingsPanel = SettingsPanel() }
        settingsPanel?.show()
    }

    private func buildMenu() -> NSMenu {
        let main = NSMenu()
        func sub(_ title: String, _ items: [NSMenuItem]) { let m = NSMenu(title: title); items.forEach(m.addItem); let i = NSMenuItem(title: title, action: nil, keyEquivalent: ""); i.submenu = m; main.addItem(i) }
        func item(_ t: String, _ a: Selector?, _ k: String = "", _ mods: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let i = NSMenuItem(title: t, action: a, keyEquivalent: k); i.keyEquivalentModifierMask = mods; return i
        }
        sub("MetalHDR Player", [
            item("About MetalHDR Player", #selector(NSApplication.orderFrontStandardAboutPanel(_:))),
            .separator(),
            item("Settings…", #selector(showSettings(_:)), ","),
            .separator(),
            item("Hide MetalHDR Player", #selector(NSApplication.hide(_:)), "h"),
            item("Quit MetalHDR Player", #selector(NSApplication.terminate(_:)), "q"),
        ])
        sub("File", [
            item("Open…", #selector(openDocument(_:)), "o"),
            item("New Window", #selector(newPlayerWindow(_:)), "n"),
            .separator(),
            item("Close", #selector(NSWindow.performClose(_:)), "w"),
        ])
        sub("Playback", [
            item("Play / Pause", #selector(PlayerWindowController.togglePlay(_:)), " ", []),
            item("Back 5 s", #selector(PlayerWindowController.back(_:)), String(UnicodeScalar(NSLeftArrowFunctionKey)!), []),
            item("Forward 5 s", #selector(PlayerWindowController.forward(_:)), String(UnicodeScalar(NSRightArrowFunctionKey)!), []),
            item("Next Frame", #selector(PlayerWindowController.nextFrame(_:)), ".", []),
            item("Previous Frame", #selector(PlayerWindowController.prevFrame(_:)), ",", []),
            .separator(),
            item("Next File", #selector(PlayerWindowController.nextFile(_:)), "n", []),
            item("Previous File", #selector(PlayerWindowController.prevFile(_:)), "p", []),
        ])
        sub("View", [
            item("HDR On / Off", #selector(PlayerWindowController.toggleHDR(_:)), "h", []),
            item("Split Compare", #selector(PlayerWindowController.toggleSplit(_:)), "s", []),
            item("Super Resolution: Next Level", #selector(PlayerWindowController.cycleVSR(_:)), "v", []),
            item("Upscaler: Neural / Classic / Apple", #selector(PlayerWindowController.cycleUpscaler(_:)), "u", []),
            item("Stats Overlay", #selector(PlayerWindowController.toggleHUD(_:)), "i", []),
            .separator(),
            item("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control]),
        ])
        sub("Window", [item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m")])
        return main
    }
}

// MARK: - Window

final class PlayerWindowController: NSWindowController, NSWindowDelegate {
    var engine: PlaybackEngine?
    let view: PlayerView
    var onClose: (() -> Void)?
    private var files: [String] = []
    private var index = -1
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    var isEmpty: Bool { files.isEmpty }

    init?(player _: Void = ()) {
        let e: PlaybackEngine
        do { e = try PlaybackEngine() } catch {
            let a = NSAlert(); a.messageText = "MetalHDR Player can't start"; a.informativeText = error.localizedDescription; a.runModal()
            return nil
        }
        engine = e
        view = PlayerView(engine: e)
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 540), styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        w.titlebarAppearsTransparent = true
        w.backgroundColor = .black
        w.collectionBehavior = [.fullScreenPrimary]
        w.contentView = view
        w.title = "MetalHDR Player"
        w.minSize = NSSize(width: 320, height: 200)
        w.center()
        w.setFrameAutosaveName("MetalHDRPlayer")
        super.init(window: w)
        w.delegate = self
        view.controller = self
        e.onStatus = { [weak self] s in DispatchQueue.main.async { self?.view.showMessage(s) } }
        timeObserver = e.player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 4), queue: .main) { [weak self] _ in self?.view.syncControls() }
        endObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: nil, queue: .main) { [weak self] n in
            guard let self, (n.object as? AVPlayerItem) === self.engine?.player.currentItem else { return }
            UserDefaults.standard.removeObject(forKey: self.engine?.posKey ?? "")
            if self.index + 1 < self.files.count { self.play(self.index + 1) }
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    func windowWillClose(_ n: Notification) {
        engine?.savePosition()
        engine?.player.pause()
        engine?.player.replaceCurrentItem(with: nil)
        if let timeObserver { engine?.player.removeTimeObserver(timeObserver) }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        view.stop()
        onClose?()
    }

    func open(_ paths: [String]) {
        files = paths
        play(0)
    }

    func play(_ i: Int) {
        guard let engine, i >= 0, i < files.count else { return }
        engine.savePosition()
        index = i
        let path = files[i]
        window?.title = (path as NSString).lastPathComponent + (files.count > 1 ? "  (\(i + 1)/\(files.count))" : "")
        window?.representedURL = URL(fileURLWithPath: path)
        NSDocumentController.shared.noteNewRecentDocumentURL(URL(fileURLWithPath: path))
        view.showMessage("Opening…")
        Task { @MainActor in
            do {
                try await engine.open(path)
                guard self.files.indices.contains(i), self.files[i] == path else { return }
                self.view.mediaChanged()
                self.fitWindow()
                engine.player.play()
            } catch {
                self.view.showMessage("Can't play “\((path as NSString).lastPathComponent)”: \(error.localizedDescription)")
            }
        }
    }

    // First open: size the window to the video (up to 80% of the screen).
    private var fitted = false
    private func fitWindow() {
        guard !fitted, let w = window, let screen = w.screen ?? NSScreen.main, !w.styleMask.contains(.fullScreen), let engine else { return }
        fitted = true
        let vis = screen.visibleFrame
        var size = engine.naturalSize
        if size.width < 960 { size = CGSize(width: 960, height: 960 * size.height / max(size.width, 1)) }
        let k = min(1, vis.width * 0.8 / size.width, vis.height * 0.8 / size.height)
        let r = NSRect(x: 0, y: 0, width: (size.width * k).rounded(), height: (size.height * k).rounded())
        w.setContentSize(r.size)
        w.center()
    }

    // MARK: actions
    @objc func togglePlay(_ s: Any?) { guard let p = engine?.player, p.currentItem != nil else { return (NSApp.delegate as? AppDelegate)?.openDocument(nil) ?? () }; p.timeControlStatus == .paused ? p.play() : p.pause(); view.poke() }
    func seek(by dt: Double) {
        guard let p = engine?.player else { return }
        p.seek(to: CMTime(seconds: max(0, p.currentTime().seconds + dt), preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        view.osd(dt > 0 ? "+\(Int(dt)) s" : "−\(Int(-dt)) s")
    }
    @objc func back(_ s: Any?) { seek(by: -5) }
    @objc func forward(_ s: Any?) { seek(by: 5) }
    @objc func nextFrame(_ s: Any?) { engine?.player.pause(); engine?.player.currentItem?.step(byCount: 1) }
    @objc func prevFrame(_ s: Any?) { engine?.player.pause(); engine?.player.currentItem?.step(byCount: -1) }
    @objc func nextFile(_ s: Any?) { play(index + 1) }
    @objc func prevFile(_ s: Any?) { play(index - 1) }
    @objc func toggleHDR(_ s: Any?) { SettingsStore.shared.value.hdr.toggle(); view.osd("HDR \(SettingsStore.shared.value.hdr ? "on" : "off")") }
    @objc func toggleSplit(_ s: Any?) { let v = SettingsStore.shared.value.view; SettingsStore.shared.value.view = v == "split" ? "normal" : "split"; view.osd(v == "split" ? "Split off" : "Split: left = original") }
    @objc func cycleVSR(_ s: Any?) {
        let order = [-1, 0, 1, 2, 3, 4], cur = SettingsStore.shared.value.vsr
        let next = order[((order.firstIndex(of: cur) ?? 0) + 1) % order.count]
        SettingsStore.shared.value.vsr = next
        view.osd("Super resolution: \(next < 0 ? "auto" : next == 0 ? "off" : "level \(next)")")
    }
    @objc func cycleUpscaler(_ s: Any?) {
        let order = ["neural", "classic", "apple"], cur = SettingsStore.shared.value.upscaler
        let next = order[((order.firstIndex(of: cur) ?? -1) + 1) % order.count]
        SettingsStore.shared.value.upscaler = next
        view.osd(["neural": "Upscaler: neural (ArtCNN)", "classic": "Upscaler: classic (FSR-style)", "apple": "Upscaler: Apple (VideoToolbox)"][next]!)
    }
    @objc func toggleHUD(_ s: Any?) { SettingsStore.shared.value.showHud.toggle() }
    func setVolume(_ v: Float) { engine?.player.volume = max(0, min(1, v)); engine?.player.isMuted = false; view.osd("Volume \(Int((engine?.player.volume ?? 0) * 100))%") }

    func audioMenu() async -> NSMenu {
        let m = NSMenu()
        guard let engine, let (g, opts) = await engine.audioOptions(), !opts.isEmpty else {
            m.addItem(withTitle: "No audio tracks", action: nil, keyEquivalent: ""); return m
        }
        let sel = engine.player.currentItem?.currentMediaSelection.selectedMediaOption(in: g)
        for (i, o) in opts.enumerated() {
            let it = NSMenuItem(title: "\(i + 1). \(o.displayName)", action: #selector(pickAudio(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = (g, o)
            it.state = o == sel ? .on : .off
            m.addItem(it)
        }
        return m
    }
    @objc func pickAudio(_ s: NSMenuItem) {
        guard let (g, o) = s.representedObject as? (AVMediaSelectionGroup, AVMediaSelectionOption) else { return }
        engine?.selectAudio(o, in: g)
        view.osd("Audio: \(o.displayName)")
    }
}

// MARK: - Video view

final class PlayerView: NSView {
    weak var controller: PlayerWindowController?
    let engine: PlaybackEngine
    let metalLayer = CAMetalLayer()
    let playerLayer: AVPlayerLayer
    private var link: CADisplayLink?
    private var needsFrame = true
    private var live: LiveDisplay?
    private var liveRaw: [String: Any]?
    private var liveTimer: Timer?
    private var gpuMs = 0.0
    private let hud = PlayerView.label(mono: true)
    private let message = PlayerView.label(mono: false)
    private let osdLabel = PlayerView.label(mono: false)
    private let bar = NSVisualEffectView()
    private let playButton = NSButton()
    private let seekSlider = NSSlider()
    private let timeLabel = PlayerView.label(mono: true)
    private let volumeSlider = NSSlider()
    private var hideTimer: Timer?
    private var osdTimer: Timer?
    private var scrubbing = false

    static func label(mono: Bool) -> NSTextField {
        let l = NSTextField(labelWithString: "")
        l.textColor = .white
        l.font = mono ? .monospacedSystemFont(ofSize: 11, weight: .regular) : .systemFont(ofSize: 15, weight: .medium)
        l.maximumNumberOfLines = 0
        l.translatesAutoresizingMaskIntoConstraints = false
        l.shadow = { let s = NSShadow(); s.shadowColor = .black; s.shadowBlurRadius = 3; return s }()
        return l
    }

    init(engine: PlaybackEngine) {
        self.engine = engine
        defer { engine.renderer.neural.onReady = { [weak self] in self?.needsFrame = true } }
        playerLayer = AVPlayerLayer(player: engine.player)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        metalLayer.device = engine.renderer.device
        metalLayer.pixelFormat = .rgba16Float
        metalLayer.colorspace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
        metalLayer.wantsExtendedDynamicRangeContent = true
        metalLayer.framebufferOnly = true
        metalLayer.maximumDrawableCount = 3
        metalLayer.backgroundColor = NSColor.black.cgColor
        playerLayer.videoGravity = .resizeAspect
        playerLayer.isHidden = true
        layer?.addSublayer(metalLayer)
        layer?.addSublayer(playerLayer)
        registerForDraggedTypes([.fileURL])
        buildOverlay()
        NotificationCenter.default.addObserver(forName: SettingsStore.changed, object: nil, queue: .main) { [weak self] _ in self?.settingsChanged() }
        liveTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.readLive() }
        readLive()
        showMessage("Drop a video here, or press ⌘O")
        settingsChanged()
    }
    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, link == nil else { return }
        let l = displayLink(target: self, selector: #selector(tick(_:)))
        l.add(to: .main, forMode: .common)
        link = l
        window?.makeFirstResponder(self)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeAlways, .inVisibleRect, .mouseEnteredAndExited], owner: self))
    }
    override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); layout() }

    func stop() { link?.invalidate(); link = nil; liveTimer?.invalidate(); hideTimer?.invalidate() }

    // Video area: the picture's aspect ratio, centred.
    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        let s = engine.naturalSize
        let k = min(bounds.width / max(s.width, 1), bounds.height / max(s.height, 1))
        let w = (s.width * k).rounded(), h = (s.height * k).rounded()
        let fit = CGRect(x: ((bounds.width - w) / 2).rounded(), y: ((bounds.height - h) / 2).rounded(), width: w, height: h)
        let scale = window?.backingScaleFactor ?? 2
        metalLayer.frame = fit
        metalLayer.contentsScale = scale
        metalLayer.drawableSize = CGSize(width: max(1, fit.width * scale), height: max(1, fit.height * scale))
        playerLayer.frame = bounds
        CATransaction.commit()
        needsFrame = true
    }

    func mediaChanged() {
        let hdr = engine.hdrSource != nil
        playerLayer.isHidden = !hdr
        metalLayer.isHidden = hdr
        showMessage("")
        needsLayout = true
        needsFrame = true
        syncControls()
        poke()
    }

    func settingsChanged() {
        needsFrame = true
        hud.isHidden = !SettingsStore.shared.value.showHud
        updateHud()
    }

    private func readLive() {
        guard let screen = window?.screen else { return }
        let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.intValue ?? -1
        let d = Displays.read().first { ($0["id"] as? Int) == id }
        liveRaw = d
        let nl = LiveDisplay(linear: d?["linear"] as? Double, edrPotential: d?["edrPotential"] as? Double)
        if nl.linear != live?.linear || nl.edrPotential != live?.edrPotential { live = nl; needsFrame = true }
        updateHud()
    }

    @objc private func tick(_ l: CADisplayLink) {
        guard engine.hdrSource == nil else { return }
        let fresh = engine.pull(hostTime: l.targetTimestamp)
        guard fresh || needsFrame, engine.frame != nil, let drawable = metalLayer.nextDrawable(),
              let cmd = engine.renderer.queue.makeCommandBuffer() else { return }
        _ = engine.draw(into: drawable.texture, settings: SettingsStore.shared.value, live: live, cmd: cmd)
        cmd.addCompletedHandler { [weak self] c in
            let ms = (c.gpuEndTime - c.gpuStartTime) * 1000
            DispatchQueue.main.async { self?.gpuMs = self.map { $0.gpuMs * 0.9 + ms * 0.1 } ?? ms }
        }
        cmd.present(drawable)
        cmd.commit()
        needsFrame = false
    }

    // MARK: overlay

    private func buildOverlay() {
        bar.material = .hudWindow
        bar.blendingMode = .withinWindow
        bar.state = .active
        bar.wantsLayer = true
        bar.layer?.cornerRadius = 10
        bar.translatesAutoresizingMaskIntoConstraints = false
        func button(_ symbol: String, _ tip: String, _ action: Selector) -> NSButton {
            let b = NSButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: tip)!, target: self, action: action)
            b.isBordered = false; b.contentTintColor = .white; b.toolTip = tip
            return b
        }
        playButton.target = self; playButton.action = #selector(playClicked)
        playButton.isBordered = false; playButton.contentTintColor = .white
        playButton.image = NSImage(systemSymbolName: "play.fill", accessibilityDescription: "Play")
        seekSlider.minValue = 0; seekSlider.maxValue = 1; seekSlider.isContinuous = true
        seekSlider.target = self; seekSlider.action = #selector(seekChanged(_:))
        volumeSlider.minValue = 0; volumeSlider.maxValue = 1; volumeSlider.doubleValue = 1
        volumeSlider.target = self; volumeSlider.action = #selector(volumeChanged(_:))
        volumeSlider.widthAnchor.constraint(equalToConstant: 80).isActive = true
        timeLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        let stack = NSStackView(views: [playButton, timeLabel, seekSlider,
                                        button("speaker.wave.2.fill", "Volume", #selector(muteClicked)), volumeSlider,
                                        button("waveform", "Audio track", #selector(audioClicked(_:))),
                                        button("slider.horizontal.3", "MetalHDR settings (⌘,)", #selector(settingsClicked)),
                                        button("arrow.up.left.and.arrow.down.right", "Full screen (⌃⌘F)", #selector(fullClicked))])
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 6, left: 12, bottom: 6, right: 12)
        stack.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(stack)
        addSubview(bar); addSubview(hud); addSubview(message); addSubview(osdLabel)
        message.alignment = .center
        osdLabel.font = .systemFont(ofSize: 20, weight: .semibold)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: bar.leadingAnchor), stack.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
            stack.topAnchor.constraint(equalTo: bar.topAnchor), stack.bottomAnchor.constraint(equalTo: bar.bottomAnchor),
            bar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16), bar.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            bar.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -14),
            hud.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14), hud.topAnchor.constraint(equalTo: topAnchor, constant: 34),
            message.centerXAnchor.constraint(equalTo: centerXAnchor), message.centerYAnchor.constraint(equalTo: centerYAnchor),
            message.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, multiplier: 0.8),
            osdLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -20), osdLabel.topAnchor.constraint(equalTo: topAnchor, constant: 34),
        ])
    }

    func showMessage(_ s: String) { message.stringValue = s; message.isHidden = s.isEmpty }
    func osd(_ s: String) {
        osdLabel.stringValue = s; osdLabel.isHidden = false
        osdTimer?.invalidate()
        osdTimer = Timer.scheduledTimer(withTimeInterval: 1.4, repeats: false) { [weak self] _ in self?.osdLabel.isHidden = true }
    }

    static func fmt(_ t: Double) -> String {
        guard t.isFinite, t >= 0 else { return "--:--" }
        let s = Int(t), h = s / 3600, m = (s % 3600) / 60, sec = s % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
    }

    func syncControls() {
        let p = engine.player
        playButton.image = NSImage(systemSymbolName: p.timeControlStatus == .paused ? "play.fill" : "pause.fill", accessibilityDescription: "Play/Pause")
        let d = p.currentItem?.duration.seconds ?? 0, t = p.currentTime().seconds
        if !scrubbing, d.isFinite, d > 0 { seekSlider.doubleValue = t / d }
        timeLabel.stringValue = "\(PlayerView.fmt(t)) / \(PlayerView.fmt(d))"
        updateHud()
    }

    private func updateHud() {
        guard SettingsStore.shared.value.showHud else { return }
        let s = SettingsStore.shared.value
        var lines: [String] = []
        if let hdr = engine.hdrSource {
            lines.append("\(hdr) source: shown by macOS's HDR pipeline (no processing)")
        } else if engine.frame != nil {
            let st = engine.renderer.stats
            lines.append("SDR \(st.source.0)×\(st.source.1) → \(st.output.0)×\(st.output.1)   VSR \(s.vsr < 0 ? "auto→" : "")\(st.level)  \(st.upscaler)   GPU \(String(format: "%.1f", gpuMs)) ms")
            if let c = st.curve {
                lines.append(s.hdr && s.enabled ? "HDR peak \(Int(c.peakNits)) nits  mid grey \(Int(s.midGreyNits))  (SDR white ~\(Int(c.sdrWhite)))\(s.deband ? "  deband" : "")" : "HDR off")
            }
            if let e = st.appleError, s.upscaler == "apple" { lines.append("Apple scaler: \(e)") }
            if st.neuralMs > 0 { lines.append("network \(String(format: "%.1f", st.neuralMs)) ms (blocking, before the GPU passes)") }
            if let e = st.neuralError, s.upscaler == "neural" { lines.append("Neural upscaler: \(e)") }
        }
        if let d = liveRaw {
            let lin = d["linear"] as? Double, br = d["brightness"] as? Double
            lines.append(s.brightnessAuto && lin != nil
                ? "brightness auto \(Int((br ?? 0) * 100))% (linear \(String(format: "%.2f", lin!)))  EDR headroom now \(d["edrNow"] ?? "?")x, max \(d["edrPotential"] ?? "?")x"
                : "brightness manual \(Int(s.brightness))%")
        }
        if engine.prepared { lines.append("converted for playback by ffmpeg") }
        hud.stringValue = lines.joined(separator: "\n")
    }

    // Controls hide while playing and the mouse is still.
    func poke() {
        bar.isHidden = false
        NSCursor.setHiddenUntilMouseMoves(false)
        hideTimer?.invalidate()
        hideTimer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: false) { [weak self] _ in
            guard let self, self.engine.player.timeControlStatus != .paused, !self.scrubbing else { return }
            let m = self.convert(self.window?.mouseLocationOutsideOfEventStream ?? .zero, from: nil)
            if self.bar.frame.contains(m) { return }
            self.bar.isHidden = true
            NSCursor.setHiddenUntilMouseMoves(true)
        }
    }
    override func mouseMoved(with e: NSEvent) { poke() }
    override func mouseDown(with e: NSEvent) { if e.clickCount == 2 { window?.toggleFullScreen(nil) } }

    @objc private func playClicked() { controller?.togglePlay(nil) }
    @objc private func fullClicked() { window?.toggleFullScreen(nil) }
    @objc private func settingsClicked() { (NSApp.delegate as? AppDelegate)?.showSettings(nil) }
    @objc private func muteClicked() { engine.player.isMuted.toggle(); osd(engine.player.isMuted ? "Muted" : "Sound on") }
    @objc private func volumeChanged(_ s: NSSlider) { engine.player.volume = Float(s.doubleValue); engine.player.isMuted = false }
    @objc private func seekChanged(_ s: NSSlider) {
        guard let d = engine.player.currentItem?.duration.seconds, d.isFinite else { return }
        let ev = NSApp.currentEvent
        scrubbing = ev?.type == .leftMouseDragged || ev?.type == .leftMouseDown
        let tol = scrubbing ? CMTime(value: 1, timescale: 2) : .zero
        engine.player.seek(to: CMTime(seconds: s.doubleValue * d, preferredTimescale: 600), toleranceBefore: tol, toleranceAfter: tol)
        if ev?.type == .leftMouseUp { scrubbing = false }
    }
    @objc private func audioClicked(_ b: NSButton) {
        Task { @MainActor in
            guard let menu = await controller?.audioMenu() else { return }
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: b.bounds.height + 4), in: b)
        }
    }

    override func keyDown(with e: NSEvent) {
        guard let c = controller else { return }
        poke()
        switch e.charactersIgnoringModifiers?.lowercased() {
        case " ": c.togglePlay(nil)
        case "j": c.seek(by: -10)
        case "l": c.seek(by: 10)
        case "m": muteClicked()
        case "f": window?.toggleFullScreen(nil)
        default:
            switch Int(e.keyCode) {
            case 123: c.seek(by: -5)
            case 124: c.seek(by: 5)
            case 126: c.setVolume(engine.player.volume + 0.05)
            case 125: c.setVolume(engine.player.volume - 0.05)
            case 53: if window?.styleMask.contains(.fullScreen) == true { window?.toggleFullScreen(nil) }
            default: super.keyDown(with: e)
            }
        }
    }

    // MARK: drag & drop
    override func draggingEntered(_ s: NSDraggingInfo) -> NSDragOperation { .copy }
    override func performDragOperation(_ s: NSDraggingInfo) -> Bool {
        let urls = s.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        guard !urls.isEmpty else { return false }
        controller?.open(urls.map(\.path))
        return true
    }
}
