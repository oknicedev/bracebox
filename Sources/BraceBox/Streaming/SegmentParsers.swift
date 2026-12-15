import Foundation

/// Big-endian reads over a byte array, never trapping: a read past `end` returns nil.
struct ByteReader {
    let d: [UInt8]
    var p: Int
    let end: Int
    init(_ d: [UInt8], _ start: Int = 0, _ end: Int? = nil) { self.d = d; p = start; self.end = min(end ?? d.count, d.count) }
    var left: Int { max(0, end - p) }
    mutating func u8() -> UInt8? { guard p < end else { return nil }; defer { p += 1 }; return d[p] }
    mutating func u16() -> UInt16? { guard p + 2 <= end else { return nil }; defer { p += 2 }; return UInt16(d[p]) << 8 | UInt16(d[p + 1]) }
    mutating func u24() -> UInt32? { guard p + 3 <= end else { return nil }; defer { p += 3 }; return UInt32(d[p]) << 16 | UInt32(d[p + 1]) << 8 | UInt32(d[p + 2]) }
    mutating func u32() -> UInt32? {
        guard p + 4 <= end else { return nil }
        defer { p += 4 }
        return UInt32(d[p]) << 24 | UInt32(d[p + 1]) << 16 | UInt32(d[p + 2]) << 8 | UInt32(d[p + 3])
    }
    mutating func u64() -> UInt64? {
        guard let a = u32(), let b = u32() else { return nil }
        return UInt64(a) << 32 | UInt64(b)
    }
    mutating func bytes(_ n: Int) -> [UInt8]? { guard n >= 0, p + n <= end else { return nil }; defer { p += n }; return Array(d[p..<p + n]) }
    mutating func skip(_ n: Int) { p = min(end, p + max(0, n)) }
    mutating func fourCC() -> String? { bytes(4).map { String(decoding: $0.map { $0 >= 0x20 && $0 < 0x7F ? $0 : 0x3F }, as: UTF8.self) } }
    mutating func cString() -> String? {
        guard p < end else { return nil }
        var q = p
        while q < end && d[q] != 0 { q += 1 }
        defer { p = min(end, q + 1) }
        return String(decoding: d[p..<q], as: UTF8.self)
    }
}

// MARK: - ISO BMFF (fMP4, CMAF, MP4)

/// What an ISO BMFF segment (an init segment, a media segment/chunk, or a whole MP4) holds.
struct MP4Info {
    struct Box { var type: String; var offset: Int; var size: Int; var depth: Int; var detail: String }
    struct Track {
        var id = 0
        var handler = ""
        var entry = ""                 // sample entry 4cc (avc1, encv, mp4a…)
        var originalFormat: String?    // frma, for encrypted entries
        var codec: String?             // RFC 6381 codec string, from the decoder configuration
        var timescale: UInt32?
        var duration: UInt64?          // mdhd, in timescale units
        var width = 0, height = 0
        var language: String?
        var channels = 0, sampleRate = 0
        var scheme: String?            // cenc, cbcs…
        var config: (type: String, bytes: [UInt8])?   // avcC / hvcC, whole
        var defaultKID: String?
        var ivSize: Int?
        var kind: StreamKit.Media {
            switch handler {
            case "vide": return .video
            case "soun": return .audio
            case "text", "subt", "sbtl", "clcp": return .text
            default: return .other
            }
        }
    }
    struct Fragment {
        var track = 0
        var baseTime: UInt64?          // tfdt
        var samples = 0
        var ticks: UInt64 = 0          // summed sample durations
        var firstSync: Bool?
        var durationsKnown = true
        // Where the samples are (for reading them: text cues, captions, keyframes).
        var moofOffset = 0
        var baseDataOffset: Int?
        var defaultSize: UInt32?
        var defaultDuration: UInt32?
        var defaultFlags: UInt32?
        var runs: [Run] = []
    }
    struct Run { var dataOffset: Int32?; var samples: [Sample] }
    struct Sample { var duration: UInt32?; var size: UInt32?; var cto: Int32 = 0; var flags: UInt32? }
    /// A sample's timing (track timescale ticks) and bytes.
    struct SampleData { var time: UInt64; var duration: UInt32; var cto: Int32; var sync: Bool; var range: Range<Int> }
    struct Event { var scheme: String; var value: String; var timescale: UInt32; var time: UInt64?; var timeDelta: UInt32?; var duration: UInt32; var id: UInt32; var message: [UInt8]; var offset: Int }
    struct PSSH { var system: String; var kids: [String]; var dataSize: Int }

    var majorBrand: String?
    var brands: [String] = []
    var segmentBrands: [String] = []   // styp
    var boxes: [Box] = []
    var tracks: [Track] = []
    var fragments: [Fragment] = []
    var events: [Event] = []
    var pssh: [PSSH] = []
    var sequence: UInt32?
    var sidx: (timescale: UInt32, earliest: UInt64, durations: [UInt32], sap: [Bool])?
    var producerTime: Date?
    var mdatBytes = 0
    var hasMoov: Bool { boxes.contains { $0.type == "moov" } }
    var hasMoof: Bool { boxes.contains { $0.type == "moof" } }
    var errors: [String] = []
    var trex: [Int: (duration: UInt32, size: UInt32, flags: UInt32)] = [:]

