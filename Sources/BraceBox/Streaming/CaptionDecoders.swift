import Foundation

/// A cue decoded from media: subtitle samples (WebVTT or TTML in fMP4), a WebVTT or TTML segment,
/// or CEA-608 captions carried in the video. Times are on the media timeline, in seconds.
struct MediaCue: Equatable {
    var start: Double
    var end: Double
    var text: String
    var row: Int? = nil          // CEA-608 row, 0…14, of the first line
    var settings: String? = nil  // WebVTT cue settings as written
    var channel: String? = nil   // CC1…CC4
}

enum CaptionExtract {
    struct Found {
        var cues: [MediaCue] = []
        var format = ""                    // WebVTT in fMP4, TTML in fMP4, CEA-608, WebVTT…
        var notes: [String] = []
        var cea708Packets = 0
        var timestampMap: String?          // X-TIMESTAMP-MAP, as written
        var trackID: Int?
    }

    // MARK: fMP4

    /// Text tracks' cues and the video tracks' CEA-608 captions in a parsed fMP4 segment.
    static func fromMP4(_ m: MP4Info, bytes d: [UInt8]) -> [Found] {
        var out: [Found] = []
        for t in m.tracks {
            let frags = m.fragments.filter { $0.track == t.id }
            guard !frags.isEmpty else { continue }
            let ts = Double(t.timescale ?? 1)
            let samples = frags.flatMap { m.samples(of: $0, dataCount: d.count) }
            guard !samples.isEmpty else { continue }
            let entry = t.originalFormat ?? t.entry
            if entry == "wvtt" {
                var f = Found(format: "WebVTT in fMP4", trackID: t.id)
                for s in samples { f.cues += wvttSample(d, s.range, start: Double(Int64(s.time) + Int64(s.cto)) / ts, duration: Double(s.duration) / ts) }
                out.append(f)
            } else if entry == "stpp" {
                var f = Found(format: "TTML in fMP4", trackID: t.id)
                for s in samples {
                    let start = Double(Int64(s.time) + Int64(s.cto)) / ts, dur = Double(s.duration) / ts
                    let doc = String(decoding: d[s.range], as: UTF8.self)
                    var cues = ttml(doc)
                    // ISO/IEC 14496-30 puts TTML times on the track timeline; some packagers write
                    // them relative to the sample. Whichever fits the sample.
                    if !cues.isEmpty, !cues.allSatisfy({ $0.start >= start - 1 && $0.start <= start + dur + 1 }),
                       cues.allSatisfy({ $0.start >= -0.01 && $0.start <= dur + 1 }) {
                        cues = cues.map { var c = $0; c.start += start; c.end += start; return c }
                        if !f.notes.contains(where: { $0.hasPrefix("TTML times") }) { f.notes.append("TTML times are relative to each sample") }
                    }
                    f.cues += cues.map { var c = $0; c.start = max(c.start, start); c.end = min(c.end, start + dur); return c }.filter { $0.end > $0.start }
                }
                out.append(f)
            } else if t.kind == .video, t.config != nil, t.scheme == nil {
                var dec = CEA608()
                let fed = feed608(m, track: t, bytes: d, into: &dec)
                dec.finish(time: fed.end ?? 0)
                if !dec.cues.isEmpty || fed.dtvcc > 0 || dec.sawData {
                    var f = Found(cues: dec.cues, format: "CEA-608 in the video", cea708Packets: fed.dtvcc, trackID: t.id)
                    if fed.dtvcc > 0 { f.notes.append("\(fed.dtvcc) CEA-708 packets (DTVCC) too; BraceBox reads the 608 part") }
                    out.append(f)
                }
            }
        }
        return out
    }

