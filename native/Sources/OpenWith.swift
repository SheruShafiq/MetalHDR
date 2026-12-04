import AppKit
import Foundation
import UniformTypeIdentifiers

enum OpenWith {
    static let browserIds = ["com.google.Chrome", "com.google.Chrome.beta", "com.google.Chrome.canary", "org.chromium.Chromium"]

    static func runningBrowser() -> NSRunningApplication? {
        for id in browserIds { if let a = NSRunningApplication.runningApplications(withBundleIdentifier: id).first { return a } }
        return nil
    }

    // Writes a request into the spool folder (atomically) and waits for the
    // extension's helper connection to take it. Starts Chrome if it isn't running.
    static func deliver(_ paths: [String], launch: Bool) -> Bool {
        let fm = FileManager.default
        let dir = Spool.dir
        let name = UUID().uuidString
        let tmp = dir.appendingPathComponent(".\(name).tmp"), f = dir.appendingPathComponent("\(name).json")
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: ["paths": paths, "t": Date().timeIntervalSince1970]).write(to: tmp)
            try fm.moveItem(at: tmp, to: f)
        } catch {
            Log.write("spool write failed: \(error)"); return false
        }
        func taken(within s: TimeInterval) -> Bool {
            let end = Date().addingTimeInterval(s)
            while Date() < end {
                if !fm.fileExists(atPath: f.path) { return true }
                usleep(150_000)
            }
            return !fm.fileExists(atPath: f.path)
        }
        if taken(within: 2.5) { return true }
        if launch, runningBrowser() == nil, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.Chrome") {
            Log.write("starting Chrome for open request")
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
            if taken(within: 30) { return true }
        } else if taken(within: 4) {
            return true
        }
        try? fm.removeItem(at: f)
        return false
    }
}

// Finder "Open With MetalHDR" (hands the files to the extension's player).
enum OpenWithApp {
    static let delegate = AppDelegate()

    static func run() -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.delegate = delegate
        app.run()
        exit(0)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var pending: [String] = []
    private var gotFiles = false
    private var busy = false

    func application(_ application: NSApplication, open urls: [URL]) {
        gotFiles = true
        pending += urls.filter(\.isFileURL).map(\.path)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { self.flush() } // collect a multi-file open
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Launched without files (double-click, Spotlight): the helper has no
        // window of its own, so say what it is and quit.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            guard !self.gotFiles else { return }
            NSApp.activate(ignoringOtherApps: true)
            let a = NSAlert()
            a.messageText = "MetalHDR Helper"
            a.informativeText = "This runs in the background for the MetalHDR Chrome extension (live display brightness, and playing any file in its player). There's nothing to open here."
            a.runModal()
            NSApp.terminate(nil)
        }
    }

    private func flush() {
        guard !busy, !pending.isEmpty else { return }
        busy = true
        let paths = pending
        pending = []
        DispatchQueue.global().async {
            let ok = OpenWith.deliver(paths, launch: true)
            DispatchQueue.main.async {
                if ok {
                    if let b = OpenWith.runningBrowser() {
                        if #available(macOS 14.0, *) { NSApp.yieldActivation(to: b) }
                        b.activate()
                    }
                } else {
                    NSApp.activate(ignoringOtherApps: true)
                    let a = NSAlert()
                    a.messageText = "MetalHDR couldn't reach Chrome"
                    a.informativeText = "Make sure Chrome is open with the MetalHDR extension loaded (after installing the helper, click the extension's reload button in chrome://extensions), then try again."
                    a.runModal()
                }
                self.busy = false
                if self.pending.isEmpty { NSApp.terminate(nil) } else { self.flush() }
            }
        }
    }
}
