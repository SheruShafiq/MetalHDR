import AppKit
import AVFoundation

// The control bar: a timeline, and under it the transport on the left and
// labelled Chapters / Speed / Subtitles / Audio / Picture menus on the right.

enum TimeText {
    static func fmt(_ t: Double) -> String {
        guard t.isFinite, t >= 0 else { return "--:--" }
        let s = Int(t), h = s / 3600, m = (s % 3600) / 60, sec = s % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
    }
    // "1:02:03", "62:03" or "90" (seconds)
    static func parse(_ s: String) -> Double? {
        let p = s.trimmingCharacters(in: .whitespaces).split(separator: ":", omittingEmptySubsequences: false)
        guard (1...3).contains(p.count) else { return nil }
        var t = 0.0
        for x in p { guard let v = Double(x), v >= 0 else { return nil }; t = t * 60 + v }
        return t
    }
}

// A symbol, optionally with a label, that lights up under the mouse.
final class BarButton: NSButton {
    private var hovering = false { didSet { needsDisplay = true } }
    var lit = false { didSet { needsDisplay = true } }   // e.g. subtitles are on
    private let symbol: String, pointSize: CGFloat
    private(set) var text = ""

    init(_ symbol: String, _ tip: String, size: CGFloat = 15, target: AnyObject?, action: Selector) {
        self.symbol = symbol; pointSize = size
        super.init(frame: .zero)
        self.target = target; self.action = action
        isBordered = false
        focusRingType = .none
        refusesFirstResponder = true
        toolTip = tip
        setAccessibilityLabel(tip)
        setSymbol(symbol)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    required init?(coder: NSCoder) { fatalError() }

    func setSymbol(_ s: String) {
        image = NSImage(systemSymbolName: s, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: pointSize, weight: .medium))
        needsDisplay = true
    }
    func setText(_ s: String) { guard s != text else { return }; text = s; invalidateIntrinsicContentSize(); needsDisplay = true }

    private var label: NSAttributedString {
        NSAttributedString(string: text, attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium), .foregroundColor: tint])
    }
    private var tint: NSColor { lit ? NSColor(srgbRed: 1, green: 0.78, blue: 0.3, alpha: 1) : NSColor(white: 1, alpha: isEnabled ? 0.92 : 0.35) }
    override var intrinsicContentSize: NSSize {
        let i = image?.size ?? .zero
        return NSSize(width: max(30, ceil(i.width) + 14 + (text.isEmpty ? 0 : ceil(label.size().width) + (image == nil ? 0 : 6))), height: 30)
    }
    override func draw(_ r: NSRect) {
        if hovering && isEnabled || isHighlighted {
            NSColor(white: 1, alpha: isHighlighted ? 0.24 : 0.14).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 7, yRadius: 7).fill()
        }
        let i = image?.size ?? .zero, t = text.isEmpty ? .zero : label.size()
        var x = (bounds.width - i.width - (text.isEmpty ? 0 : t.width + (image == nil ? 0 : 6))) / 2
        if let image {
            let tinted = image.withSymbolConfiguration(.init(paletteColors: [tint])) ?? image
            tinted.draw(in: NSRect(x: x, y: (bounds.height - i.height) / 2, width: i.width, height: i.height), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            x += i.width + 6
        }
        if !text.isEmpty { label.draw(at: NSPoint(x: x, y: (bounds.height - t.height) / 2)) }
    }
    override func mouseEntered(with e: NSEvent) { hovering = true }
    override func mouseExited(with e: NSEvent) { hovering = false }
}

