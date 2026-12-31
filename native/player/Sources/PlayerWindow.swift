import AppKit
import AVFoundation
import Metal
import QuartzCore

// A player window: what the keys, menus and buttons do (controller), and the
// picture with its overlays (PlayerView).

final class PlayerWindowController: NSWindowController, NSWindowDelegate, NSMenuItemValidation {
    var engine: PlaybackEngine?
    let view: PlayerView
    var onClose: (() -> Void)?
    private(set) var files: [String] = []
    private(set) var index = -1
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var saveTimer: Timer?
    private var repeatMode = "off"      // off | one | all
    private(set) var rate = 1.0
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
        w.appearance = NSAppearance(named: .darkAqua)
        w.backgroundColor = .black
        w.collectionBehavior = [.fullScreenPrimary]
        w.contentView = view
        w.title = "MetalHDR Player"
        w.minSize = NSSize(width: 400, height: 240)
        w.center()
        if !Prefs.testing { w.setFrameAutosaveName("MetalHDRPlayer") }
        super.init(window: w)
        w.delegate = self
        view.controller = self
        e.onStatus = { [weak self] s in DispatchQueue.main.async { self?.view.showMessage(s) } }
        e.onTracks = { [weak self] in self?.view.tracksChanged() }
        timeObserver = e.player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 4), queue: .main) { [weak self] _ in self?.view.syncControls() }
        endObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: nil, queue: .main) { [weak self] n in
            guard let self, (n.object as? AVPlayerItem) === self.engine?.player.currentItem else { return }
            self.ended()
        }
        // So a crash or a forced quit doesn't lose the place.
        saveTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            if let e = self?.engine, e.player.timeControlStatus == .playing { e.savePosition() }
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    func windowWillClose(_ n: Notification) {
        engine?.close()
        engine?.player.pause()
        engine?.player.replaceCurrentItem(with: nil)
        if let timeObserver { engine?.player.removeTimeObserver(timeObserver) }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        saveTimer?.invalidate()
        view.stop()
        onClose?()
    }
    func windowDidEnterFullScreen(_ n: Notification) { view.poke() }
    func windowDidExitFullScreen(_ n: Notification) { view.poke() }

    private func ended() {
        Prefs.set(nil, engine?.posKey ?? "")
        if repeatMode == "one" { engine?.player.seek(to: .zero); play() }
        else if index + 1 < files.count { play(index + 1) }
        else if repeatMode == "all" { if files.count == 1 { engine?.player.seek(to: .zero); play() } else { play(0) } }
        else { view.poke() }
    }

    // Videos to play, and / or subtitle files for the current one.
    func open(_ paths: [String]) {
        let isSub = { (p: String) in SubtitleFinder.fileTypes.contains((p as NSString).pathExtension.lowercased()) }
        let videos = paths.filter { !isSub($0) }, subs = paths.filter(isSub)
        if !videos.isEmpty {
            // Dropped together with one video, a subtitle file is that video's.
            if videos.count == 1, let s = subs.first { Prefs.set("f:\(s)", "sub:\(videos[0])") }
            files = videos
            play(0)
        } else if let s = subs.first {
            guard engine?.player.currentItem != nil else { return view.osd("Open a video first") }
            engine?.addSubtitleFile(s)
            view.osd("Subtitles: \((s as NSString).lastPathComponent)")
        }
    }

    func play(_ i: Int) {
        guard let engine, i >= 0, i < files.count else { return }
        index = i
        let path = files[i], name = (path as NSString).lastPathComponent
        window?.title = name + (files.count > 1 ? "  (\(i + 1)/\(files.count))" : "")
        window?.representedURL = URL(fileURLWithPath: path)
        if !Prefs.testing { NSDocumentController.shared.noteNewRecentDocumentURL(URL(fileURLWithPath: path)) }
        engine.player.pause()
        view.showMessage("Opening…")
        Task { @MainActor in
            do {
                try await engine.open(path)
                self.view.mediaChanged()
                self.fitWindow()
                self.play()
            } catch is CancellationError {
            } catch {
                if self.files.indices.contains(self.index), self.files[self.index] == path { self.view.showMessage("Can't play “\(name)”: \(error.localizedDescription)") }
            }
        }
    }
    private func play() { engine?.player.defaultRate = Float(rate); engine?.player.play() }

    // First open: size the window to the video (up to 80% of the screen).
    private var fitted = false
    private func fitWindow() {
        guard !fitted, !Prefs.testing, let w = window, let screen = w.screen ?? NSScreen.main, !w.styleMask.contains(.fullScreen), let engine else { return }
        fitted = true
        let vis = screen.visibleFrame
        var size = engine.naturalSize
        if size.width < 960 { size = CGSize(width: 960, height: 960 * size.height / max(size.width, 1)) }
        let k = min(1, vis.width * 0.8 / size.width, vis.height * 0.8 / size.height)
        w.setContentSize(NSSize(width: (size.width * k).rounded(), height: (size.height * k).rounded()))
        w.center()
    }

    // MARK: playback
    private var s: Settings { get { SettingsStore.shared.value } set { SettingsStore.shared.value = newValue } }

    @objc func togglePlay(_ sender: Any?) {
        guard let p = engine?.player, p.currentItem != nil else { (NSApp.delegate as? AppDelegate)?.openDocument(nil); return }
        if p.timeControlStatus == .paused {
            if let e = engine, e.duration > 0, p.currentTime().seconds >= e.duration - 0.2 { p.seek(to: .zero) }   // at the end: again from the start
            play()
        } else { p.pause() }
        view.poke()
    }
    func seek(to t: Double) {
        guard let e = engine, e.player.currentItem != nil else { return }
        e.player.seek(to: CMTime(seconds: max(0, e.duration > 0 ? min(t, e.duration - 0.05) : t), preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        view.poke()
    }
    func seek(by dt: Double) {
        guard let e = engine, e.player.currentItem != nil else { return }
        seek(to: e.player.currentTime().seconds + dt)
        view.osd(dt > 0 ? "+\(Int(dt)) s" : "−\(Int(-dt)) s")
    }
    @objc func back(_ sender: Any?) { seek(by: -5) }
    @objc func forward(_ sender: Any?) { seek(by: 5) }
    @objc func nextFrame(_ sender: Any?) { engine?.player.pause(); engine?.player.currentItem?.step(byCount: 1) }
    @objc func prevFrame(_ sender: Any?) { engine?.player.pause(); engine?.player.currentItem?.step(byCount: -1) }
    @objc func nextFile(_ sender: Any?) { play(index + 1) }
    @objc func prevFile(_ sender: Any?) { play(index - 1) }

    @objc func jumpToTime(_ sender: Any?) {
        guard let w = window, let e = engine, e.player.currentItem != nil else { return }
        let a = NSAlert()
        a.messageText = "Jump to time"
        a.informativeText = "Hours, minutes and seconds, such as 1:02:30. The video is \(TimeText.fmt(e.duration)) long."
        let f = NSTextField(string: TimeText.fmt(e.player.currentTime().seconds))
        f.frame = NSRect(x: 0, y: 0, width: 200, height: 24)
        a.accessoryView = f
        a.addButton(withTitle: "Jump"); a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = f
        a.beginSheetModal(for: w) { [weak self] r in
            if r == .alertFirstButtonReturn, let t = TimeText.parse(f.stringValue) { self?.seek(to: t) }
        }
    }

    func setRate(_ r: Double) {
        rate = min(4, max(0.25, r))
        guard let p = engine?.player else { return }
        p.defaultRate = Float(rate)
        if p.timeControlStatus != .paused { p.rate = Float(rate) }
        view.osd("Speed \(PlayerView.rateText(rate))")
        view.syncControls()
    }
    static let rates = [0.25, 0.5, 0.75, 1, 1.25, 1.5, 1.75, 2, 3]
    func stepRate(_ up: Bool) { if let r = up ? Self.rates.first(where: { $0 > rate + 0.01 }) : Self.rates.last(where: { $0 < rate - 0.01 }) { setRate(r) } }

    func stepChapter(_ d: Int) {
        guard let e = engine, !e.chapters.isEmpty else { return view.osd("No chapters") }
        let t = e.player.currentTime().seconds, now = e.chapter(at: t) ?? 0
        // Back goes to this chapter's start first, as disc players do.
        let i = d < 0 && t - e.chapters[now].start > 3 ? now : min(max(now + d, 0), e.chapters.count - 1)
        seek(to: e.chapters[i].start)
        view.osd(e.chapters[i].title)
    }

    func setVolume(_ v: Float) {
        guard let p = engine?.player else { return }
        p.volume = max(0, min(1, v)); p.isMuted = false
        Prefs.set(Double(p.volume), "volume")
        view.osd("Volume \(Int((p.volume * 100).rounded()))%")
        view.syncControls()
    }

    // MARK: picture
    // HDR video: its own HDR <-> MetalHDR. SDR video: MetalHDR on / off.
    @objc func toggleHDR(_ sender: Any?) {
        guard let e = engine else { return }
        if e.hdrSource != nil {
            guard e.canProcess else { return view.osd("Only the video's own Dolby Vision is available") }
            setPicture(e.processes(s) && s.hdrVideo == "metalhdr" ? "native" : "metalhdr")
        } else { setPicture(s.hdr && s.enabled ? "off" : "on") }
    }
    func setPicture(_ m: String) {
        var n = s
        if m == "on" || m == "off" { n.hdr = m == "on"; if m == "on" { n.enabled = true } }
        else { n.hdrVideo = m; if m != "native" { n.enabled = true } else if n.view == "split" { n.view = "normal" } }
        s = n
        view.osd("Picture: \(view.pictureName(long: true))")
        view.syncControls()
    }
    @objc func toggleSplit(_ sender: Any?) {
        guard s.view != "split" else { s.view = "normal"; return view.osd("Split off") }
        if let e = engine, e.hdrSource != nil {
            guard e.canProcess else { return view.osd("Only the video's own Dolby Vision is available") }
            var n = s; n.view = "split"; n.enabled = true; if n.hdrVideo == "native" { n.hdrVideo = "metalhdr" }
            s = n
            view.osd("Left: the video's own \(e.hdrSource!)   ·   Right: \(view.pictureName(long: true))")
        } else { s.view = "split"; view.osd("Left: original   ·   Right: \(view.pictureName(long: true))") }
    }
    @objc func cycleVSR(_ sender: Any?) {
        let order = [-1, 0, 1, 2, 3, 4], next = order[((order.firstIndex(of: s.vsr) ?? 0) + 1) % order.count]
        s.vsr = next
        view.osd("Super resolution: \(next < 0 ? "auto" : next == 0 ? "off" : "level \(next)")")
    }
    @objc func cycleUpscaler(_ sender: Any?) {
        let order = ["neural", "classic", "apple"], next = order[((order.firstIndex(of: s.upscaler) ?? -1) + 1) % order.count]
        s.upscaler = next
        view.osd(["neural": "Upscaler: neural (ArtCNN)", "classic": "Upscaler: classic (FSR-style)", "apple": "Upscaler: Apple (VideoToolbox)"][next]!)
    }
    @objc func toggleHUD(_ sender: Any?) { s.showHud.toggle() }
    @objc func toggleOnTop(_ sender: Any?) {
        guard let w = window else { return }
        w.level = w.level == .floating ? .normal : .floating
        view.osd(w.level == .floating ? "Stays on top" : "No longer on top")
    }

    // MARK: tracks
    func cycleAudio() {
        guard let e = engine, e.audioTracks.count > 1 else { return view.osd("No other audio track") }
        chooseAudio(((e.currentAudio ?? -1) + 1) % e.audioTracks.count)
    }
    private func chooseAudio(_ i: Int) { engine?.chooseAudio(i); view.osd("Audio: \(engine?.audioTracks[i].label ?? "")"); view.syncControls() }
    func cycleSubtitles() {
        guard let e = engine else { return }
        let t = e.subtitles.filter(\.usable)
        guard !t.isEmpty else { return view.osd("No subtitles in this video") }
        let next = e.subtitle.flatMap { c in t.firstIndex(of: c) }.map { $0 + 1 } ?? 0
        chooseSubtitle(next < t.count ? t[next] : nil)
    }
    private func chooseSubtitle(_ t: SubtitleTrack?) { engine?.chooseSubtitle(t); view.osd("Subtitles: \(t?.label ?? "off")") }
    func shiftSubtitles(_ d: Double) {
        guard let e = engine, e.subtitle != nil else { return view.osd("Subtitles are off") }
        e.subtitleDelay = d == 0 ? 0 : ((e.subtitleDelay + d) * 10).rounded() / 10
        view.osd("Subtitles \(PlayerView.delayText(e.subtitleDelay))")
    }
    private func addSubtitleFile() {
        guard let w = window else { return }
        let p = NSOpenPanel()
        p.message = "Choose a subtitle file (SRT, VTT, ASS or SUP)"
        p.allowsOtherFileTypes = true
        if let f = files.indices.contains(index) ? files[index] : nil { p.directoryURL = URL(fileURLWithPath: f).deletingLastPathComponent() }
        p.beginSheetModal(for: w) { [weak self] r in
            guard r == .OK, let u = p.url else { return }
            guard SubtitleFinder.fileTypes.contains(u.pathExtension.lowercased()) else { self?.view.osd("That isn't a subtitle file"); return }
            self?.open([u.path])
        }
    }

    // MARK: menus (used by the menu bar, the control bar and the right-click menu)

    private func item(_ title: String, on: Bool = false, key: String = "", mods: NSEvent.ModifierFlags = [], enabled: Bool = true, _ run: @escaping () -> Void) -> NSMenuItem {
        let i = ActionItem(title, run)
        i.state = on ? .on : .off
        i.keyEquivalent = key; i.keyEquivalentModifierMask = mods
        if !enabled { i.action = nil }
        return i
    }
    private func note(_ t: String) -> NSMenuItem { NSMenuItem(title: t, action: nil, keyEquivalent: "") }
    private func sub(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: nil, keyEquivalent: ""), m = NSMenu(title: title)
        items.forEach(m.addItem); i.submenu = m
        return i
    }

    func audioItems() -> [NSMenuItem] {
        guard let e = engine, !e.audioTracks.isEmpty else { return [note("No audio tracks")] }
        let cur = e.currentAudio
        return e.audioTracks.enumerated().map { i, t in item(t.label, on: i == cur) { [weak self] in self?.chooseAudio(i) } }
            + [.separator(), item("Next Audio Track", key: "a", enabled: e.audioTracks.count > 1) { [weak self] in self?.cycleAudio() }]
    }
    func subtitleItems() -> [NSMenuItem] {
        guard let e = engine, e.player.currentItem != nil else { return [note("No video open")] }
        var m = [item("Off", on: e.subtitle == nil) { [weak self] in self?.chooseSubtitle(nil) }]
        m += e.subtitles.map { t in item(t.label, on: t == e.subtitle, enabled: t.usable) { [weak self] in self?.chooseSubtitle(t) } }
        if e.subtitles.isEmpty { m.append(note("No subtitles in this video")) }
        if e.subtitlesLoading { m.append(note("Reading from the file…")) }
        m += [.separator(), item("Add Subtitle File…") { [weak self] in self?.addSubtitleFile() },
              item("Next Subtitles", key: "c") { [weak self] in self?.cycleSubtitles() }, .separator()]
        m.append(sub("Size", [("Small", 75.0), ("Medium", 100), ("Large", 130), ("Very Large", 165)].map { n, v in item(n, on: s.subSize == v) { [weak self] in self?.s.subSize = v } }))
        m.append(sub("Style", [("Outline", "outline"), ("Dark Box", "box")].map { n, v in item(n, on: s.subStyle == v) { [weak self] in self?.s.subStyle = v } }))
        let on = e.subtitle != nil
        m.append(sub("Timing: \(PlayerView.delayText(e.subtitleDelay))", [
            item("Show 0.1 s Later", key: "g", enabled: on) { [weak self] in self?.shiftSubtitles(0.1) },
            item("Show 0.1 s Sooner", key: "g", mods: .shift, enabled: on) { [weak self] in self?.shiftSubtitles(-0.1) },
            item("Reset", enabled: on) { [weak self] in self?.shiftSubtitles(0) }]))
        return m
    }
    func pictureItems() -> [NSMenuItem] {
        guard let e = engine else { return [] }
        if let kind = e.hdrSource {
            let cur = e.processes(s) ? s.hdrVideo : "native"
            var m = [item("Video's Own HDR (\(kind))", on: cur == "native") { [weak self] in self?.setPicture("native") },
                     item("MetalHDR", on: cur == "metalhdr", enabled: e.canProcess) { [weak self] in self?.setPicture("metalhdr") },
                     item("SDR", on: cur == "sdr", enabled: e.canProcess) { [weak self] in self?.setPicture("sdr") }]
            if !e.canProcess { m.append(note("This Dolby Vision video can only be shown by macOS")) }
            return m + [.separator(), item("Switch Between HDR and MetalHDR", key: "h", enabled: e.canProcess) { [weak self] in self?.toggleHDR(nil) }] + pictureTail(e.canProcess)
        }
        let on = s.hdr && s.enabled
        return [item("MetalHDR", on: on) { [weak self] in self?.setPicture("on") }, item("Original (SDR)", on: !on) { [weak self] in self?.setPicture("off") },
                .separator(), item("MetalHDR On / Off", key: "h") { [weak self] in self?.toggleHDR(nil) }] + pictureTail(true)
    }
    private func pictureTail(_ can: Bool) -> [NSMenuItem] {
        [item("Split Compare", on: s.view == "split", key: "s", enabled: can) { [weak self] in self?.toggleSplit(nil) },
         .separator(), item("Picture Settings…") { (NSApp.delegate as? AppDelegate)?.showSettings(nil) }]
    }
    func speedItems() -> [NSMenuItem] {
        Self.rates.map { r in item(r == 1 ? "Normal" : PlayerView.rateText(r), on: abs(r - rate) < 0.01) { [weak self] in self?.setRate(r) } }
            + [.separator(), item("Faster", key: "]") { [weak self] in self?.stepRate(true) }, item("Slower", key: "[") { [weak self] in self?.stepRate(false) }]
    }
    func chapterItems() -> [NSMenuItem] {
        guard let e = engine, !e.chapters.isEmpty else { return [note("No chapters")] }
        let cur = e.chapter(at: e.player.currentTime().seconds)
        return e.chapters.enumerated().map { i, c in item("\(c.title)   \(TimeText.fmt(c.start))", on: i == cur) { [weak self] in self?.seek(to: c.start) } }
            + [.separator(), item("Next Chapter", key: String(UnicodeScalar(NSRightArrowFunctionKey)!), mods: .shift) { [weak self] in self?.stepChapter(1) },
               item("Previous Chapter", key: String(UnicodeScalar(NSLeftArrowFunctionKey)!), mods: .shift) { [weak self] in self?.stepChapter(-1) }]
    }
    func repeatItems() -> [NSMenuItem] {
        [("Off", "off"), ("This File", "one"), ("All Files", "all")].map { n, v in item(n, on: repeatMode == v) { [weak self] in self?.repeatMode = v } }
    }
    func zoomItems() -> [NSMenuItem] {
        PlayerView.Zoom.allCases.map { z in item(z.rawValue, on: view.zoom == z) { [weak self] in self?.view.zoom = z } }
            + [.separator()] + PlayerView.aspects.map { n, a in item(n, on: view.aspect == a) { [weak self] in self?.view.aspect = a } }
            + [.separator(), item("Next Zoom", key: "z") { [weak self] in self?.cycleZoom() }]
    }
    func cycleZoom() {
        let all = PlayerView.Zoom.allCases
        view.zoom = all[(all.firstIndex(of: view.zoom)! + 1) % all.count]
        view.osd("Zoom: \(view.zoom.rawValue)")
    }
    func moreItems() -> [NSMenuItem] {
        var m = [sub("Zoom", zoomItems()), sub("Repeat", repeatItems()), sub("Speed", speedItems()), sub("Chapters", chapterItems())]
        if files.count > 1 { m.append(sub("Files", files.enumerated().map { i, f in item((f as NSString).lastPathComponent, on: i == index) { [weak self] in self?.play(i) } })) }
        return m + [.separator(), item("Jump to Time…", key: "t") { [weak self] in self?.jumpToTime(nil) },
                    item("Stay on Top", on: window?.level == .floating) { [weak self] in self?.toggleOnTop(nil) },
                    item("Stats Overlay", on: s.showHud, key: "i") { [weak self] in self?.toggleHUD(nil) }]
    }
    func contextMenu() -> NSMenu {
        let m = NSMenu()
        ([sub("Subtitles", subtitleItems()), sub("Audio", audioItems()), sub("Picture", pictureItems()), .separator()] + moreItems()).forEach(m.addItem)
        return m
    }

    func validateMenuItem(_ i: NSMenuItem) -> Bool {
        switch i.action {
        case #selector(toggleSplit(_:)): i.state = s.view == "split" ? .on : .off; return engine?.canProcess ?? false
        case #selector(toggleHUD(_:)): i.state = s.showHud ? .on : .off
        case #selector(toggleOnTop(_:)): i.state = window?.level == .floating ? .on : .off
        case #selector(nextFile(_:)): return index + 1 < files.count
        case #selector(prevFile(_:)): return index > 0
        case #selector(back(_:)), #selector(forward(_:)), #selector(nextFrame(_:)), #selector(prevFrame(_:)), #selector(jumpToTime(_:)): return engine?.player.currentItem != nil
        default: break
        }
        return true
    }
}