    /// Every sample of a fragment: its decode time, duration, composition offset, whether it's a
    /// sync sample, and where its bytes are in the data that was parsed.
    func samples(of f: Fragment, dataCount: Int) -> [SampleData] {
        let defaults = trex[f.track]
        var out: [SampleData] = []
        var time = f.baseTime ?? 0
        var pos = f.baseDataOffset ?? f.moofOffset
        let base = pos
        for run in f.runs {
            if let o = run.dataOffset { pos = base + Int(o) }
            for s in run.samples {
                let size = Int(s.size ?? f.defaultSize ?? defaults?.size ?? 0)
                let dur = s.duration ?? f.defaultDuration ?? defaults?.duration ?? 0
                let flags = s.flags ?? f.defaultFlags ?? defaults?.flags ?? 0
                guard pos >= 0, pos + size <= dataCount else { return out }
                out.append(SampleData(time: time, duration: dur, cto: s.cto, sync: (flags >> 16) & 1 == 0, range: pos..<(pos + size)))
                pos += size
                time += UInt64(dur)
            }
        }
        return out
    }

    static func looksLike(_ d: [UInt8]) -> Bool {
        guard d.count >= 8 else { return false }
        let t = String(decoding: d[4..<8], as: UTF8.self)
        return ["ftyp", "styp", "moof", "moov", "sidx", "emsg", "prft", "free", "mdat", "skip"].contains(t)
    }

    /// Parses `d`; `initTracks` (from the init segment) supply timescales and defaults to a media segment.
    static func parse(_ d: [UInt8], initTracks: [Track] = [], initTrex: [Int: (duration: UInt32, size: UInt32, flags: UInt32)] = [:]) -> MP4Info {
        var info = MP4Info()
        info.trex = initTrex
        var state = State()
        walk(d, 0, d.count, depth: 0, &info, &state)
        if !initTracks.isEmpty && info.tracks.isEmpty { info.tracks = initTracks }
        return info
    }

    private struct State {
        var moofStart = 0
        var track = Track()
        var frag = Fragment()
        var tfhd: (duration: UInt32?, flags: UInt32?) = (nil, nil)
        var hevc: [UInt8]?, avc: [UInt8]?, av1: [UInt8]?, vp: [UInt8]?, aot: Int?, oti: UInt8?
    }

    private static let containers: Set<String> = ["moov", "trak", "mdia", "minf", "stbl", "mvex", "moof", "traf", "edts", "dinf", "sinf", "schi", "udta"]
    private static let visual: Set<String> = ["avc1", "avc3", "hvc1", "hev1", "dvh1", "dvhe", "dva1", "dvav", "av01", "vp08", "vp09", "encv", "mp4v"]
    private static let audio: Set<String> = ["mp4a", "enca", "ac-3", "ec-3", "ac-4", "Opus", "fLaC", "mp3 ", "alac", "dtsc", "dtsh", "dtsl"]

    private static func walk(_ d: [UInt8], _ start: Int, _ end: Int, depth: Int, _ info: inout MP4Info, _ st: inout State) {
        var p = start
        while p + 8 <= end {
            var r = ByteReader(d, p, end)
            guard var size = r.u32().map(Int.init), let type = r.fourCC() else { break }
            if size == 1 { size = Int(clamping: r.u64() ?? 0) } else if size == 0 { size = end - p }
            let header = r.p - p
            if size < header || p + size > end {
                info.errors.append("Box ‘\(type)’ at byte \(p) claims \(size) bytes but only \(end - p) are left (truncated or corrupt).")
                info.boxes.append(Box(type: type, offset: p, size: end - p, depth: depth, detail: "truncated"))
                break
            }
            let bodyStart = p + header, boxEnd = p + size
            let index = info.boxes.count
            info.boxes.append(Box(type: type, offset: p, size: size, depth: depth, detail: ""))
            var detail = ""
            if type == "trak" { st.track = Track(); st.avc = nil; st.hevc = nil; st.av1 = nil; st.vp = nil; st.aot = nil; st.oti = nil }
            if type == "moof" { st.moofStart = p }
            if type == "traf" { st.frag = Fragment(); st.frag.moofOffset = st.moofStart; st.tfhd = (nil, nil) }
            if containers.contains(type) {
                walk(d, bodyStart, boxEnd, depth: depth + 1, &info, &st)
            } else {
                detail = parseLeaf(type, d, bodyStart, boxEnd, depth: depth, &info, &st)
            }
            if type == "trak" { finishTrack(&st); info.tracks.append(st.track) }
            if type == "traf" { info.fragments.append(st.frag) }
            if type == "trak" {
                let t = st.track
                detail = "track \(t.id) · \(t.handler)" + (t.codec.map { " · " + $0 } ?? "")
            }
            info.boxes[index].detail = detail
            p = boxEnd
        }
    }

    private static func finishTrack(_ st: inout State) {
        let fmt = st.track.originalFormat ?? st.track.entry
        if let a = st.avc, a.count >= 4 {
            st.track.codec = String(format: "%@.%02X%02X%02X", fmt, a[1], a[2], a[3])
        } else if let h = st.hevc, h.count >= 13 {
            st.track.codec = hevcCodec(fmt, profileTierLevel: Array(h[1...12]))
        } else if let a = st.av1, a.count >= 3 {
            let profile = a[1] >> 5, level = a[1] & 0x1F, tier = a[2] >> 7
            let high = (a[2] >> 6) & 1, twelve = (a[2] >> 5) & 1
            let depth = twelve == 1 ? 12 : high == 1 ? 10 : 8
            st.track.codec = String(format: "av01.%d.%02d%@.%02d", profile, level, tier == 1 ? "H" : "M", depth)
        } else if let v = st.vp, v.count >= 7 {
            st.track.codec = String(format: "%@.%02d.%02d.%02d", fmt, v[4], v[5], v[6] >> 4)
        } else if fmt == "mp4a" {
            if let oti = st.oti, oti != 0x40 { st.track.codec = String(format: "mp4a.%02X", oti) }
            else { st.track.codec = "mp4a.40." + String(st.aot ?? 2) }
        } else if ["ac-3", "ec-3", "ac-4"].contains(fmt) {
            st.track.codec = fmt
        } else if fmt == "Opus" { st.track.codec = "opus" }
        else if fmt == "fLaC" { st.track.codec = "flac" }
        else if fmt == "wvtt" || fmt == "stpp" { st.track.codec = fmt }
        else if !fmt.isEmpty { st.track.codec = fmt }
    }

