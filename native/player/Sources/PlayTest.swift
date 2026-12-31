import AVFoundation
import CoreImage
import Foundation
import Metal
import QuartzCore

// Headless playback check (no window, muted):
//   --play-test <file> [--seconds 2] [--size WxH] [--settings '<json>'] [--layer-png <out.png>]
// Opens the file the way the player does (converting it if needed), plays it
// muted, pulls frames at 120 Hz like the display link and renders each new one
// offscreen; then seeks to the middle and checks frames keep coming.
// --layer-png draws the AVPlayerLayer offscreen too (HDR films in their own HDR), and reports its mean colour.
enum PlayTest {
    static func run(_ a: [String]) -> Int32 {
        func arg(_ k: String) -> String? { a.firstIndex(of: k).flatMap { $0 + 1 < a.count ? a[$0 + 1] : nil } }
        guard let path = arg("--play-test") else { return 1 }
        let seconds = Double(arg("--seconds") ?? "") ?? 2
        var settings = Settings()
        if let j = arg("--settings"), let d = j.data(using: .utf8), let s = try? JSONDecoder().decode(Settings.self, from: d) { settings = s }
        SettingsStore.shared.value = settings   // in memory only (Prefs.testing)
        let engine: PlaybackEngine
        do { engine = try PlaybackEngine(); engine.renderer.neural.waitForLoad = true } catch { print(jsonString(["ok": false, "error": "\(error)"])); return 1 }
        // --sub <language | s4 | off>, --audio <language>: as if chosen earlier.
        if let v = arg("--sub") { v.hasPrefix("s") && Int(v.dropFirst()) != nil ? Prefs.set(v, "sub:\(path)") : Prefs.set(v, "subLang") }
        if let v = arg("--audio") { Prefs.set(v, "audioLang") }
        var statuses: [String] = []
        engine.onStatus = { statuses.append($0) }

        var openError: String?
        var done = false
        Task {
            do { try await engine.open(path) } catch { openError = error.localizedDescription }
            done = true
        }
        let t0 = Date()
        while !done, Date().timeIntervalSince(t0) < 600 { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        if let openError { print(jsonString(["ok": false, "error": openError, "status": statuses])); return 2 }
        let openMs = Date().timeIntervalSince(t0) * 1000

        var ow = 1280, oh = 720
        if let sz = arg("--size") { let p = sz.split(separator: "x").compactMap { Int($0) }; if p.count == 2 { ow = p[0]; oh = p[1] } }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: ow, height: oh, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        let target = engine.renderer.device.makeTexture(descriptor: d)!
        engine.player.isMuted = true

        // Plays for `secs`, counting new frames; returns (frames, last pts, gpu ms).
        func play(_ secs: Double) -> (Int, Double, Double) {
            engine.player.play()
            var n = 0, gpu = 0.0
            let end = Date().addingTimeInterval(secs)
            while Date() < end {
                RunLoop.main.run(until: Date().addingTimeInterval(1.0 / 120))
                if engine.pull(hostTime: CACurrentMediaTime()), let cmd = engine.renderer.queue.makeCommandBuffer() {
                    _ = engine.draw(into: target, settings: settings, live: LiveDisplay(linear: 0.5, edrPotential: 16), cmd: cmd)
                    cmd.commit(); cmd.waitUntilCompleted()
                    gpu += (cmd.gpuEndTime - cmd.gpuStartTime) * 1000
                    n += 1
                }
            }
            engine.player.pause()
            // HDR sources bypass the pipeline: report the player's clock instead.
            let pts = engine.processing && engine.framePTS.isValid ? engine.framePTS.seconds : engine.player.currentTime().seconds
            return (n, pts.isFinite ? pts : -1, n > 0 ? gpu / Double(n) : 0)
        }
        let (n1, pts1, gpu1) = play(seconds)
        let dur = engine.player.currentItem?.duration.seconds ?? 0
        var seekOK = false
        let mid = dur.isFinite && dur > 1 ? dur / 2 : 0
        engine.player.seek(to: CMTime(seconds: mid, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { seekOK = $0 }
        let ts = Date()
        while !seekOK, Date().timeIntervalSince(ts) < 5 { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        let (n2, pts2, _) = play(min(1, seconds))

        // The track list, and the chosen subtitles read out of the file.
        let ti = Date()
        while !engine.infoLoaded || engine.subtitlesLoading || (engine.subtitle != nil && engine.cues.isEmpty), Date().timeIntervalSince(ti) < 10 { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        let cues = engine.cues.prefix(20).map { c -> [String: Any] in
            var d: [String: Any] = ["start": c.start, "end": c.end, "text": c.plain, "align": c.align]
            if case .picture(let p) = c.body { d["objects"] = p.objects.map { o in [o.x, o.y, o.w, o.h] }; d["decodes"] = p.objects.allSatisfy { PGS.image($0, p.palette) != nil } }
            return d
        }
        var layerMean: [Double] = []
        if let o = arg("--layer-png") { layerMean = layerPicture(engine.player, engine.naturalSize, URL(fileURLWithPath: o)) }
        // Switching the picture while paused: the renderer must get a frame, and give the film back.
        var switched: [Bool] = []
        if engine.hdrSource != nil, engine.canProcess {
            for m in ["metalhdr", "native"] {
                var s2 = settings; s2.hdrVideo = m
                engine.applyPicture(s2)
                let t = Date()
                while m == "metalhdr", engine.frame == nil, Date().timeIntervalSince(t) < 3 { RunLoop.main.run(until: Date().addingTimeInterval(0.01)); engine.pull(hostTime: CACurrentMediaTime()) }
                switched.append(m == "metalhdr" ? engine.frame != nil : !engine.processing)
            }
        }
        let st = engine.renderer.stats
        print(jsonString([
            "ok": true, "openMs": Int(openMs), "prepared": engine.prepared, "status": statuses,
            "hdrSource": engine.hdrSource ?? NSNull(), "natural": [engine.naturalSize.width, engine.naturalSize.height],
            "duration": dur.isFinite ? dur : 0, "frames": n1, "lastPts": pts1, "gpuMs": gpu1,
            "seekTo": mid, "framesAfterSeek": n2, "ptsAfterSeek": pts2,
            "upscaler": st.upscaler, "level": st.level, "source": [st.source.0, st.source.1], "audioTracks": engine.audioTracks.map(\.label), "audio": engine.currentAudio ?? -1,
            "subtitles": engine.subtitles.map { ["id": $0.id, "label": $0.label, "usable": $0.usable] as [String: Any] }, "subtitle": engine.subtitle?.id ?? "off", "cueCount": engine.cues.count, "cues": Array(cues),
            "chapters": engine.chapters.map(\.title), "switched": switched, "canProcess": engine.canProcess, "layerMean": layerMean,
            "status_ok": engine.player.currentItem?.status == .readyToPlay,
        ]))
        return 0
    }

    // What macOS shows of the film, drawn offscreen while it plays. Returns the mean linear sRGB colour.
    private static func layerPicture(_ player: AVPlayer, _ size: CGSize, _ url: URL) -> [Double] {
        let w = 640, h = max(1, Int(640 * size.height / max(1, size.width)))
        let space = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
        guard let dev = MTLCreateSystemDefaultDevice(), let queue = dev.makeCommandQueue() else { return [] }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: w, height: h, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]; d.storageMode = .shared
        guard let tex = dev.makeTexture(descriptor: d) else { return [] }
        let r = CARenderer(mtlTexture: tex, options: [kCARendererColorSpace: space, kCARendererMetalCommandQueue: queue])
        let root = CALayer(), film = AVPlayerLayer(player: player)
        root.frame = CGRect(x: 0, y: 0, width: w, height: h); film.frame = root.frame
        root.addSublayer(film)
        r.layer = root; r.bounds = root.frame
        CATransaction.flush()
        player.play()
        var ready = 0
        let end = Date().addingTimeInterval(5)
        while Date() < end, ready < 15 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
            r.beginFrame(atTime: CACurrentMediaTime(), timeStamp: nil); r.addUpdate(r.bounds); r.render(); r.endFrame()
            if film.isReadyForDisplay { ready += 1 }
        }
        player.pause()
        guard ready > 0 else { return [] }
        if let cmd = queue.makeCommandBuffer() { cmd.commit(); cmd.waitUntilCompleted() }   // the last frame is finished
        var px = [Float16](repeating: 0, count: w * h * 4)
        tex.getBytes(&px, bytesPerRow: w * 8, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        if let im = CIImage(mtlTexture: tex, options: [.colorSpace: space]) {
            try? CIContext().writePNGRepresentation(of: im, to: url, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        }
        return (0..<3).map { c in stride(from: c, to: px.count, by: 4).reduce(0.0) { $0 + Double(px[$1]) } / Double(w * h) }
    }
}