// The timeline: click or drag anywhere on it; chapters are gaps in the line.
final class SeekBar: NSView {
    var duration = 0.0 { didSet { if duration != oldValue { needsDisplay = true } } }
    var time = 0.0 { didSet { if abs(time - oldValue) > 0.05 { needsDisplay = true } } }
    var chapters: [Chapter] = [] { didSet { needsDisplay = true } }
    private(set) var dragging = false
    private var hoverX: CGFloat? { didSet { needsDisplay = true } }
    var onSeek: ((Double, Bool) -> Void)?                 // time, finished
    var onHover: ((Double, CGFloat)?) -> Void = { _ in }  // time under the mouse and its x here

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self))
        setAccessibilityElement(true); setAccessibilityRole(.slider); setAccessibilityLabel("Position")
    }
    required init?(coder: NSCoder) { fatalError() }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 22) }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for e: NSEvent?) -> Bool { true }
    override func accessibilityValue() -> Any? { "\(TimeText.fmt(time)) of \(TimeText.fmt(duration))" }

    override func draw(_ r: NSRect) {
        let active = dragging || hoverX != nil, h: CGFloat = active ? 6 : 4
        let y = (bounds.height - h) / 2, w = bounds.width
        guard w > 0 else { return }
        let done = duration > 0 ? CGFloat(min(1, max(0, time / duration))) * w : 0
        // One piece per chapter.
        let cuts = [0] + chapters.map { duration > 0 ? CGFloat($0.start / duration) * w : 0 }.filter { $0 > 3 && $0 < w - 3 } + [w]
        for (a, b) in zip(cuts, cuts.dropFirst()) {
            let piece = NSRect(x: a, y: y, width: max(1, b - a - (b < w ? 2 : 0)), height: h)
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(roundedRect: piece, xRadius: h / 2, yRadius: h / 2).addClip()
            NSColor(white: 1, alpha: 0.26).setFill(); piece.fill()
            if let x = hoverX, x > done { NSColor(white: 1, alpha: 0.22).setFill(); NSRect(x: 0, y: y, width: x, height: h).intersection(piece).fill() }
            NSColor(srgbRed: 1, green: 0.72, blue: 0.2, alpha: 1).setFill(); NSRect(x: 0, y: y, width: done, height: h).intersection(piece).fill()
            NSGraphicsContext.restoreGraphicsState()
        }
        let k: CGFloat = active ? 14 : 10
        NSColor.white.setFill()
        NSBezierPath(ovalIn: NSRect(x: min(max(done - k / 2, 0), w - k), y: (bounds.height - k) / 2, width: k, height: k)).fill()
    }

    private func at(_ e: NSEvent) -> (Double, CGFloat) {
        let x = min(max(convert(e.locationInWindow, from: nil).x, 0), bounds.width)
        return (Double(x / max(1, bounds.width)) * duration, x)
    }
    private func hover(_ e: NSEvent) { guard duration > 0 else { return }; let p = at(e); hoverX = p.1; onHover(p) }
    override func mouseEntered(with e: NSEvent) { hover(e) }
    override func mouseMoved(with e: NSEvent) { hover(e); super.mouseMoved(with: e) }
    override func mouseExited(with e: NSEvent) { if !dragging { hoverX = nil; onHover(nil) } }
    override func mouseDown(with e: NSEvent) { guard duration > 0 else { return }; dragging = true; move(e, false) }
    override func mouseDragged(with e: NSEvent) { if dragging { move(e, false) } }
    override func mouseUp(with e: NSEvent) {
        guard dragging else { return }
        dragging = false
        move(e, true)
        if !bounds.contains(convert(e.locationInWindow, from: nil)) { hoverX = nil; onHover(nil) }
    }
    private func move(_ e: NSEvent, _ end: Bool) { let p = at(e); time = p.0; hoverX = p.1; onHover(p); onSeek?(p.0, end) }
}