    /// `hvc1.1.6.L93.B0` from the 12 profile_tier_level bytes (ISO/IEC 14496-15 annex E).
    static func hevcCodec(_ fmt: String, profileTierLevel b: [UInt8]) -> String {
        guard b.count >= 12 else { return fmt }
        let space = ["", "A", "B", "C"][Int(b[0] >> 6)]
        let tier = (b[0] >> 5) & 1
        let profile = b[0] & 0x1F
        var compat = UInt32(b[1]) << 24 | UInt32(b[2]) << 16 | UInt32(b[3]) << 8 | UInt32(b[4])
        var rev: UInt32 = 0
        for _ in 0..<32 { rev = rev << 1 | (compat & 1); compat >>= 1 }
        var cons = Array(b[5...10])
        while let last = cons.last, last == 0 { cons.removeLast() }
        let level = b[11]
        var s = "\(fmt).\(space)\(profile).\(String(rev, radix: 16, uppercase: true)).\(tier == 1 ? "H" : "L")\(level)"
        for c in cons { s += String(format: ".%02X", c) }
        return s
    }

    // swiftlint:disable:next cyclomatic_complexity function_body_length
    private static func parseLeaf(_ type: String, _ d: [UInt8], _ s: Int, _ e: Int, depth: Int, _ info: inout MP4Info, _ st: inout State) -> String {
        var r = ByteReader(d, s, e)
        switch type {
        case "ftyp", "styp":
            guard let major = r.fourCC(), let minor = r.u32() else { return "" }
            var compat: [String] = []
            while r.left >= 4, let b = r.fourCC() { compat.append(b) }
            var seen: Set<String> = []
            let unique = ([major] + compat).filter { seen.insert($0).inserted }
            if type == "ftyp" { info.majorBrand = major; info.brands = Array(unique.dropFirst()) } else { info.segmentBrands = unique }
            return "\(major) \(minor) · " + compat.joined(separator: " ")
        case "mvhd":
            guard let v = r.u8() else { return "" }
            r.skip(3)
            r.skip(v == 1 ? 16 : 8)
            guard let ts = r.u32() else { return "" }
            let dur = v == 1 ? r.u64() : r.u32().map(UInt64.init)
            return "timescale \(ts)" + (dur.map { $0 > 0 && $0 != UInt64(UInt32.max) ? String(format: " · %.3f s", Double($0) / Double(max(ts, 1))) : "" } ?? "")
        case "tkhd":
            guard let v = r.u8() else { return "" }
            r.skip(3); r.skip(v == 1 ? 16 : 8)
            guard let id = r.u32() else { return "" }
            st.track.id = Int(id)
            r.skip(4); r.skip(v == 1 ? 8 : 4); r.skip(8 + 2 + 2 + 2 + 2 + 36)
            if let w = r.u32(), let h = r.u32() { st.track.width = Int(w >> 16); st.track.height = Int(h >> 16) }
            return "track \(id)" + (st.track.width > 0 ? " · \(st.track.width)×\(st.track.height)" : "")
        case "mdhd":
            guard let v = r.u8() else { return "" }
            r.skip(3); r.skip(v == 1 ? 16 : 8)
            guard let ts = r.u32() else { return "" }
            let dur = v == 1 ? r.u64() : r.u32().map(UInt64.init)
            st.track.timescale = ts
            st.track.duration = dur
            if let l = r.u16() {
                let chars = [(l >> 10) & 0x1F, (l >> 5) & 0x1F, l & 0x1F].map { Character(UnicodeScalar(UInt8($0 + 0x60))) }
                let lang = String(chars)
                if lang != "und" && chars.allSatisfy({ $0.isLetter }) { st.track.language = lang }
            }
            return "timescale \(ts)" + (st.track.language.map { " · \($0)" } ?? "")
        case "hdlr":
            r.skip(8)
            st.track.handler = r.fourCC() ?? ""
            return st.track.handler
        case "stsd":
            r.skip(4)
            guard let n = r.u32() else { return "" }
            var p = r.p
            for _ in 0..<min(Int(n), 8) {
                var er = ByteReader(d, p, e)
                guard let size = er.u32().map(Int.init), let fmt = er.fourCC(), size >= 8, p + size <= e else { break }
                st.track.entry = fmt
                let entryIndex = info.boxes.count
                info.boxes.append(Box(type: fmt, offset: p, size: size, depth: depth + 1, detail: ""))
                var fields = 8
                if visual.contains(fmt) {
                    fields = 86
                    var vr = ByteReader(d, p + 8 + 24, p + size)
                    if let w = vr.u16(), let h = vr.u16() { st.track.width = Int(w); st.track.height = Int(h) }
                    info.boxes[entryIndex].detail = "\(st.track.width)×\(st.track.height)"
                } else if audio.contains(fmt) {
                    fields = 36
                    var ar = ByteReader(d, p + 8 + 16, p + size)
                    if let ch = ar.u16(), let _ = ar.u16() { st.track.channels = Int(ch); ar.skip(4); st.track.sampleRate = Int((ar.u32() ?? 0) >> 16) }
                    info.boxes[entryIndex].detail = "\(st.track.channels) ch · \(st.track.sampleRate) Hz"
                } else if fmt == "stpp" {
                    var tr = ByteReader(d, p + 16, p + size)
                    let ns = tr.cString() ?? "", _ = tr.cString(), mime = tr.cString() ?? ""
                    fields = tr.p - p
                    info.boxes[entryIndex].detail = [ns, mime].filter { !$0.isEmpty }.joined(separator: " · ")
                }
                if p + fields < p + size { walk(d, p + fields, p + size, depth: depth + 2, &info, &st) }
                p += size
            }
            return "\(n) sample entr\(n == 1 ? "y" : "ies")"
        case "avcC":
            st.track.config = ("avcC", Array(d[s..<e]))
            st.avc = r.bytes(min(r.left, 8))
            if let a = st.avc, a.count >= 4 { return String(format: "profile %d · level %.1f", a[1], Double(a[3]) / 10) }
            return ""
        case "hvcC":
            st.track.config = ("hvcC", Array(d[s..<e]))
            st.hevc = r.bytes(min(r.left, 23))
            return ""
        case "av1C":
            st.av1 = r.bytes(min(r.left, 4)); return ""
        case "vpcC":
            st.vp = r.bytes(min(r.left, 12)); return ""
        case "esds":
            r.skip(4)
            // ES_Descriptor → DecoderConfigDescriptor → DecoderSpecificInfo
            func descriptor(_ r: inout ByteReader) -> (tag: UInt8, len: Int)? {
                guard let tag = r.u8() else { return nil }
                var len = 0
                for _ in 0..<4 { guard let b = r.u8() else { return nil }; len = len << 7 | Int(b & 0x7F); if b & 0x80 == 0 { break } }
                return (tag, len)
            }
            if let es = descriptor(&r), es.tag == 0x03 {
                r.skip(2)
                let flags = r.u8() ?? 0
                if flags & 0x80 != 0 { r.skip(2) }
                if flags & 0x40 != 0 { r.skip(Int(r.u8() ?? 0)) }
                if flags & 0x20 != 0 { r.skip(2) }
                if let dc = descriptor(&r), dc.tag == 0x04 {
                    st.oti = r.u8()
                    r.skip(12)
                    if let ds = descriptor(&r), ds.tag == 0x05, ds.len > 0, let b0 = r.u8() {
                        var aot = Int(b0 >> 3)
                        if aot == 31, let b1 = r.u8() { aot = 32 + Int((b0 & 0x07) << 3 | b1 >> 5) }
                        st.aot = aot
                    }
                }
            }
            return st.oti.map { String(format: "object type 0x%02X", $0) } ?? ""
        case "frma":
            st.track.originalFormat = r.fourCC()
            return st.track.originalFormat ?? ""
        case "schm":
            r.skip(4)
            st.track.scheme = r.fourCC()
            return st.track.scheme ?? ""
        case "tenc":
            guard let v = r.u8() else { return "" }
            r.skip(3); r.skip(1)
            if v == 0 { r.skip(1) } else { r.skip(1) }
            let protected = r.u8() ?? 0
            let iv = r.u8() ?? 0
            if let kid = r.bytes(16) { st.track.defaultKID = StreamKit.hexUUID(kid) }
            st.track.ivSize = Int(iv)
            return "protected \(protected) · IV \(iv) · KID \(st.track.defaultKID ?? "?")"
        case "pssh":
            guard let v = r.u8() else { return "" }
            r.skip(3)
            guard let sys = r.bytes(16) else { return "" }
            var kids: [String] = []
            if v > 0, let n = r.u32() { for _ in 0..<min(Int(n), 64) { if let k = r.bytes(16) { kids.append(StreamKit.hexUUID(k)) } } }
            let size = Int(r.u32() ?? 0)
            let id = StreamKit.hexUUID(sys)
            info.pssh.append(PSSH(system: id, kids: kids, dataSize: size))
            return (StreamKit.drmName(id) ?? id) + (kids.isEmpty ? "" : " · \(kids.count) KID")
        case "trex":
            r.skip(4)
            guard let id = r.u32() else { return "" }
            r.skip(4)
            if let dur = r.u32(), let size = r.u32(), let flags = r.u32() { info.trex[Int(id)] = (dur, size, flags) }
            return "track \(id)"
        case "mfhd":
            r.skip(4)
            info.sequence = r.u32()
            return info.sequence.map { "sequence \($0)" } ?? ""
        case "tfhd":
            r.skip(1)
            guard let flags = r.u24(), let id = r.u32() else { return "" }
            st.frag.track = Int(id)
            if flags & 0x01 != 0 { st.frag.baseDataOffset = r.u64().map { Int(clamping: $0) } }
            if flags & 0x02 != 0 { r.skip(4) }
            if flags & 0x08 != 0 { st.tfhd.duration = r.u32() }
            if flags & 0x10 != 0 { st.frag.defaultSize = r.u32() }
            if flags & 0x20 != 0 { st.tfhd.flags = r.u32() }
            st.frag.defaultDuration = st.tfhd.duration
            st.frag.defaultFlags = st.tfhd.flags
            return "track \(id)" + (st.tfhd.duration.map { " · default duration \($0)" } ?? "")
        case "tfdt":
            guard let v = r.u8() else { return "" }
            r.skip(3)
            st.frag.baseTime = v == 1 ? r.u64() : r.u32().map(UInt64.init)
            return st.frag.baseTime.map { "base media decode time \($0)" } ?? ""
        case "trun":
            let version = r.u8() ?? 0
            guard let flags = r.u24(), let n = r.u32() else { return "" }
            var run = Run(dataOffset: nil, samples: [])
            if flags & 0x01 != 0 { run.dataOffset = r.u32().map { Int32(bitPattern: $0) } }
            var firstFlags: UInt32?
            if flags & 0x04 != 0 { firstFlags = r.u32() }
            let defaults = info.trex[st.frag.track]
            var ticks: UInt64 = 0
            var known = true
            for i in 0..<Int(n) {
                var dur: UInt32?
                var sflags: UInt32?
                var sample = Sample()
                if flags & 0x100 != 0 { dur = r.u32() }
                if flags & 0x200 != 0 { sample.size = r.u32() }
                if flags & 0x400 != 0 { sflags = r.u32() }
                if flags & 0x800 != 0 { let c = r.u32() ?? 0; sample.cto = version == 0 ? Int32(clamping: c) : Int32(bitPattern: c) }
                sample.duration = dur
                sample.flags = sflags ?? (i == 0 ? firstFlags : nil)
                if run.samples.count < 100_000 { run.samples.append(sample) }
                let dd = dur ?? st.tfhd.duration ?? defaults?.duration
                if let dd { ticks += UInt64(dd) } else { known = false }
                if i == 0 {
                    let f = firstFlags ?? sflags ?? st.tfhd.flags ?? defaults?.flags
                    if let f { st.frag.firstSync = (f >> 16) & 1 == 0 }
                }
                if r.left == 0 && i < Int(n) - 1 && flags & 0xF00 != 0 { break }
            }
            st.frag.runs.append(run)
            st.frag.samples += Int(n)
            st.frag.ticks += ticks
            st.frag.durationsKnown = st.frag.durationsKnown && known
            return "\(n) samples" + (known ? " · \(ticks) ticks" : "")
        case "sidx":
            guard let v = r.u8() else { return "" }
            r.skip(3); r.skip(4)
            guard let ts = r.u32() else { return "" }
            let earliest = (v == 0 ? r.u32().map(UInt64.init) : r.u64()) ?? 0
            r.skip(v == 0 ? 4 : 8); r.skip(2)
            let count = Int(r.u16() ?? 0)
            var durs: [UInt32] = [], saps: [Bool] = []
            for _ in 0..<min(count, 10_000) {
                r.skip(4)
                guard let dur = r.u32(), let sap = r.u32() else { break }
                durs.append(dur); saps.append(sap >> 31 == 1)
            }
            if info.sidx == nil { info.sidx = (ts, earliest, durs, saps) }
            return "\(count) reference\(count == 1 ? "" : "s") · timescale \(ts)"
        case "emsg":
            guard let v = r.u8() else { return "" }
            r.skip(3)
            var ev = Event(scheme: "", value: "", timescale: 1, time: nil, timeDelta: nil, duration: 0, id: 0, message: [], offset: s)
            if v == 0 {
                ev.scheme = r.cString() ?? ""; ev.value = r.cString() ?? ""
                ev.timescale = r.u32() ?? 1; ev.timeDelta = r.u32(); ev.duration = r.u32() ?? 0; ev.id = r.u32() ?? 0
            } else {
                ev.timescale = r.u32() ?? 1; ev.time = r.u64(); ev.duration = r.u32() ?? 0; ev.id = r.u32() ?? 0
                ev.scheme = r.cString() ?? ""; ev.value = r.cString() ?? ""
            }
            ev.message = r.bytes(r.left) ?? []
            info.events.append(ev)
            return ev.scheme + (ev.value.isEmpty ? "" : " · " + ev.value)
        case "prft":
            r.skip(4); r.skip(4)
            if let ntp = r.u64() {
                let secs = Double(ntp >> 32) + Double(ntp & 0xFFFF_FFFF) / 4_294_967_296
                info.producerTime = Date(timeIntervalSince1970: secs - 2_208_988_800)
                return ISO8601DateFormatter().string(from: info.producerTime!)
            }
            return ""
        case "mdat":
            info.mdatBytes += e - s
            return ByteCountFormatter.string(fromByteCount: Int64(e - s), countStyle: .file)
        case "senc":
            r.skip(4)
            return r.u32().map { "\($0) samples" } ?? ""
        default:
            return ""
        }
    }
}

