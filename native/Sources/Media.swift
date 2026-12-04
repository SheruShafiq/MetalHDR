import Foundation

// ffprobe/ffmpeg: what's in a file, what Chrome can play of it, and how to
// turn the rest into fragmented MP4 that Chrome's Media Source Extensions can.
enum Media {
    static let ffmpeg = findTool("ffmpeg")
    static let ffprobe = findTool("ffprobe")

    // Chrome starts native hosts with a minimal PATH, so look in the usual places.
    static func findTool(_ name: String) -> String? {
        var dirs: [String] = []
        if let d = ProcessInfo.processInfo.environment["METALHDR_FFMPEG_DIR"] { dirs.append(d) }
        if let r = Bundle.main.resourcePath { dirs.append(r) }
        dirs += ["/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin", "/usr/bin"]
        return dirs.map { "\($0)/\(name)" }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    enum Failure: Error, CustomStringConvertible {
        case noTool(String), probe(String), notFound(String)
        var description: String {
            switch self {
            case .noTool(let t): return "\(t) not found (install it with: brew install ffmpeg)"
            case .probe(let m): return "ffprobe failed: \(m)"
            case .notFound(let p): return "file not found: \(p)"
            }
        }
    }

    static func probe(_ path: String) throws -> [String: Any] {
        guard let ffprobe else { throw Failure.noTool("ffprobe") }
        guard FileManager.default.fileExists(atPath: path) else { throw Failure.notFound(path) }
        let r = runTool(ffprobe, ["-v", "error", "-print_format", "json", "-show_format", "-show_streams", "-show_chapters", path], timeout: 30)
        guard r.status == 0, let j = try? JSONSerialization.jsonObject(with: r.out) as? [String: Any] else {
            throw Failure.probe(r.err.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return analyze(path, j)
    }

    // MARK: analysis

    static func analyze(_ path: String, _ j: [String: Any]) -> [String: Any] {
        let fmt = j["format"] as? [String: Any] ?? [:]
        let container = fmt["format_name"] as? String ?? ""
        var video: [[String: Any]] = [], audio: [[String: Any]] = [], subs: [[String: Any]] = []
        for s in j["streams"] as? [[String: Any]] ?? [] {
            let disp = s["disposition"] as? [String: Any] ?? [:]
            let tags = s["tags"] as? [String: Any] ?? [:]
            var t: [String: Any] = [
                "index": s["index"] as? Int ?? 0,
                "codec": s["codec_name"] as? String ?? "unknown",
                "lang": (tags["language"] ?? tags["LANGUAGE"]) as? String ?? "",
                "title": (tags["title"] ?? tags["TITLE"]) as? String ?? "",
                "default": (disp["default"] as? Int ?? 0) == 1,
                "forced": (disp["forced"] as? Int ?? 0) == 1,
            ]
            if let p = s["profile"] as? String { t["profile"] = p }
            switch s["codec_type"] as? String {
            case "video":
                if (disp["attached_pic"] as? Int ?? 0) == 1 { continue } // cover art
                videoTrack(&t, s)
                video.append(t)
            case "audio":
                audioTrack(&t, s)
                audio.append(t)
            case "subtitle":
                let c = t["codec"] as? String ?? ""
                t["text"] = ["subrip", "ass", "ssa", "webvtt", "mov_text", "text"].contains(c)
                subs.append(t)
            default: continue
            }
        }
        let chapters = (j["chapters"] as? [[String: Any]] ?? []).map { c -> [String: Any] in
            let tags = c["tags"] as? [String: Any] ?? [:]
            return ["start": Double(c["start_time"] as? String ?? "") ?? 0, "end": Double(c["end_time"] as? String ?? "") ?? 0,
                    "title": tags["title"] as? String ?? ""]
        }
        let pickDefault = { (a: [[String: Any]]) in a.first { $0["default"] as? Bool == true } ?? a.first }
        let v0 = pickDefault(video), a0 = pickDefault(audio)
        // Chrome can play the file as-is only if its default tracks are ones it
        // decodes (an AC-3 track plays silently, without any error).
        let directContainer = container.contains("mp4") || container.contains("matroska") || container.contains("webm")
        // Chrome also ignores the default flag and plays the first audio track it can decode.
        let firstAudio = audio.first?["index"] as? Int
        let direct = directContainer && (v0 == nil || v0?["copy"] as? Bool == true) && (a0 == nil || a0?["copy"] as? Bool == true)
            && (a0 == nil || a0?["index"] as? Int == firstAudio)
        var size: Int64 = 0
        if let s = fmt["size"] as? String { size = Int64(s) ?? 0 }
        return [
            "name": (path as NSString).lastPathComponent, "size": size,
            "duration": Double(fmt["duration"] as? String ?? "") ?? 0,
            "container": container, "title": ((fmt["tags"] as? [String: Any])?["title"] as? String) ?? "",
            "video": video, "audio": audio, "subs": subs, "chapters": chapters,
            "defaultVideo": v0?["index"] ?? -1, "defaultAudio": a0?["index"] ?? -1,
            "direct": direct,
        ]
    }

    static func bitDepth(_ pixFmt: String) -> Int {
        if pixFmt.contains("p10") || pixFmt.contains("10le") || pixFmt.contains("10be") { return 10 }
        if pixFmt.contains("p12") || pixFmt.contains("12le") { return 12 }
        return 8
    }

    private static func videoTrack(_ t: inout [String: Any], _ s: [String: Any]) {
        let codec = t["codec"] as? String ?? ""
        let pix = s["pix_fmt"] as? String ?? ""
        let depth = bitDepth(pix)
        let profile = (s["profile"] as? String ?? "").lowercased()
        let level = s["level"] as? Int ?? -1
        t["width"] = s["width"] as? Int ?? 0
        t["height"] = s["height"] as? Int ?? 0
        t["pixFmt"] = pix
        t["bitDepth"] = depth
        t["fps"] = rate(s["avg_frame_rate"] as? String ?? s["r_frame_rate"] as? String ?? "")
        t["transfer"] = s["color_transfer"] as? String ?? ""
        t["primaries"] = s["color_primaries"] as? String ?? ""
        t["matrix"] = s["color_space"] as? String ?? ""
        let dovi = (s["side_data_list"] as? [[String: Any]] ?? []).first { ($0["side_data_type"] as? String ?? "").contains("DOVI") }
        if let dovi { t["dolbyVision"] = dovi["dv_profile"] as? Int ?? 0 }
        let is420 = pix == "yuv420p" || pix == "yuvj420p" || pix == "yuv420p10le"
        var copy = false, mime = ""
        switch codec {
        case "h264":
            // Chrome decodes 8-bit 4:2:0 H.264 only (not High 10 / 4:2:2 / 4:4:4).
            copy = depth == 8 && is420
            let idc = profile.contains("high") ? 100 : profile.contains("main") ? 77 : 66
            mime = String(format: "avc1.%02X00%02X", idc, max(level, 10))
        case "hevc":
            copy = is420
            mime = depth > 8 ? "hvc1.2.4.L\(max(level, 93)).B0" : "hvc1.1.6.L\(max(level, 93)).B0"
        case "vp9":
            copy = is420
            mime = String(format: "vp09.%02d.41.%02d", depth > 8 ? 2 : 0, depth)
        case "av1":
            copy = is420
            mime = String(format: "av01.0.%02dM.%02d", max(level, 8), depth)
        default:
            copy = false
        }
        t["copy"] = copy
        t["mime"] = copy ? mime : ""
        // Fallback when Chrome can't take the original: hardware HEVC (keeps 10-bit / HDR).
        t["transcodeMime"] = depth > 8 ? "hvc1.2.4.L153.B0" : "hvc1.1.6.L153.B0"
    }

    private static func audioTrack(_ t: inout [String: Any], _ s: [String: Any]) {
        let codec = t["codec"] as? String ?? ""
        let ch = s["channels"] as? Int ?? 2
        t["channels"] = ch
        t["layout"] = s["channel_layout"] as? String ?? ""
        t["sampleRate"] = Int(s["sample_rate"] as? String ?? "") ?? 0
        let profile = (s["profile"] as? String ?? "").lowercased()
        var copy = false, mime = ""
        switch codec {
        case "aac": copy = ch <= 8; mime = profile.contains("he") ? "mp4a.40.5" : "mp4a.40.2"
        case "mp3": copy = ch <= 2; mime = "mp4a.69"
        case "opus": copy = ch <= 8; mime = "opus"
        case "flac": copy = ch <= 8; mime = "flac"
        default: copy = false
        }
        t["copy"] = copy
        t["mime"] = copy ? mime : ""
        // Everything else (AC-3, E-AC-3, DTS, TrueHD, PCM, Vorbis, ALAC...) is
        // decoded by ffmpeg and sent as lossless FLAC.
        t["transcodeMime"] = "flac"
    }

    private static func rate(_ r: String) -> Double {
        let p = r.split(separator: "/").compactMap { Double($0) }
        if p.count == 2, p[1] > 0 { return (p[0] / p[1] * 1000).rounded() / 1000 }
        return p.first ?? 0
    }

    // MARK: locate (dropped files only come with name, size and date)

    static func locate(name: String, size: Int64, mtimeMs: Double) -> String? {
        let fm = FileManager.default
        func matches(_ p: String) -> Bool {
            guard let a = try? fm.attributesOfItem(atPath: p), (a[.size] as? NSNumber)?.int64Value == size else { return false }
            guard mtimeMs > 0, let d = a[.modificationDate] as? Date else { return true }
            return abs(d.timeIntervalSince1970 * 1000 - mtimeMs) < 2000
        }
        let esc = name.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "*", with: "\\*")
        let r = runTool("/usr/bin/mdfind", ["kMDItemFSName == \"\(esc)\""], timeout: 10)
        let hits = String(decoding: r.out, as: UTF8.self).split(separator: "\n").map(String.init)
        if let p = hits.first(where: matches) { return p }
        // Spotlight can be off or skip a volume: look in the usual places (bounded).
        let home = fm.homeDirectoryForCurrentUser.path
        var roots = ["\(home)/Movies", "\(home)/Downloads", "\(home)/Desktop"]
        roots += ((try? fm.contentsOfDirectory(atPath: "/Volumes")) ?? []).map { "/Volumes/\($0)" }
        let deadline = Date().addingTimeInterval(4)
        for root in roots {
            guard let e = fm.enumerator(at: URL(fileURLWithPath: root), includingPropertiesForKeys: nil,
                                        options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
            for case let u as URL in e {
                if Date() > deadline { return nil }
                if e.level > 5 { e.skipDescendants(); continue }
                if u.lastPathComponent == name, matches(u.path) { return u.path }
            }
        }
        return nil
    }

    // MARK: streaming

    struct StreamSpec {
        var start = 0.0
        var video = -1, audio = -1          // absolute stream indexes, -1 = none
        var videoMode = "copy"              // copy | hevc | h264
        var audioMode = "copy"              // copy | flac | aac
        var tenBit = false
        var videoCodec = ""
    }

    // Fragmented MP4 with the file's own timestamps, so the player's
    // MediaSource can append a restart (seek, track switch) at the right time.
    // Without delay_moov + frag_discont the mp4 muxer rebases every track to
    // 0, which loses both the position and the A/V offset after a seek.
    static func streamArgs(_ path: String, _ s: StreamSpec) -> [String] {
        var a = ["-nostdin", "-hide_banner", "-loglevel", "error"]
        if s.start > 0.05 { a += ["-ss", String(format: "%.3f", s.start)] }
        a += ["-copyts", "-start_at_zero", "-i", path]
        if s.video >= 0 { a += ["-map", "0:\(s.video)"] }
        if s.audio >= 0 { a += ["-map", "0:\(s.audio)"] }
        if s.video >= 0 {
            switch s.videoMode {
            case "hevc":
                a += ["-c:v", "hevc_videotoolbox", "-q:v", "65", "-tag:v", "hvc1",
                      "-profile:v", s.tenBit ? "main10" : "main", "-pix_fmt", s.tenBit ? "p010le" : "nv12"]
            case "h264":
                a += ["-c:v", "h264_videotoolbox", "-q:v", "65", "-profile:v", "high", "-pix_fmt", "nv12"]
            default:
                a += ["-c:v", "copy"]
                if s.videoCodec == "hevc" { a += ["-tag:v", "hvc1"] } // Chrome wants hvc1 (parameter sets in the header)
            }
        }
        if s.audio >= 0 {
            switch s.audioMode {
            case "flac": a += ["-c:a", "flac", "-compression_level", "0", "-strict", "-2"]
            case "aac": a += ["-c:a", "aac_at", "-b:a", "384k"]
            default: a += ["-c:a", "copy"]
            }
        }
        a += ["-sn", "-dn", "-map_metadata", "-1", "-map_chapters", "-1",
              "-f", "mp4", "-movflags", "+frag_keyframe+empty_moov+default_base_moof+delay_moov+frag_discont", "-frag_duration", "1000000",
              "pipe:1"]
        return a
    }
}
