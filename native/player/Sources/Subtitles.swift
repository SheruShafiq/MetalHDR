import AppKit
import CoreGraphics
import CryptoKit
import Foundation

// Subtitles: finding the tracks, getting them out of the file, parsing.
// Text (SRT, WebVTT, ASS, MP4 text) and Blu-ray pictures (PGS) are supported.
// ASS keeps its placement, colours and italics, but not its animations or drawings.

struct SubRun: Equatable { var text: String; var italic = false, bold = false, underline = false; var color: UInt32? = nil; var scale = 1.0 }

struct SubCue {
    enum Body {
        case text([SubRun])
        case picture(PGS.Picture)
    }
    var start: Double, end: Double
    var body: Body
    var align = 2                       // numpad layout: 2 = bottom centre, 8 = top centre
    var pos: CGPoint? = nil             // 0...1 of the picture, when the file places it exactly
    var plain: String { if case .text(let r) = body { return r.map(\.text).joined() }; return "" }
}

struct SubtitleTrack: Equatable {
    enum Kind: Equatable { case embedded(index: Int, ext: String), file(String), unsupported }
    let id: String                      // stable for this file: "s4", or "f:/path/movie.srt"
    let kind: Kind
    let lang: String                    // ISO 639 code as in the file, or ""
    let title: String
    let codec: String
    let forced: Bool
    let sdh: Bool

    var usable: Bool { kind != .unsupported }
    var label: String {
        let name = Lang.name(lang)
        var s = name ?? (title.isEmpty ? "Subtitles" : title)
        if name != nil, !title.isEmpty, title.caseInsensitiveCompare(name!) != .orderedSame {
            // "English (SDH)" already says English.
            s = title.lowercased().hasPrefix(name!.lowercased()) ? title : "\(name!) · \(title)"
        }
        if forced, !s.lowercased().contains("forced") { s += " (forced)" }
        if case .file = kind { s += " (file)" }
        if !usable { s += " (\(codec) pictures can't be shown)" }
        return s
    }
}

enum Lang {
    // "eng", "en", "en-US" -> "English"
    static func name(_ code: String) -> String? {
        let c = code.lowercased()
        guard !c.isEmpty, c != "und", c != "mul", c != "zxx" else { return nil }
        guard let n = Locale(identifier: "en").localizedString(forLanguageCode: canonical(c)), n.lowercased() != c else { return nil }
        return n
    }
    // Two-letter form where there is one, so "eng" in one file matches "en" in another.
    static func canonical(_ code: String) -> String {
        let base = String(code.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first ?? "")
        let old = ["rum": "ro", "ger": "de", "fre": "fr", "chi": "zh", "cze": "cs", "dut": "nl", "gre": "el", "per": "fa", "slo": "sk", "ice": "is", "mac": "mk", "may": "ms", "alb": "sq", "arm": "hy", "baq": "eu", "bur": "my", "geo": "ka", "tib": "bo", "wel": "cy"]
        if let o = old[base] { return o }
        return Locale.LanguageCode(base).identifier(.alpha2) ?? base
    }
    static func same(_ a: String, _ b: String) -> Bool { !a.isEmpty && !b.isEmpty && canonical(a) == canonical(b) }
}

enum SubtitleFinder {
    static let fileTypes = ["srt", "vtt", "ass", "ssa", "sup"]

    static func embedded(_ info: [String: Any]) -> [SubtitleTrack] {
        (info["subs"] as? [[String: Any]] ?? []).map { s in
            let i = s["index"] as? Int ?? 0, codec = s["codec"] as? String ?? "", title = s["title"] as? String ?? ""
            let ext: String? = switch codec {
            case "subrip", "mov_text", "text": "srt"
            case "ass", "ssa": "ass"
            case "webvtt": "vtt"
            case "hdmv_pgs_subtitle": "sup"
            default: nil
            }
            let t = title.lowercased()
            return SubtitleTrack(id: "s\(i)", kind: ext.map { .embedded(index: i, ext: $0) } ?? .unsupported, lang: s["lang"] as? String ?? "", title: title, codec: codec,
                                 forced: (s["forced"] as? Bool ?? false) || t.contains("forced"), sdh: t.contains("sdh") || t.contains("hearing"))
        }
    }

