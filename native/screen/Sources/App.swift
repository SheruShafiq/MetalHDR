import AppKit
import Carbon
import ServiceManagement

enum ScreenApp {
    static let delegate = AppDelegate()
    static func run() -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.delegate = delegate
        app.run()
        exit(0)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var item: NSStatusItem!
    private let menu = NSMenu()
    private var settings: SettingsWindow?
    private var panel: SettingsWindow?
    private var welcome: WelcomeWindow?
    private var frontApp: NSRunningApplication?

    private var termSource: DispatchSourceSignal?
    func applicationWillTerminate(_ n: Notification) { Backlight.shared.end() }

    func applicationDidFinishLaunching(_ n: Notification) {
        Log.fileName = "metalhdr.log"
        // Two copies would each process the other's overlay.
        let twins = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "").filter { $0.processIdentifier != getpid() && !$0.isTerminated }
        if !twins.isEmpty { Log.write("already running; quitting this copy"); exit(0) }
        // Run from the disk image (or a quarantined copy macOS relocated), permissions and the login item would not stick.
        let path = Bundle.main.bundlePath
        if path.hasPrefix("/Volumes/") || path.contains("/AppTranslocation/") {
            let a = NSAlert()
            a.messageText = "Move MetalHDR to your Applications folder"
            a.informativeText = "Drag MetalHDR into Applications, then open it from there."
            NSApp.activate(ignoringOtherApps: true)
            a.runModal()
            exit(0)
        }
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        menu.delegate = self
        item.menu = menu
        updateIcon()
        // Remember the app in front before our menu opens (menu bar items don't take focus,
        // but be safe): "HDR for <app>" acts on it.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            if let a = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication, a.processIdentifier != getpid() { self?.frontApp = a }
        }
        frontApp = NSWorkspace.shared.frontmostApplication
        NotificationCenter.default.addObserver(forName: Engine.stateChanged, object: nil, queue: .main) { [weak self] _ in
            self?.updateIcon()
        }
        NotificationCenter.default.addObserver(forName: Store.changed, object: nil, queue: .main) { [weak self] _ in self?.updateIcon() }
        // Backlight boost: if the last run ended without putting the limit back, do it now; and put it back on the way out.
        Backlight.shared.recover()
        signal(SIGTERM, SIG_IGN)
        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        term.setEventHandler { Backlight.shared.end(); exit(0) }
        term.resume()
        termSource = term
        Control.serve()
        Engine.shared.setup()
        HotKey.register { [weak self] in self?.togglePanel() }
        if !UserDefaults.standard.bool(forKey: WelcomeWindow.shownKey) {
            welcome = WelcomeWindow()
            welcome?.show()
        } else if !Engine.shared.hasPermission { Engine.shared.requestPermission() }
    }

    private func updateIcon() {
        let d = Store.shared.data
        let active = d.master && Engine.shared.running
        item.button?.image = NSImage(systemSymbolName: active ? "sun.max.fill" : "sun.max", accessibilityDescription: "MetalHDR")
        item.button?.appearsDisabled = !d.master
        item.button?.toolTip = active ? "MetalHDR: HDR on" : d.master ? "MetalHDR: on, no app with HDR is open" : "MetalHDR: off"
    }

    func menuNeedsUpdate(_ m: NSMenu) {
        m.removeAllItems()
        let d = Store.shared.data
        func add(_ title: String, _ sel: Selector?, _ state: Bool? = nil, key: String = "", obj: Any? = nil) -> NSMenuItem {
            let i = NSMenuItem(title: title, action: sel, keyEquivalent: key)
            i.target = self
            if let state { i.state = state ? .on : .off }
            i.representedObject = obj
            m.addItem(i)
            return i
        }
        _ = add("HDR", #selector(toggleMaster), d.master)
        if let e = Engine.shared.lastError {
            let i = add("⚠︎ \(e)", Engine.shared.hasPermission ? nil : #selector(openPrivacy))
            i.toolTip = e
        } else if Engine.shared.running {
            let st = Engine.shared.status()
            let ds = st["displays"] as? [[String: Any]] ?? []
            let fps = ds.compactMap { $0["fps"] as? Double }.max() ?? 0
            let ms = ds.compactMap { $0["gpuMs"] as? Double }.max() ?? 0
            let delay = ds.compactMap { $0["delayMs"] as? Double }.max() ?? 0
            if ds.contains(where: { $0["boost"] as? Bool == true }) {
                let st = Backlight.shared.state
                let z = add("Running · backlight boost · " + (st == "waiting" ? "waiting for HDR to leave the screen" : st == "refused" ? "macOS didn't take it" : st), nil)
                z.toolTip = "The app in front fills the screen: nothing is drawn over it, and the backlight limit is raised instead. macOS keeps the limit up for about 15 seconds after HDR was last on screen; the boost comes once it lets go."
            } else if ds.contains(where: { $0["aside"] as? Bool == true }) {
                let z = add("Standing aside (HDR is off for this app)", nil)
                z.toolTip = "The app in front fills the screen and has HDR off here, so MetalHDR draws nothing and captures nothing: the app runs as if MetalHDR weren't there."
            } else if ds.contains(where: { $0["waiting"] as? Bool == true }) {
                let z = add("Waiting for the game to fill the screen", nil)
                z.toolTip = "The app in front uses Zero Delay or Backlight Boost, which need it to fill the screen. Until it does, MetalHDR draws nothing and captures nothing, so it adds no delay."
            } else if ds.contains(where: { $0["direct"] as? Bool == true }) {
                let z = add("Running · zero delay (no screen capture)", nil)
                z.toolTip = "The app in front fills the screen: HDR is applied by the macOS compositor itself, in the same pass that draws the screen."
            } else {
                _ = add(String(format: "Running · %.0f fps · GPU %.1f ms · delay %.0f ms", fps, ms, delay), nil)
            }
            if ds.contains(where: { $0["gameMode"] as? Bool == true && $0["direct"] as? Bool != true }) {
                let g = add("Game mode: on (a game fills the screen)", nil)
                g.toolTip = "Lighter capture and a solid overlay while one app with HDR on fills the screen. Switches itself on and off."
            }
        }
        m.addItem(.separator())
        if let a = frontApp, let b = a.metalHDRKey, a.processIdentifier != getpid() {
            _ = add("HDR for “\(a.localizedName ?? b)”", #selector(toggleApp(_:)), Store.shared.isEnabled(b), obj: a)
        }
        let apps = NSMenuItem(title: "Apps", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        let running = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && $0.processIdentifier != getpid() && !systemBundles.contains($0.metalHDRKey ?? "") }
            .sorted { ($0.localizedName ?? "").localizedCaseInsensitiveCompare($1.localizedName ?? "") == .orderedAscending }
        for a in running {
            guard let b = a.metalHDRKey else { continue }
            let i = NSMenuItem(title: a.localizedName ?? b, action: #selector(toggleApp(_:)), keyEquivalent: "")
            i.target = self; i.state = Store.shared.isEnabled(b) ? .on : .off; i.representedObject = a
            i.image = a.icon.map { ic in let c = ic.copy() as! NSImage; c.size = NSSize(width: 16, height: 16); return c }
            sub.addItem(i)
        }
        sub.addItem(.separator())
        let def = NSMenuItem(title: "HDR for apps without their own setting", action: #selector(toggleDefault), keyEquivalent: "")
        def.target = self; def.state = d.defaultEnabled ? .on : .off
        sub.addItem(def)
        apps.submenu = sub
        m.addItem(apps)
        m.addItem(.separator())
        _ = add("Settings…", #selector(showSettings), key: ",")
        let p = add("Settings Over Games", #selector(togglePanel), panel?.window.isVisible ?? false, key: "h")
        p.keyEquivalentModifierMask = [.control, .option]
        if DirectLook.available {
            // Per app: it suits games, not apps that may show HDR video of their own (browsers).
            let z = NSMenuItem(title: "Zero Delay (Experimental)", action: nil, keyEquivalent: "")
            z.toolTip = "For games. While a chosen app fills the screen, macOS's compositor applies the HDR look itself: no screen capture and none of its delay, at a cost of about a tenth of the game's frame rate. A simpler picture: no deband or Specular pop."
            let zs = NSMenu()
            for a in running {
                guard let b = a.metalHDRKey else { continue }
                let i = NSMenuItem(title: a.localizedName ?? b, action: #selector(toggleDirect(_:)), keyEquivalent: "")
                i.target = self; i.state = Store.shared.isDirect(b) ? .on : .off; i.representedObject = a
                i.image = a.icon.map { ic in let c = ic.copy() as! NSImage; c.size = NSSize(width: 16, height: 16); return c }
                zs.addItem(i)
            }
            z.submenu = zs
            m.addItem(z)
        }
        if Backlight.shared.available {
            let z = NSMenuItem(title: "Backlight Boost (Experimental)", action: nil, keyEquivalent: "")
            z.toolTip = "For games, on the built-in display. While a chosen app fills the screen, nothing is drawn over it and the backlight limit is raised instead (white goes from 600 to as much as 1000 nits). No cost to the game at all, but no HDR look either: the whole picture gets brighter, black stays black. It starts about 15 seconds after HDR was last on screen."
            let zs = NSMenu()
            for a in running {
                guard let b = a.metalHDRKey else { continue }
                let i = NSMenuItem(title: a.localizedName ?? b, action: #selector(toggleBoost(_:)), keyEquivalent: "")
                i.target = self; i.state = Store.shared.isBoost(b) ? .on : .off; i.representedObject = a
                i.image = a.icon.map { ic in let c = ic.copy() as! NSImage; c.size = NSSize(width: 16, height: 16); return c }
                zs.addItem(i)
            }
            z.submenu = zs
            m.addItem(z)
        }
        _ = add("Show Where HDR Applies", #selector(toggleMask), Engine.shared.showMask)
        _ = add("Open at Login", #selector(toggleLogin), SMAppService.mainApp.status == .enabled)
        m.addItem(.separator())
        _ = add("About MetalHDR", #selector(about))
        _ = add("Quit MetalHDR", #selector(quit), key: "q")
    }

    @objc private func toggleMaster() { Store.shared.data.master.toggle() }
    @objc private func toggleDefault() { Store.shared.data.defaultEnabled.toggle() }
    @objc private func toggleMask() { Engine.shared.showMask.toggle() }
    @objc private func toggleDirect(_ i: NSMenuItem) {
        guard let a = i.representedObject as? NSRunningApplication, let b = a.metalHDRKey else { return }
        Store.shared.setDirect(b, !Store.shared.isDirect(b), name: a.localizedName)
    }
    @objc private func toggleBoost(_ i: NSMenuItem) {
        guard let a = i.representedObject as? NSRunningApplication, let b = a.metalHDRKey else { return }
        Store.shared.setBoost(b, !Store.shared.isBoost(b), name: a.localizedName)
    }
    @objc private func toggleApp(_ i: NSMenuItem) {
        guard let a = i.representedObject as? NSRunningApplication, let b = a.metalHDRKey else { return }
        Store.shared.setEnabled(b, !Store.shared.isEnabled(b), name: a.localizedName)
    }
    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() } else { try SMAppService.mainApp.register() }
        } catch { Log.write("login item: \(error.localizedDescription)") }
    }
    @objc private func openPrivacy() {
        Engine.shared.requestPermission()
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
    }
    @objc private func showSettings() {
        if settings == nil { settings = SettingsWindow() }
        NSApp.activate(ignoringOtherApps: true)
        settings?.show(app: frontApp)
    }
    // The settings as a panel over full-screen games, for the app in front (Control-Option-H).
    @objc func togglePanel() {
        if panel == nil { panel = SettingsWindow(floating: true) }
        guard let p = panel else { return }
        if p.window.isVisible { p.window.orderOut(nil) } else { p.show(app: frontApp) }
    }
    @objc private func about() {
        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(options: [.credits: NSAttributedString(
            string: "Free and open source (MIT).\nIncludes code based on AMD FidelityFX Super Resolution 1 (MIT).",
            attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor])])
    }
    @objc private func quit() { NSApp.terminate(nil) }
}

// A system-wide shortcut (Control-Option-H). Carbon's hot keys need no Accessibility permission.
enum HotKey {
    private static var action: (() -> Void)?
    private static var ref: EventHotKeyRef?
    static func register(_ f: @escaping () -> Void) {
        action = f
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in DispatchQueue.main.async { HotKey.action?() }; return noErr }, 1, &spec, nil, nil)
        let st = RegisterEventHotKey(UInt32(kVK_ANSI_H), UInt32(controlKey | optionKey), EventHotKeyID(signature: 0x4D484452, id: 1), GetApplicationEventTarget(), 0, &ref)
        if st != noErr { Log.write("couldn't register Control-Option-H (\(st)): another app uses it") }
    }
}
