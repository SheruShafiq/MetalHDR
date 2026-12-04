import AppKit
import Foundation

// Native-messaging host. Requests from the extension:
//   {id, cmd: 'hello', role: 'main' | 'page'}   -> version, ffmpeg, server base URL, displays
//   {id, cmd: 'probe', path}                    -> tracks + what Chrome can play; registers the file
//   {id, cmd: 'locate', name, size, mtime}      -> path of a dropped file (Spotlight)
//   {id, cmd: 'release', mediaId}
//   {id, cmd: 'displays'}
// Pushed to the extension:
//   {type: 'displays', displays}   whenever brightness / EDR headroom / layout change
//   {type: 'open', paths}          files sent with "Open With MetalHDR" (role 'main' only)
enum Host {
    static let port = NativePort()
    static var server: MediaServer!
    static var role = "page"
    static var lastDisplays = ""

    static func run(origin: String) -> Never {
        Log.write("host \(helperVersion) started for \(origin)")
        server = MediaServer(origin: origin)
        do { try server.start() } catch { Log.write("media server: \(error)") }
        port.onMessage = handle
        port.onClose = { server.stopAll(); exit(0) }
        port.start()
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in tick() }
        RunLoop.main.run()
        exit(0)
    }

    static func tick() {
        let d = Displays.read()
        let s = jsonString(d)
        if s != lastDisplays {
            lastDisplays = s
            port.send(["type": "displays", "displays": d])
        }
        if role == "main" { drainSpool() }
    }

    static func handle(_ m: [String: Any]) {
        let id = m["id"] ?? NSNull()
        let reply = { (result: Any?, error: String?) in
            var r: [String: Any] = ["type": "reply", "id": id, "ok": error == nil]
            if let error { r["error"] = error } else { r["result"] = result ?? NSNull() }
            port.send(r)
        }
        switch m["cmd"] as? String ?? "" {
        case "hello":
            role = m["role"] as? String ?? "page"
            reply(["version": helperVersion, "ffmpeg": Media.ffmpeg != nil, "server": server.base,
                   "pid": Int(getpid()), "displays": Displays.read()], nil)
        case "displays":
            reply(Displays.read(), nil)
        case "probe":
            guard let path = m["path"] as? String else { return reply(nil, "missing path") }
            DispatchQueue.global().async {
                do {
                    var info = try Media.probe(path)
                    info["id"] = server.register(path: path, info: info)
                    info["server"] = server.base
                    reply(info, nil)
                } catch { reply(nil, "\(error)") }
            }
        case "locate":
            guard let name = m["name"] as? String, let size = (m["size"] as? NSNumber)?.int64Value else { return reply(nil, "missing name/size") }
            let mtime = (m["mtime"] as? NSNumber)?.doubleValue ?? 0
            DispatchQueue.global().async {
                let found: Any = Media.locate(name: name, size: size, mtimeMs: mtime) ?? ""
                reply(["path": found], nil)
            }
        case "release":
            if let mid = m["mediaId"] as? String { server.release(mid) }
            reply(true, nil)
        default:
            reply(nil, "unknown command")
        }
    }

    // "Open With MetalHDR" drops a JSON file here; the extension's main
    // connection turns it into a player tab.
    static func drainSpool() {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: Spool.dir.path) else { return }
        for n in names.sorted() where n.hasSuffix(".json") && !n.hasPrefix(".") {
            let f = Spool.dir.appendingPathComponent(n)
            guard let d = try? Data(contentsOf: f) else { continue }
            try? fm.removeItem(at: f)
            guard let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any], let paths = j["paths"] as? [String], !paths.isEmpty else { continue }
            Log.write("open request: \(paths.count) file(s)")
            port.send(["type": "open", "paths": paths])
        }
    }
}

enum CLI {
    static func run(_ a: [String]) -> Int32 {
        switch a.first ?? "" {
        case "--version":
            print(helperVersion)
        case "--displays":
            print(jsonString(Displays.read()))
        case "--probe" where a.count > 1:
            do { print(jsonString(try Media.probe(a[1]))) } catch { FileHandle.standardError.write(Data("\(error)\n".utf8)); return 1 }
        case "--locate" where a.count > 2:
            print(Media.locate(name: a[1], size: Int64(a[2]) ?? 0, mtimeMs: a.count > 3 ? Double(a[3]) ?? 0 : 0) ?? "")
        case "--open" where a.count > 1:
            // Same as Open With, without UI. --no-launch: don't start Chrome.
            let paths = a.dropFirst().filter { $0 != "--no-launch" }.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
            let ok = OpenWith.deliver(paths, launch: !a.contains("--no-launch"))
            print(ok ? "delivered" : "not delivered (is Chrome running with the MetalHDR extension?)")
            return ok ? 0 : 2
        default:
            print("""
            MetalHDR Helper \(helperVersion)
              --displays                 brightness / EDR headroom of each display (JSON)
              --probe <file>             tracks and what Chrome can play (JSON)
              --locate <name> <size> [mtimeMs]
              --open <file>... [--no-launch]   send files to the MetalHDR player in Chrome
            """)
            return a.first == "--help" ? 0 : 1
        }
        return 0
    }
}
