import Foundation

/// Small decoders shared by the streaming tools: codec strings (RFC 6381), DRM system IDs,
/// ISO 8601 durations, timestamps, bitrates and language tags.
enum StreamKit {

    // MARK: Codecs

    /// "avc1.640028" → "H.264 High, Level 4.0". Unknown codecs come back as nil.
    static func describeCodec(_ raw: String) -> String? {
        let c = raw.trimmingCharacters(in: .whitespaces)
        let parts = c.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard let fourcc = parts.first?.lowercased() else { return nil }
        switch fourcc {
        case "avc1", "avc3":
            guard parts.count > 1, parts[1].count >= 6, let v = UInt32(parts[1].prefix(6), radix: 16) else { return "H.264 / AVC" }
            let profile = Int(v >> 16), constraints = Int((v >> 8) & 0xFF), level = Int(v & 0xFF)
            var name: String
            switch profile {
            case 66: name = constraints & 0x40 != 0 ? "Constrained Baseline" : "Baseline"
            case 77: name = "Main"
            case 88: name = "Extended"
            case 100: name = "High"
            case 110: name = "High 10"
            case 122: name = "High 4:2:2"
            case 244: name = "High 4:4:4"
            default: name = "profile \(profile)"
            }
            if fourcc == "avc3" { name += " (in-band parameter sets)" }
            return "H.264 \(name), Level \(level / 10).\(level % 10)"
        case "hvc1", "hev1":
            // hvc1.1.6.L93.B0 → profile 1 (Main), tier L/H, level 93/30 = 3.1
            var s = "HEVC"
            if parts.count > 1 {
                let p = parts[1].trimmingCharacters(in: CharacterSet(charactersIn: "ABCabc"))
                switch Int(p) ?? 0 {
                case 1: s += " Main"
                case 2: s += " Main 10"
                case 3: s += " Main Still Picture"
                case 4: s += " Range Extensions"
                default: break
                }
            }
            if parts.count > 3, let t = parts[3].first, let lvl = Int(parts[3].dropFirst()) {
                s += ", \(t == "H" ? "High" : "Main") tier, Level \(formatLevel(Double(lvl) / 30))"
            }
            if fourcc == "hev1" { s += " (in-band parameter sets)" }
            return s
        case "av01":
            // av01.0.08M.10 → profile 0 (Main), level 08 (4.0), tier M, 10-bit
            var s = "AV1"
            if parts.count > 1 { s += ["0": " Main", "1": " High", "2": " Professional"][parts[1]] ?? "" }
            if parts.count > 2, parts[2].count >= 3, let seq = Int(parts[2].prefix(2)) {
                s += ", Level \(2 + (seq >> 2)).\(seq & 3)" + (parts[2].hasSuffix("H") ? " High tier" : "")
            }
            if parts.count > 3, let bits = Int(parts[3]) { s += ", \(bits)-bit" }
            return s
        case "vp09":
            var s = "VP9"
            if parts.count > 1, let p = Int(parts[1]) { s += " profile \(p)" }
            if parts.count > 2, let l = Int(parts[2]) { s += ", Level \(l / 10).\(l % 10)" }
            if parts.count > 3, let b = Int(parts[3]) { s += ", \(b)-bit" }
            return s
        case "vp8": return "VP8"
        case "dvh1", "dvhe", "dvav", "dva1", "dav1":
            var s = "Dolby Vision"
            if parts.count > 1, let p = Int(parts[1]) { s += " profile \(p)" }
            if parts.count > 2, let l = Int(parts[2]) { s += ", level \(l)" }
            return s + ([ "dav1": " (AV1)", "dvav": " (AVC)", "dva1": " (AVC)" ][fourcc] ?? " (HEVC)")
        case "mp4a":
            guard parts.count > 1 else { return "MPEG-4 Audio" }
            if parts[1] == "40", parts.count > 2 {
                switch parts[2] {
                case "2": return "AAC-LC"
                case "5": return "HE-AAC (AAC-LC + SBR)"
                case "29": return "HE-AACv2 (AAC-LC + SBR + PS)"
                case "34": return "MP3"
                case "42": return "xHE-AAC (USAC)"
                default: return "MPEG-4 Audio object type \(parts[2])"
                }
            }
            if parts[1] == "69" || parts[1] == "6B" || parts[1] == "6b" { return "MP3" }
            if parts[1] == "a5" || parts[1] == "A5" { return "Dolby Digital (AC-3)" }
            if parts[1] == "a6" || parts[1] == "A6" { return "Dolby Digital Plus (E-AC-3)" }
            return "MPEG-4 Audio"
        case "ac-3": return "Dolby Digital (AC-3)"
        case "ec-3": return "Dolby Digital Plus (E-AC-3)"
        case "ac-4": return "Dolby AC-4"
        case "opus", "Opus": return "Opus"
        case "flac", "fLaC": return "FLAC"
        case "alac": return "Apple Lossless"
        case "dtsc", "dtsh", "dtsl", "dtse", "dtsx": return "DTS"
        case "mha1", "mhm1": return "MPEG-H 3D Audio"
        case "wvtt": return "WebVTT in MP4"
        case "stpp": return "TTML in MP4" + (c.contains("im1t") ? " (IMSC1 text)" : c.contains("im1i") ? " (IMSC1 image)" : "")
        case "tx3g": return "3GPP timed text"
        case "c608": return "CEA-608 captions"
        case "jpeg", "png": return "Thumbnail images"
        default: return nil
        }
    }

