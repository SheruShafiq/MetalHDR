import Foundation
import Network

// Media for the extension's player, on 127.0.0.1 only, behind a random token:
//   GET /<token>/file/<id>      the file itself, with Range support (formats Chrome plays)
//   GET /<token>/stream/<id>?t=&v=&a=&vc=&ac=
//                               fragmented MP4 from ffmpeg, starting at t seconds
//   GET /<token>/ping
// Only files the extension opened (probe) are served; ids are random.
final class MediaServer {
    struct Item { let path: String; let info: [String: Any] }

    let token = randomHex(16)
    private(set) var port: UInt16 = 0
    private let q = DispatchQueue(label: "metalhdr.server")
    private var listener: NWListener?
    private let origin: String
    private var items: [String: Item] = [:]        // on q
    private var streams: [String: Process] = [:]   // media id -> running ffmpeg, on q
    private var allProcs = Set<Process>()          // on q

    init(origin: String) {
        self.origin = origin.hasSuffix("/") ? String(origin.dropLast()) : origin
    }

    var base: String { "http://127.0.0.1:\(port)/\(token)" }

    func start() throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let l = try NWListener(using: params)
        let ready = DispatchSemaphore(value: 0)
        l.stateUpdateHandler = { [weak self] st in
            switch st {
            case .ready: self?.port = l.port?.rawValue ?? 0; ready.signal()
            case .failed(let e): Log.write("server failed: \(e)"); ready.signal()
            default: break
            }
        }
        l.newConnectionHandler = { [weak self] c in self?.accept(c) }
        l.start(queue: q)
        listener = l
        _ = ready.wait(timeout: .now() + 5)
    }

    func register(path: String, info: [String: Any]) -> String {
        let id = randomHex(8)
        q.sync { items[id] = Item(path: path, info: info) }
        return id
    }

    func release(_ id: String) {
        q.async {
            self.items[id] = nil
            if let p = self.streams.removeValue(forKey: id), p.isRunning { p.terminate() }
        }
    }

    func stopAll() {
        q.sync { for p in allProcs where p.isRunning { p.terminate() } }
    }

    // MARK: HTTP

    private func accept(_ c: NWConnection) {
        c.start(queue: q)
        receiveHead(c, Data())
    }

    private func receiveHead(_ c: NWConnection, _ buf: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, done, err in
            guard let self else { return }
            var b = buf
            if let data { b.append(data) }
            if let r = b.range(of: Data("\r\n\r\n".utf8)) {
                self.handle(c, String(decoding: b[..<r.lowerBound], as: UTF8.self))
            } else if done || err != nil || b.count > 32768 {
                c.cancel()
            } else {
                self.receiveHead(c, b)
            }
        }
    }

    private func handle(_ c: NWConnection, _ head: String) {
        let lines = head.components(separatedBy: "\r\n")
        let first = lines[0].split(separator: " ")
        guard first.count >= 2, let url = URLComponents(string: "http://h\(first[1])") else { return respond(c, 400) }
        var headers: [String: String] = [:]
        for l in lines.dropFirst() {
            if let i = l.firstIndex(of: ":") { headers[l[..<i].lowercased()] = l[l.index(after: i)...].trimmingCharacters(in: .whitespaces) }
        }
        let method = String(first[0])
        if method == "OPTIONS" {
            return respond(c, 204, extra: ["Access-Control-Allow-Methods": "GET", "Access-Control-Allow-Headers": "Range",
                                           "Access-Control-Allow-Private-Network": "true", "Access-Control-Max-Age": "600"])
        }
        guard method == "GET" || method == "HEAD" else { return respond(c, 405) }
        let seg = url.path.split(separator: "/").map(String.init)
        guard seg.count >= 2, seg[0] == token else { return respond(c, 403) }
        var query: [String: String] = [:]
        for it in url.queryItems ?? [] { query[it.name] = it.value ?? "" }
        switch seg[1] {
        case "ping": respond(c, 200, "ok")
        case "file" where seg.count >= 3:
            guard let item = items[seg[2]] else { return respond(c, 404) }
            serveFile(c, item, headers["range"], head: method == "HEAD")
        case "stream" where seg.count >= 3:
            guard let item = items[seg[2]] else { return respond(c, 404) }
            serveStream(c, seg[2], item, query)
        default: respond(c, 404)
        }
    }

    private func headString(_ status: Int, _ h: [String: String]) -> Data {
        let reason = [200: "OK", 204: "No Content", 206: "Partial Content", 400: "Bad Request", 403: "Forbidden",
                      404: "Not Found", 405: "Method Not Allowed", 416: "Range Not Satisfiable", 500: "Internal Server Error"][status] ?? "Status"
        var all = h
        all["Access-Control-Allow-Origin"] = origin
        all["Access-Control-Expose-Headers"] = "Content-Length, Content-Range, Accept-Ranges"
        all["Vary"] = "Origin"
        all["Connection"] = "close"
        var s = "HTTP/1.1 \(status) \(reason)\r\n"
        for (k, v) in all.sorted(by: { $0.key < $1.key }) { s += "\(k): \(v)\r\n" }
        return Data((s + "\r\n").utf8)
    }

    private func respond(_ c: NWConnection, _ status: Int, _ body: String = "", extra: [String: String] = [:]) {
        var h = extra
        h["Content-Length"] = "\(body.utf8.count)"
        h["Content-Type"] = "text/plain; charset=utf-8"
        var d = headString(status, h)
        d.append(Data(body.utf8))
        c.send(content: d, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in c.cancel() })
    }

    private func finish(_ c: NWConnection) {
        c.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in c.cancel() })
    }

    // MARK: files

    private static func mime(_ path: String) -> String {
        switch (path as NSString).pathExtension.lowercased() {
        case "mp4", "m4v", "mov": return "video/mp4"
        case "webm": return "video/webm"
        case "mkv", "mk3d": return "video/x-matroska"
        case "m4a": return "audio/mp4"
        case "mp3": return "audio/mpeg"
        case "flac": return "audio/flac"
        default: return "application/octet-stream"
        }
    }

    private func serveFile(_ c: NWConnection, _ item: Item, _ range: String?, head: Bool) {
        guard let fh = FileHandle(forReadingAtPath: item.path),
              let size = (try? FileManager.default.attributesOfItem(atPath: item.path)[.size] as? NSNumber)?.int64Value else {
            return respond(c, 404)
        }
        var start: Int64 = 0, end = size - 1, status = 200
        if let r = range, r.hasPrefix("bytes=") {
            let spec = r.dropFirst(6).split(separator: ",").first.map(String.init) ?? ""
            let ab = spec.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
            if ab.count == 2, ab[0].isEmpty, let n = Int64(ab[1]) {
                start = max(0, size - n)
            } else if let s = Int64(ab.first ?? "") {
                start = s
                if ab.count > 1, let e = Int64(ab[1]) { end = min(e, size - 1) }
            }
            guard start <= end, start < size else {
                try? fh.close()
                return respond(c, 416, extra: ["Content-Range": "bytes */\(size)"])
            }
            status = 206
        }
        var h = ["Content-Type": Self.mime(item.path), "Content-Length": "\(end - start + 1)", "Accept-Ranges": "bytes",
                 "Cache-Control": "no-store"]
        if status == 206 { h["Content-Range"] = "bytes \(start)-\(end)/\(size)" }
        c.send(content: headString(status, h), completion: .idempotent)
        if head { try? fh.close(); return finish(c) }
        fh.seek(toFileOffset: UInt64(start))
        pump(c, fh, end - start + 1)
    }

    private func pump(_ c: NWConnection, _ fh: FileHandle, _ remaining: Int64) {
        if remaining <= 0 { try? fh.close(); return finish(c) }
        let d = fh.readData(ofLength: Int(min(remaining, 1 << 20)))
        if d.isEmpty { try? fh.close(); return finish(c) }
        c.send(content: d, completion: .contentProcessed { [weak self] err in
            if err != nil { try? fh.close(); c.cancel(); return }
            self?.pump(c, fh, remaining - Int64(d.count))
        })
    }

    // MARK: ffmpeg streams

    private func serveStream(_ c: NWConnection, _ id: String, _ item: Item, _ query: [String: String]) {
        guard let ffmpeg = Media.ffmpeg else { return respond(c, 500, "ffmpeg not found (brew install ffmpeg)") }
        var spec = Media.StreamSpec()
        spec.start = max(0, Double(query["t"] ?? "") ?? 0)
        spec.video = Int(query["v"] ?? "") ?? -1
        spec.audio = Int(query["a"] ?? "") ?? -1
        spec.videoMode = ["copy", "hevc", "h264"].contains(query["vc"] ?? "") ? query["vc"]! : "copy"
        spec.audioMode = ["copy", "flac", "aac"].contains(query["ac"] ?? "") ? query["ac"]! : "copy"
        if let v = (item.info["video"] as? [[String: Any]])?.first(where: { $0["index"] as? Int == spec.video }) {
            spec.tenBit = (v["bitDepth"] as? Int ?? 8) > 8
            spec.videoCodec = v["codec"] as? String ?? ""
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ffmpeg)
        p.arguments = Media.streamArgs(item.path, spec)
        let out = Pipe(), err = Pipe()
        p.standardOutput = out; p.standardError = err; p.standardInput = FileHandle.nullDevice
        // One stream per media: a seek replaces the previous one.
        if let old = streams[id], old.isRunning { old.terminate() }
        do { try p.run() } catch { return respond(c, 500, "can't start ffmpeg: \(error)") }
        streams[id] = p
        allProcs.insert(p)
        Log.write("stream \(id) t=\(spec.start) v=\(spec.video)/\(spec.videoMode) a=\(spec.audio)/\(spec.audioMode)")
        c.send(content: headString(200, ["Content-Type": "video/mp4", "Cache-Control": "no-store"]), completion: .idempotent)
        c.stateUpdateHandler = { st in
            switch st {
            case .failed, .cancelled: if p.isRunning { p.terminate() }
            default: break
            }
        }
        var errText = Data()
        let errLock = NSLock()
        err.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }
            errLock.lock(); if errText.count < 8192 { errText.append(d) }; errLock.unlock()
        }
        let reader = Thread { [weak self] in
            let sent = DispatchSemaphore(value: 0)
            var ok = true
            let h = out.fileHandleForReading
            while ok {
                let d = h.availableData   // blocks until ffmpeg writes or exits
                if d.isEmpty { break }
                c.send(content: d, completion: .contentProcessed { e in if e != nil { ok = false }; sent.signal() })
                sent.wait()               // backpressure: ffmpeg blocks while the player isn't reading
            }
            if p.isRunning { p.terminate() }
            p.waitUntilExit()
            errLock.lock(); let msg = String(decoding: errText, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines); errLock.unlock()
            if p.terminationReason == .exit, p.terminationStatus != 0 { Log.write("ffmpeg \(id) exited \(p.terminationStatus): \(msg)") }
            self?.q.async {
                guard let self else { return }
                if self.streams[id] === p { self.streams[id] = nil }
                self.allProcs.remove(p)
                self.finish(c)
            }
        }
        reader.name = "stream-\(id)"
        reader.start()
    }
}