// MARK: - MPEG-2 transport stream

struct TSInfo {
    struct Stream {
        var pid: Int
        var type: UInt8
        var program = 0
        var packets = 0
        var firstPTS: UInt64?
        var lastPTS: UInt64?
        var ptsList: [UInt64] = []
        var firstRandomAccess: Bool?
        var firstKeyframe: Bool?
        var codec: String?
        var ccErrors = 0
        var pesCount = 0
        var registration: String?
        var label: String {
            switch type {
            case 0x1B: return "H.264"
            case 0x24: return "HEVC"
            case 0x0F: return "AAC (ADTS)"
            case 0x11: return "AAC (LATM)"
            case 0x03, 0x04: return "MPEG audio"
            case 0x81: return "AC-3"
            case 0x87: return "E-AC-3"
            case 0x15: return "ID3 timed metadata"
            case 0x86: return "SCTE-35"
            case 0xDB: return "H.264 (SAMPLE-AES)"
            case 0xCF: return "AAC (SAMPLE-AES)"
            case 0xC1: return "AC-3 (SAMPLE-AES)"
            case 0xC2: return "E-AC-3 (SAMPLE-AES)"
            case 0x06: return registration.map { "private (\($0))" } ?? "private data"
            default: return String(format: "stream type 0x%02X", type)
            }
        }
        var kind: StreamKit.Media {
            switch type {
            case 0x1B, 0x24, 0xDB, 0x02, 0x10: return .video
            case 0x0F, 0x11, 0x03, 0x04, 0x81, 0x87, 0xCF, 0xC1, 0xC2: return .audio
            default: return .other
            }
        }
        /// First to last PTS plus one frame (the median gap between PTS values).
        var duration: Double? {
            guard let a = firstPTS, let b = lastPTS, b >= a else { return nil }
            let sorted = ptsList.sorted()
            var gaps: [UInt64] = []
            for i in 1..<max(1, sorted.count) where sorted[i] > sorted[i - 1] { gaps.append(sorted[i] - sorted[i - 1]) }
            let frame = gaps.isEmpty ? 0 : gaps.sorted()[gaps.count / 2]
            return Double(b - a + frame) / 90_000
        }
    }
    struct Event { var pid: Int; var kind: String; var pts: UInt64?; var summary: String; var detail: String }