    /// The broad kind of a codec: video, audio or text.
    enum Media { case video, audio, text, other }
    static func mediaKind(_ codec: String) -> Media {
        let f = codec.split(separator: ".").first.map { $0.lowercased() } ?? ""
        if ["avc1", "avc3", "hvc1", "hev1", "av01", "vp09", "vp8", "dvh1", "dvhe", "dvav", "dva1", "dav1"].contains(f) { return .video }
        if ["mp4a", "ac-3", "ec-3", "ac-4", "opus", "flac", "alac", "dtsc", "dtsh", "dtsl", "dtse", "dtsx", "mha1", "mhm1"].contains(f) { return .audio }
        if ["wvtt", "stpp", "tx3g", "c608"].contains(f) { return .text }
        return .other
    }

    static func shortCodec(_ codec: String) -> String {
        let f = codec.split(separator: ".").first.map { $0.lowercased() } ?? codec
        switch f {
        case "avc1", "avc3": return "H.264"
        case "hvc1", "hev1": return "HEVC"
        case "av01": return "AV1"
        case "vp09": return "VP9"
        case "dvh1", "dvhe", "dvav", "dva1", "dav1": return "DoVi"
        case "mp4a": return describeCodec(codec)?.replacingOccurrences(of: " (AAC-LC + SBR)", with: "").replacingOccurrences(of: " (AAC-LC + SBR + PS)", with: "") ?? "AAC"
        case "ac-3": return "AC-3"
        case "ec-3": return "E-AC-3"
        case "ac-4": return "AC-4"
        default: return codec
        }
    }

    private static func formatLevel(_ d: Double) -> String {
        d == d.rounded() ? String(Int(d)) : String(format: "%.1f", d)
    }

    // MARK: DRM