    /// Feeds one video track's caption data, in presentation order, to a 608 decoder that may have
    /// been fed the segments before. Returns the CEA-708 packet count and where the samples end.
    @discardableResult
    static func feed608(_ m: MP4Info, track t: MP4Info.Track? = nil, bytes d: [UInt8], into dec: inout CEA608) -> (dtvcc: Int, end: Double?) {
        guard let t = t ?? m.tracks.first(where: { $0.kind == .video && $0.config != nil }), let cfg = t.config else { return (0, nil) }
        let ts = Double(t.timescale ?? 1)
        let samples = m.fragments.filter { $0.track == t.id }.flatMap { m.samples(of: $0, dataCount: d.count) }
        let isHEVC = cfg.type == "hvcC"
        let lengthSize = isHEVC ? (cfg.bytes.count > 21 ? Int(cfg.bytes[21] & 3) + 1 : 4) : (cfg.bytes.count > 4 ? Int(cfg.bytes[4] & 3) + 1 : 4)
        var dtvcc = 0
        let ordered = samples.sorted { Int64($0.time) + Int64($0.cto) < Int64($1.time) + Int64($1.cto) }
        for s in ordered {
            let time = Double(Int64(s.time) + Int64(s.cto)) / ts
            for nal in lengthPrefixed(d, s.range, lengthSize) {
                guard let triples = ccData(nal, hevc: isHEVC) else { continue }
                for c in triples { if c.type >= 2 { dtvcc += 1 } else { dec.feed(field: Int(c.type), c.b1, c.b2, time: time) } }
            }
        }
        return (dtvcc, ordered.last.map { Double(Int64($0.time) + Int64($0.cto) + Int64($0.duration)) / ts })
    }

    /// One wvtt sample: vttc boxes (payl text, sttg settings, iden id) are cues; vtte means none.
    static func wvttSample(_ d: [UInt8], _ range: Range<Int>, start: Double, duration: Double) -> [MediaCue] {
        var cues: [MediaCue] = []
        var p = range.lowerBound
        while p + 8 <= range.upperBound {
            var r = ByteReader(d, p, range.upperBound)
            guard let size = r.u32().map(Int.init), size >= 8, let type = r.fourCC(), p + size <= range.upperBound else { break }
            if type == "vttc" {
                var text = "", settings: String?
                var q = p + 8
                while q + 8 <= p + size {
                    var rr = ByteReader(d, q, p + size)
                    guard let bs = rr.u32().map(Int.init), bs >= 8, let bt = rr.fourCC(), q + bs <= p + size else { break }
                    let body = String(decoding: d[(q + 8)..<(q + bs)], as: UTF8.self)
                    if bt == "payl" { text = body } else if bt == "sttg" { settings = body }
                    q += bs
                }
                cues.append(MediaCue(start: start, end: start + duration, text: text, settings: settings))
            }
            p += size
        }
        return cues
    }

    // MARK: Text segments