// The picture and time above the timeline while the mouse is on it.
final class SeekPreview: NSView {
    private let picture = NSImageView(), label = NSTextField(labelWithString: "")
    private var generator: AVAssetImageGenerator?
    private var wanted: Double?, busy = false
    private var ratio: NSLayoutConstraint?

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor(white: 0.08, alpha: 0.92).cgColor
        layer?.cornerRadius = 8
        isHidden = true
        label.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium); label.textColor = .white; label.alignment = .center
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        picture.imageScaling = .scaleProportionallyUpOrDown
        for v in [picture, label] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        NSLayoutConstraint.activate([
            picture.topAnchor.constraint(equalTo: topAnchor, constant: 4), picture.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            picture.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4), picture.widthAnchor.constraint(equalToConstant: 200),
            label.topAnchor.constraint(equalTo: picture.bottomAnchor, constant: 3), label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -5),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6), label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
    override func hitTest(_ p: NSPoint) -> NSView? { nil }

    func setAsset(_ a: AVAsset?, size: CGSize) {
        generator?.cancelAllCGImageGeneration()
        generator = a.map(AVAssetImageGenerator.init(asset:))
        generator?.appliesPreferredTrackTransform = true
        generator?.maximumSize = CGSize(width: 400, height: 400)
        // The nearest key frame would be faster, but can be ten seconds off.
        generator?.requestedTimeToleranceBefore = CMTime(seconds: 1.5, preferredTimescale: 600)
        generator?.requestedTimeToleranceAfter = CMTime(seconds: 1.5, preferredTimescale: 600)
        picture.image = nil; wanted = nil; busy = false
        ratio?.isActive = false
        ratio = picture.heightAnchor.constraint(equalToConstant: a == nil ? 0 : min(220, (200 * size.height / max(1, size.width)).rounded()))
        ratio?.isActive = true
    }
    func show(_ t: Double, chapter: String?) {
        label.stringValue = TimeText.fmt(t) + (chapter.map { "  ·  \($0)" } ?? "")
        isHidden = false
        wanted = t
        next()
    }
    private func next() {
        guard !busy, let t = wanted, let g = generator else { return }
        wanted = nil; busy = true
        g.generateCGImageAsynchronously(for: CMTime(seconds: t, preferredTimescale: 600)) { [weak self] img, _, _ in
            DispatchQueue.main.async {
                guard let self, self.generator === g else { return }
                self.busy = false
                if let img { self.picture.image = NSImage(cgImage: img, size: .zero) }
                self.next()
            }
        }
    }
}

final class ControlBar: NSView {
    let seek = SeekBar()
    private let elapsed = NSTextField(labelWithString: "0:00"), remaining = NSTextField(labelWithString: "0:00")
    let volume = NSSlider(value: 1, minValue: 0, maxValue: 1, target: nil, action: nil)
    let prev, back, play, forward, next, mute, chapters, speed, subtitles, audio, picture, more, settings, full: BarButton

