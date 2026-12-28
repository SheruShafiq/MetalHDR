import AppKit
import AVFoundation
import Metal
import QuartzCore

// MetalHDR Player: windows, controls, menus and the settings panel.
// One PlaybackEngine per window; settings are global (SettingsStore).

final class SettingsStore {
    static let shared = SettingsStore()
    static let changed = Notification.Name("MetalHDRSettingsChanged")
    var value = Prefs.testing ? Settings() : Settings.load() {
        didSet { if value != oldValue { if !Prefs.testing { value.save() }; NotificationCenter.default.post(name: SettingsStore.changed, object: nil) } }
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

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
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
        openFiles(p.urls.map(\.path))
    }
    private func openFiles(_ paths: [String]) {
        if let w = (NSApp.keyWindow?.windowController as? PlayerWindowController) ?? windows.first(where: { $0.isEmpty }) { w.open(paths) } else { newWindow(files: paths) }
    }
    @objc func newPlayerWindow(_ sender: Any?) { newWindow(files: []) }
    @objc func showSettings(_ sender: Any?) {
        if settingsPanel == nil { settingsPanel = SettingsPanel() }
        settingsPanel?.show()
    }

    @objc func openRecent(_ s: NSMenuItem) { if let u = s.representedObject as? URL { openFiles([u.path]) } }
    @objc func clearRecent(_ s: Any?) { NSDocumentController.shared.clearRecentDocuments(nil) }

    // The front player (the settings panel may be the key window).
    private var front: PlayerWindowController? {
        ((NSApp.mainWindow ?? NSApp.keyWindow)?.windowController as? PlayerWindowController) ?? windows.last
    }

    // Menus that depend on the film are filled when opened.
    private var dynamic: [ObjectIdentifier: () -> [NSMenuItem]] = [:]
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard let f = dynamic[ObjectIdentifier(menu)] else { return }
        menu.removeAllItems()
        f().forEach(menu.addItem)
    }

    func buildMenu() -> NSMenu {
        let main = NSMenu()
        func sub(_ title: String, _ items: [NSMenuItem]) { let m = NSMenu(title: title); items.forEach(m.addItem); let i = NSMenuItem(title: title, action: nil, keyEquivalent: ""); i.submenu = m; main.addItem(i) }
        func live(_ title: String, _ items: @escaping () -> [NSMenuItem]) -> NSMenuItem {
            let m = NSMenu(title: title), i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            m.delegate = self; m.autoenablesItems = true
            dynamic[ObjectIdentifier(m)] = items
            i.submenu = m
            return i
        }
        func item(_ t: String, _ a: Selector?, _ k: String = "", _ mods: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let i = NSMenuItem(title: t, action: a, keyEquivalent: k); i.keyEquivalentModifierMask = mods; return i
        }
        func key(_ k: Int) -> String { String(UnicodeScalar(k)!) }
        typealias W = PlayerWindowController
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
            live("Open Recent") { [unowned self] in
                let r = NSDocumentController.shared.recentDocumentURLs.map { u in
                    let i = item(u.lastPathComponent, #selector(self.openRecent(_:))); i.representedObject = u; i.target = self; return i
                }
                let c = item("Clear Menu", r.isEmpty ? nil : #selector(self.clearRecent(_:))); c.target = self
                return r + (r.isEmpty ? [] : [.separator()]) + [c]
            },
            item("New Window", #selector(newPlayerWindow(_:)), "n"),
            .separator(),
            item("Close", #selector(NSWindow.performClose(_:)), "w"),
        ])
        sub("Playback", [
            item("Play / Pause", #selector(W.togglePlay(_:)), " ", []),
            item("Back 5 s", #selector(W.back(_:)), key(NSLeftArrowFunctionKey), []),
            item("Forward 5 s", #selector(W.forward(_:)), key(NSRightArrowFunctionKey), []),
            item("Jump to Time…", #selector(W.jumpToTime(_:)), "t", []),
            item("Next Frame", #selector(W.nextFrame(_:)), ".", []),
            item("Previous Frame", #selector(W.prevFrame(_:)), ",", []),
            .separator(),
            live("Speed") { [unowned self] in front?.speedItems() ?? [] },
            live("Chapters") { [unowned self] in front?.chapterItems() ?? [] },
            live("Repeat") { [unowned self] in front?.repeatItems() ?? [] },
            .separator(),
            item("Next File", #selector(W.nextFile(_:)), "n", []),
            item("Previous File", #selector(W.prevFile(_:)), "p", []),
        ])
        main.addItem(live("Audio") { [unowned self] in front?.audioItems() ?? [] })
        main.addItem(live("Subtitles") { [unowned self] in front?.subtitleItems() ?? [] })
        sub("Video", [
            live("Picture") { [unowned self] in front?.pictureItems() ?? [] },
            live("Zoom") { [unowned self] in front?.zoomItems() ?? [] },
            item("Split Compare", #selector(W.toggleSplit(_:)), "s", []),
            .separator(),
            item("Super Resolution: Next Level", #selector(W.cycleVSR(_:)), "v", []),
            item("Upscaler: Neural / Classic / Apple", #selector(W.cycleUpscaler(_:)), "u", []),
            item("Stats Overlay", #selector(W.toggleHUD(_:)), "i", []),
        ])
        sub("Window", [
            item("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control]),
            item("Stay on Top", #selector(W.toggleOnTop(_:)), "t", [.command, .control]),
            item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
        ])
        return main
    }
}