    var packets = 0
    var packetSize = 188
    var streams: [Int: Stream] = [:]
    var pmtPIDs: Set<Int> = []
    var pcrPID: Int?
    var firstPCR: UInt64?, lastPCR: UInt64?
    var startsWithPAT = false
    var firstPacketPIDs: [Int] = []
    var packetsBeforePMT = 0
    var patSeen = false, pmtSeen = false
    var events: [Event] = []
    var errors: [String] = []
    var syncLosses = 0

    static func looksLike(_ d: [UInt8]) -> Bool {
        guard d.count >= 188 else { return false }
        if d[0] == 0x47 && (d.count < 376 || d[188] == 0x47) { return true }
        return d.count >= 196 && d[4] == 0x47 && d[196] == 0x47   // M2TS (192-byte packets)
    }

    static func parse(_ d: [UInt8]) -> TSInfo {
        var info = TSInfo()
        let m2ts = d.count >= 196 && d[0] != 0x47 && d[4] == 0x47
        let step = m2ts ? 192 : 188
        info.packetSize = step
        var lastCC: [Int: UInt8] = [:]
        var pesStart: [Int: [UInt8]] = [:]       // the first PES of each video/audio PID (to find keyframes, codec)
        var pesDone: Set<Int> = []
        var sections: [Int: [UInt8]] = [:]
        var id3: [(pid: Int, pts: UInt64?, bytes: [UInt8])] = []
        var p = m2ts ? 4 : 0
        var first = true
        while p + 188 <= d.count {
            guard d[p] == 0x47 else {
                info.syncLosses += 1
                // Resynchronise on the next sync byte.
                var q = p + 1
                while q + 188 <= d.count && !(d[q] == 0x47 && (q + 188 >= d.count || d[q + 188] == 0x47)) { q += 1 }
                p = q
                continue
            }
            info.packets += 1
            let b1 = d[p + 1], b2 = d[p + 2], b3 = d[p + 3]
            let pusi = b1 & 0x40 != 0
            let pid = Int(b1 & 0x1F) << 8 | Int(b2)
            let afc = (b3 >> 4) & 3
            let cc = b3 & 0x0F
            if first { info.startsWithPAT = pid == 0; first = false }
            if info.firstPacketPIDs.count < 4 { info.firstPacketPIDs.append(pid) }
            var payload = p + 4
            var discontinuity = false
            var randomAccess = false
            if afc & 2 != 0 {
                let len = Int(d[p + 4])
                if len > 0 && p + 5 < p + 188 {
                    let flags = d[p + 5]
                    discontinuity = flags & 0x80 != 0
                    randomAccess = flags & 0x40 != 0
                    if flags & 0x10 != 0, len >= 7 {
                        var r = ByteReader(d, p + 6, p + 12)
                        if let hi = r.u32(), let lo = r.u16() {
                            let base = UInt64(hi) << 1 | UInt64(lo >> 15)
                            if info.pcrPID == nil || info.pcrPID == pid {
                                if info.firstPCR == nil { info.firstPCR = base }
                                info.lastPCR = base
                            }
                        }
                    }
                }
                payload = p + 5 + len
            }
            let hasPayload = afc & 1 != 0 && payload < p + 188
            if pid != 0x1FFF, afc & 1 != 0 {
                if let last = lastCC[pid], !discontinuity, cc != (last + 1) & 0x0F, cc != last,
                   pid == 0 || info.pmtPIDs.contains(pid) || info.streams[pid] != nil {
                    if info.streams[pid] != nil { info.streams[pid]!.ccErrors += 1 }
                    if info.errors.count < 8 {
                        info.errors.append(String(format: "Continuity counter jump on PID 0x%X (packet %d): packets lost, or segments spliced without a discontinuity flag.", pid, info.packets))
                    }
                }
                lastCC[pid] = cc
            }
            info.streams[pid]?.packets += 1
            if !info.pmtSeen && pid != 0 && pid != 0x11 && pid != 0x1FFF && !info.pmtPIDs.contains(pid) { info.packetsBeforePMT += 1 }
            if hasPayload {
                let end = p + 188
                if pid == 0 || info.pmtPIDs.contains(pid) || info.streams[pid]?.type == 0x86 {
                    // PSI / SCTE-35 sections.
                    if pusi {
                        let pointer = Int(d[payload])
                        let s = payload + 1 + pointer
                        if s < end { sections[pid] = Array(d[s..<end]) }
                    } else if sections[pid] != nil {
                        sections[pid]! += d[payload..<end]
                    }
                    if let sec = sections[pid], sec.count >= 3 {
                        let len = Int(sec[1] & 0x0F) << 8 | Int(sec[2])
                        if sec.count >= 3 + len {
                            let table = Array(sec[0..<3 + len])
                            sections[pid] = nil
                            if pid == 0 { info.patSeen = true; parsePAT(table, &info) }
                            else if info.pmtPIDs.contains(pid) { info.pmtSeen = true; parsePMT(table, &info) }
                            else if table[0] == 0xFC {
                                let cue = SCTE35(bytes: table)
                                info.events.append(Event(pid: pid, kind: "SCTE-35", pts: nil, summary: cue.summary, detail: cue.report))
                            }
                        }
                    }
                } else if var st = info.streams[pid] {
                    if pusi, payload + 9 <= end, d[payload] == 0, d[payload + 1] == 0, d[payload + 2] == 1 {
                        st.pesCount += 1
                        let flags = d[payload + 7] >> 6
                        let hdrLen = Int(d[payload + 8])
                        var pts: UInt64?
                        if flags & 2 != 0, payload + 14 <= end {
                            let v = readPTS(d, payload + 9)
                            pts = v
                            if st.firstPTS == nil { st.firstPTS = v; st.firstRandomAccess = randomAccess }
                            st.lastPTS = max(st.lastPTS ?? 0, v)
                            if st.ptsList.count < 20_000 { st.ptsList.append(v) }
                        }
                        let body = min(end, payload + 9 + hdrLen)
                        if st.type == 0x15 {
                            id3.append((pid, pts, Array(d[body..<end])))
                        } else if pesStart[pid] == nil {
                            pesStart[pid] = Array(d[body..<end])
                        } else {
                            pesDone.insert(pid)
                        }
                    } else if !pusi {
                        if st.type == 0x15, let k = id3.lastIndex(where: { $0.pid == pid }), id3[k].bytes.count < 64 * 1024 {
                            id3[k].bytes += d[payload..<end]
                        } else if pesStart[pid] != nil, !pesDone.contains(pid), (pesStart[pid]?.count ?? 0) < 64 * 1024 {
                            pesStart[pid]! += d[payload..<end]
                        }
                    }
                    info.streams[pid] = st
                }
            }
            p += step
        }
        // Keyframes and codec strings from the first PES of each stream.
        for (pid, var st) in info.streams {
            guard let pes = pesStart[pid] else { continue }
            switch st.type {
            case 0x1B, 0xDB:
                let nals = nalUnits(pes, hevc: false)
                st.firstKeyframe = nals.contains { $0.type == 5 }
                if let sps = nals.first(where: { $0.type == 7 }), sps.payload.count >= 4 {
                    st.codec = String(format: "avc1.%02X%02X%02X", sps.payload[1], sps.payload[2], sps.payload[3])
                }
            case 0x24:
                let nals = nalUnits(pes, hevc: true)
                st.firstKeyframe = nals.contains { (16...21).contains($0.type) }
                if let sps = nals.first(where: { $0.type == 33 }) {
                    let rbsp = removeEmulation(sps.payload)
                    if rbsp.count >= 15 { st.codec = MP4Info.hevcCodec("hvc1", profileTierLevel: Array(rbsp[3...14])) }
                }
            case 0x0F, 0xCF:
                if pes.count >= 7, pes[0] == 0xFF, pes[1] & 0xF0 == 0xF0 {
                    let aot = Int(pes[2] >> 6) + 1
                    st.codec = "mp4a.40.\(aot)"
                }
            case 0x81, 0xC1: st.codec = "ac-3"
            case 0x87, 0xC2: st.codec = "ec-3"
            default: break
            }
            info.streams[pid] = st
        }
        // ID3 payloads.
        for t in id3.prefix(200) {
            let frames = ID3.frames(t.bytes)
            info.events.append(Event(pid: t.pid, kind: "ID3", pts: t.pts,
                                     summary: frames.map { $0.id + ($0.text.isEmpty ? "" : ": " + $0.text) }.joined(separator: " · "),
                                     detail: frames.map { "\($0.id)  \($0.text)" }.joined(separator: "\n")))
        }
        return info
    }

