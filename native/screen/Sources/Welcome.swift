import AppKit
import ServiceManagement

// Shown once, on the first launch: what MetalHDR does, how to turn it on, why it
// needs Screen Recording, and whether to open at login (nothing is switched on silently).
final class WelcomeWindow: NSObject, NSWindowDelegate {
    static let shownKey = "loginItemOffered"   // the name early versions used
    let window: NSWindow
    private let login = NSButton(checkboxWithTitle: "Open MetalHDR at login", target: nil, action: nil)

    override init() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 480), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Welcome to MetalHDR"
        window.isReleasedWhenClosed = false
        super.init()
        window.delegate = self

        let icon = NSImageView(image: NSApp.applicationIconImage)
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.widthAnchor.constraint(equalToConstant: 96).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 96).isActive = true
        let title = NSTextField(labelWithString: "MetalHDR")
        title.font = .systemFont(ofSize: 26, weight: .bold)
        let sub = NSTextField(labelWithString: "Real HDR for the SDR apps and games you choose.")
        sub.textColor = .secondaryLabelColor

        func step(_ symbol: String, _ head: String, _ body: String) -> NSView {
            let im = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage())
            im.symbolConfiguration = .init(pointSize: 20, weight: .medium)
            im.contentTintColor = .controlAccentColor
            im.widthAnchor.constraint(equalToConstant: 32).isActive = true
            let h = NSTextField(labelWithString: head); h.font = .boldSystemFont(ofSize: 13)
            let b = NSTextField(wrappingLabelWithString: body); b.textColor = .secondaryLabelColor
            b.preferredMaxLayoutWidth = 340
            let t = NSStackView(views: [h, b]); t.orientation = .vertical; t.alignment = .leading; t.spacing = 2
            let r = NSStackView(views: [im, t]); r.alignment = .top; r.spacing = 12
            return r
        }
        let steps = NSStackView(views: [
            step("rectangle.dashed.badge.record", "Allow Screen Recording", "MetalHDR has to see an app's picture to brighten it. Nothing is saved or sent anywhere. macOS may ask you to reopen MetalHDR afterwards."),
            step("sun.max", "Pick your apps", "Bring a game or app to the front, click the sun in the menu bar and choose HDR for that app."),
            step("slider.horizontal.3", "Make it yours", "Every app can have its own peak brightness, contrast and colour in Settings."),
        ])
        steps.orientation = .vertical; steps.alignment = .leading; steps.spacing = 14

        login.state = .on
        let go = NSButton(title: "Continue", target: self, action: #selector(done))
        go.keyEquivalent = "\r"; go.controlSize = .large
        let stack = NSStackView(views: [icon, title, sub, steps, login, go])
        stack.orientation = .vertical; stack.alignment = .centerX; stack.spacing = 10
        stack.setCustomSpacing(22, after: sub); stack.setCustomSpacing(22, after: steps); stack.setCustomSpacing(16, after: login)
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 32, bottom: 24, right: 32)
        stack.widthAnchor.constraint(equalToConstant: 460).isActive = true
        window.contentView = stack
        window.setContentSize(stack.fittingSize)
    }

    func show() {
        window.center()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    @objc private func done() {
        UserDefaults.standard.set(true, forKey: WelcomeWindow.shownKey)
        if login.state == .on { do { try SMAppService.mainApp.register() } catch { Log.write("login item: \(error.localizedDescription)") } }
        window.close()
        if !Engine.shared.hasPermission { Engine.shared.requestPermission() }
    }
}