    init(target: PlayerView) {
        func b(_ s: String, _ tip: String, _ a: Selector, _ size: CGFloat = 15) -> BarButton { BarButton(s, tip, size: size, target: target, action: a) }
        prev = b("backward.end.fill", "Previous file (P)", #selector(PlayerView.prevClicked))
        back = b("gobackward.10", "Back 10 s (J)", #selector(PlayerView.backClicked), 16)
        play = b("play.fill", "Play / Pause (Space)", #selector(PlayerView.playClicked), 21)
        forward = b("goforward.10", "Forward 10 s (L)", #selector(PlayerView.forwardClicked), 16)
        next = b("forward.end.fill", "Next file (N)", #selector(PlayerView.nextClicked))
        mute = b("speaker.wave.2.fill", "Mute (M)", #selector(PlayerView.muteClicked))
        chapters = b("list.bullet", "Chapters", #selector(PlayerView.chaptersClicked(_:)))
        speed = b("gauge.with.needle", "Speed ([ and ])", #selector(PlayerView.speedClicked(_:)))
        subtitles = b("captions.bubble", "Subtitles (C)", #selector(PlayerView.subtitlesClicked(_:)))
        audio = b("waveform", "Audio track (A)", #selector(PlayerView.audioClicked(_:)))
        picture = b("sun.max.fill", "Picture: the video's own HDR, MetalHDR or SDR (H)", #selector(PlayerView.pictureClicked(_:)))
        more = b("ellipsis.circle", "Zoom, repeat and more", #selector(PlayerView.moreClicked(_:)))
        settings = b("slider.horizontal.3", "Settings (⌘,)", #selector(PlayerView.settingsClicked))
        full = b("arrow.up.left.and.arrow.down.right", "Full screen (F)", #selector(PlayerView.fullClicked))
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.backgroundColor = NSColor(white: 0.07, alpha: 0.86).cgColor
        layer?.cornerRadius = 14
        layer?.borderWidth = 0.5
        layer?.borderColor = NSColor(white: 1, alpha: 0.14).cgColor
        for l in [elapsed, remaining] {
            l.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
            l.textColor = NSColor(white: 1, alpha: 0.85)
            l.setContentCompressionResistancePriority(.required, for: .horizontal)
            l.setContentHuggingPriority(.required, for: .horizontal)
        }
        volume.target = target; volume.action = #selector(PlayerView.volumeChanged(_:))
        volume.controlSize = .small
        volume.trackFillColor = .white
        volume.refusesFirstResponder = true
        volume.toolTip = "Volume (↑ and ↓)"
        volume.widthAnchor.constraint(equalToConstant: 74).isActive = true
        let top = NSStackView(views: [elapsed, seek, remaining])
        top.spacing = 10; top.distribution = .fill
        let left = NSStackView(views: [prev, back, play, forward, next, mute, volume])
        left.spacing = 2
        left.setCustomSpacing(10, after: next)
        let right = NSStackView(views: [chapters, speed, subtitles, audio, picture, more, settings, full])
        right.spacing = 2
        let bottom = NSStackView(views: [left, NSView(), right])
        bottom.distribution = .fill
        let all = NSStackView(views: [top, bottom])
        all.orientation = .vertical; all.spacing = 3
        all.translatesAutoresizingMaskIntoConstraints = false
        addSubview(all)
        NSLayoutConstraint.activate([
            all.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12), all.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            all.topAnchor.constraint(equalTo: topAnchor, constant: 8), all.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            top.widthAnchor.constraint(equalTo: all.widthAnchor), bottom.widthAnchor.constraint(equalTo: all.widthAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
    // Clicks between the buttons don't reach the video (a double click there would go full screen).
    override func mouseDown(with e: NSEvent) {}
    override var mouseDownCanMoveWindow: Bool { false }

    struct State {
        var time = 0.0, duration = 0.0, playing = false, volume = 1.0, muted = false, rate = 1.0
        var chapters: [Chapter] = [], files = 1, index = 0
        var subtitle: String?, hasSubtitles = false, audio: String?, audioCount = 0
        var picture = "", processed = false, hasMedia = false, fullScreen = false
    }
    private var symbols: [ObjectIdentifier: String] = [:]
    private func symbol(_ b: BarButton, _ s: String) { if symbols[ObjectIdentifier(b)] != s { symbols[ObjectIdentifier(b)] = s; b.setSymbol(s) } }

    func update(_ s: State, width: CGFloat) {
        // Narrow windows drop the labels, then the controls that are also in the menus and on keys.
        let wide = width >= 860, narrow = width < 620, tiny = width < 480
        symbol(play, s.playing ? "pause.fill" : "play.fill")
        symbol(mute, s.muted || s.volume == 0 ? "speaker.slash.fill" : s.volume < 0.5 ? "speaker.wave.1.fill" : "speaker.wave.2.fill")
        symbol(full, s.fullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
        if !seek.dragging { seek.time = s.time }
        seek.duration = s.duration; if seek.chapters.count != s.chapters.count || s.chapters.isEmpty { seek.chapters = s.chapters }
        let t = seek.dragging ? seek.time : s.time
        elapsed.stringValue = TimeText.fmt(t)
        remaining.stringValue = "−" + TimeText.fmt(max(0, s.duration - t))
        volume.doubleValue = s.muted ? 0 : s.volume
        prev.isHidden = s.files < 2 || narrow; next.isHidden = s.files < 2 || narrow
        prev.isEnabled = s.index > 0; next.isEnabled = s.index + 1 < s.files
        volume.isHidden = narrow
        back.isHidden = tiny; forward.isHidden = tiny; settings.isHidden = tiny; more.isHidden = tiny; speed.isHidden = narrow
        chapters.isHidden = s.chapters.isEmpty || narrow
        speed.lit = s.rate != 1; speed.setText(s.rate != 1 || wide ? PlayerView.rateText(s.rate) : "")
        subtitles.lit = s.subtitle != nil; subtitles.setText(wide ? s.subtitle ?? (s.hasSubtitles ? "Off" : "None") : "")
        audio.isHidden = tiny; audio.setText(wide && s.audioCount > 1 ? s.audio ?? "" : "")
        picture.lit = s.processed; picture.setText(tiny ? "" : s.picture)
        for b in [back, play, forward, speed, subtitles, audio, picture] { b.isEnabled = s.hasMedia || b === play }
    }
}
