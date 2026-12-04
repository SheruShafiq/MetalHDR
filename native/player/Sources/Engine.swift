import AVFoundation
import CoreMedia
import Metal

// Playback: AVPlayer decodes (VideoToolbox, hardware), keeps A/V in sync and
// plays the audio; each new video frame is pulled from an
// AVPlayerItemVideoOutput as 420v YCbCr and drawn through the Renderer.
// HDR sources (PQ / HLG / Dolby Vision) skip the pipeline: an AVPlayerLayer
// shows them with macOS's own HDR handling, as the extension does in Chrome.
// Files AVFoundation can't open (MKV, AVI, DTS, ...) are converted first (Prepare).
final class PlaybackEngine {
    let renderer: Renderer
    let player = AVPlayer()
    private(set) var output: AVPlayerItemVideoOutput?
    private(set) var path: String?            // the file the user opened
    private(set) var playURL: URL?            // what AVPlayer plays (the file, or the prepared copy)
    private(set) var prepared = false
    private(set) var hdrSource: String?       // "PQ" | "HLG" | "Dolby Vision" when passed through
    private(set) var frame: CVPixelBuffer?
    private(set) var framePTS = CMTime.invalid
    private(set) var framesDrawn = 0
    private(set) var naturalSize = CGSize(width: 16, height: 9)
    var onStatus: ((String) -> Void)?

    init() throws {
        renderer = try Renderer()
        player.actionAtItemEnd = .pause
        player.preventsDisplaySleepDuringVideoPlayback = true
    }

    // Opens a file. Throws with a readable message.
    func open(_ path: String) async throws {
        self.path = path
        frame = nil
        framesDrawn = 0
        prepared = false
        hdrSource = nil
        var url = URL(fileURLWithPath: path)
        var asset = AVURLAsset(url: url)
        let playable = (try? await asset.load(.isPlayable)) ?? false
        let hasVideo = !((try? await asset.loadTracks(withMediaType: .video)) ?? []).isEmpty
        if !playable || !hasVideo {
            guard Media.ffmpeg != nil else { throw PlayerError("macOS can't play this file, and ffmpeg isn't installed to convert it (brew install ffmpeg).") }
            url = try await Prepare.run(path) { [weak self] p in self?.onStatus?(p) }
            asset = AVURLAsset(url: url)
            prepared = true
        }
        playURL = url
        guard let vt = try await asset.loadTracks(withMediaType: .video).first else { throw PlayerError("No video track.") }
        let (size, transform, fds) = try await vt.load(.naturalSize, .preferredTransform, .formatDescriptions)
        let r = CGRect(origin: .zero, size: size).applying(transform)
        naturalSize = CGSize(width: abs(r.width), height: abs(r.height))
        hdrSource = PlaybackEngine.hdrKind(fds)

        let item = AVPlayerItem(asset: asset)
        if hdrSource == nil {
            let out = AVPlayerItemVideoOutput(pixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            ])
            out.suppressesPlayerRendering = true
            item.add(out)
            output = out
        } else {
            output = nil
        }
        await MainActor.run { player.replaceCurrentItem(with: item) }
        let pos = UserDefaults.standard.double(forKey: posKey)
        let dur = (try? await asset.load(.duration).seconds) ?? 0
        if pos > 10, dur > 0, pos < dur - 10 { await player.seek(to: CMTime(seconds: pos, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) }
    }

    static func hdrKind(_ fds: [CMFormatDescription]) -> String? {
        for fd in fds {
            let sub = CMFormatDescriptionGetMediaSubType(fd)
            if sub == fourCC("dvh1") || sub == fourCC("dvhe") || sub == fourCC("dva1") || sub == fourCC("dvav") { return "Dolby Vision" }
            let tf = CMFormatDescriptionGetExtension(fd, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String
            if tf == (kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String) { return "PQ (HDR10)" }
            if tf == (kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String) { return "HLG" }
        }
        return nil
    }

    var posKey: String { "pos:\(path ?? "")" }
    func savePosition() {
        guard path != nil, let item = player.currentItem else { return }
        let t = player.currentTime().seconds, d = item.duration.seconds
        if d.isFinite, t > d - 10 { UserDefaults.standard.removeObject(forKey: posKey) } else if t.isFinite { UserDefaults.standard.set(t, forKey: posKey) }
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

    // Draws the current frame into `target`.
    func draw(into target: MTLTexture, settings: Settings, live: LiveDisplay?, cmd: MTLCommandBuffer) -> Bool {
        guard let frame else { return false }
        var s = settings
        if !s.enabled { s.hdr = false; s.vsr = 0; s.view = "normal" }
        renderer.encode(frame: frame, pts: framePTS, target: target, settings: s, live: live, cmd: cmd)
        framesDrawn += 1
        return true
    }

    // Audio tracks (AVFoundation media selection).
    func audioOptions() async -> (AVMediaSelectionGroup, [AVMediaSelectionOption])? {
        guard let asset = await MainActor.run(body: { player.currentItem?.asset }), let g = try? await asset.loadMediaSelectionGroup(for: .audible) else { return nil }
        return (g, g.options)
    }
    func selectAudio(_ o: AVMediaSelectionOption, in g: AVMediaSelectionGroup) { player.currentItem?.select(o, in: g) }
}

struct PlayerError: LocalizedError {
    let message: String
    init(_ m: String) { message = m }
    var errorDescription: String? { message }
}

func fourCC(_ s: String) -> FourCharCode { s.utf8.reduce(0) { ($0 << 8) | FourCharCode($1) } }