    // movie.srt, movie.en.srt, movie.English.forced.srt next to movie.mkv (or in Subs / Subtitles).
    static func beside(_ path: String) -> [SubtitleTrack] {
        let dir = (path as NSString).deletingLastPathComponent, base = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        var found: [SubtitleTrack] = []
        for d in [dir, dir + "/Subs", dir + "/Subtitles", dir + "/subs", dir + "/subtitles"] {
            for f in ((try? FileManager.default.contentsOfDirectory(atPath: d)) ?? []).sorted() where fileTypes.contains((f as NSString).pathExtension.lowercased()) {
                let name = (f as NSString).deletingPathExtension
                guard name == base || name.hasPrefix(base + ".") else { continue }
                let t = file("\(d)/\(f)", base: base)
                // On a case-insensitive disk "Subs" and "subs" are one folder.
                if !found.contains(where: { $0.id.lowercased() == t.id.lowercased() }) { found.append(t) }
            }
        }
        return found
    }

    static func file(_ path: String, base: String? = nil) -> SubtitleTrack {
        let name = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        var lang = "", forced = false, sdh = false
        let rest = base.flatMap { name.hasPrefix($0) ? String(name.dropFirst($0.count)) : nil } ?? name
        for p in rest.split(separator: ".").suffix(3).map({ $0.lowercased() }) {
            if p == "forced" { forced = true } else if p == "sdh" || p == "cc" { sdh = true }
            else if (2...3).contains(p.count) || p.contains("-"), Lang.name(p) != nil { lang = p }
            else if let l = ["english": "en", "french": "fr", "german": "de", "spanish": "es", "italian": "it", "dutch": "nl", "russian": "ru", "arabic": "ar", "urdu": "ur", "hindi": "hi"][p] { lang = l }
        }
        return SubtitleTrack(id: "f:\(path)", kind: .file(path), lang: lang, title: lang.isEmpty ? name : "", codec: (path as NSString).pathExtension.lowercased(), forced: forced, sdh: sdh)
    }

    // Which track to show when the user hasn't picked one for this file.
    // wanted: a language, "off", or nil (never chosen anything).
    static func pick(_ tracks: [SubtitleTrack], wanted: String?, audioLang: String) -> SubtitleTrack? {
        if wanted == "off" { return nil }
        let t = tracks.filter(\.usable)
        if let w = wanted, let m = t.filter({ Lang.same($0.lang, w) }).min(by: { rank($0) < rank($1) }) { return m }
        // Lines in another language than the one being spoken.
        if let f = t.first(where: { $0.forced && Lang.same($0.lang, audioLang) }) { return f }
        // A file someone put next to the film is meant to be seen.
        if wanted == nil { return t.first { if case .file = $0.kind { return true }; return false } }
        return nil
    }
    private static func rank(_ t: SubtitleTrack) -> Int { (t.forced ? 2 : 0) + (t.sdh ? 1 : 0) }
}

// Copies the subtitle tracks out of the file with ffmpeg (all in one read) into
// the cache. Tracks can be read while it's still working: on a slow disk a big
// film takes minutes, and its first lines are there after seconds.
final class SubtitleExtractor {
    let dir: URL
    private let path: String
    private let tracks: [(Int, String)]
    private let lock = NSLock()
    private var process: Process?
    private var stopped = false, _finished = false
    var finished: Bool { lock.lock(); defer { lock.unlock() }; return _finished }
    private var marker: URL { dir.appendingPathComponent("done") }

    init?(path: String, tracks: [SubtitleTrack]) {
        self.tracks = tracks.compactMap { if case .embedded(let i, let e) = $0.kind { return (i, e) }; return nil }
        guard !self.tracks.isEmpty, Media.ffmpeg != nil, let key = try? Prepare.key(path) else { return nil }
        self.path = path
        dir = Prepare.cacheDir.appendingPathComponent("subs-\(key)", isDirectory: true)
    }

    func file(_ index: Int, _ ext: String) -> URL { dir.appendingPathComponent("\(index).\(ext)") }