    /// A WebVTT or TTML document: a sidecar file, an HLS subtitle segment, or a DASH text segment.
    static func fromText(_ s: String) -> Found? {
        let t = s.hasPrefix("\u{FEFF}") ? String(s.dropFirst()) : s
        if t.hasPrefix("WEBVTT") {
            var f = Found(format: "WebVTT")
            var problems: [StreamProblem] = [], meta: [String: String] = [:]
            f.cues = SubtitleAnalyzer.cues(t as NSString, syntax: .webvtt, problems: &problems, meta: &meta).map {
                MediaCue(start: $0.start, end: $0.end, text: $0.text, settings: $0.settings.isEmpty ? nil : $0.settings.map { "\($0.key):\($0.value)" }.sorted().joined(separator: " "))
            }
            for line in t.split(separator: "\n", maxSplits: 12).prefix(12) where line.hasPrefix("X-TIMESTAMP-MAP") {
                f.timestampMap = line.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return f
        }
        let head = t.prefix(400)
        if head.contains("<tt") || head.contains("<?xml") && t.contains("<tt") {
            return Found(cues: ttml(t), format: "TTML")
        }
        return nil
    }

    /// The seconds X-TIMESTAMP-MAP adds to a WebVTT segment's cue times: MPEGTS/90000 − LOCAL.
    static func timestampOffset(_ map: String) -> Double? {
        var mpegts: Double?, local: Double?
        for part in map.replacingOccurrences(of: "X-TIMESTAMP-MAP=", with: "").split(separator: ",") {
            let kv = part.split(separator: ":", maxSplits: 1).map { String($0).trimmingCharacters(in: .whitespaces) }
            guard kv.count == 2 else { continue }
            if kv[0] == "MPEGTS" { mpegts = Double(kv[1]).map { $0 / 90_000 } }
            if kv[0] == "LOCAL" { local = StreamKit.timestamp(kv[1]) }
        }
        guard let m = mpegts else { return nil }
        return m - (local ?? 0)
    }

    static func ttml(_ doc: String) -> [MediaCue] {
        var problems: [StreamProblem] = [], meta: [String: String] = [:]
        return SubtitleAnalyzer.cues(doc as NSString, syntax: .ttml, problems: &problems, meta: &meta).map {
            MediaCue(start: $0.start, end: $0.end, text: plain($0.text))
        }
    }

    /// Cue text without markup: line breaks kept, tags dropped, entities decoded.
    static func plain(_ s: String) -> String {
        var t = s.replacingOccurrences(of: #"<br\s*/?>"#, with: "\n", options: .regularExpression)
        t = t.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
        for (e, c) in [("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&apos;", "'"), ("&nbsp;", "\u{00A0}"), ("&amp;", "&")] { t = t.replacingOccurrences(of: e, with: c) }
        return t.split(separator: "\n", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: MPEG-TS

    /// CEA-608 from the SEI of an MPEG-TS segment's H.264 or HEVC stream.
    static func fromTS(_ d: [UInt8]) -> Found? {
        let info = TSInfo.parse(d)
        guard let video = info.streams.values.first(where: { $0.type == 0x1B || $0.type == 0x24 }) else { return nil }
        let hevc = video.type == 0x24
        var dec = CEA608()
        var dtvcc = 0
        let pes = TSPES.collect(d, pid: video.pid, packetSize: info.packetSize)
        let ordered = pes.sorted { ($0.pts ?? 0) < ($1.pts ?? 0) }
        for p in ordered {
            let time = Double(p.pts ?? 0) / 90_000
            for nal in annexB(p.payload) {
                guard let triples = ccData(nal, hevc: hevc) else { continue }
                for c in triples { if c.type >= 2 { dtvcc += 1 } else { dec.feed(field: Int(c.type), c.b1, c.b2, time: time) } }
            }
        }
        let last = ordered.last.flatMap(\.pts).map { Double($0) / 90_000 + 1.0 / 30 } ?? 0
        dec.finish(time: last)
        guard !dec.cues.isEmpty || dtvcc > 0 || dec.sawData else { return nil }
        var f = Found(cues: dec.cues, format: "CEA-608 in the video", cea708Packets: dtvcc)
        if dtvcc > 0 { f.notes.append("\(dtvcc) CEA-708 packets (DTVCC) too; BraceBox reads the 608 part") }
        return f
    }

    // MARK: NAL units and SEI

    static func lengthPrefixed(_ d: [UInt8], _ range: Range<Int>, _ n: Int) -> [ArraySlice<UInt8>] {
        var out: [ArraySlice<UInt8>] = []
        var p = range.lowerBound
        while p + n <= range.upperBound {
            var len = 0
            for i in 0..<n { len = len << 8 | Int(d[p + i]) }
            p += n
            guard len > 0, p + len <= range.upperBound else { break }
            out.append(d[p..<(p + len)])
            p += len
        }
        return out
    }

    static func annexB(_ d: [UInt8]) -> [ArraySlice<UInt8>] {
        var starts: [Int] = []
        var i = 0
        while i + 3 <= d.count {
            if d[i] == 0, d[i + 1] == 0, d[i + 2] == 1 { starts.append(i + 3); i += 3 } else { i += 1 }
        }
        var out: [ArraySlice<UInt8>] = []
        for (k, s) in starts.enumerated() {
            var e = k + 1 < starts.count ? starts[k + 1] - 3 : d.count
            while e > s && d[e - 1] == 0 { e -= 1 }   // the zero of a 4-byte start code
            if e > s { out.append(d[s..<e]) }
        }
        return out
    }

    /// The cc_data triples of an SEI NAL unit's ATSC A/53 user data (GA94), or nil if it has none.
    static func ccData(_ nal: ArraySlice<UInt8>, hevc: Bool) -> [(type: UInt8, b1: UInt8, b2: UInt8)]? {
        guard let h = nal.first else { return nil }
        let headerLen: Int
        if hevc { guard (h >> 1) & 0x3F == 39, nal.count > 2 else { return nil }; headerLen = 2 }
        else { guard h & 0x1F == 6, nal.count > 1 else { return nil }; headerLen = 1 }
        let rbsp = unescape(nal.dropFirst(headerLen))
        var out: [(UInt8, UInt8, UInt8)] = []
        var i = 0
        var found = false
        while i < rbsp.count {
            var type = 0, size = 0
            while i < rbsp.count && rbsp[i] == 0xFF { type += 255; i += 1 }
            guard i < rbsp.count else { break }
            type += Int(rbsp[i]); i += 1
            while i < rbsp.count && rbsp[i] == 0xFF { size += 255; i += 1 }
            guard i < rbsp.count else { break }
            size += Int(rbsp[i]); i += 1
            guard i + size <= rbsp.count else { break }
            if type == 4, size >= 10, rbsp[i] == 0xB5 {
                let p = i + 1
                let provider = Int(rbsp[p]) << 8 | Int(rbsp[p + 1])
                let id = String(decoding: rbsp[(p + 2)..<(p + 6)], as: UTF8.self)
                if provider == 0x31, id == "GA94", rbsp[p + 6] == 0x03 {
                    let flags = rbsp[p + 7]
                    let count = Int(flags & 0x1F)
                    var q = p + 9
                    found = true
                    for _ in 0..<count where q + 3 <= i + size {
                        let b = rbsp[q]
                        if b & 0x04 != 0 { out.append((b & 0x03, rbsp[q + 1], rbsp[q + 2])) }   // cc_valid
                        q += 3
                    }
                }
            }
            i += size
            if i < rbsp.count && rbsp[i] == 0x80 && i == rbsp.count - 1 { break }
        }
        return found ? out : nil
    }

    /// Removes emulation-prevention bytes (00 00 03 → 00 00).
    static func unescape(_ s: ArraySlice<UInt8>) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(s.count)
        var zeros = 0
        for b in s {
            if zeros >= 2 && b == 3 { zeros = 0; continue }
            out.append(b)
            zeros = b == 0 ? zeros + 1 : 0
        }
        return out
    }
}

/// PES packets of one PID in an MPEG-TS segment, with their PTS.
enum TSPES {
    struct Packet { var pts: UInt64?; var dts: UInt64?; var payload: [UInt8] }

    static func collect(_ d: [UInt8], pid want: Int, packetSize: Int = 188) -> [Packet] {
        var out: [Packet] = []
        var cur: [UInt8]?
        var p = packetSize == 192 ? 4 : 0
        func finish() {
            guard let b = cur, b.count >= 9, b[0] == 0, b[1] == 0, b[2] == 1 else { return }
            let flags = b[7], hlen = Int(b[8])
            guard 9 + hlen <= b.count else { return }
            func ts(_ o: Int) -> UInt64? {
                guard o + 5 <= b.count else { return nil }
                return UInt64(b[o] & 0x0E) << 29 | UInt64(b[o + 1]) << 22 | UInt64(b[o + 2] & 0xFE) << 14 | UInt64(b[o + 3]) << 7 | UInt64(b[o + 4]) >> 1
            }
            let pts = flags & 0x80 != 0 ? ts(9) : nil
            let dts = flags & 0x40 != 0 ? ts(14) : pts
            out.append(Packet(pts: pts, dts: dts, payload: Array(b[(9 + hlen)...])))
        }
        while p + 188 <= d.count {
            if d[p] != 0x47 { p += 1; continue }
            let pusi = d[p + 1] & 0x40 != 0
            let pid = Int(d[p + 1] & 0x1F) << 8 | Int(d[p + 2])
            let afc = (d[p + 3] >> 4) & 3
            if pid == want, afc & 1 != 0 {
                var s = p + 4
                if afc & 2 != 0 { s += 1 + Int(d[p + 4]) }
                if s < p + 188 {
                    if pusi { finish(); cur = Array(d[s..<(p + 188)]) } else { cur? += d[s..<(p + 188)] }
                }
            }
            p += packetSize
        }
        finish()
        return out
    }
}

/// A CEA-608 decoder: the four data channels (CC1, CC2 on field 1; CC3, CC4 on field 2), pop-on,
/// roll-up and paint-on captions, PACs, mid-row codes and the special and extended characters.
/// Each change of what's on screen becomes a cue.
struct CEA608 {
    private struct Screen {
        var rows = [[Character]](repeating: [], count: 15)
        mutating func put(_ c: Character, _ r: Int, _ col: Int) {
            guard (0..<15).contains(r), (0..<32).contains(col) else { return }
            while rows[r].count <= col { rows[r].append(" ") }
            rows[r][col] = c
        }
        var text: String {
            rows.map { String($0).replacingOccurrences(of: "\u{00A0}", with: " ").trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: "\n")
        }
        var firstRow: Int? { rows.firstIndex { !String($0).trimmingCharacters(in: .whitespaces).isEmpty } }
        mutating func clear() { rows = [[Character]](repeating: [], count: 15) }
    }
    private enum Mode { case none, popOn, rollUp(Int), paintOn, text }
    private struct Channel {
        var mode = Mode.none
        var shown = Screen(), hidden = Screen()
        var row = 14, col = 0
        var open: (start: Double, text: String, row: Int?)?
    }

    private var ch = [Channel](repeating: Channel(), count: 4)
    private var active = [0, 2]                         // per field
    private var lastControl: [(UInt8, UInt8)?] = [nil, nil]
    private(set) var cues: [MediaCue] = []
    private(set) var sawData = false

    mutating func feed(field f: Int, _ a0: UInt8, _ b0: UInt8, time: Double) {
        guard f == 0 || f == 1 else { return }
        let a = a0 & 0x7F, b = b0 & 0x7F
        if a == 0 && b == 0 { return }
        sawData = true
        if (0x10...0x1F).contains(a) {
            if let l = lastControl[f], l == (a, b) { lastControl[f] = nil; return }   // sent twice
            lastControl[f] = (a, b)
            let c = f * 2 + (a & 0x08 != 0 ? 1 : 0)
            active[f] = c
            let a1 = a & 0xF7
            if (a1 == 0x14 || a1 == 0x15) && (0x20...0x2F).contains(b) { control(c, b, time) }
            else if a1 == 0x17 && (0x21...0x23).contains(b) { ch[c].col = min(31, ch[c].col + Int(b - 0x20)) }
            else if a1 == 0x11 && (0x20...0x2F).contains(b) { put(c, " ", time) }                       // mid-row code
            else if a1 == 0x11 && (0x30...0x3F).contains(b) { put(c, Self.special[Int(b - 0x30)], time) }
            else if (a1 == 0x12 || a1 == 0x13) && (0x20...0x3F).contains(b) {
                ch[c].col = max(0, ch[c].col - 1)                                                       // replaces the fallback character
                put(c, (a1 == 0x12 ? Self.extended1 : Self.extended2)[Int(b - 0x20)], time)
            } else if (0x40...0x7F).contains(b) { pac(c, a1, b, time) }
            return
        }
        lastControl[f] = nil
        let c = active[f]
        if a >= 0x20 { put(c, Self.basic(a), time) }
        if b >= 0x20 { put(c, Self.basic(b), time) }
    }

    /// The cues finished since the last call.
    mutating func take() -> [MediaCue] { defer { cues = [] }; return cues }

    mutating func finish(time: Double) {
        for i in 0..<4 { close(i, time) }
        cues.sort { ($0.start, $0.channel ?? "") < ($1.start, $1.channel ?? "") }
    }

    private static func channelName(_ i: Int) -> String { "CC\(i + 1)" }

    private mutating func control(_ c: Int, _ b: UInt8, _ t: Double) {
        switch b {
        case 0x20: ch[c].mode = .popOn
        case 0x21:
            if ch[c].col > 0 {
                ch[c].col -= 1
                editScreen(c) { s, r, col in if col < s.rows[r].count { s.rows[r][col] = " " } }
                amend(c, t)
            }
        case 0x24: editScreen(c) { s, r, col in if col < s.rows[r].count { s.rows[r].removeSubrange(col...) } }; amend(c, t)
        case 0x25, 0x26, 0x27:
            let n = Int(b - 0x23)
            if case .rollUp = ch[c].mode {} else { ch[c].shown.clear(); ch[c].hidden.clear(); show(c, t); ch[c].row = 14 }
            ch[c].mode = .rollUp(n); ch[c].col = 0
        case 0x29: ch[c].mode = .paintOn
        case 0x2A, 0x2B: ch[c].mode = .text
        case 0x2C: ch[c].shown.clear(); show(c, t)
        case 0x2D:
            if case .rollUp(let n) = ch[c].mode {
                amend(c, t)
                let base = ch[c].row
                var s = Screen()
                for r in max(0, base - n + 1)...base where r - 1 >= 0 && r - 1 >= base - n + 1 { s.rows[r - 1] = ch[c].shown.rows[r] }
                ch[c].shown = s
                ch[c].col = 0
                show(c, t)
            }
        case 0x2E: ch[c].hidden.clear()
        case 0x2F:
            let shown = ch[c].shown
            ch[c].shown = ch[c].hidden
            ch[c].hidden = shown
            ch[c].mode = .popOn
            show(c, t)
        default: break
        }
    }

    private static let pacRows: [UInt8: (Int, Int)] = [0x11: (0, 1), 0x12: (2, 3), 0x15: (4, 5), 0x16: (6, 7), 0x17: (8, 9), 0x10: (10, 10), 0x13: (11, 12), 0x14: (13, 14)]

    private mutating func pac(_ c: Int, _ a1: UInt8, _ b: UInt8, _ t: Double) {
        guard let rows = Self.pacRows[a1] else { return }
        let row = b >= 0x60 ? rows.1 : rows.0
        let code = Int(b & 0x1F)
        let col = code >= 0x10 ? (code - 0x10) / 2 * 4 : 0
        if case .rollUp(let n) = ch[c].mode, row != ch[c].row {
            // The window moves to the new base row.
            var s = Screen()
            let delta = row - ch[c].row
            for r in 0..<15 where r + delta >= 0 && r + delta < 15 && r > ch[c].row - n && r <= ch[c].row { s.rows[r + delta] = ch[c].shown.rows[r] }
            ch[c].shown = s
            amend(c, t)
        }
        ch[c].row = row
        ch[c].col = col
    }

    private mutating func put(_ c: Int, _ char: Character, _ t: Double) {
        let (r, col) = (ch[c].row, ch[c].col)
        switch ch[c].mode {
        case .popOn: ch[c].hidden.put(char, r, col)
        case .rollUp, .paintOn: ch[c].shown.put(char, r, col); amend(c, t)
        case .none, .text: return
        }
        ch[c].col = min(31, col + 1)
    }

    private mutating func editScreen(_ c: Int, _ edit: (inout Screen, Int, Int) -> Void) {
        let (r, col) = (ch[c].row, ch[c].col)
        if case .popOn = ch[c].mode { edit(&ch[c].hidden, r, col) } else { edit(&ch[c].shown, r, col) }
    }

    /// What's on screen changed: the cue showing ends now and the new text starts.
    private mutating func show(_ c: Int, _ t: Double) {
        let text = ch[c].shown.text
        if ch[c].open?.text == text { return }
        close(c, t)
        ch[c].open = text.isEmpty ? nil : (t, text, ch[c].shown.firstRow)
    }

    /// The text showing grew (roll-up and paint-on write straight to the screen): same cue, more text.
    private mutating func amend(_ c: Int, _ t: Double) {
        let text = ch[c].shown.text
        if ch[c].open == nil { if !text.isEmpty { ch[c].open = (t, text, ch[c].shown.firstRow) } }
        else if text.isEmpty { close(c, t) }
        else { ch[c].open!.text = text; ch[c].open!.row = ch[c].shown.firstRow }
    }

    private mutating func close(_ c: Int, _ t: Double) {
        if let o = ch[c].open, !o.text.isEmpty {
            cues.append(MediaCue(start: o.start, end: max(t, o.start + 0.001), text: o.text, row: o.row, channel: Self.channelName(c)))
        }
        ch[c].open = nil
    }

    static func basic(_ b: UInt8) -> Character {
        switch b {
        case 0x27: return "’"
        case 0x2A: return "á"
        case 0x5C: return "é"
        case 0x5E: return "í"
        case 0x5F: return "ó"
        case 0x60: return "ú"
        case 0x7B: return "ç"
        case 0x7C: return "÷"
        case 0x7D: return "Ñ"
        case 0x7E: return "ñ"
        case 0x7F: return "█"
        default: return Character(UnicodeScalar(b))
        }
    }
    static let special: [Character] = Array("®°½¿™¢£♪à\u{00A0}èâêîôû")
    static let extended1: [Character] = Array("ÁÉÓÚÜü‘¡*'—©℠•“”ÀÂÇÈÊËëÎÏïÔÙùÛ«»")
    static let extended2: [Character] = Array("ÃãÍÌìÒòÕõ{}\\^_|~ÄäÖöß¥¤│ÅåØø┌┐└┘")

    // MARK: Encoding (for test fixtures)

    /// The byte pairs that put `lines` on screen as one pop-on caption on CC1 (control codes doubled,
    /// odd parity), then EOC; and an EDM pair to clear it.
    static func popOnPairs(_ lines: [String], row: Int = 13) -> [(UInt8, UInt8)] {
        func parity(_ b: UInt8) -> UInt8 { b.nonzeroBitCount % 2 == 0 ? b | 0x80 : b }
        func ctl(_ a: UInt8, _ b: UInt8) -> [(UInt8, UInt8)] { [(parity(a), parity(b)), (parity(a), parity(b))] }
        var out = ctl(0x14, 0x20) + ctl(0x14, 0x2E)
        let rowCodes: [(UInt8, UInt8)] = [(0x11, 0x40), (0x11, 0x60), (0x12, 0x40), (0x12, 0x60), (0x15, 0x40), (0x15, 0x60), (0x16, 0x40), (0x16, 0x60), (0x17, 0x40), (0x17, 0x60), (0x10, 0x40), (0x13, 0x40), (0x13, 0x60), (0x14, 0x40), (0x14, 0x60)]
        for (i, l) in lines.enumerated() {
            let pc = rowCodes[min(14, row - lines.count + 1 + i)]
            out += ctl(pc.0, pc.1)
            var bytes = Array(l.utf8.filter { $0 >= 0x20 && $0 < 0x7F })
            if bytes.count % 2 == 1 { bytes.append(0) }
            for k in stride(from: 0, to: bytes.count, by: 2) { out.append((parity(bytes[k]), parity(bytes[k + 1]))) }
        }
        return out + ctl(0x14, 0x2F)
    }
    static var clearPairs: [(UInt8, UInt8)] {
        func parity(_ b: UInt8) -> UInt8 { b.nonzeroBitCount % 2 == 0 ? b | 0x80 : b }
        return [(parity(0x14), parity(0x2C)), (parity(0x14), parity(0x2C))]
    }
}
