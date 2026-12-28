import AppKit
import Darwin
import Foundation
import QuartzCore

// A Unix socket for scripts and tests: one JSON request per connection, one
// JSON reply.
//   {"cmd":"status"}
//   {"cmd":"enable","bundle":"com.google.Chrome","on":true}   per-app HDR on/off
//   {"cmd":"forget","bundle":"…"}                            remove an app's own entry (back to the default)
//   {"cmd":"master","on":false}
//   {"cmd":"mask","on":true}                                 tint the pixels HDR applies to
//   {"cmd":"direct","bundle":"…","on":true}                  zero delay while that app fills the screen (Direct.swift)
//   {"cmd":"boost","bundle":"…","on":true}                   backlight boost while that app fills the screen (Backlight.swift)
//   {"cmd":"set","bundle":"…"|null,"settings":{…}}           default / an app's own settings
//   {"cmd":"quit"}
//   {"cmd":"snapshot","path":"/x.exr","region":[x,y,w,h]}   HDR screenshot, overlay included
// "snapshot" only exists in debug builds (METALHDR_DEBUG=1 native/install.sh): in a
// normal build any local program could take screenshots through MetalHDR's permission.
enum Control {
    static var socketPath: String {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/MetalHDR", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("control.sock").path
    }

    private static var source: DispatchSourceRead?

    static func serve() {
        let path = socketPath
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { p in path.utf8CString.withUnsafeBytes { p.copyMemory(from: UnsafeRawBufferPointer(rebasing: $0.prefix(p.count - 1))) } }
        let ok = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        guard ok == 0, listen(fd, 8) == 0 else { Log.write("control socket: \(String(cString: strerror(errno)))"); close(fd); return }
        chmod(path, 0o600)
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .global())
        src.setEventHandler {
            let c = accept(fd, nil, nil)
            guard c >= 0 else { return }
            DispatchQueue.global().async { handle(c) }
        }
        src.resume()
        source = src
    }

    private static func handle(_ c: Int32) {
        defer { close(c) }
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(c, &buf, buf.count)
            if n <= 0 { break }
            data.append(buf, count: n)
            if buf[..<n].contains(10) { break }
        }
        let reply: [String: Any]
        do {
            guard let req = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw AppError("bad request") }
            reply = try syncAwait { try await run(req) }
        } catch {
            reply = ["ok": false, "error": error.localizedDescription]
        }
        let out = Data((jsonString(reply) + "\n").utf8)
        out.withUnsafeBytes { _ = write(c, $0.baseAddress, out.count) }
    }

    @MainActor
    private static func run(_ r: [String: Any]) async throws -> [String: Any] {
        let cmd = r["cmd"] as? String ?? ""
        switch cmd {
        case "status":
            return ["ok": true, "status": Engine.shared.status()]
        case "enable":
            guard let b = r["bundle"] as? String else { throw AppError("bundle?") }
            Store.shared.setEnabled(b, r["on"] as? Bool ?? true, name: nil)
        case "forget":                                        // drop an app's own entry: back to the default
            guard let b = r["bundle"] as? String else { throw AppError("bundle?") }
            Store.shared.data.apps[b] = nil
        case "master":
            Store.shared.data.master = r["on"] as? Bool ?? true
        case "default":
            Store.shared.data.defaultEnabled = r["on"] as? Bool ?? false
        case "direct":
            guard let b = r["bundle"] as? String else { throw AppError("bundle?") }
            Store.shared.setDirect(b, r["on"] as? Bool ?? true, name: nil)
        case "boost":
            guard let b = r["bundle"] as? String else { throw AppError("bundle?") }
            Store.shared.setBoost(b, r["on"] as? Bool ?? true, name: nil)
        case "mask":
            Engine.shared.showMask = r["on"] as? Bool ?? false
        case "set":
            guard let j = r["settings"], let d = try? JSONSerialization.data(withJSONObject: j) else { throw AppError("settings?") }
            let s = try JSONDecoder().decode(Settings.self, from: d)   // missing keys keep defaults
            var data = Store.shared.data
            if let b = r["bundle"] as? String {
                var p = data.apps[b] ?? AppProfile(enabled: false, custom: nil, name: nil)
                p.custom = s
                data.apps[b] = p
            } else {
                data.defaults = s
            }
            Store.shared.data = data
        case "quit":
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { NSApp.terminate(nil) }
            return ["ok": true]
#if METALHDR_DEBUG
        case "snapshot":
            let path = r["path"] as? String ?? NSTemporaryDirectory() + "metalhdr-snapshot.exr"
            var region: CGRect? = nil
            if let a = r["region"] as? [Double], a.count == 4 { region = CGRect(x: a[0], y: a[1], width: a[2], height: a[3]) }
            return ["ok": true, "snapshot": try await Engine.shared.snapshot(path: path, region: region)]
        case "forceDirect":
            var st = StoreData.initialDefaults
            if let j = r["settings"], let d = try? JSONSerialization.data(withJSONObject: j), let t = try? JSONDecoder().decode(Settings.self, from: d) { st = t }
            Probe.forceSettings = st
            Probe.forceBoost = r["boost"] as? Bool ?? false
            Probe.forceDirectUntil = CACurrentMediaTime() + (r["seconds"] as? Double ?? 3)
            return ["ok": true]
        case "probe":
            if r["flash"] as? Bool == true { return try await FlashLog.run(r) }
            if r["ab"] != nil { return try await PaceLog.ab(r) }
            if r["pace"] as? String == "start" { try await PaceLog.start(); return ["ok": true] }
            if let m = r["mark"] as? String { PaceLog.mark(m); return ["ok": true] }
            if r["pace"] as? String == "stop" { await PaceLog.stop(r["path"] as? String); return ["ok": true] }
            if let pid = r["front"] as? Int {   // treat this process as the app in front (a stand-in game that doesn't take the keyboard)
                Engine.shared.frontPID = pid == 0 ? (NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0) : pid_t(pid)   // 0 = back to the real one
                Engine.shared.sessions.values.forEach { $0.refresh() }
                return ["ok": true]
            }
            return try await (r["cost"] as? Bool == true ? Probe.cost(r) : Probe.run(r))
#endif
        default:
            throw AppError("unknown command \(cmd)")
        }
        try await Task.sleep(nanoseconds: 300_000_000)   // let the change reach the screen
        return ["ok": true, "status": Engine.shared.status()]
    }

    // Client: MetalHDR --ctl '<json>'
    static func client(_ json: String) -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let path = socketPath
        withUnsafeMutableBytes(of: &addr.sun_path) { p in path.utf8CString.withUnsafeBytes { p.copyMemory(from: UnsafeRawBufferPointer(rebasing: $0.prefix(p.count - 1))) } }
        let ok = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        guard ok == 0 else { print("{\"ok\":false,\"error\":\"MetalHDR isn't running\"}"); return 1 }
        let d = Data((json + "\n").utf8)
        d.withUnsafeBytes { _ = write(fd, $0.baseAddress, d.count) }
        var out = Data()
        var buf = [UInt8](repeating: 0, count: 65536)
        while true { let n = read(fd, &buf, buf.count); if n <= 0 { break }; out.append(buf, count: n) }
        close(fd)
        print(String(decoding: out, as: UTF8.self), terminator: "")
        return 0
    }
}

func syncAwait<T>(_ f: @escaping () async throws -> T) throws -> T {
    let sem = DispatchSemaphore(value: 0)
    var r: Result<T, Error>!
    Task.detached { do { r = .success(try await f()) } catch { r = .failure(error) }; sem.signal() }
    sem.wait()
    return try r.get()
}
