import Foundation

// Chrome native messaging: each message is a 32-bit little-endian length plus
// UTF-8 JSON, on stdin (from the extension) and stdout (to it). Messages to
// the extension can be at most 1 MB.
final class NativePort {
    var onMessage: (([String: Any]) -> Void)?
    var onClose: (() -> Void)?
    private let writeLock = NSLock()

    func start() {
        let t = Thread { [self] in
            while true {
                guard let h = Self.readExact(4) else { break }
                let n = Int(h[0]) | Int(h[1]) << 8 | Int(h[2]) << 16 | Int(h[3]) << 24
                guard n <= 64 << 20, let body = Self.readExact(n) else { break }
                if let obj = try? JSONSerialization.jsonObject(with: Data(body)) as? [String: Any] {
                    DispatchQueue.main.async { self.onMessage?(obj) }
                } else {
                    Log.write("ignored malformed message (\(n) bytes)")
                }
            }
            DispatchQueue.main.async { self.onClose?() }
        }
        t.name = "native-messaging-in"
        t.start()
    }

    private static func readExact(_ n: Int) -> [UInt8]? {
        var buf = [UInt8](repeating: 0, count: n)
        var got = 0
        while got < n {
            let r = buf.withUnsafeMutableBytes { read(0, $0.baseAddress! + got, n - got) }
            if r < 0 && errno == EINTR { continue }
            if r <= 0 { return nil }
            got += r
        }
        return buf
    }

    func send(_ obj: [String: Any]) {
        guard JSONSerialization.isValidJSONObject(obj), let d = try? JSONSerialization.data(withJSONObject: obj) else {
            Log.write("can't encode message \(obj["type"] ?? "?")"); return
        }
        guard d.count < 1_000_000 else { Log.write("message too large (\(d.count) bytes)"); return }
        var out = Data([UInt8(d.count & 0xff), UInt8((d.count >> 8) & 0xff), UInt8((d.count >> 16) & 0xff), UInt8((d.count >> 24) & 0xff)])
        out.append(d)
        writeLock.lock(); defer { writeLock.unlock() }
        out.withUnsafeBytes { p in
            var off = 0
            while off < p.count {
                let w = write(1, p.baseAddress! + off, p.count - off)
                if w < 0 && errno == EINTR { continue }
                if w <= 0 { return }
                off += w
            }
        }
    }
}
