import Foundation

enum Log {
    static var fileName = "helper.log"   // set before the first write
    private static let lock = NSLock()
    private static let url: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/MetalHDR")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(fileName)
    }()

    // stdout belongs to native messaging, so logs go to stderr and a file.
    static func write(_ msg: String) {
        let line = "\(ISO8601DateFormatter().string(from: Date())) [\(getpid())] \(msg)\n"
        FileHandle.standardError.write(Data(line.utf8))
        lock.lock(); defer { lock.unlock() }
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path), (attrs[.size] as? Int ?? 0) > 2_000_000 {
            try? FileManager.default.removeItem(at: url.appendingPathExtension("1"))
            try? FileManager.default.moveItem(at: url, to: url.appendingPathExtension("1"))
        }
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close()
        } else {
            try? Data(line.utf8).write(to: url)
        }
    }
}

func randomHex(_ bytes: Int) -> String {
    var b = [UInt8](repeating: 0, count: bytes)
    _ = SecRandomCopyBytes(kSecRandomDefault, bytes, &b)
    return b.map { String(format: "%02x", $0) }.joined()
}

func jsonString(_ obj: Any) -> String {
    guard let d = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) else { return "null" }
    return String(decoding: d, as: UTF8.self)
}

struct RunResult { let status: Int32; let out: Data; let err: String }

// Runs a tool to completion (stdout and stderr drained concurrently, so large
// outputs can't deadlock).
func runTool(_ exe: String, _ args: [String], timeout: TimeInterval = 60) -> RunResult {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exe)
    p.arguments = args
    let o = Pipe(), e = Pipe()
    p.standardOutput = o; p.standardError = e; p.standardInput = FileHandle.nullDevice
    var out = Data(), err = Data()
    let g = DispatchGroup()
    do { try p.run() } catch { return RunResult(status: -1, out: Data(), err: "\(error)") }
    g.enter(); DispatchQueue.global().async { out = o.fileHandleForReading.readDataToEndOfFile(); g.leave() }
    g.enter(); DispatchQueue.global().async { err = e.fileHandleForReading.readDataToEndOfFile(); g.leave() }
    if g.wait(timeout: .now() + timeout) == .timedOut { p.terminate(); g.wait() }
    p.waitUntilExit()
    return RunResult(status: p.terminationStatus, out: out, err: String(decoding: err, as: UTF8.self))
}

// Spool folder shared by the Open With app and the host.
enum Spool {
    static var dir: URL {
        if let d = ProcessInfo.processInfo.environment["METALHDR_SPOOL"], !d.isEmpty { return URL(fileURLWithPath: d) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/MetalHDR/spool")
    }
}
