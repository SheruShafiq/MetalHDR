import AVFoundation
import CoreMedia
import Metal

// Playback: AVPlayer decodes (VideoToolbox, hardware), keeps A/V in sync and
// plays the audio. The picture takes one of two ways:
//   processed  each new frame is pulled from an AVPlayerItemVideoOutput as YCbCr
//              and drawn through the Renderer (SDR video; HDR video if the user
//              prefers MetalHDR's picture, or SDR, to the film's own HDR)
//   native     HDR video (PQ / HLG / Dolby Vision) on an AVPlayerLayer, with
//              macOS's own HDR handling
// Files AVFoundation can't open (MKV, AVI, DTS, ...) are converted first (Prepare).

struct AudioTrack { let label: String; let lang: String; let option: AVMediaSelectionOption }
struct Chapter { let start: Double; let title: String }

final class PlaybackEngine {
    let renderer: Renderer
    let player = AVPlayer()
    private(set) var output: AVPlayerItemVideoOutput?
    private(set) var path: String?            // the file the user opened
    private(set) var playURL: URL?            // what AVPlayer plays (the file, or the prepared copy)
    private(set) var prepared = false
    private(set) var hdrSource: String?       // "HDR10" | "HLG" | "Dolby Vision", nil for SDR
    private(set) var canProcess = true        // false: only macOS can show this film (Dolby Vision without an HDR10 base)
    private(set) var frame: CVPixelBuffer?
    private(set) var framePTS = CMTime.invalid
    private(set) var framesDrawn = 0
    private(set) var naturalSize = CGSize(width: 16, height: 9)
    private(set) var audioTracks: [AudioTrack] = []
    private(set) var chapters: [Chapter] = []
    private(set) var subtitles: [SubtitleTrack] = []
    private(set) var subtitle: SubtitleTrack?         // shown now
    private(set) var cues: [SubCue] = []
    private(set) var subtitlesLoading = false
    private(set) var infoLoaded = false               // ffprobe has answered
    var subtitleDelay = 0.0                           // seconds; + = later
    var onStatus: ((String) -> Void)?
    var onTracks: (() -> Void)?                       // tracks, chapters or subtitle lines changed (main thread)

    private var audioGroup: AVMediaSelectionGroup?
    private var extractor: SubtitleExtractor?
    private var poll: Timer?
    private var generation = 0

    init() throws {
        renderer = try Renderer()
        player.actionAtItemEnd = .pause
        player.preventsDisplaySleepDuringVideoPlayback = true
        // pickAudio() chooses. AVPlayer's own choice comes late and sometimes undoes the user's.
        player.appliesMediaSelectionCriteriaAutomatically = false
        player.volume = Float(Prefs.double("volume") ?? 1)
    }

    func close() {
        savePosition()
        poll?.invalidate(); poll = nil
        extractor?.stop(); extractor = nil
        generation += 1
    }