    private static func readPTS(_ d: [UInt8], _ i: Int) -> UInt64 {
        let a = UInt64(d[i] >> 1) & 0x07, b = UInt64(d[i + 1]), c = UInt64(d[i + 2] >> 1), e = UInt64(d[i + 3]), f = UInt64(d[i + 4] >> 1)
        return a << 30 | b << 22 | c << 15 | e << 7 | f
    }

    private static func parsePAT(_ t: [UInt8], _ info: inout TSInfo) {
        guard t.count >= 12, t[0] == 0x00 else { return }
        var i = 8
        while i + 4 <= t.count - 4 {
            let program = Int(t[i]) << 8 | Int(t[i + 1])
            let pid = Int(t[i + 2] & 0x1F) << 8 | Int(t[i + 3])
            if program != 0 { info.pmtPIDs.insert(pid) }
            i += 4
        }
    }

    private static func parsePMT(_ t: [UInt8], _ info: inout TSInfo) {
        guard t.count >= 16, t[0] == 0x02 else { return }
        let program = Int(t[3]) << 8 | Int(t[4])
        info.pcrPID = Int(t[8] & 0x1F) << 8 | Int(t[9])
        let infoLen = Int(t[10] & 0x0F) << 8 | Int(t[11])
        var i = 12 + infoLen
        while i + 5 <= t.count - 4 {
            let type = t[i]
            let pid = Int(t[i + 1] & 0x1F) << 8 | Int(t[i + 2])
            let esLen = Int(t[i + 3] & 0x0F) << 8 | Int(t[i + 4])
            var reg: String?
            var j = i + 5
            while j + 2 <= min(t.count - 4, i + 5 + esLen) {
                let tag = t[j], len = Int(t[j + 1])
                if tag == 0x05, len >= 4, j + 6 <= t.count { reg = String(decoding: t[j + 2..<j + 6], as: UTF8.self) }
                if tag == 0x6A { reg = reg ?? "AC-3" }
                if tag == 0x7A { reg = reg ?? "E-AC-3" }
                j += 2 + len
            }
            if info.streams[pid] == nil {
                var st = Stream(pid: pid, type: type)
                st.program = program
                st.registration = reg
                info.streams[pid] = st
            }
            i += 5 + esLen
        }
    }