    static let drmSystems: [String: String] = [
        "edef8ba9-79d6-4ace-a3c8-27dcd51d21ed": "Widevine",
        "9a04f079-9840-4286-ab92-e65be0885f95": "PlayReady",
        "79f0049a-4098-8642-ab92-e65be0885f95": "PlayReady (legacy byte order)",
        "94ce86fb-07ff-4f43-adb8-93d2fa968ca2": "FairPlay",
        "e2719d58-a985-b3c9-781a-b030af78d30e": "ClearKey (DASH-IF)",
        "1077efec-c0b2-4d02-ace3-3c1e52e2fb4b": "W3C Common PSSH (ClearKey)",
        "5e629af5-38da-4063-8977-97ffbd9902d4": "Marlin",
        "f239e769-efa3-4850-9c16-a903c6932efb": "Adobe Primetime",
        "adb41c24-2dbf-4a6d-958b-4457c0d27b95": "Nagra",
        "80a6be7e-1448-4c37-9e70-d5aebe04c8d2": "Irdeto",
        "644fe7b5-260f-4fad-949a-0762ffb054b4": "CMLA (OMA)",
        "3d5e6d35-9b9a-41e8-b843-dd3c6e72c42c": "ChinaDRM",
        "279fe473-512c-48fe-ade8-d176fee6b40f": "Arris Titanium",
        "b4413586-c58c-ffb0-94a5-d4896c1af6c3": "VisionCrypt",
        "a68129d3-575b-4f1a-9cba-3223846cf7c3": "Verimatrix VCAS",
        "9a27dd82-fde2-4725-8cbc-4234aa06ec09": "Verimatrix VCAS",
        "29701fe4-3cc7-4a34-8c5b-ae90c7439a47": "Apple FairPlay (CENC)",
    ]

    static func drmName(_ uuidLike: String) -> String? {
        var s = uuidLike.lowercased()
        if s.hasPrefix("urn:uuid:") { s.removeFirst(9) }
        if s == "urn:mpeg:dash:mp4protection:2011" { return "Common Encryption (CENC)" }
        if s.hasPrefix("com.apple.streamingkeydelivery") { return "FairPlay" }
        if s == "com.microsoft.playready" { return "PlayReady" }
        if s == "com.widevine" || s == "com.widevine.alpha" { return "Widevine" }
        if s == "identity" { return "AES-128 / ClearKey" }
        if s.count == 32, s.allSatisfy(\.isHexDigit) {
            let a = Array(s)
            s = String(a[0..<8]) + "-" + String(a[8..<12]) + "-" + String(a[12..<16]) + "-" + String(a[16..<20]) + "-" + String(a[20..<32])
        }
        return drmSystems[s]
    }

    /// A PSSH box (base64): system, version, key IDs and the size of its data.
    static func describePSSH(_ base64: String) -> String? {
        guard let d = Data(base64Encoded: base64.trimmingCharacters(in: .whitespacesAndNewlines), options: .ignoreUnknownCharacters), d.count >= 32 else { return nil }
        let b = [UInt8](d)
        guard b[4] == 0x70, b[5] == 0x73, b[6] == 0x73, b[7] == 0x68 else { return nil }   // "pssh"
        let version = Int(b[8])
        let sys = hexUUID(Array(b[12..<28]))
        var p = 28
        var kids: [String] = []
        if version > 0, p + 4 <= b.count {
            let n = Int(b[p]) << 24 | Int(b[p + 1]) << 16 | Int(b[p + 2]) << 8 | Int(b[p + 3])
            p += 4
            for _ in 0..<min(n, 32) where p + 16 <= b.count { kids.append(hexUUID(Array(b[p..<p + 16]))); p += 16 }
        }
        var dataSize = 0
        if p + 4 <= b.count { dataSize = Int(b[p]) << 24 | Int(b[p + 1]) << 16 | Int(b[p + 2]) << 8 | Int(b[p + 3]) }
        var s = "PSSH v\(version) · \(drmName(sys) ?? sys)"
        if !kids.isEmpty { s += " · KID \(kids.joined(separator: ", "))" }
        s += " · \(dataSize) bytes of system data"
        return s
    }

    static func hexUUID(_ b: [UInt8]) -> String {
        let h = b.map { String(format: "%02x", $0) }.joined()
        let a = Array(h)
        guard a.count == 32 else { return h }
        return String(a[0..<8]) + "-" + String(a[8..<12]) + "-" + String(a[12..<16]) + "-" + String(a[16..<20]) + "-" + String(a[20..<32])
    }