    func start() {
        let fm = FileManager.default
        if fm.fileExists(atPath: marker.path) {
            try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: dir.path)
            lock.lock(); _finished = true; lock.unlock()
            return
        }
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        Thread.detachNewThread { [self] in
            var ok = run(tracks)
            // One damaged track fails the whole run: take them one by one.
            if !ok, tracks.count > 1 { ok = tracks.map { run([$0]) }.contains(true) }
            lock.lock()
            if ok, !stopped { try? Data().write(to: marker) }
            _finished = true
            lock.unlock()
            Self.trim()
        }
    }

    func stop() { lock.lock(); stopped = true; let p = process; lock.unlock(); if let p, p.isRunning { p.terminate() } }

    private func run(_ list: [(Int, String)]) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Media.ffmpeg!)
        var a = ["-nostdin", "-hide_banner", "-loglevel", "error", "-y", "-i", path]
        for (i, ext) in list {
            a += ["-map", "0:\(i)", "-c:s", ["srt": "srt", "ass": "ass", "vtt": "webvtt"][ext] ?? "copy", "-flush_packets", "1", file(i, ext).path]
        }
        p.arguments = a
        p.standardInput = FileHandle.nullDevice; p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        lock.lock()
        if stopped { lock.unlock(); return false }
        do { try p.run() } catch { lock.unlock(); return false }
        process = p
        lock.unlock()
        p.waitUntilExit()
        return p.terminationStatus == 0
    }

    // Keeps the last ten films' subtitles.
    private static func trim() {
        let fm = FileManager.default
        let date = { (u: URL) in (try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast }
        let all = ((try? fm.contentsOfDirectory(at: Prepare.cacheDir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []).filter { $0.lastPathComponent.hasPrefix("subs-") }
        for d in all.sorted(by: { date($0) > date($1) }).dropFirst(10) { try? fm.removeItem(at: d) }
    }
}

// MARK: - Parsing

enum SubtitleParser {
    static func load(_ url: URL) -> [SubCue] {
        guard let d = try? Data(contentsOf: url) else { return [] }
        if url.pathExtension.lowercased() == "sup" { return PGS.parse(d) }
        let s = text(d).replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        return ["ass", "ssa"].contains(url.pathExtension.lowercased()) ? ass(s) : srt(s)
    }

    // UTF-8 / UTF-16, else a guess at the old encoding.
    static func text(_ d: Data) -> String {
        if d.starts(with: [0xFF, 0xFE]) || d.starts(with: [0xFE, 0xFF]) { return String(data: d, encoding: .utf16) ?? "" }
        if let s = String(data: d, encoding: .utf8) { return s.hasPrefix("\u{FEFF}") ? String(s.dropFirst()) : s }
        var out: NSString?
        let e = NSString.stringEncoding(for: d, encodingOptions: nil, convertedString: &out, usedLossyConversion: nil)
        if e != 0, let out { return out as String }
        return String(decoding: d, as: UTF8.self)   // e.g. a file still being written, cut inside a character
    }

    // "01:02:03,456", "02:03.456", "0:01:02.50"
    static func time(_ s: Substring) -> Double? {
        let p = s.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".").split(separator: ":")
        guard (2...3).contains(p.count) else { return nil }
        var t = 0.0
        for x in p { guard let v = Double(x) else { return nil }; t = t * 60 + v }
        return t
    }

    // SRT and WebVTT: a "start --> end" line, then text up to an empty line.
    static func srt(_ s: String) -> [SubCue] {
        let lines = s.split(separator: "\n", omittingEmptySubsequences: false)
        var out: [SubCue] = []
        var i = 0
        while i < lines.count {
            guard let r = lines[i].range(of: "-->"), let a = time(lines[i][..<r.lowerBound]),
                  let b = time(lines[i][r.upperBound...].drop(while: { $0 == " " || $0 == "\t" }).prefix(while: { $0 != " " && $0 != "\t" })) else { i += 1; continue }
            i += 1
            var body: [Substring] = []
            while i < lines.count, !lines[i].allSatisfy(\.isWhitespace) {
                // A missing empty line: the next cue's number and times.
                if lines[i].contains("-->") { if let l = body.last, Int(l.trimmingCharacters(in: .whitespaces)) != nil { body.removeLast() }; break }
                body.append(lines[i]); i += 1
            }
            var (runs, align, pos) = markup(body.joined(separator: "\n"), base: SubRun(text: ""), play: CGSize(width: 384, height: 288), fontSize: 0)
            if runs.allSatisfy({ $0.text.allSatisfy(\.isWhitespace) }) || b <= a { continue }
            runs = trimmed(runs)
            out.append(SubCue(start: a, end: b, body: .text(runs), align: align ?? 2, pos: pos))
        }
        return out.sorted { $0.start < $1.start }
    }

    static func ass(_ s: String) -> [SubCue] {
        struct Style { var run = SubRun(text: ""); var align = 2; var size = 0.0 }
        var styles: [String: Style] = [:], play = CGSize(width: 384, height: 288)
        var section = "", format: [String] = []
        var out: [SubCue] = []
        func fields(_ v: Substring, _ n: Int) -> [String] { v.split(separator: ",", maxSplits: max(0, n - 1), omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) } }
        for line in s.split(separator: "\n") {
            if line.hasPrefix("[") { section = line.lowercased(); continue }
            guard let c = line.firstIndex(of: ":") else { continue }
            let key = line[..<c].trimmingCharacters(in: .whitespaces).lowercased(), v = line[line.index(after: c)...]
            switch key {
            case "playresx": if let n = Double(v.trimmingCharacters(in: .whitespaces)), n > 0 { play.width = n }
            case "playresy": if let n = Double(v.trimmingCharacters(in: .whitespaces)), n > 0 { play.height = n }
            case "format": format = fields(v, 99).map { $0.lowercased() }
            case "style":
                let f = Dictionary(zip(format, fields(v, format.count)), uniquingKeysWith: { a, _ in a })
                var st = Style()
                st.run.bold = (Int(f["bold"] ?? "") ?? 0) != 0; st.run.italic = (Int(f["italic"] ?? "") ?? 0) != 0; st.run.underline = (Int(f["underline"] ?? "") ?? 0) != 0
                st.run.color = color(f["primarycolour"] ?? "")
                st.size = Double(f["fontsize"] ?? "") ?? 0
                let al = Int(f["alignment"] ?? "") ?? 2
                st.align = section.contains("v4+") ? al : legacyAlign(al)
                styles[f["name"] ?? ""] = st
            case "dialogue":
                let f = Dictionary(zip(format, fields(v, format.count)), uniquingKeysWith: { a, _ in a })
                guard let a = time(Substring(f["start"] ?? "")), let b = time(Substring(f["end"] ?? "")), b > a, let t = f["text"] else { continue }
                let st = styles[f["style"] ?? ""] ?? styles["Default"] ?? Style()
                let (runs, align, pos) = markup(t, base: st.run, play: play, fontSize: st.size)
                if runs.allSatisfy({ $0.text.allSatisfy(\.isWhitespace) }) { continue }
                out.append(SubCue(start: a, end: b, body: .text(trimmed(runs)), align: align ?? st.align, pos: pos))
            default: break
            }
        }
        return out.sorted { $0.start < $1.start }
    }

    private static func legacyAlign(_ a: Int) -> Int { let col = max(1, a & 3); return a & 4 != 0 ? 6 + col : a & 8 != 0 ? 3 + col : col }

    // &HAABBGGRR -> 0xRRGGBB (nil for white, the user's own colour)
    static func color(_ s: String) -> UInt32? {
        guard let v = UInt32(s.uppercased().filter { $0.isHexDigit }, radix: 16) else { return nil }
        let rgb = (v & 0xFF) << 16 | (v & 0xFF00) | (v >> 16) & 0xFF
        return rgb == 0xFFFFFF ? nil : rgb
    }

    private static func trimmed(_ r: [SubRun]) -> [SubRun] {
        var r = r
        while let f = r.first, f.text.allSatisfy(\.isWhitespace) { r.removeFirst() }
        while let l = r.last, l.text.allSatisfy(\.isWhitespace) { r.removeLast() }
        if let l = r.last { r[r.count - 1].text = String(l.text.reversed().drop(while: \.isWhitespace).reversed()) }
        return r
    }

    // {\i1} / {\an8} / {\pos(x,y)} blocks and <i> / <font color> tags. Some SRT files use both.
    static func markup(_ s: String, base: SubRun, play: CGSize, fontSize: Double) -> ([SubRun], Int?, CGPoint?) {
        var runs: [SubRun] = [], cur = base, align: Int?, pos: CGPoint?, drawing = false
        var colors: [UInt32?] = []
        func add(_ t: String) {
            if drawing || t.isEmpty { return }
            if let l = runs.last { var x = l; x.text = cur.text; if x == cur { runs[runs.count - 1].text += t; return } }
            var n = cur; n.text = t; runs.append(n)
        }
        let c = Array(s)
        var i = 0, buf = ""
        func flush() { add(buf); buf = "" }
        while i < c.count {
            if c[i] == "{", let e = c[i...].firstIndex(of: "}"), i + 1 < e, c[(i + 1)..<e].contains("\\") {
                flush()
                for raw in splitTags(String(c[(i + 1)..<e])) {
                    let t = raw.trimmingCharacters(in: .whitespaces)
                    func num(_ p: String) -> Double? { t.hasPrefix(p) ? Double(t.dropFirst(p.count)) : nil }
                    if let v = num("an") { align = Int(v) }
                    else if t.hasPrefix("pos(") || t.hasPrefix("move(") {
                        let n = t.drop(while: { $0 != "(" }).dropFirst().prefix(while: { $0 != ")" }).split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
                        if n.count >= 2 { pos = CGPoint(x: n[0] / play.width, y: n[1] / play.height) }
                    }
                    else if let v = num("i") { cur.italic = v != 0 }
                    else if let v = num("b") { cur.bold = v != 0 }
                    else if let v = num("u") { cur.underline = v != 0 }
                    else if let v = num("fs"), fontSize > 0 { cur.scale = min(3, max(0.3, v / fontSize)) }
                    else if let v = num("a") { align = legacyAlign(Int(v)) }
                    else if let v = num("p") { drawing = v > 0 }
                    else if t.hasPrefix("c&") { cur.color = color(String(t.dropFirst(1))) }
                    else if t.hasPrefix("1c&") { cur.color = color(String(t.dropFirst(2))) }
                    else if t == "c" || t == "1c" { cur.color = base.color }
                    else if t == "r" { cur = base }
                }
                i = e + 1; continue
            }
            if c[i] == "<", let e = c[i...].firstIndex(of: ">"), i + 1 < e, c[i + 1].isLetter || c[i + 1] == "/" {
                let tag = String(c[(i + 1)..<e]).lowercased()
                flush()
                switch tag {
                case "i": cur.italic = true
                case "/i": cur.italic = base.italic
                case "b": cur.bold = true
                case "/b": cur.bold = base.bold
                case "u": cur.underline = true
                case "/u": cur.underline = base.underline
                case "/font": cur.color = colors.popLast() ?? base.color
                default:
                    if tag.hasPrefix("font") {
                        colors.append(cur.color)
                        if let r = tag.range(of: "color=") {
                            let v = tag[r.upperBound...].trimmingCharacters(in: CharacterSet(charactersIn: "\"' ")).prefix(while: { $0 != "\"" && $0 != "'" && $0 != " " })
                            let named: [String: UInt32] = ["yellow": 0xFFFF00, "red": 0xFF0000, "green": 0x00FF00, "blue": 0x0000FF, "cyan": 0x00FFFF, "white": 0xFFFFFF]
                            if let x = v.hasPrefix("#") ? UInt32(v.dropFirst(), radix: 16) : named[String(v)] { cur.color = x == 0xFFFFFF ? nil : x }
                        }
                    }
                }
                i = e + 1; continue
            }
            if c[i] == "\\", i + 1 < c.count, "Nnh".contains(c[i + 1]) { buf.append(c[i + 1] == "h" ? "\u{00A0}" : "\n"); i += 2; continue }
            if c[i] == "&", let e = c[i...].prefix(7).firstIndex(of: ";"), let v = ["amp": "&", "lt": "<", "gt": ">", "nbsp": "\u{00A0}", "lrm": "\u{200E}", "rlm": "\u{200F}", "quot": "\""][String(c[(i + 1)..<e])] { buf += v; i = e + 1; continue }
            buf.append(c[i]); i += 1
        }
        flush()
        return (runs, align.map { min(9, max(1, $0)) }, pos)
    }

    // "\i1\t(0,100,\fs20)\b1" -> ["i1", "t(0,100,\fs20)", "b1"]: tags inside an animation aren't applied.
    private static func splitTags(_ s: String) -> [String] {
        var out: [String] = [], cur = "", depth = 0
        for ch in s {
            if ch == "(" { depth += 1 } else if ch == ")" { depth -= 1 }
            if ch == "\\", depth <= 0 { if !cur.isEmpty { out.append(cur) }; cur = "" } else { cur.append(ch) }
        }
        if !cur.isEmpty { out.append(cur) }
        return out
    }
}