    struct NAL { var type: Int; var payload: [UInt8] }

    /// NAL units in an Annex B byte stream (start codes 00 00 01 / 00 00 00 01).
    static func nalUnits(_ b: [UInt8], hevc: Bool, limit: Int = 64) -> [NAL] {
        var starts: [Int] = []
        var i = 0
        while i + 3 <= b.count && starts.count < limit {
            if b[i] == 0, b[i + 1] == 0, b[i + 2] == 1 { starts.append(i + 3); i += 3 } else { i += 1 }
        }
        var out: [NAL] = []
        for (k, s) in starts.enumerated() where s < b.count {
            var e = k + 1 < starts.count ? starts[k + 1] - 3 : b.count
            if e > s, b[e - 1] == 0 { e -= 1 }
            let type = hevc ? Int((b[s] >> 1) & 0x3F) : Int(b[s] & 0x1F)
            out.append(NAL(type: type, payload: Array(b[s..<max(s, e)])))
        }
        return out
    }

    static func removeEmulation(_ b: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(b.count)
        var zeros = 0
        for x in b {
            if zeros >= 2 && x == 3 { zeros = 0; continue }
            out.append(x)
            zeros = x == 0 ? zeros + 1 : 0
        }
        return out
    }
}

// MARK: - ID3 (timed metadata, packed audio timestamps)

