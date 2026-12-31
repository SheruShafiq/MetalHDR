import CryptoKit
import Foundation

// Converts a file AVFoundation can't open into an MP4 it can, with ffmpeg:
// video Apple decodes (H.264, HEVC, AV1) is copied, anything else is encoded
// to HEVC on the Media Engine; audio Apple decodes (AAC, AC-3, E-AC-3, ALAC,
// MP3) is copied, anything else (DTS, TrueHD, FLAC, Opus, ...) becomes ALAC
// (lossless). Every audio track is kept. Copies are cached, so reopening is
// instant; only the last few are kept.
//
// Remuxing runs at disk speed (seconds for a film); converting the video
// takes much longer, and the window shows the progress.
enum Prepare {
    static let cacheDir: URL = {
        // Tests use their own folder: only the last few copies are kept, so they'd push out the user's films.
        let d = ProcessInfo.processInfo.environment["METALHDR_PLAYER_CACHE"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("com.metalhdr.player", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()
    static let keep = 3

    // Names a file's cached copies: changes when the file does.
    static func key(_ path: String) throws -> String {
        let attrs = try FileManager.default.attributesOfItem(atPath: path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return SHA256.hash(data: Data("\(path)|\(size)|\(mtime)".utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    static func run(_ path: String, progress: @escaping (String) -> Void) async throws -> URL {
        // ffmpeg runs for as long as it takes: keep it off Swift's cooperative threads.
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<URL, Error>) in
            Thread.detachNewThread { c.resume(with: Result { try runSync(path, progress: progress) }) }
        }
    }

    static func runSync(_ path: String, progress: @escaping (String) -> Void) throws -> URL {
        let key = try key(path)
        let info = try Media.probe(path)
        let videos = info["video"] as? [[String: Any]] ?? []
        guard let v = videos.first(where: { ($0["index"] as? Int) == (info["defaultVideo"] as? Int) }) ?? videos.first else { throw PlayerError("No video track.") }
        // Dolby Vision profile 5 has its own colours: labelled as plain HEVC, macOS shows them purple and green.
        // (Copies made before this was handled are labelled that way, so these have a name of their own.)
        let dolby5 = v["codec"] as? String == "hevc" && v["dolbyVision"] as? Int == 5
        let out = cacheDir.appendingPathComponent(dolby5 ? "\(key)-dv5.mp4" : "\(key).mp4")
        if FileManager.default.fileExists(atPath: out.path) {
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: out.path)
            return out
        }
        guard let ffmpeg = Media.ffmpeg else { throw PlayerError("ffmpeg not found") }
        let duration = info["duration"] as? Double ?? 0
        let audios = info["audio"] as? [[String: Any]] ?? []

        var args = ["-nostdin", "-hide_banner", "-loglevel", "error", "-y", "-i", path, "-map", "0:\(v["index"] as? Int ?? 0)"]
        for a in audios { args += ["-map", "0:\(a["index"] as? Int ?? 0)"] }
        let vcodec = v["codec"] as? String ?? ""
        let bits = v["bitDepth"] as? Int ?? 8
        var converting = false
        switch vcodec {
        case "h264" where bits == 8: args += ["-c:v", "copy"]
        case "hevc" where dolby5: args += ["-c:v", "copy", "-tag:v", "dvh1", "-strict", "unofficial"]   // "unofficial" lets ffmpeg write the Dolby Vision header
        case "hevc": args += ["-c:v", "copy", "-tag:v", "hvc1"]
        case "av1": args += ["-c:v", "copy"]
        default:
            converting = true
            args += ["-c:v", "hevc_videotoolbox", "-q:v", "70", "-tag:v", "hvc1", "-profile:v", bits > 8 ? "main10" : "main", "-pix_fmt", bits > 8 ? "p010le" : "nv12"]
        }
        let copyAudio: Set<String> = ["aac", "ac3", "eac3", "alac", "mp3"]
        for (i, a) in audios.enumerated() {
            if copyAudio.contains(a["codec"] as? String ?? "") { args += ["-c:a:\(i)", "copy"] } else { args += ["-c:a:\(i)", "alac"] }
            if let lang = a["lang"] as? String, !lang.isEmpty { args += ["-metadata:s:a:\(i)", "language=\(lang)"] }
            if let t = a["title"] as? String, !t.isEmpty { args += ["-metadata:s:a:\(i)", "title=\(t)"] }
            args += ["-disposition:a:\(i)", (a["index"] as? Int) == (info["defaultAudio"] as? Int) ? "default" : "0"]
        }
        let tmp = cacheDir.appendingPathComponent(".\(key).\(getpid()).part.mp4")
        args += ["-sn", "-dn", "-map_chapters", "0", "-f", "mp4", "-progress", "pipe:1", "-nostats", tmp.path]

        let what = converting ? "Converting the video (\(vcodec.uppercased()) → HEVC)" : "Preparing the file"
        progress("\(what)…")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ffmpeg)
        p.arguments = args
        let pipe = Pipe(), err = Pipe()
        p.standardOutput = pipe; p.standardError = err; p.standardInput = FileHandle.nullDevice
        try p.run()
        Log.write("prepare: \(path) -> \(out.lastPathComponent) (\(converting ? "convert" : "remux"))")
        // ffmpeg -progress: key=value lines; out_time_us is the position.
        let handle = pipe.fileHandleForReading
        var buf = ""
        while true {
            let d = handle.availableData
            if d.isEmpty { break }
            buf += String(decoding: d, as: UTF8.self)
            while let nl = buf.firstIndex(of: "\n") {
                let line = String(buf[..<nl]); buf.removeSubrange(...nl)
                if line.hasPrefix("out_time_us="), duration > 0, let us = Double(line.dropFirst(12)) {
                    progress("\(what)… \(min(99, Int(us / 1e6 / duration * 100)))%")
                }
            }
        }
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            try? FileManager.default.removeItem(at: tmp)
            let e = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw PlayerError("ffmpeg couldn't convert it: \(e.split(separator: "\n").last ?? "")")
        }
        if FileManager.default.fileExists(atPath: out.path) { try? FileManager.default.removeItem(at: tmp) }   // another player made it meanwhile
        else { try FileManager.default.moveItem(at: tmp, to: out) }
        trim()
        return out
    }

    // Keeps the most recently used copies.
    static func trim() {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: cacheDir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        let done = files.filter { $0.pathExtension == "mp4" && !$0.lastPathComponent.hasPrefix(".") }
        let sorted = done.sorted { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da > db
        }
        for f in sorted.dropFirst(keep) { try? fm.removeItem(at: f) }
        // Leftovers of interrupted runs (not one that's still being written).
        for f in files where f.lastPathComponent.hasPrefix(".") {
            let d = (try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if d < Date().addingTimeInterval(-3600) { try? fm.removeItem(at: f) }
        }
    }
}