    // Opens a file. Throws with a readable message.
    @MainActor
    func open(_ path: String) async throws {
        close()
        let gen = generation
        self.path = path
        frame = nil
        framesDrawn = 0
        prepared = false
        hdrSource = nil
        canProcess = true
        audioTracks = []; audioGroup = nil; chapters = []; subtitles = []; subtitle = nil; cues = []
        subtitlesLoading = false
        infoLoaded = false
        subtitleDelay = 0
        onTracks?()
        var url = URL(fileURLWithPath: path)
        var asset = AVURLAsset(url: url)
        let playable = (try? await asset.load(.isPlayable)) ?? false
        let video = try? await asset.loadTracks(withMediaType: .video).first
        // Some files call Dolby Vision profile 5 plain HEVC: macOS opens them, with the wrong colours.
        let mislabelled = ((try? await video?.load(.formatDescriptions)) ?? []).contains(where: PlaybackEngine.mislabelledDolbyVision)
        if !playable || video == nil || mislabelled {
            guard Media.ffmpeg != nil else { throw PlayerError("macOS can't play this file as it is, and ffmpeg isn't installed to convert it (brew install ffmpeg).") }
            url = try await Prepare.run(path) { [weak self] p in self?.onStatus?(p) }
            asset = AVURLAsset(url: url)
        }
        guard let vt = try await asset.loadTracks(withMediaType: .video).first else { throw PlayerError("No video track.") }
        let (size, transform, fds) = try await vt.load(.naturalSize, .preferredTransform, .formatDescriptions)
        let group = try? await asset.loadMediaSelectionGroup(for: .audible)
        let dur = (try? await asset.load(.duration).seconds) ?? 0
        guard gen == generation else { throw CancellationError() }   // another file was opened meanwhile

        prepared = url.path != path
        playURL = url
        let r = CGRect(origin: .zero, size: size).applying(transform)
        naturalSize = CGSize(width: abs(r.width), height: abs(r.height))
        hdrSource = PlaybackEngine.hdrKind(fds)
        canProcess = !fds.contains(where: PlaybackEngine.needsDolbyVision)
        audioGroup = group
        audioTracks = (group?.options ?? []).enumerated().map { i, o in AudioTrack(label: "\(i + 1). \(o.displayName)", lang: o.extendedLanguageTag ?? "", option: o) }

        let item = AVPlayerItem(asset: asset)
        item.audioTimePitchAlgorithm = .timeDomain   // speech keeps its pitch at other speeds
        output = nil
        player.replaceCurrentItem(with: item)
        applyPicture(SettingsStore.shared.value)
        let pos = Prefs.double(posKey) ?? 0
        if pos > 10, dur > 0, pos < dur - 10 { await player.seek(to: CMTime(seconds: pos, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) }
        guard gen == generation else { throw CancellationError() }
        pickAudio()
        // What only ffprobe knows (names, chapters, subtitles) can come a moment later.
        Task { @MainActor in
            let info = await Task.detached { try? Media.probe(path) }.value ?? [:]
            guard gen == self.generation else { return }
            self.gotInfo(info, path)
        }
    }

    private func gotInfo(_ info: [String: Any], _ path: String) {
        let a = info["audio"] as? [[String: Any]] ?? []
        if a.count == audioTracks.count {
            audioTracks = zip(a, audioTracks).map { t, old in
                let lang = t["lang"] as? String ?? "", title = t["title"] as? String ?? "", ch = t["channels"] as? Int ?? 2
                let name = Lang.name(lang)
                let layout = [1: "mono", 2: "stereo", 6: "5.1", 7: "6.1", 8: "7.1"][ch] ?? "\(ch) channels"
                let codec = ["eac3": "Dolby Digital+", "ac3": "Dolby Digital", "truehd": "TrueHD", "dts": "DTS", "aac": "AAC", "flac": "FLAC", "opus": "Opus", "mp3": "MP3"][t["codec"] as? String ?? ""] ?? (t["codec"] as? String ?? "").uppercased()
                var parts = [name ?? (title.isEmpty ? "Track \(t["index"] ?? "")" : title)]
                if let name, !title.isEmpty, title.caseInsensitiveCompare(name) != .orderedSame { parts.append(title) }
                return AudioTrack(label: "\(parts.joined(separator: " · "))  (\(codec) \(layout))", lang: lang, option: old.option)
            }
            pickAudio()
        }
        chapters = (info["chapters"] as? [[String: Any]] ?? []).enumerated().map { i, c in
            let t = c["title"] as? String ?? ""
            return Chapter(start: c["start"] as? Double ?? 0, title: t.isEmpty ? "Chapter \(i + 1)" : t)
        }
        if chapters.count < 2 { chapters = [] }
        subtitles = SubtitleFinder.beside(path) + SubtitleFinder.embedded(info)
        extractor = SubtitleExtractor(path: path, tracks: subtitles)
        extractor?.start()
        // This file's own choice first, then the language chosen last.
        let saved = Prefs.string("sub:\(path)")
        if saved?.hasPrefix("f:") == true, let s = saved, !subtitles.contains(where: { $0.id == s }), FileManager.default.fileExists(atPath: String(s.dropFirst(2))) {
            subtitles.insert(SubtitleFinder.file(String(s.dropFirst(2))), at: 0)
        }
        if saved != "off" {
            let audio = currentAudio.map { audioTracks[$0].lang } ?? ""
            show(subtitles.first { $0.id == saved && $0.usable } ?? SubtitleFinder.pick(subtitles, wanted: Prefs.string("subLang"), audioLang: audio))
        }
        infoLoaded = true
        onTracks?()
    }

    // MARK: picture

    // Is the picture drawn by the Renderer, with these settings?
    func processes(_ s: Settings) -> Bool { hdrSource == nil || (canProcess && s.enabled && s.hdrVideo != "native") }
    var processing: Bool { output != nil }

    // Attaches or removes the video output to match the settings. While it's attached,
    // AVPlayerLayer shows nothing (except in split view, where it's the left half).
    @discardableResult
    func applyPicture(_ s: Settings) -> Bool {
        guard let item = player.currentItem else { return false }
        let want = processes(s)
        output?.suppressesPlayerRendering = !(hdrSource != nil && s.view == "split")
        guard want != (output != nil) else { return false }
        if want {
            let out = AVPlayerItemVideoOutput(pixelBufferAttributes: [
                // HDR as the 10-bit signal it is, for our own conversion.
                kCVPixelBufferPixelFormatTypeKey as String: hdrSource != nil ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            ])
            out.suppressesPlayerRendering = !(hdrSource != nil && s.view == "split")
            item.add(out)
            output = out
        } else {
            if let output { item.remove(output) }
            output = nil
            frame = nil
        }
        // Paused, a new output gets no frame until the player moves.
        if player.rate == 0, item.status == .readyToPlay { player.seek(to: player.currentTime(), toleranceBefore: .zero, toleranceAfter: .zero) }
        return true
    }

    static func hdrKind(_ fds: [CMFormatDescription]) -> String? {
        for fd in fds {
            let sub = CMFormatDescriptionGetMediaSubType(fd)
            if ["dvh1", "dvhe", "dva1", "dvav"].contains(where: { sub == fourCC($0) }) { return "Dolby Vision" }
            let tf = CMFormatDescriptionGetExtension(fd, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String
            if tf == (kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String) { return "HDR10" }
            if tf == (kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String) { return "HLG" }
        }
        return nil
    }
    // Dolby Vision profile 5 stores its colours in a form only a Dolby decoder reads.
    static func needsDolbyVision(_ fd: CMFormatDescription) -> Bool {
        let sub = CMFormatDescriptionGetMediaSubType(fd)
        let atoms = CMFormatDescriptionGetExtension(fd, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any]
        for k in ["dvcC", "dvvC"] {
            if let d = (atoms?[k] as? Data) ?? (atoms?[k] as? [Data])?.first, d.count > 2 { return d[d.startIndex + 2] >> 1 == 5 }
        }
        return ["dvh1", "dvhe"].contains { sub == fourCC($0) }
    }
    static func mislabelledDolbyVision(_ fd: CMFormatDescription) -> Bool {
        let sub = CMFormatDescriptionGetMediaSubType(fd)
        return needsDolbyVision(fd) && ["hvc1", "hev1"].contains { sub == fourCC($0) }
    }

    // Takes the frame due at `hostTime` if there's a new one.
    @discardableResult
    func pull(hostTime: CFTimeInterval) -> Bool {
        guard let output else { return false }
        let t = output.itemTime(forHostTime: hostTime)
        guard output.hasNewPixelBuffer(forItemTime: t) else { return false }
        var shown = CMTime.invalid
        guard let pb = output.copyPixelBuffer(forItemTime: t, itemTimeForDisplay: &shown) else { return false }
        frame = pb
        framePTS = shown.isValid ? shown : t
        return true
    }

    // The settings as they apply to this video.
    func effective(_ settings: Settings) -> Settings {
        var s = settings
        if !s.enabled { s.hdr = false; s.vsr = 0; s.view = "normal" }
        if hdrSource != nil {
            s.hdr = s.hdrVideo == "metalhdr"
            if s.view == "split" { s.view = "normal" }   // the left half is the film's own HDR, on the layer below
        }
        return s
    }

    // Draws the current frame into `target`.
    func draw(into target: MTLTexture, settings: Settings, live: LiveDisplay?, cmd: MTLCommandBuffer) -> Bool {
        guard let frame else { return false }
        renderer.encode(frame: frame, pts: framePTS, target: target, settings: effective(settings), live: live, cmd: cmd)
        framesDrawn += 1
        return true
    }

    // MARK: position

    var posKey: String { "pos:\(path ?? "")" }
    var duration: Double { let d = player.currentItem?.duration.seconds ?? 0; return d.isFinite ? d : 0 }
    func savePosition() {
        guard path != nil, player.currentItem != nil else { return }
        let t = player.currentTime().seconds, d = duration
        if d > 0, t > d - 10 { Prefs.set(nil, posKey) } else if t.isFinite, t > 0 { Prefs.set(t, posKey) }
    }
    // The chapter playing at t.
    func chapter(at t: Double) -> Int? { chapters.lastIndex { $0.start <= t + 0.05 } }

    // MARK: audio

    var currentAudio: Int? {
        guard let g = audioGroup, let o = player.currentItem?.currentMediaSelection.selectedMediaOption(in: g) else { return nil }
        return audioTracks.firstIndex { $0.option == o }
    }
    // This file's own choice, else the language chosen last, else the Mac's languages, else the file's default.
    private func pickAudio() {
        guard let p = path else { return }
        if let i = Prefs.double("audio:\(p)").map({ Int($0) }), audioTracks.indices.contains(i) { select(i) }
        else {
            for l in [Prefs.string("audioLang")].compactMap({ $0 }) + Locale.preferredLanguages {
                if let c = currentAudio, Lang.same(audioTracks[c].lang, l) { return }
                if let i = audioTracks.firstIndex(where: { Lang.same($0.lang, l) }) { return select(i) }
            }
        }
    }
    private func select(_ i: Int) { if let g = audioGroup { player.currentItem?.select(audioTracks[i].option, in: g) } }
    func chooseAudio(_ i: Int) {
        guard audioTracks.indices.contains(i), let p = path else { return }
        select(i)
        Prefs.set(Double(i), "audio:\(p)")
        if !audioTracks[i].lang.isEmpty { Prefs.set(audioTracks[i].lang, "audioLang") }
    }

    // MARK: subtitles

    func chooseSubtitle(_ t: SubtitleTrack?) {
        guard let p = path else { return }
        show(t)
        Prefs.set(t?.id ?? "off", "sub:\(p)")
        if let t { if !t.lang.isEmpty { Prefs.set(t.lang, "subLang") } } else { Prefs.set("off", "subLang") }
    }
    func addSubtitleFile(_ file: String) {
        let t = SubtitleFinder.file(file)
        subtitles.removeAll { $0.id == t.id }
        subtitles.insert(t, at: 0)
        chooseSubtitle(t)
    }

    private func show(_ t: SubtitleTrack?) {
        poll?.invalidate(); poll = nil
        subtitle = t; cues = []; subtitlesLoading = false
        if t != nil { load() }
        onTracks?()
    }
    private func load() {
        guard let t = subtitle else { return }
        let url: URL, done: Bool
        switch t.kind {
        case .file(let f): url = URL(fileURLWithPath: f); done = true
        case .embedded(let i, let ext): guard let x = extractor else { return }; done = x.finished; url = x.file(i, ext)
        case .unsupported: return
        }
        subtitlesLoading = true
        let gen = generation
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let c = SubtitleParser.load(url)
            DispatchQueue.main.async {
                guard let self, gen == self.generation, self.subtitle == t else { return }
                self.cues = c
                self.subtitlesLoading = !done
                self.onTracks?()
                if !done { self.poll = Timer.scheduledTimer(withTimeInterval: 0.7, repeats: false) { [weak self] _ in self?.load() } }
            }
        }
    }
}

// What the player remembers (volume, positions, track choices). Tests keep it in memory,
// away from the user's own.
enum Prefs {
    static var testing = false
    private static var memory: [String: Any] = [:]
    static func get(_ k: String) -> Any? { testing ? memory[k] : UserDefaults.standard.object(forKey: k) }
    static func set(_ v: Any?, _ k: String) {
        if testing { memory[k] = v } else if let v { UserDefaults.standard.set(v, forKey: k) } else { UserDefaults.standard.removeObject(forKey: k) }
    }
    static func double(_ k: String) -> Double? { get(k) as? Double }
    static func string(_ k: String) -> String? { get(k) as? String }
}

struct PlayerError: LocalizedError {
    let message: String
    init(_ m: String) { message = m }
    var errorDescription: String? { message }
}

func fourCC(_ s: String) -> FourCharCode { s.utf8.reduce(0) { ($0 << 8) | FourCharCode($1) } }