// MARK: - Blu-ray pictures

// PGS (.sup): each display set gives the picture's objects (run-length coded,
// 8-bit palette) and where they go. Pictures stay compressed until shown.
enum PGS {
    struct Object { let w: Int, h: Int, x: Int, y: Int; let rle: [UInt8] }
    struct Picture { let size: CGSize; let objects: [Object]; let palette: [UInt32] }   // palette: RGBA, premultiplied

    static func parse(_ data: Data) -> [SubCue] {
        let d = [UInt8](data)
        var i = 0
        func u16(_ p: Int) -> Int { Int(d[p]) << 8 | Int(d[p + 1]) }
        var palettes: [Int: [UInt32]] = [:], objects: [Int: (Int, Int, [UInt8])] = [:]
        struct Comp { var time = 0.0, w = 0, h = 0, palette = 0; var refs: [(Int, Int, Int)] = [] }
        var comp: Comp?
        var out: [SubCue] = []
        while i + 13 <= d.count {
            guard d[i] == 0x50, d[i + 1] == 0x47 else { i += 1; continue }
            let pts = Double(u16(i + 2) << 16 | u16(i + 4)) / 90000, type = d[i + 10], len = u16(i + 11), p = i + 13, e = p + len
            if e > d.count { break }
            i = e
            switch type {
            case 0x16 where len >= 11:
                if d[p + 7] == 0x80 { palettes = [:]; objects = [:] }   // new epoch
                var c = Comp(time: pts, w: u16(p), h: u16(p + 2), palette: Int(d[p + 9]))
                var q = p + 11
                for _ in 0..<Int(d[p + 10]) where q + 8 <= e {
                    c.refs.append((u16(q), u16(q + 4), u16(q + 6)))
                    q += d[q + 3] & 0x80 != 0 ? 16 : 8
                }
                comp = c
                // Whatever was showing ends here.
                if let l = out.indices.last, out[l].end == .infinity { out[l].end = pts }
            case 0x14 where len >= 2:
                var pal = palettes[Int(d[p])] ?? [UInt32](repeating: 0, count: 256)
                for q in stride(from: p + 2, to: e - 4, by: 5) { pal[Int(d[q])] = rgba(Double(d[q + 1]), Double(d[q + 2]), Double(d[q + 3]), Double(d[q + 4])) }
                palettes[Int(d[p])] = pal
            case 0x15 where len >= 4:
                let id = u16(p)
                if d[p + 3] & 0x80 != 0 { if len >= 11 { objects[id] = (u16(p + 7), u16(p + 9), Array(d[(p + 11)..<e])) } }
                else if var o = objects[id] { o.2 += d[(p + 4)..<e]; objects[id] = o }
            case 0x80:
                guard let c = comp, !c.refs.isEmpty, c.w > 0, c.h > 0 else { comp = nil; continue }
                let obs = c.refs.compactMap { r in objects[r.0].map { Object(w: $0.0, h: $0.1, x: r.1, y: r.2, rle: $0.2) } }
                if !obs.isEmpty { out.append(SubCue(start: c.time, end: .infinity, body: .picture(Picture(size: CGSize(width: c.w, height: c.h), objects: obs, palette: palettes[c.palette] ?? [])))) }
                comp = nil
            default: break
            }
        }
        // The last one of a file (or of a file still being written).
        if let l = out.indices.last, out[l].end == .infinity { out[l].end = out[l].start + 5 }
        return out
    }