// A menu item that runs a closure.
final class ActionItem: NSMenuItem {
    private let run: () -> Void
    init(_ title: String, _ run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
    }
    required init(coder: NSCoder) { fatalError() }
    @objc private func fire() { run() }
}

// MARK: - Video view

final class PlayerView: NSView {
    enum Zoom: String, CaseIterable { case fit = "Fit", fill = "Fill (Crop Edges)", stretch = "Stretch" }
    static let aspects: [(String, Double?)] = [("Video's Own Shape", nil), ("16:9", 16.0 / 9), ("4:3", 4.0 / 3), ("2.39:1", 2.39)]

    weak var controller: PlayerWindowController?
    let engine: PlaybackEngine
    let metalLayer = CAMetalLayer()
    private let clip = CALayer()             // cuts the metal layer to the right half in an HDR film's split view
    private let divider = CALayer()
    let playerLayer: AVPlayerLayer
    let subtitles = SubtitleView()
    private(set) var bar: ControlBar!
    private let preview = SeekPreview()
    private var previewX: NSLayoutConstraint!
    var zoom = Zoom.fit { didSet { needsLayout = true } }
    var aspect: Double? { didSet { needsLayout = true } }
    private var link: CADisplayLink?
    private var needsFrame = true
    private var live: LiveDisplay?
    private var liveRaw: [String: Any]?
    private var liveTimer: Timer?
    private var gpuMs = 0.0
    private let hud = PlayerView.label(mono: true)
    private let message = PlayerView.label(mono: false)
    private let openButton = NSButton(title: "Open Video…", target: nil, action: nil)
    private let osdLabel = PlayerView.label(mono: false)
    private let osdBox = NSView()
    private let titleLabel = PlayerView.label(mono: false)
    private var hideTimer: Timer?
    private var osdTimer: Timer?
    private var controlsShown = true

