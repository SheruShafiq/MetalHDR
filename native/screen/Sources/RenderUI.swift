#if METALHDR_DEBUG
import AppKit

// MetalHDR --render-ui <folder>: draws the windows to PNG files without showing
// them (checks and documentation pictures).
func renderUI(to dir: String) -> Int32 {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    if let p = Bundle.main.path(forResource: "MetalHDR", ofType: "icns") { NSApp.applicationIconImage = NSImage(contentsOfFile: p) }
    for (name, look) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
        for (file, w) in [("settings", SettingsWindow(forPicture: true).window), ("panel", SettingsWindow(forPicture: true, floating: true).window), ("welcome", WelcomeWindow().window)] {
            w.appearance = NSAppearance(named: look)
            guard let v = w.contentView?.superview else { return 1 }
            w.displayIfNeeded(); v.layoutSubtreeIfNeeded()
            guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(v.bounds.width * 2), pixelsHigh: Int(v.bounds.height * 2), bitsPerSample: 8, samplesPerPixel: 4,
                                             hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return 1 }
            rep.size = v.bounds.size
            v.cacheDisplay(in: v.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(file)-\(name).png"))
        }
    }
    return 0
}
#endif