    // MARK: Time

    /// ISO 8601 duration ("PT1H2M3.5S", "P1DT2H", "-PT5S") in seconds.
    static func isoDuration(_ s: String) -> Double? {
        var str = s.trimmingCharacters(in: .whitespaces)
        var sign = 1.0
        if str.hasPrefix("-") { sign = -1; str.removeFirst() }
        guard str.hasPrefix("P") else { return nil }
        str.removeFirst()
        var total = 0.0, num = "", inTime = false, any = false
        for ch in str {
            if ch == "T" { inTime = true; continue }
            if ch.isNumber || ch == "." || ch == "," { num.append(ch == "," ? "." : ch); continue }
            guard let v = Double(num) else { return nil }
            num = ""
            any = true
            switch (ch, inTime) {
            case ("Y", false): total += v * 365 * 86400
            case ("M", false): total += v * 30 * 86400
            case ("W", false): total += v * 7 * 86400
            case ("D", false): total += v * 86400
            case ("H", true): total += v * 3600
            case ("M", true): total += v * 60
            case ("S", true): total += v
            default: return nil
            }
        }
        return any && num.isEmpty ? sign * total : nil
    }

    static func isoDurationString(_ seconds: Double) -> String {
        var s = "PT"
        var r = seconds
        let h = Int(r / 3600); r -= Double(h) * 3600
        let m = Int(r / 60); r -= Double(m) * 60
        if h > 0 { s += "\(h)H" }
        if m > 0 { s += "\(m)M" }
        if r > 0.0005 || (h == 0 && m == 0) { s += r == r.rounded() ? "\(Int(r))S" : String(format: "%.3fS", r).replacingOccurrences(of: "0+S$", with: "S", options: .regularExpression) }
        return s
    }

    /// "00:01:02.345", "1:02.3", "00:01:02,345", "01:02:03:12" (frames need `fps`) → seconds.
    static func timestamp(_ s: String, fps: Double = 25) -> Double? {
        let t = s.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty, t.first!.isNumber else { return nil }
        let norm = t.replacingOccurrences(of: ",", with: ".")
        let fields = norm.split(separator: ":", omittingEmptySubsequences: false)
        guard fields.count >= 2, fields.count <= 4 else { return nil }
        var parts: [Double] = []
        for f in fields { guard let v = Double(f) else { return nil }; parts.append(v) }
        if fields.count == 4 { return parts[0] * 3600 + parts[1] * 60 + parts[2] + parts[3] / fps }   // SMPTE
        if fields.count == 3 { return parts[0] * 3600 + parts[1] * 60 + parts[2] }
        return parts[0] * 60 + parts[1]
    }

    /// Seconds → "01:02:03.450" (hours always shown) or "02:03.450" (`short` drops zero hours).
    static func clock(_ seconds: Double, short: Bool = false, ms: Bool = true, comma: Bool = false) -> String {
        let neg = seconds < 0
        let total = Int((abs(seconds) * 1000).rounded())
        let h = total / 3_600_000, m = (total / 60_000) % 60, s = (total / 1000) % 60, f = total % 1000
        var out = short && h == 0 ? String(format: "%02d:%02d", m, s) : String(format: "%02d:%02d:%02d", h, m, s)
        if ms { out += String(format: "%@%03d", comma ? "," : ".", f) }
        return (neg ? "-" : "") + out
    }

    /// A friendly length: "4 min 03 s", "1 h 02 min", "12.5 s".
    static func humanDuration(_ s: Double) -> String {
        if s.isNaN || s.isInfinite { return "—" }
        if s < 60 { return s == s.rounded() ? "\(Int(s)) s" : String(format: "%.3g s", s) }
        let t = Int(s.rounded())
        if t < 3600 { return String(format: "%d min %02d s", t / 60, t % 60) }
        return String(format: "%d h %02d min %02d s", t / 3600, (t / 60) % 60, t % 60)
    }