enum ID3 {
    struct Frame { var id: String; var text: String }

    /// The frames of an ID3v2 tag (TXXX, TIT2, PRIV, the HLS packed-audio timestamp…).
    static func frames(_ b: [UInt8]) -> [Frame] {
        guard b.count >= 10, b[0] == 0x49, b[1] == 0x44, b[2] == 0x33 else { return [] }
        let version = b[3]
        let size = syncsafe(b, 6)
        var p = 10
        let end = min(b.count, 10 + size)
        var out: [Frame] = []
        while p + 10 <= end {
            let id = String(decoding: b[p..<p + 4], as: UTF8.self)
            guard id.allSatisfy({ $0.isLetter || $0.isNumber }) else { break }
            let fsize = version >= 4 ? syncsafe(b, p + 4) : Int(b[p + 4]) << 24 | Int(b[p + 5]) << 16 | Int(b[p + 6]) << 8 | Int(b[p + 7])
            let body = Array(b[min(end, p + 10)..<min(end, p + 10 + fsize)])
            var text = ""
            if id == "PRIV" {
                let owner = body.prefix { $0 != 0 }
                let ownerS = String(decoding: owner, as: UTF8.self)
                let data = Array(body.dropFirst(owner.count + 1))
                if ownerS == "com.apple.streaming.transportStreamTimestamp", data.count >= 8 {
                    var v: UInt64 = 0
                    for x in data.prefix(8) { v = v << 8 | UInt64(x) }
                    text = "\(ownerS) = \(v & 0x1_FFFF_FFFF) (\(String(format: "%.3f", Double(v & 0x1_FFFF_FFFF) / 90_000)) s)"
                } else {
                    text = ownerS + " · \(data.count) bytes"
                }
            } else if id.hasPrefix("T") || id == "WXXX" || id.hasPrefix("W") {
                let enc = body.first ?? 0
                let raw = Array(body.dropFirst())
                let parts = (enc == 1 || enc == 2 ? String(data: Data(raw), encoding: .utf16) : String(decoding: raw, as: UTF8.self))?
                    .split(separator: "\0", omittingEmptySubsequences: true).map(String.init) ?? []
                text = parts.joined(separator: " = ")
            } else {
                text = "\(body.count) bytes"
            }
            out.append(Frame(id: id, text: text))
            p += 10 + fsize
        }
        return out
    }

    private static func syncsafe(_ b: [UInt8], _ i: Int) -> Int {
        guard i + 4 <= b.count else { return 0 }
        return Int(b[i] & 0x7F) << 21 | Int(b[i + 1] & 0x7F) << 14 | Int(b[i + 2] & 0x7F) << 7 | Int(b[i + 3] & 0x7F)
    }
}