    static func label(mono: Bool) -> NSTextField {
        let l = NSTextField(labelWithString: "")
        l.textColor = .white
        l.font = mono ? .monospacedSystemFont(ofSize: 11, weight: .regular) : .systemFont(ofSize: 15, weight: .medium)
        l.maximumNumberOfLines = 0
        l.translatesAutoresizingMaskIntoConstraints = false
        l.shadow = { let s = NSShadow(); s.shadowColor = .black; s.shadowBlurRadius = 3; return s }()
        return l
    }
    static func rateText(_ r: Double) -> String { (r == r.rounded() ? String(Int(r)) : String(format: "%g", r)) + "×" }
    static func delayText(_ d: Double) -> String { d == 0 ? "in time" : String(format: "%.1f s %@", abs(d), d > 0 ? "later" : "sooner") }

    init(engine: PlaybackEngine) {
        self.engine = engine
        defer { engine.renderer.neural.onReady = { [weak self] in self?.needsFrame = true } }
        playerLayer = AVPlayerLayer(player: engine.player)
        super.init(frame: NSRect(x: 0, y: 0, width: 960, height: 540))
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        metalLayer.device = engine.renderer.device
        metalLayer.pixelFormat = .rgba16Float
        metalLayer.colorspace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
        metalLayer.wantsExtendedDynamicRangeContent = true
        metalLayer.framebufferOnly = true
        metalLayer.maximumDrawableCount = 3
        metalLayer.backgroundColor = NSColor.black.cgColor
        playerLayer.videoGravity = .resize   // layout() works out the frame
        playerLayer.isHidden = true
        clip.masksToBounds = true
        clip.addSublayer(metalLayer)
        divider.backgroundColor = NSColor(white: 1, alpha: 0.8).cgColor
        divider.isHidden = true
        layer?.addSublayer(playerLayer)
        layer?.addSublayer(clip)
        layer?.addSublayer(divider)
        registerForDraggedTypes([.fileURL])
        buildOverlay()
        NotificationCenter.default.addObserver(forName: SettingsStore.changed, object: nil, queue: .main) { [weak self] _ in self?.settingsChanged() }
        liveTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.readLive() }
        readLive()
        showMessage("Drop a video here")
        openButton.isHidden = false
        settingsChanged()
        syncControls()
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
    override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); needsLayout = true }

    func stop() { link?.invalidate(); link = nil; liveTimer?.invalidate(); hideTimer?.invalidate(); osdTimer?.invalidate() }

    // Where the picture goes (with Fill, larger than the view).
    var videoRect: CGRect {
        let s = engine.naturalSize, a = aspect ?? Double(s.width / max(s.height, 1))
        if zoom == .stretch { return bounds }
        let byWidth = CGSize(width: bounds.width, height: bounds.width / a), byHeight = CGSize(width: bounds.height * a, height: bounds.height)
        let z = (byWidth.height <= bounds.height) == (zoom == .fit) ? byWidth : byHeight
        let w = z.width.rounded(), h = z.height.rounded()
        return CGRect(x: ((bounds.width - w) / 2).rounded(), y: ((bounds.height - h) / 2).rounded(), width: w, height: h)
    }
    // An HDR film's split view: its own HDR on the left (playerLayer), ours on the right.
    private var hdrSplit: Bool { engine.hdrSource != nil && engine.processing && SettingsStore.shared.value.view == "split" }

    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        let fit = videoRect, scale = window?.backingScaleFactor ?? 2
        let half = hdrSplit ? (fit.width / 2).rounded() : 0
        clip.frame = CGRect(x: fit.minX + half, y: fit.minY, width: fit.width - half, height: fit.height)
        metalLayer.frame = CGRect(x: -half, y: 0, width: fit.width, height: fit.height)
        metalLayer.contentsScale = scale
        metalLayer.drawableSize = CGSize(width: max(1, fit.width * scale), height: max(1, fit.height * scale))
        divider.frame = CGRect(x: fit.minX + half - 1, y: fit.minY, width: 2, height: fit.height)
        divider.isHidden = !hdrSplit
        playerLayer.frame = fit
        playerLayer.isHidden = engine.processing && !hdrSplit
        clip.isHidden = !engine.processing
        CATransaction.commit()
        subtitles.frame = bounds
        subtitles.videoRect = fit
        updateLift()
        needsFrame = true
        syncControls()
    }

    func mediaChanged() {
        showMessage("")
        // macOS's still pictures of Dolby Vision profile 5 have the wrong colours: only show the time.
        preview.setAsset(engine.canProcess ? engine.player.currentItem?.asset : nil, size: engine.naturalSize)
        needsLayout = true
        tracksChanged()
        poke()
    }
    // Tracks, chapters or subtitle lines arrived.
    func tracksChanged() {
        subtitles.cues = engine.cues
        syncControls()
    }

    func settingsChanged() {
        let s = SettingsStore.shared.value
        engine.applyPicture(s)
        if subtitles.settings != s { subtitles.settings = s }
        needsLayout = true
        needsFrame = true
        hud.isHidden = !s.showHud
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
        let fresh = engine.processing && engine.pull(hostTime: l.targetTimestamp)
        if engine.subtitle != nil {
            let t = engine.processing && engine.framePTS.isValid && engine.frame != nil ? engine.framePTS : engine.player.currentTime()
            subtitles.show(at: t.seconds - engine.subtitleDelay)
        }
        guard engine.processing, fresh || needsFrame, engine.frame != nil, let drawable = metalLayer.nextDrawable(),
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
        bar = ControlBar(target: self)
        bar.seek.onSeek = { [weak self] t, end in self?.scrub(t, end) }
        bar.seek.onHover = { [weak self] h in self?.hover(h) }
        osdBox.wantsLayer = true
        osdBox.layer?.backgroundColor = NSColor(white: 0.07, alpha: 0.8).cgColor
        osdBox.layer?.cornerRadius = 9
        osdBox.isHidden = true
        osdLabel.font = .systemFont(ofSize: 16, weight: .semibold)
        osdLabel.shadow = nil
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.maximumNumberOfLines = 1
        message.alignment = .center
        message.font = .systemFont(ofSize: 17, weight: .medium)
        openButton.target = self; openButton.action = #selector(openClicked)
        openButton.bezelStyle = .rounded; openButton.controlSize = .large
        openButton.isHidden = true
        osdBox.addSubview(osdLabel)
        addSubview(subtitles)
        for v in [hud, message, openButton, osdBox, titleLabel, preview, bar!] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        previewX = preview.centerXAnchor.constraint(equalTo: bar.seek.leadingAnchor)
        // Weaker than the window's hold on its own size (500): the overlays fit the window, never the other way round.
        let weak = NSLayoutConstraint.Priority(490)
        previewX.priority = weak
        for l in [hud, message, osdLabel, titleLabel] { l.setContentCompressionResistancePriority(weak, for: .horizontal); l.setContentCompressionResistancePriority(weak, for: .vertical) }
        let wide = bar.widthAnchor.constraint(equalTo: widthAnchor, constant: -32)
        wide.priority = weak
        NSLayoutConstraint.activate([
            bar.centerXAnchor.constraint(equalTo: centerXAnchor), wide, bar.widthAnchor.constraint(lessThanOrEqualToConstant: 1080),
            bar.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -16),
            hud.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14), hud.topAnchor.constraint(equalTo: topAnchor, constant: 40),
            message.centerXAnchor.constraint(equalTo: centerXAnchor), message.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -28),
            message.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, multiplier: 0.8),
            openButton.centerXAnchor.constraint(equalTo: centerXAnchor), openButton.topAnchor.constraint(equalTo: message.bottomAnchor, constant: 12),
            osdLabel.leadingAnchor.constraint(equalTo: osdBox.leadingAnchor, constant: 14), osdLabel.trailingAnchor.constraint(equalTo: osdBox.trailingAnchor, constant: -14),
            osdLabel.topAnchor.constraint(equalTo: osdBox.topAnchor, constant: 8), osdLabel.bottomAnchor.constraint(equalTo: osdBox.bottomAnchor, constant: -8),
            osdBox.centerXAnchor.constraint(equalTo: centerXAnchor), osdBox.topAnchor.constraint(equalTo: topAnchor, constant: 44),
            osdBox.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -40),
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20), titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 14),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -20),
            previewX, preview.bottomAnchor.constraint(equalTo: bar.topAnchor, constant: -8),
            preview.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 8), preview.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
        ])
    }

    func showMessage(_ s: String) { message.stringValue = s; message.isHidden = s.isEmpty; openButton.isHidden = true }
    func osd(_ s: String) {
        osdLabel.stringValue = s; osdBox.isHidden = false
        osdTimer?.invalidate()
        osdTimer = Timer.scheduledTimer(withTimeInterval: 1.6, repeats: false) { [weak self] _ in self?.osdBox.isHidden = true }
    }

    // "HDR10" / "MetalHDR" / "SDR": what's on screen.
    func pictureName(long: Bool = false) -> String {
        let s = SettingsStore.shared.value
        if let h = engine.hdrSource {
            if !engine.processes(s) { return long ? "video's own HDR (\(h))" : h }
            return s.hdrVideo == "metalhdr" ? "MetalHDR" : "SDR"
        }
        return s.hdr && s.enabled ? "MetalHDR" : "SDR"
    }

    var barState: ControlBar.State {
        let p = engine.player
        var s = ControlBar.State()
        s.time = p.currentTime().seconds.isFinite ? p.currentTime().seconds : 0; s.duration = engine.duration
        s.playing = p.timeControlStatus != .paused
        s.volume = Double(p.volume); s.muted = p.isMuted; s.rate = controller?.rate ?? 1
        s.chapters = engine.chapters
        s.files = controller?.files.count ?? 0; s.index = controller?.index ?? 0
        s.hasSubtitles = engine.subtitles.contains(where: \.usable)
        s.subtitle = engine.subtitle.map { Lang.name($0.lang) ?? "On" }
        s.audioCount = engine.audioTracks.count
        s.audio = engine.currentAudio.map { Lang.name(engine.audioTracks[$0].lang) ?? "Track \($0 + 1)" }
        s.picture = pictureName(); s.processed = s.picture == "MetalHDR"
        s.hasMedia = p.currentItem != nil
        s.fullScreen = window?.styleMask.contains(.fullScreen) ?? false
        return s
    }
    func syncControls() {
        // Nobody sees them while they're hidden.
        if controlsShown { bar.update(barState, width: min(bounds.width - 32, 1080)) }
        updateHud()
    }

    private func updateHud() {
        let s = SettingsStore.shared.value
        guard s.showHud else { return }
        var lines: [String] = []
        if let hdr = engine.hdrSource, !engine.processing {
            lines.append("\(hdr) \(Int(engine.naturalSize.width))×\(Int(engine.naturalSize.height)): the video's own HDR, shown by macOS (no processing)")
        } else if engine.frame != nil {
            let st = engine.renderer.stats, e = engine.effective(s)
            lines.append("\(engine.hdrSource ?? "SDR") \(st.source.0)×\(st.source.1) → \(st.output.0)×\(st.output.1)   VSR \(e.vsr < 0 ? "auto→" : "")\(st.level)  \(st.upscaler)   GPU \(String(format: "%.1f", gpuMs)) ms")
            if let c = st.curve {
                lines.append(e.hdr ? "MetalHDR peak \(Int(c.peakNits)) nits  mid grey \(Int(s.midGreyNits))  (SDR white ~\(Int(c.sdrWhite)))\(s.deband && engine.hdrSource == nil ? "  deband" : "")" : "MetalHDR off")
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

    // The controls and the title bar fade while playing and the mouse is still.
    func poke() {
        setControls(true)
        hideTimer?.invalidate()
        hideTimer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: false) { [weak self] _ in
            guard let self, self.engine.player.timeControlStatus != .paused, !self.bar.seek.dragging else { return }
            let m = self.convert(self.window?.mouseLocationOutsideOfEventStream ?? .zero, from: nil)
            if self.bar.frame.contains(m) { return }
            self.setControls(false)
            if self.bounds.contains(m), self.window?.isKeyWindow == true { NSCursor.setHiddenUntilMouseMoves(true) }
        }
    }
    private func setControls(_ on: Bool) {
        let full = window?.styleMask.contains(.fullScreen) ?? false
        titleLabel.stringValue = window?.title ?? ""
        titleLabel.isHidden = !(on && full)
        guard on != controlsShown else { if on { syncControls() }; return }
        controlsShown = on
        if on { bar.isHidden = false; syncControls() } else { preview.isHidden = true }
        let titlebar = window?.standardWindowButton(.closeButton)?.superview
        NSAnimationContext.runAnimationGroup({ c in
            c.duration = on ? 0.12 : 0.3
            bar.animator().alphaValue = on ? 1 : 0
            titlebar?.animator().alphaValue = on || full ? 1 : 0
        }, completionHandler: { [weak self] in if let self, !self.controlsShown { self.bar.isHidden = true } })
        updateLift()
    }
    // Subtitles move up while the controls would cover them.
    private func updateLift() { subtitles.lift = controlsShown ? bar.fittingSize.height + 16 + 10 : 0 }

    override func mouseMoved(with e: NSEvent) { poke() }
    override func mouseDown(with e: NSEvent) { if e.clickCount == 2 { window?.toggleFullScreen(nil) } }
    override func menu(for e: NSEvent) -> NSMenu? { controller?.contextMenu() }
    override func scrollWheel(with e: NSEvent) {
        guard engine.player.currentItem != nil, e.momentumPhase == [], abs(e.scrollingDeltaY) > abs(e.scrollingDeltaX) else { return }
        let up = e.isDirectionInvertedFromDevice ? -e.scrollingDeltaY : e.scrollingDeltaY   // away from you = louder
        controller?.setVolume(engine.player.volume + Float(up) * (e.hasPreciseScrollingDeltas ? 0.003 : 0.04))
    }

    private func hover(_ h: (Double, CGFloat)?) {
        guard let (t, x) = h else { preview.isHidden = true; return }
        previewX.constant = x
        preview.show(t, chapter: engine.chapter(at: t).map { engine.chapters[$0].title })
        poke()
    }
    // While dragging, one seek at a time: the next starts when the last one is shown.
    private var seeking = false, pending: (Double, Bool)?
    private func scrub(_ t: Double, _ end: Bool) {
        if seeking { pending = (t, end); return }
        seeking = true
        let tol = end ? CMTime.zero : CMTime(value: 1, timescale: 2)
        engine.player.seek(to: CMTime(seconds: t, preferredTimescale: 600), toleranceBefore: tol, toleranceAfter: tol) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.seeking = false
                if let p = self.pending { self.pending = nil; self.scrub(p.0, p.1) }
            }
        }
        syncControls()
    }

    @objc func playClicked() { controller?.togglePlay(nil) }
    @objc func backClicked() { controller?.seek(by: -10) }
    @objc func forwardClicked() { controller?.seek(by: 10) }
    @objc func prevClicked() { controller?.prevFile(nil) }
    @objc func nextClicked() { controller?.nextFile(nil) }
    @objc func fullClicked() { window?.toggleFullScreen(nil) }
    @objc func settingsClicked() { (NSApp.delegate as? AppDelegate)?.showSettings(nil) }
    @objc func openClicked() { (NSApp.delegate as? AppDelegate)?.openDocument(nil) }
    @objc func muteClicked() { engine.player.isMuted.toggle(); osd(engine.player.isMuted ? "Muted" : "Sound on"); syncControls() }
    @objc func volumeChanged(_ s: NSSlider) { controller?.setVolume(Float(s.doubleValue)) }
    private func pop(_ items: [NSMenuItem]?, _ b: NSView) {
        let m = NSMenu()
        items?.forEach(m.addItem)
        // Above the bar, its right edge on the button's.
        m.popUp(positioning: nil, at: NSPoint(x: min(0, b.bounds.width - m.size.width), y: b.isFlipped ? -m.size.height - 10 : b.bounds.height + m.size.height + 10), in: b)
        poke()
    }
    @objc func chaptersClicked(_ b: NSButton) { pop(controller?.chapterItems(), b) }
    @objc func speedClicked(_ b: NSButton) { pop(controller?.speedItems(), b) }
    @objc func subtitlesClicked(_ b: NSButton) { pop(controller?.subtitleItems(), b) }
    @objc func audioClicked(_ b: NSButton) { pop(controller?.audioItems(), b) }
    @objc func pictureClicked(_ b: NSButton) { pop(controller?.pictureItems(), b) }
    @objc func moreClicked(_ b: NSButton) { pop(controller?.moreItems(), b) }

    override func keyDown(with e: NSEvent) {
        guard let c = controller, e.modifierFlags.isDisjoint(with: [.command, .control, .option]) else { return super.keyDown(with: e) }
        let shift = e.modifierFlags.contains(.shift)
        poke()
        switch e.charactersIgnoringModifiers?.lowercased() ?? "" {
        case " ", "k": c.togglePlay(nil)
        case "j": c.seek(by: -10)
        case "l": c.seek(by: 10)
        case ".": c.nextFrame(nil)
        case ",": c.prevFrame(nil)
        case "m": muteClicked()
        case "f": window?.toggleFullScreen(nil)
        case "n": c.nextFile(nil)
        case "p": c.prevFile(nil)
        case "h": c.toggleHDR(nil)
        case "s": c.toggleSplit(nil)
        case "v": c.cycleVSR(nil)
        case "u": c.cycleUpscaler(nil)
        case "i": c.toggleHUD(nil)
        case "c": c.cycleSubtitles()
        case "a": c.cycleAudio()
        case "g": c.shiftSubtitles(shift ? -0.1 : 0.1)
        case "z": c.cycleZoom()
        case "t": c.jumpToTime(nil)
        case "[": c.stepRate(false)
        case "]": c.stepRate(true)
        case let k where k.count == 1 && "0123456789".contains(k): if engine.duration > 0 { c.seek(to: engine.duration * Double(k)! / 10) }
        default:
            switch Int(e.keyCode) {
            case 123: if shift { c.stepChapter(-1) } else { c.seek(by: -5) }
            case 124: if shift { c.stepChapter(1) } else { c.seek(by: 5) }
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