    private static func rgba(_ y: Double, _ cr: Double, _ cb: Double, _ a: Double) -> UInt32 {
        let l = 1.164 * (y - 16), al = a / 255
        func b(_ v: Double) -> UInt32 { UInt32(min(255, max(0, v)) * al + 0.5) }
        return b(l + 1.793 * (cr - 128)) | b(l - 0.213 * (cb - 128) - 0.533 * (cr - 128)) << 8 | b(l + 2.112 * (cb - 128)) << 16 | UInt32(a) << 24
    }

    static func image(_ o: Object, _ palette: [UInt32]) -> CGImage? {
        guard o.w > 0, o.h > 0, o.w <= 8192, o.h <= 8192, palette.count == 256 else { return nil }
        var px = [UInt32](repeating: 0, count: o.w * o.h)
        let r = o.rle
        var i = 0, x = 0, y = 0
        while i < r.count, y < o.h {
            var color = 0, n = 1
            if r[i] != 0 { color = Int(r[i]); i += 1 } else {
                guard i + 1 < r.count else { break }
                let f = Int(r[i + 1]); i += 2
                if f == 0 { x = 0; y += 1; continue }
                n = f & 0x3F
                if f & 0x40 != 0 { guard i < r.count else { break }; n = n << 8 | Int(r[i]); i += 1 }
                if f & 0x80 != 0 { guard i < r.count else { break }; color = Int(r[i]); i += 1 }
            }
            let end = min(o.w, x + n)
            if x < end { for k in x..<end { px[y * o.w + k] = palette[color] } }
            x = end
        }
        let data = px.withUnsafeBytes { Data($0) }
        guard let prov = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(width: o.w, height: o.h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: o.w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: prov, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

// MARK: - Drawing

// Shows the cues due at a time over the picture, at SDR brightness.
final class SubtitleView: NSView {
    var cues: [SubCue] = [] { didSet { longest = cues.map { $0.end - $0.start }.max() ?? 0; shown = []; update(force: true) } }
    var videoRect = CGRect.zero { didSet { if videoRect != oldValue { needsDisplay = true } } }
    var lift: CGFloat = 0 { didSet { if lift != oldValue { needsDisplay = true } } }     // room for the controls
    var settings = Settings() { didSet { needsDisplay = true } }
    private(set) var time = 0.0
    private(set) var shown: [Int] = []
    private var longest = 0.0
    private var images: [Int: [(CGImage, CGRect)]] = [:]   // decoded pictures of the shown cues

    override var isFlipped: Bool { true }
    override func hitTest(_ p: NSPoint) -> NSView? { nil }
    override var isOpaque: Bool { false }

    func show(at t: Double) { time = t; update(force: false) }

    private func update(force: Bool) {
        // Cues are sorted by start: look back only as far as the longest one lasts.
        var lo = 0, hi = cues.count
        while lo < hi { let m = (lo + hi) / 2; if cues[m].start <= time { lo = m + 1 } else { hi = m } }
        var now: [Int] = []
        var i = lo - 1
        while i >= 0, cues[i].start > time - longest - 0.001 { if cues[i].end > time { now.append(i) }; i -= 1 }
        now.reverse()
        guard force || now != shown else { return }
        shown = now
        images = [:]
        for k in now {
            if case .picture(let p) = cues[k].body {
                images[k] = p.objects.compactMap { o in PGS.image(o, p.palette).map { ($0, CGRect(x: CGFloat(o.x) / p.size.width, y: CGFloat(o.y) / p.size.height, width: CGFloat(o.w) / p.size.width, height: CGFloat(o.h) / p.size.height)) } }
            }
        }
        needsDisplay = true
    }

    private func attributed(_ runs: [SubRun], size: CGFloat, align: NSTextAlignment, outline: Bool) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let para = NSMutableParagraphStyle(); para.alignment = align
        let bright = CGFloat(settings.subBrightness / 100)
        for r in runs {
            let fs = size * r.scale
            var f = NSFont.systemFont(ofSize: fs, weight: r.bold ? .heavy : .semibold)
            if r.italic { f = NSFontManager.shared.convert(f, toHaveTrait: .italicFontMask) }
            let c = r.color ?? 0xFFFFFF
            var a: [NSAttributedString.Key: Any] = [.font: f, .paragraphStyle: para]
            if outline {
                a[.strokeWidth] = 14.0; a[.strokeColor] = NSColor.black   // % of the font size, centred on the letter's edge
            } else {
                a[.foregroundColor] = NSColor(srgbRed: CGFloat(c >> 16 & 255) / 255 * bright, green: CGFloat(c >> 8 & 255) / 255 * bright, blue: CGFloat(c & 255) / 255 * bright, alpha: 1)
                if r.underline { a[.underlineStyle] = NSUnderlineStyle.single.rawValue }
            }
            out.append(NSAttributedString(string: r.text, attributes: a))
        }
        return out
    }

    override func draw(_ dirty: NSRect) {
        guard !shown.isEmpty, videoRect.width > 0, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let area = videoRect.intersection(bounds)   // zoomed in, the picture is larger than the window
        guard !area.isEmpty else { return }
        let size = max(12, min(area.height, area.width * 0.62) * 0.052) * CGFloat(settings.subSize / 100)
        let bottom = min(area.maxY - area.height * CGFloat(settings.subPosition / 100), bounds.maxY - lift)
        var used: [Int: CGFloat] = [:]   // lines at the same place stack up
        for i in shown {
            let cue = cues[i]
            switch cue.body {
            case .picture:
                let up = max(0, lift - (bounds.maxY - area.maxY) - area.height * 0.04)
                for (img, r) in images[i] ?? [] {
                    let t = CGRect(x: videoRect.minX + r.minX * videoRect.width, y: videoRect.minY + r.minY * videoRect.height - (r.midY > 0.5 ? up : 0), width: r.width * videoRect.width, height: r.height * videoRect.height)
                    ctx.saveGState()
                    ctx.setAlpha(CGFloat(settings.subBrightness / 100))
                    ctx.interpolationQuality = .high
                    ctx.translateBy(x: t.minX, y: t.maxY); ctx.scaleBy(x: 1, y: -1)
                    ctx.draw(img, in: CGRect(origin: .zero, size: t.size))
                    ctx.restoreGState()
                }
            case .text(let runs):
                let col = (cue.align - 1) % 3, row = (cue.align - 1) / 3
                let al: NSTextAlignment = [.left, .center, .right][col]
                let fill = attributed(runs, size: size, align: al, outline: false)
                let box = fill.boundingRect(with: NSSize(width: area.width * 0.9, height: 10000), options: [.usesLineFragmentOrigin, .usesFontLeading])
                let w = ceil(box.width) + 2, h = ceil(box.height)
                var x = [area.minX + area.width * 0.05, area.midX - w / 2, area.maxX - area.width * 0.05 - w][col], y: CGFloat
                if let p = cue.pos {
                    let px = videoRect.minX + p.x * videoRect.width, py = videoRect.minY + p.y * videoRect.height
                    x = [px, px - w / 2, px - w][col]; y = [py - h, py - h / 2, py][row]
                    x = min(max(x, 0), max(0, bounds.width - w)); y = min(max(y, 0), max(0, bounds.height - h))
                } else {
                    let off = used[row * 3 + col] ?? 0
                    y = row == 0 ? bottom - h - off : row == 2 ? area.minY + area.height * 0.05 + off : area.midY - h / 2 + off
                    used[row * 3 + col] = off + h + size * 0.15
                }
                let r = CGRect(x: x, y: y, width: w, height: h)
                if settings.subStyle == "box" {
                    NSColor(white: 0, alpha: 0.65).setFill()
                    NSBezierPath(roundedRect: r.insetBy(dx: -size * 0.35, dy: -size * 0.12), xRadius: size * 0.2, yRadius: size * 0.2).fill()
                } else {
                    ctx.saveGState()
                    ctx.setLineJoin(.round)
                    ctx.setShadow(offset: CGSize(width: 0, height: -size * 0.04), blur: size * 0.12, color: NSColor(white: 0, alpha: 0.8).cgColor)
                    attributed(runs, size: size, align: al, outline: true).draw(with: r, options: [.usesLineFragmentOrigin, .usesFontLeading])
                    ctx.restoreGState()
                }
                fill.draw(with: r, options: [.usesLineFragmentOrigin, .usesFontLeading])
            }
        }
    }
}