    // MARK: Sizes

    static func bitrate(_ bps: Double) -> String {
        if bps >= 1_000_000 { return String(format: bps >= 10_000_000 ? "%.0f Mbps" : "%.2f Mbps", bps / 1_000_000).replacingOccurrences(of: ".00 ", with: " ") }
        if bps >= 1000 { return String(format: "%.0f kbps", bps / 1000) }
        return String(format: "%.0f bps", bps)
    }

    /// "1920x1080" → "1080p · 16:9".
    static func resolutionLabel(width w: Int, height h: Int) -> String {
        guard w > 0, h > 0 else { return "" }
        let short = min(w, h)
        let name: String
        switch short {
        case 2160...: name = "4K"
        case 1440..<2160: name = "1440p"
        default: name = "\(short)p"
        }
        func gcd(_ a: Int, _ b: Int) -> Int { b == 0 ? a : gcd(b, a % b) }
        let g = gcd(w, h)
        var ratio = "\(w / g):\(h / g)"
        let r = Double(w) / Double(h)
        for (n, v) in [("16:9", 16.0 / 9), ("4:3", 4.0 / 3), ("21:9", 21.0 / 9), ("9:16", 9.0 / 16), ("1:1", 1.0)] where abs(r - v) < 0.02 { ratio = n }
        return "\(name) · \(ratio)"
    }

    // MARK: Language

    static func languageName(_ tag: String) -> String? {
        let t = tag.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty, t.count <= 16 else { return nil }
        let name = Locale(identifier: "en").localizedString(forIdentifier: t.replacingOccurrences(of: "_", with: "-"))
        return name == t ? nil : name
    }

    // MARK: Text helpers

    /// Resolves a (possibly relative) reference against a base, like a player would.
    static func resolve(_ ref: String, base: URL?) -> URL? {
        let r = ref.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !r.isEmpty else { return nil }
        if let u = URL(string: r), u.scheme != nil { return u }
        let escaped = r.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed.union(CharacterSet(charactersIn: "%#"))) ?? r
        if let base { return URL(string: escaped, relativeTo: base)?.absoluteURL }
        return nil
    }
}

/// A finding of a linter, with the line it's about (zero-based).
struct StreamProblem: Equatable {
    enum Severity: Int, Comparable { case info, warning, error
        static func < (a: Severity, b: Severity) -> Bool { a.rawValue < b.rawValue }
    }
    var severity: Severity
    var line: Int
    var message: String
    /// The text it's about (UTF-16 range), underlined in the editor; nil for the whole line.
    var range: NSRange? = nil
}

/// A reference in the text that can be opened: a playlist, segment, subtitle file, ad tag…
struct StreamLink {
    enum Kind { case playlist, manifest, media, subtitle, key, ad, tracking, web, image, other }
    var range: NSRange
    var raw: String
    var kind: Kind
}

extension StreamLink.Kind {
    /// From what a URL looks like (its extension; ad servers rarely have one).
    static func guess(_ s: String) -> StreamLink.Kind {
        let path = (URL(string: s)?.path ?? s).lowercased()
        let ext = (path as NSString).pathExtension
        switch ext {
        case "m3u8", "m3u": return .playlist
        case "mpd", "ism", "isml": return .manifest
        case "ts", "m4s", "mp4", "m4v", "m4a", "aac", "ac3", "ec3", "mp3", "cmfv", "cmfa", "webm", "mov", "fmp4", "mkv": return .media
        case "vtt", "webvtt", "srt", "ttml", "dfxp", "sbv", "ass", "ssa": return .subtitle
        case "xml" where path.contains("caption") || path.contains("subtitle"): return .subtitle
        case "xml", "json": return .other
        case "key", "bin": return .key
        case "png", "jpg", "jpeg", "gif", "webp", "svg": return .image
        case "js", "html", "htm": return .web
        default: return .other
        }
    }
}
