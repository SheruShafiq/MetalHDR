import AppKit
import AVFoundation

// Pictures of the player without showing a window (checks and documentation):
//   --ui-shot <out.png> <file> [--at 5] [--size 1280x720] [--settings '<json>'] [--sub <lang | s4>]
//             [--audio <lang>] [--zoom fill] [--hide-controls]
//   --ui-shot <out.png> --panel <tab>
// The film's frame is drawn as SDR (a PNG can't show the rest); the controls and subtitles are the real views.
// Prints what the menus contain.
enum UIShot {
    static func run(_ a: [String]) -> Int32 {
        func arg(_ k: String) -> String? { a.firstIndex(of: k).flatMap { $0 + 1 < a.count ? a[$0 + 1] : nil } }
        guard let i = a.firstIndex(of: "--ui-shot"), i + 1 < a.count else { return 1 }
        let out = URL(fileURLWithPath: a[i + 1])
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        if let j = arg("--settings"), let s = try? JSONDecoder().decode(Settings.self, from: Data(j.utf8)) { SettingsStore.shared.value = s }
        func wait(_ secs: Double, _ until: () -> Bool = { false }) { let e = Date().addingTimeInterval(secs); while !until(), Date() < e { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) } }
        func shot(_ v: NSView) -> NSBitmapImageRep {
            let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(v.bounds.width * 2), pixelsHigh: Int(v.bounds.height * 2), bitsPerSample: 8, samplesPerPixel: 4,
                                       hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            rep.size = v.bounds.size
            v.cacheDisplay(in: v.bounds, to: rep)
            return rep
        }
        if let tab = arg("--panel") {
            let p = SettingsPanel()
            p.panel.appearance = NSAppearance(named: .darkAqua)
            p.tabs.selectTabViewItem(withIdentifier: tab)
            guard let v = p.panel.contentView?.superview else { return 1 }
            v.layoutSubtreeIfNeeded()
            try? shot(v).representation(using: .png, properties: [:])?.write(to: out)
            return 0
        }
        guard i + 2 < a.count, let c = PlayerWindowController(player: ()), let engine = c.engine else { return 1 }
        let path = a[i + 2], size = (arg("--size") ?? "1280x720").split(separator: "x").compactMap { Double($0) }
        if let v = arg("--sub") { v.hasPrefix("s") && Int(v.dropFirst()) != nil ? Prefs.set(v, "sub:\(path)") : Prefs.set(v, "subLang") }
        if let v = arg("--audio") { Prefs.set(v, "audioLang") }
        engine.player.isMuted = true
        if path != "--empty" {
            c.open([path])
            wait(60) { engine.infoLoaded && engine.player.currentItem?.status == .readyToPlay && !engine.subtitlesLoading && (engine.subtitle == nil || !engine.cues.isEmpty) }
            engine.player.pause()
            var done = false
            let at = Double(arg("--at") ?? "") ?? 1
            engine.player.seek(to: CMTime(seconds: at, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { _ in done = true }
            wait(5) { done }
            c.view.subtitles.show(at: at - engine.subtitleDelay)
        }
        c.window?.setContentSize(NSSize(width: size[0], height: size[1]))
        if arg("--zoom") == "fill" { c.view.zoom = .fill }
        engine.player.isMuted = false   // paused; so the volume shows as it would
        c.view.needsLayout = true
        c.view.layoutSubtreeIfNeeded()
        // The picture goes underneath, and the controls may have faded while the file opened.
        c.view.layer?.backgroundColor = nil; c.view.metalLayer.backgroundColor = nil
        c.view.bar.layer?.removeAllAnimations(); c.view.bar.isHidden = false; c.view.bar.alphaValue = 1
        c.view.bar.update(c.view.barState, width: min(size[0] - 32, 1080))
        c.view.layoutSubtreeIfNeeded()
        if a.contains("--hide-controls") { c.view.bar.isHidden = true; c.view.subtitles.lift = 0 }
        let overlay = shot(c.view)

        let W = Int(size[0] * 2), H = Int(size[1] * 2)
        let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(.black); ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
        if let asset = engine.player.currentItem?.asset {
            let g = AVAssetImageGenerator(asset: asset)
            g.requestedTimeToleranceBefore = .zero; g.requestedTimeToleranceAfter = .zero
            var img: CGImage?, got = false
            g.generateCGImageAsynchronously(for: engine.player.currentTime()) { im, _, _ in img = im; got = true }
            wait(10) { got }
            let r = c.view.videoRect
            if let img { ctx.draw(img, in: CGRect(x: r.minX * 2, y: CGFloat(H) - r.maxY * 2, width: r.width * 2, height: r.height * 2)) }
        }
        if let o = overlay.cgImage { ctx.draw(o, in: CGRect(x: 0, y: 0, width: W, height: H)) }
        guard let im = ctx.makeImage() else { return 1 }
        try? NSBitmapImageRep(cgImage: im).representation(using: .png, properties: [:])?.write(to: out)
        func titles(_ m: [NSMenuItem]) -> [String] {
            m.filter { !$0.isSeparatorItem }.flatMap { i in ["\(i.state == .on ? "✓ " : "")\(i.title)\(i.action == nil && i.submenu == nil ? " (off)" : "")"] + titles(i.submenu?.items ?? []).map { "  " + $0 } }
        }
        // A long message must not resize the window either.
        c.view.osd(String(repeating: "A long message ", count: 30))
        wait(0.3)
        let b = c.view.bounds, bar = c.view.bar.frame
        print(jsonString(["size": [b.width, b.height], "barInside": b.contains(bar), "subtitles": titles(c.subtitleItems()), "audio": titles(c.audioItems()), "picture": titles(c.pictureItems()), "chapters": titles(c.chapterItems()), "more": titles(c.moreItems()),
                          "shown": c.view.subtitles.shown.map { c.view.subtitles.cues[$0].plain }]))
        return 0
    }
}
