import Foundation

/// HLS playlists (RFC 8216 and its successor draft, including Low-Latency HLS): master and media
/// playlists parsed into the inspector's cards, links for every URI, and a linter with the rules
/// players and Apple's authoring spec actually enforce.
enum HLSAnalyzer {
    struct Attr { var name: String; var value: String; var quoted: Bool; var valueRange: NSRange }

    /// `NAME=VALUE,NAME="quoted, value"` → attributes, with where each value sits in the text.
    static func attributes(_ s: String, base: Int) -> [Attr] {
        let u = Array(s.utf16)
        var out: [Attr] = []
        var i = 0
        while i < u.count {
            while i < u.count && (u[i] == 0x20 || u[i] == 0x2C) { i += 1 }
            var j = i
            while j < u.count && u[j] != 0x3D && u[j] != 0x2C { j += 1 }
            guard j < u.count, u[j] == 0x3D else {
                if j > i { out.append(Attr(name: "", value: String(utf16CodeUnits: Array(u[i..<j]), count: j - i), quoted: false, valueRange: NSRange(location: base + i, length: j - i))) }
                i = j + 1; continue
            }
            let name = String(utf16CodeUnits: Array(u[i..<j]), count: j - i).trimmingCharacters(in: .whitespaces)
            var k = j + 1
            if k < u.count, u[k] == 0x22 {
                var e = k + 1
                while e < u.count && u[e] != 0x22 { e += 1 }
                out.append(Attr(name: name, value: String(utf16CodeUnits: Array(u[(k + 1)..<e]), count: e - k - 1), quoted: true,
                                valueRange: NSRange(location: base + k + 1, length: e - k - 1)))
                k = e + 1
            } else {
                var e = k
                while e < u.count && u[e] != 0x2C { e += 1 }
                out.append(Attr(name: name, value: String(utf16CodeUnits: Array(u[k..<e]), count: e - k).trimmingCharacters(in: .whitespaces), quoted: false,
                                valueRange: NSRange(location: base + k, length: e - k)))
                k = e
            }
            i = k
        }
        return out
    }

    struct Variant {
        var line: Int
        var attrs: [String: String]
        var uri: String?
        var uriLine: Int?
        var bandwidth: Double { Double(attrs["BANDWIDTH"] ?? "") ?? 0 }
    }

    static let knownTags: Set<String> = [
        "#EXTM3U", "#EXTINF", "#EXT-X-VERSION", "#EXT-X-TARGETDURATION", "#EXT-X-MEDIA-SEQUENCE", "#EXT-X-DISCONTINUITY-SEQUENCE",
        "#EXT-X-ENDLIST", "#EXT-X-PLAYLIST-TYPE", "#EXT-X-I-FRAMES-ONLY", "#EXT-X-BYTERANGE", "#EXT-X-DISCONTINUITY", "#EXT-X-KEY",
        "#EXT-X-MAP", "#EXT-X-PROGRAM-DATE-TIME", "#EXT-X-GAP", "#EXT-X-BITRATE", "#EXT-X-PART", "#EXT-X-PART-INF",
        "#EXT-X-SERVER-CONTROL", "#EXT-X-PRELOAD-HINT", "#EXT-X-RENDITION-REPORT", "#EXT-X-SKIP", "#EXT-X-DATERANGE",
        "#EXT-X-MEDIA", "#EXT-X-STREAM-INF", "#EXT-X-I-FRAME-STREAM-INF", "#EXT-X-SESSION-DATA", "#EXT-X-SESSION-KEY",
        "#EXT-X-CONTENT-STEERING", "#EXT-X-INDEPENDENT-SEGMENTS", "#EXT-X-START", "#EXT-X-DEFINE", "#EXT-X-CUE-OUT",
        "#EXT-X-CUE-OUT-CONT", "#EXT-X-CUE-IN", "#EXT-X-CUE", "#EXT-OATCLS-SCTE35", "#EXT-X-SCTE35", "#EXT-X-ASSET",
        "#EXT-X-SPLICEPOINT-SCTE35", "#EXT-X-TILES", "#EXT-X-IMAGES-ONLY", "#EXT-X-IMAGE-STREAM-INF", "#EXT-X-ALLOW-CACHE",
        "#EXT-X-CUE-SPAN", "#EXT-X-PLACEMENT-OPPORTUNITY", "#EXT-X-SEGMENT-TYPE",
    ]
    static let masterTags: Set<String> = ["#EXT-X-MEDIA", "#EXT-X-STREAM-INF", "#EXT-X-I-FRAME-STREAM-INF", "#EXT-X-SESSION-DATA", "#EXT-X-SESSION-KEY", "#EXT-X-CONTENT-STEERING", "#EXT-X-IMAGE-STREAM-INF"]
    static let mediaTags: Set<String> = ["#EXTINF", "#EXT-X-TARGETDURATION", "#EXT-X-MEDIA-SEQUENCE", "#EXT-X-ENDLIST", "#EXT-X-PLAYLIST-TYPE", "#EXT-X-PART", "#EXT-X-PART-INF", "#EXT-X-BYTERANGE", "#EXT-X-DISCONTINUITY", "#EXT-X-MAP"]

    static func report(_ ns: NSString) -> StreamReport {
        let L = TextLines(ns)
        var r = StreamReport()
        // First pass: which kind of playlist.
        var isMaster = false, isMedia = false
        for i in 0..<L.count {
            let s = L[i]
            guard s.hasPrefix("#EXT") else { continue }
            let tag = String(s.prefix { $0 != ":" })
            if masterTags.contains(tag) { isMaster = true }
            if mediaTags.contains(tag) { isMedia = true }
        }
        if let first = (0..<L.count).first(where: { !L[$0].trimmingCharacters(in: .whitespaces).isEmpty }) {
            if !L[first].hasPrefix("#EXTM3U") { r.problem(.error, first, "A playlist must start with #EXTM3U", L.ranges[first]) }
            else if L[first].hasPrefix("\u{FEFF}") { r.problem(.warning, first, "Byte-order mark before #EXTM3U: some players refuse it") }
        }
        if isMaster && isMedia {
            r.problem(.error, 0, "Mixes master playlist tags (variants, renditions) with media playlist tags (segments): players will reject it")
        }
        if isMaster { master(L, &r) } else { media(L, &r) }
        r.playable = true
        r.problems.sort { ($0.line, -$0.severity.rawValue) < ($1.line, -$1.severity.rawValue) }
        return r
    }

    // MARK: Common

    private static func version(_ L: TextLines) -> (Int, Int)? {
        for i in 0..<L.count where L[i].hasPrefix("#EXT-X-VERSION:") {
            return (Int(L[i].dropFirst(15).trimmingCharacters(in: .whitespaces)) ?? 0, i)
        }
        return nil
    }

    /// Tag name, attribute text and where the attributes start.
    private static func split(_ L: TextLines, _ i: Int) -> (tag: String, rest: String, base: Int) {
        let s = L[i]
        guard let colon = s.firstIndex(of: ":") else { return (s.trimmingCharacters(in: .whitespaces), "", L.ranges[i].location + (s as NSString).length) }
        let tag = String(s[..<colon])
        let rest = String(s[s.index(after: colon)...])
        return (tag, rest, L.ranges[i].location + (tag as NSString).length + 1)
    }

    private static func dict(_ a: [Attr]) -> [String: String] {
        var d: [String: String] = [:]
        for x in a where !x.name.isEmpty { d[x.name] = x.value }
        return d
    }

    private static func uriLink(_ L: TextLines, _ i: Int, kind: StreamLink.Kind, _ r: inout StreamReport) -> String {
        let s = L[i]
        let lead = s.prefix { $0 == " " || $0 == "\t" }.count
        let trimmed = s.trimmingCharacters(in: .whitespaces)
        if s.hasSuffix(" ") || s.hasSuffix("\t") { r.problem(.warning, i, "Trailing whitespace after a URI: some servers and CDNs treat it as part of the path") }
        r.links.append(StreamLink(range: NSRange(location: L.ranges[i].location + lead, length: (trimmed as NSString).length), raw: trimmed, kind: kind))
        if trimmed.hasPrefix("http://") { r.problem(.info, i, "Plain http:// URI: blocked as mixed content on https pages and by App Transport Security") }
        return trimmed
    }

    private static func attrLink(_ a: [Attr], _ name: String, kind: StreamLink.Kind, _ r: inout StreamReport) {
        guard let x = a.first(where: { $0.name == name }), !x.value.isEmpty else { return }
        r.links.append(StreamLink(range: x.valueRange, raw: x.value, kind: kind))
    }

    // MARK: Master playlist

    private static func master(_ L: TextLines, _ r: inout StreamReport) {
        var variants: [Variant] = []
        var iframes: [Variant] = []
        var media: [(line: Int, attrs: [String: String])] = []
        var sessionKeys: [(Int, [String: String])] = []
        var sessionData: [(Int, [String: String])] = []
        var steering: [String: String]?
        var independent = false
        var pending: Variant?
        let ver = version(L)
        for i in 0..<L.count {
            let s = L[i]
            let t = s.trimmingCharacters(in: .whitespaces)
            if t.isEmpty { continue }
            if !t.hasPrefix("#") {
                if var v = pending {
                    v.uri = uriLink(L, i, kind: StreamLink.Kind.guess(t) == .other ? .playlist : StreamLink.Kind.guess(t), &r)
                    v.uriLine = i
                    variants.append(v)
                    pending = nil
                } else {
                    _ = uriLink(L, i, kind: StreamLink.Kind.guess(t), &r)
                    r.problem(.error, i, "A URI with no #EXT-X-STREAM-INF before it")
                }
                continue
            }
            guard t.hasPrefix("#EXT") else { continue }
            let (tag, rest, base) = split(L, i)
            let a = attributes(rest, base: base)
            let d = dict(a)
            if pending != nil {
                r.problem(.error, pending!.line, "#EXT-X-STREAM-INF must be followed by the variant's URI")
                pending = nil
            }
            if !knownTags.contains(tag) && tag.hasPrefix("#EXT-X-") {
                r.problem(.info, i, "Unknown tag \(tag): players ignore it")
            }
            switch tag {
            case "#EXT-X-STREAM-INF":
                pending = Variant(line: i, attrs: d)
                lintVariant(d, line: i, &r)
            case "#EXT-X-I-FRAME-STREAM-INF":
                iframes.append(Variant(line: i, attrs: d, uri: d["URI"]))
                attrLink(a, "URI", kind: .playlist, &r)
                if d["URI"] == nil { r.problem(.error, i, "#EXT-X-I-FRAME-STREAM-INF needs a URI attribute") }
                if d["BANDWIDTH"] == nil { r.problem(.error, i, "#EXT-X-I-FRAME-STREAM-INF needs BANDWIDTH") }
            case "#EXT-X-MEDIA":
                media.append((i, d))
                attrLink(a, "URI", kind: d["TYPE"] == "SUBTITLES" || d["TYPE"] == "AUDIO" || d["TYPE"] == "VIDEO" ? .playlist : .other, &r)
                lintMedia(d, line: i, &r)
            case "#EXT-X-SESSION-KEY":
                sessionKeys.append((i, d))
                attrLink(a, "URI", kind: .key, &r)
                if d["METHOD"] == "NONE" { r.problem(.error, i, "#EXT-X-SESSION-KEY can't have METHOD=NONE") }
            case "#EXT-X-SESSION-DATA":
                sessionData.append((i, d))
                attrLink(a, "URI", kind: .other, &r)
                if d["DATA-ID"] == nil { r.problem(.error, i, "#EXT-X-SESSION-DATA needs DATA-ID") }
                if (d["VALUE"] == nil) == (d["URI"] == nil) { r.problem(.error, i, "#EXT-X-SESSION-DATA needs exactly one of VALUE or URI") }
            case "#EXT-X-CONTENT-STEERING":
                steering = d
                attrLink(a, "SERVER-URI", kind: .other, &r)
            case "#EXT-X-INDEPENDENT-SEGMENTS": independent = true
            case "#EXT-X-IMAGE-STREAM-INF":
                attrLink(a, "URI", kind: .playlist, &r)
            default: break
            }
        }
        if let p = pending { r.problem(.error, p.line, "#EXT-X-STREAM-INF at the end, with no URI after it") }

        // Groups: referenced and defined.
        var groups: [String: [String: [Int]]] = ["AUDIO": [:], "VIDEO": [:], "SUBTITLES": [:], "CLOSED-CAPTIONS": [:]]
        for m in media { if let t = m.attrs["TYPE"], let g = m.attrs["GROUP-ID"] { groups[t, default: [:]][g, default: []].append(m.line) } }
        var used: Set<String> = []
        for v in variants {
            for t in ["AUDIO", "VIDEO", "SUBTITLES", "CLOSED-CAPTIONS"] {
                guard let g = v.attrs[t], !(t == "CLOSED-CAPTIONS" && g == "NONE") else { continue }
                used.insert(t + "/" + g)
                if groups[t]?[g] == nil { r.problem(.error, v.line, "\(t)=\"\(g)\" names a group with no #EXT-X-MEDIA TYPE=\(t)") }
            }
        }
        for (t, gs) in groups {
            for (g, lines) in gs {
                if !used.contains(t + "/" + g) { r.problem(.info, lines[0], "\(t) group \"\(g)\" isn't used by any variant") }
                let defaults = lines.filter { l in media.first { $0.line == l }?.attrs["DEFAULT"] == "YES" }
                if defaults.count > 1 { r.problem(.warning, defaults[1], "More than one DEFAULT=YES rendition in \(t) group \"\(g)\"") }
                var names: [String: Int] = [:]
                for l in lines {
                    guard let n = media.first(where: { $0.line == l })?.attrs["NAME"] else { continue }
                    if let first = names[n] { r.problem(.error, l, "Duplicate NAME \"\(n)\" in \(t) group \"\(g)\" (first on line \(first + 1))") }
                    names[n] = l
                }
            }
        }
        // Variants: duplicates, ordering, codecs consistency.
        var seen: [String: Int] = [:]
        for v in variants {
            guard let u = v.uri else { continue }
            let key = u + "|" + (v.attrs["AUDIO"] ?? "")
            if let f = seen[key] { r.problem(.warning, v.line, "Same variant URI as line \(f + 1)") }
            seen[key] = v.line
        }
        if let (vv, vl) = ver {
            let usesKeyFormat = sessionKeys.contains { $0.1["KEYFORMAT"] != nil }
            if usesKeyFormat && vv < 5 { r.problem(.warning, vl, "KEYFORMAT needs EXT-X-VERSION 5 or later") }
            if steering != nil && vv < 7 { r.problem(.info, vl, "Content steering is usually paired with EXT-X-VERSION 7+") }
        }
        if !variants.isEmpty && !independent { r.problem(.info, 0, "No #EXT-X-INDEPENDENT-SEGMENTS: Apple's authoring spec asks for it when every segment starts with a key frame") }
        if variants.count > 1 && iframes.isEmpty { r.problem(.info, 0, "No I-frame playlists (#EXT-X-I-FRAME-STREAM-INF): scrubbing previews and fast-forward won't have thumbnails") }

        // Cards.
        let rendCount = media.count
        r.title = "HLS Master Playlist"
        r.subtitle = "\(variants.count) variant\(variants.count == 1 ? "" : "s")" + (rendCount > 0 ? " · \(rendCount) rendition\(rendCount == 1 ? "" : "s")" : "")
            + (iframes.isEmpty ? "" : " · \(iframes.count) I-frame")
        r.badges.append(.init(text: "Master", tone: .accent))
        if let (v, _) = ver { r.badges.append(.init(text: "v\(v)", tone: .neutral)) }
        if independent { r.badges.append(.init(text: "Independent segments", tone: .good)) }
        if steering != nil { r.badges.append(.init(text: "Content steering", tone: .accent)) }
        if let k = sessionKeys.first { r.badges.append(.init(text: "Session key \(k.1["METHOD"] ?? "")", tone: .warn)) }
        let ranges = Set(variants.compactMap { $0.attrs["VIDEO-RANGE"] })
        if ranges.contains("PQ") { r.badges.append(.init(text: "HDR10 / PQ", tone: .accent)) }
        if ranges.contains("HLG") { r.badges.append(.init(text: "HLG", tone: .accent)) }
        if variants.contains(where: { ($0.attrs["CODECS"] ?? "").contains("dvh") }) { r.badges.append(.init(text: "Dolby Vision", tone: .accent)) }
        if variants.contains(where: { ($0.attrs["CODECS"] ?? "").contains("ec-3") || ($0.attrs["CODECS"] ?? "").contains("ac-3") }) { r.badges.append(.init(text: "Dolby audio", tone: .neutral)) }

        var facts: [StreamReport.Fact] = []
        if !variants.isEmpty {
            let bws = variants.map(\.bandwidth)
            facts.append(.init(label: "Bitrates", value: "\(StreamKit.bitrate(bws.min()!)) – \(StreamKit.bitrate(bws.max()!))"))
            let res = Set(variants.compactMap { $0.attrs["RESOLUTION"] })
            if !res.isEmpty {
                let sorted = res.compactMap { s -> (Int, Int)? in let p = s.split(separator: "x").compactMap { Int($0) }; return p.count == 2 ? (p[0], p[1]) : nil }.sorted { $0.1 < $1.1 }
                facts.append(.init(label: "Resolutions", value: sorted.map { "\($0.1)p" }.joined(separator: " · ")))
            }
            let codecs = Set(variants.flatMap { ($0.attrs["CODECS"] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } })
            for c in codecs.sorted() {
                facts.append(.init(label: c, value: StreamKit.describeCodec(c) ?? "unknown codec"))
            }
            let fps = Set(variants.compactMap { $0.attrs["FRAME-RATE"] })
            if !fps.isEmpty { facts.append(.init(label: "Frame rates", value: fps.sorted().joined(separator: " · "))) }
            facts.append(.init(label: "First variant", value: variantLabel(variants[0]) + " (players start here)", line: variants[0].line))
        }
        if let s = steering { facts.append(.init(label: "Steering", value: (s["SERVER-URI"] ?? "") + (s["PATHWAY-ID"].map { " · default pathway \($0)" } ?? ""))) }
        for (l, d) in sessionData { facts.append(.init(label: d["DATA-ID"] ?? "session data", value: d["VALUE"] ?? d["URI"] ?? "", line: l)) }
        r.cards.append(.player)
        if !facts.isEmpty { r.cards.append(.facts("Overview", facts)) }

        let rungs = variants.map { v -> StreamReport.Rung in
            let codecs = (v.attrs["CODECS"] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            let kind: StreamKit.Media = codecs.contains { StreamKit.mediaKind($0) == .video } || v.attrs["RESOLUTION"] != nil ? .video : .audio
            var detail = codecs.map(StreamKit.shortCodec).joined(separator: " + ")
            if let f = v.attrs["FRAME-RATE"] { detail += " · \(f) fps" }
            if let a = v.attrs["AVERAGE-BANDWIDTH"], let ab = Double(a) { detail += " · avg \(StreamKit.bitrate(ab))" }
            if let a = v.attrs["AUDIO"] { detail += " · audio \(a)" }
            if let h = v.attrs["HDCP-LEVEL"], h != "NONE" { detail += " · \(h)" }
            if let pw = v.attrs["PATHWAY-ID"] { detail += " · pathway \(pw)" }
            return .init(bandwidth: v.bandwidth, label: variantLabel(v), detail: detail, line: v.line, uri: v.uri, kind: kind)
        }
        if !rungs.isEmpty { r.cards.append(.ladder("Bitrate ladder", rungs)) }

        if !media.isEmpty {
            let rows = media.map { m -> StreamReport.Row in
                let d = m.attrs
                var flags: [String] = []
                if d["DEFAULT"] == "YES" { flags.append("default") }
                if d["AUTOSELECT"] == "YES" { flags.append("auto") }
                if d["FORCED"] == "YES" { flags.append("forced") }
                if let c = d["CHARACTERISTICS"] { flags.append(c.replacingOccurrences(of: "public.accessibility.", with: "")) }
                let lang = d["LANGUAGE"].map { l in StreamKit.languageName(l).map { "\($0) (\(l))" } ?? l } ?? "—"
                let extra = d["CHANNELS"].map { "\($0) ch" } ?? d["INSTREAM-ID"] ?? ""
                return .init(cells: [d["TYPE"]?.capitalized ?? "?", d["GROUP-ID"] ?? "", d["NAME"] ?? "", lang, extra, flags.joined(separator: ", ")],
                             line: m.line, open: d["URI"], play: d["TYPE"] == "AUDIO" ? d["URI"] : nil)
            }
            r.cards.append(.table(title: "Renditions", columns: ["Type", "Group", "Name", "Language", "", "Flags"], rows: rows, note: nil))
        }
        CaptionInfo.hls(variants: variants.map { ($0.line, $0.attrs) }, media: media, &r)
        if !iframes.isEmpty {
            let rows = iframes.map { v in
                StreamReport.Row(cells: [v.attrs["RESOLUTION"] ?? "", StreamKit.bitrate(v.bandwidth), v.attrs["CODECS"] ?? ""], line: v.line, open: v.uri)
            }
            r.cards.append(.table(title: "I-frame playlists", columns: ["Resolution", "Bandwidth", "Codecs"], rows: rows, note: nil))
        }
    }

    private static func variantLabel(_ v: Variant) -> String {
        var s = ""
        if let res = v.attrs["RESOLUTION"] {
            let p = res.split(separator: "x").compactMap { Int($0) }
            s = p.count == 2 ? "\(p[1])p" : res
        } else {
            let codecs = (v.attrs["CODECS"] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            s = codecs.contains { StreamKit.mediaKind($0) == .video } ? "video" : "audio"
        }
        return s + " · " + StreamKit.bitrate(v.bandwidth)
    }

    private static func lintVariant(_ d: [String: String], line i: Int, _ r: inout StreamReport) {
        if d["BANDWIDTH"] == nil { r.problem(.error, i, "#EXT-X-STREAM-INF needs BANDWIDTH") }
        else if Double(d["BANDWIDTH"]!) == nil { r.problem(.error, i, "BANDWIDTH must be a whole number of bits per second") }
        if let a = d["AVERAGE-BANDWIDTH"].flatMap(Double.init), let b = d["BANDWIDTH"].flatMap(Double.init), a > b {
            r.problem(.warning, i, "AVERAGE-BANDWIDTH (\(StreamKit.bitrate(a))) is above the peak BANDWIDTH (\(StreamKit.bitrate(b)))")
        }
        guard let codecs = d["CODECS"] else {
            r.problem(.warning, i, "No CODECS: players have to download segments to know whether they can play this variant")
            return
        }
        let list = codecs.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        for c in list where StreamKit.describeCodec(c) == nil {
            r.problem(.warning, i, "Unrecognised codec \"\(c)\"")
        }
        let hasVideo = list.contains { StreamKit.mediaKind($0) == .video }
        if hasVideo && d["RESOLUTION"] == nil { r.problem(.warning, i, "A video variant without RESOLUTION") }
        if hasVideo && d["FRAME-RATE"] == nil { r.problem(.info, i, "No FRAME-RATE: Apple's authoring spec asks for it on video variants") }
        if let res = d["RESOLUTION"], res.split(separator: "x").compactMap({ Int($0) }).count != 2 { r.problem(.error, i, "RESOLUTION must be WIDTHxHEIGHT, like 1920x1080") }
        if d["AUDIO"] != nil && !list.contains(where: { StreamKit.mediaKind($0) == .audio }) {
            r.problem(.warning, i, "Names an AUDIO group but CODECS lists no audio codec")
        }
        if let range = d["VIDEO-RANGE"], !["SDR", "PQ", "HLG"].contains(range) { r.problem(.error, i, "VIDEO-RANGE must be SDR, PQ or HLG") }
        if list.contains(where: { $0.hasPrefix("hev1") }) { r.problem(.info, i, "hev1 (parameter sets in-band) won't play on Apple devices; use hvc1") }
    }

    private static func lintMedia(_ d: [String: String], line i: Int, _ r: inout StreamReport) {
        let type = d["TYPE"] ?? ""
        if !["AUDIO", "VIDEO", "SUBTITLES", "CLOSED-CAPTIONS"].contains(type) { r.problem(.error, i, "#EXT-X-MEDIA TYPE must be AUDIO, VIDEO, SUBTITLES or CLOSED-CAPTIONS") }
        if d["GROUP-ID"] == nil { r.problem(.error, i, "#EXT-X-MEDIA needs GROUP-ID") }
        if d["NAME"] == nil { r.problem(.error, i, "#EXT-X-MEDIA needs NAME") }
        if type == "SUBTITLES" && d["URI"] == nil { r.problem(.error, i, "SUBTITLES renditions need a URI") }
        if type == "CLOSED-CAPTIONS" {
            if d["URI"] != nil { r.problem(.error, i, "CLOSED-CAPTIONS renditions must not have a URI (they're in the video)") }
            if d["INSTREAM-ID"] == nil { r.problem(.error, i, "CLOSED-CAPTIONS renditions need INSTREAM-ID (CC1…CC4 or SERVICE1…)") }
        }
        if d["FORCED"] != nil && type != "SUBTITLES" { r.problem(.error, i, "FORCED is only for SUBTITLES") }
        if d["DEFAULT"] == "YES" && d["AUTOSELECT"] == "NO" { r.problem(.error, i, "DEFAULT=YES needs AUTOSELECT=YES") }
        if (type == "AUDIO" || type == "SUBTITLES") && d["LANGUAGE"] == nil { r.problem(.warning, i, "No LANGUAGE: players can't match it to the viewer's language settings") }
        if let l = d["LANGUAGE"], StreamKit.languageName(l) == nil { r.problem(.warning, i, "\"\(l)\" isn't a language tag players recognise (use BCP 47, like en or pt-BR)") }
        if type == "AUDIO", d["CHANNELS"] == nil { r.problem(.info, i, "No CHANNELS: Apple's authoring spec asks for it on audio renditions") }
    }

    // MARK: Media playlist

    private static func media(_ L: TextLines, _ r: inout StreamReport) {
        var target: Double?, targetLine = 0
        var mediaSequence = 0
        var playlistType: String?
        var endList = false
        var iframesOnly = false
        var segments: [StreamReport.Segment] = []
        var pendingDuration: Double?, pendingLine = 0, pendingTitle = ""
        var discontinuity = false, gap = false
        var key: [String: String]? = nil
        var keys: [(Int, [String: String])] = []
        var map: [String: String]?
        var maps: [(Int, [String: String])] = []
        var pdtFirst: Date?, pdtLast: Date?, pdtExpected: Date?
        var inAd = false
        var adStart: (line: Int, planned: Double?, accumulated: Double)?
        var breaks: [StreamReport.Break] = []
        var scte: [(line: Int, text: String, decoded: SCTE35)] = []
        var marker: String?
        var partTarget: Double?
        var parts = 0
        var serverControl: [String: String]?
        var preloads = 0
        var floatDurations = false
        var usesByterange = false
        var elapsed = 0.0
        var dateranges: [(Int, [String: String])] = []
        let ver = version(L)
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let iso2 = ISO8601DateFormatter()
        func date(_ s: String) -> Date? { iso.date(from: s) ?? iso2.date(from: s) }

        func addSCTE(_ text: String, line i: Int, _ sourceRange: NSRange?) {
            let d = SCTE35(text: text)
            scte.append((i, text, d))
            if let e = d.error { r.problem(.error, i, "SCTE-35 can't be decoded: \(e)", sourceRange) }
            else if !d.crcOK { r.problem(.warning, i, "SCTE-35 CRC_32 doesn't match: the message was altered or truncated", sourceRange) }
        }

        for i in 0..<L.count {
            let s = L[i]
            let t = s.trimmingCharacters(in: .whitespaces)
            if t.isEmpty { continue }
            if !t.hasPrefix("#") {
                let uri = uriLink(L, i, kind: StreamLink.Kind.guess(t) == .other ? .media : StreamLink.Kind.guess(t), &r)
                _ = uri
                guard let d = pendingDuration else {
                    if !iframesOnly { r.problem(.error, i, "A segment URI with no #EXTINF before it") }
                    continue
                }
                if let tg = target, d.rounded() > tg, !iframesOnly {
                    r.problem(.error, pendingLine, String(format: "Segment is %.3f s, longer than #EXT-X-TARGETDURATION (%g s) once rounded: players may stall or reject the playlist", d, tg))
                }
                var seg = StreamReport.Segment(duration: d, line: pendingLine, discontinuity: discontinuity, gap: gap, inAd: inAd,
                                               encrypted: key != nil && key?["METHOD"] != "NONE", marker: marker)
                if seg.gap { seg.inAd = inAd }
                segments.append(seg)
                if let last = pdtLast { pdtExpected = last.addingTimeInterval(d); pdtLast = nil } else if let e = pdtExpected { pdtExpected = e.addingTimeInterval(d) }
                if adStart != nil { adStart!.accumulated += d }
                elapsed += d
                pendingDuration = nil; discontinuity = false; gap = false; marker = nil
                _ = pendingTitle
                continue
            }
            guard t.hasPrefix("#EXT") else { continue }
            let (tag, rest, base) = split(L, i)
            let a = attributes(rest, base: base)
            let d = dict(a)
            if !knownTags.contains(tag) && tag.hasPrefix("#EXT-X-") { r.problem(.info, i, "Unknown tag \(tag): players ignore it") }
            switch tag {
            case "#EXT-X-TARGETDURATION":
                target = Double(rest.trimmingCharacters(in: .whitespaces)); targetLine = i
                if target == nil || rest.contains(".") { r.problem(.error, i, "#EXT-X-TARGETDURATION must be a whole number of seconds") }
            case "#EXT-X-MEDIA-SEQUENCE": mediaSequence = Int(rest.trimmingCharacters(in: .whitespaces)) ?? 0
            case "#EXT-X-PLAYLIST-TYPE":
                playlistType = rest.trimmingCharacters(in: .whitespaces)
                if playlistType != "VOD" && playlistType != "EVENT" { r.problem(.error, i, "#EXT-X-PLAYLIST-TYPE must be VOD or EVENT") }
            case "#EXT-X-ENDLIST": endList = true
            case "#EXT-X-I-FRAMES-ONLY": iframesOnly = true
            case "#EXTINF":
                let parts = rest.split(separator: ",", maxSplits: 1, omittingEmptySubsequences: false)
                let ds = parts.first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
                if pendingDuration != nil { r.problem(.error, pendingLine, "#EXTINF with no segment URI after it") }
                guard let dur = Double(ds) else { r.problem(.error, i, "#EXTINF needs a duration in seconds"); continue }
                if ds.contains(".") { floatDurations = true }
                if dur <= 0 { r.problem(.warning, i, "A segment of \(ds) s") }
                pendingDuration = dur; pendingLine = i; pendingTitle = parts.count > 1 ? String(parts[1]) : ""
            case "#EXT-X-BYTERANGE": usesByterange = true
            case "#EXT-X-DISCONTINUITY": discontinuity = true; pdtExpected = nil
            case "#EXT-X-GAP": gap = true
            case "#EXT-X-KEY":
                attrLink(a, "URI", kind: .key, &r)
                let m = d["METHOD"] ?? ""
                if !["NONE", "AES-128", "SAMPLE-AES", "SAMPLE-AES-CTR"].contains(m) { r.problem(.error, i, "METHOD must be NONE, AES-128, SAMPLE-AES or SAMPLE-AES-CTR") }
                if m == "NONE" && (d["URI"] != nil || d["IV"] != nil) { r.problem(.error, i, "METHOD=NONE must not have URI or IV") }
                if m != "NONE" && d["URI"] == nil { r.problem(.error, i, "\(m) needs a key URI") }
                if m == "AES-128", let u = d["URI"], u.hasPrefix("http://") { r.problem(.warning, i, "AES-128 key served over plain http: anyone on the path can read it") }
                if let iv = d["IV"], !(iv.hasPrefix("0x") || iv.hasPrefix("0X")) || iv.count != 34 { r.problem(.error, i, "IV must be a 128-bit hex number like 0x0123…(32 hex digits)") }
                if let kf = d["KEYFORMAT"] {
                    if let name = StreamKit.drmName(kf) { _ = name } else if kf != "identity" { r.problem(.info, i, "KEYFORMAT \"\(kf)\" isn't one BraceBox knows") }
                }
                key = m == "NONE" ? nil : d
                keys.append((i, d))
            case "#EXT-X-MAP":
                attrLink(a, "URI", kind: .media, &r)
                if d["URI"] == nil { r.problem(.error, i, "#EXT-X-MAP needs a URI") }
                map = d
                maps.append((i, d))
            case "#EXT-X-PROGRAM-DATE-TIME":
                let v = rest.trimmingCharacters(in: .whitespaces)
                guard let dt = date(v) else { r.problem(.error, i, "Not an ISO 8601 date-time: \(v)"); continue }
                if pdtFirst == nil { pdtFirst = dt }
                if let e = pdtExpected, abs(dt.timeIntervalSince(e)) > 0.5 {
                    r.problem(.warning, i, String(format: "PROGRAM-DATE-TIME jumps by %+.3f s without a #EXT-X-DISCONTINUITY: drift between wall clock and media time", dt.timeIntervalSince(e)))
                }
                pdtLast = dt
                pdtExpected = dt
            case "#EXT-X-PART-INF": partTarget = d["PART-TARGET"].flatMap(Double.init)
            case "#EXT-X-PART":
                parts += 1
                attrLink(a, "URI", kind: .media, &r)
                if let pd = d["DURATION"].flatMap(Double.init), let pt = partTarget, pd > pt * 1.001 { r.problem(.error, i, String(format: "Part of %.3f s exceeds PART-TARGET %.3f s", pd, pt)) }
                if partTarget == nil { r.problem(.error, i, "#EXT-X-PART without #EXT-X-PART-INF") }
            case "#EXT-X-SERVER-CONTROL": serverControl = d
            case "#EXT-X-PRELOAD-HINT": preloads += 1; attrLink(a, "URI", kind: .media, &r)
            case "#EXT-X-RENDITION-REPORT": attrLink(a, "URI", kind: .playlist, &r)
            case "#EXT-X-DATERANGE":
                dateranges.append((i, d))
                if d["ID"] == nil { r.problem(.error, i, "#EXT-X-DATERANGE needs ID") }
                if d["START-DATE"] == nil { r.problem(.error, i, "#EXT-X-DATERANGE needs START-DATE") }
                else if date(d["START-DATE"]!) == nil { r.problem(.error, i, "START-DATE isn't an ISO 8601 date-time") }
                if d["END-ON-NEXT"] == "YES" && d["CLASS"] == nil { r.problem(.error, i, "END-ON-NEXT=YES needs a CLASS") }
                if d["END-ON-NEXT"] == "YES" && (d["DURATION"] != nil || d["END-DATE"] != nil) { r.problem(.error, i, "END-ON-NEXT can't be used with DURATION or END-DATE") }
                if pdtFirst == nil { r.problem(.warning, i, "#EXT-X-DATERANGE needs at least one #EXT-X-PROGRAM-DATE-TIME in the playlist to be placed on the timeline") }
                for k in ["SCTE35-OUT", "SCTE35-IN", "SCTE35-CMD"] {
                    if let x = a.first(where: { $0.name == k }) { addSCTE(x.value, line: i, x.valueRange) }
                }
                let isOut = d["SCTE35-OUT"] != nil || d["CLASS"]?.contains("ad") == true || (d["X-AD-ID"] != nil)
                let dur = d["DURATION"].flatMap(Double.init) ?? d["PLANNED-DURATION"].flatMap(Double.init)
                if isOut || d["SCTE35-IN"] != nil {
                    breaks.append(.init(time: elapsed, position: StreamKit.clock(elapsed, short: true, ms: false), label: "DATERANGE \(d["ID"] ?? "")" + (d["CLASS"].map { " · \($0)" } ?? ""),
                                        duration: dur, line: i, kind: .mid))
                    marker = d["SCTE35-IN"] != nil ? "in" : "out"
                }
            case "#EXT-X-CUE-OUT", "#EXT-X-CUE":
                let first = rest.split(separator: ",").first.map(String.init) ?? ""
                let planned = Double(first.replacingOccurrences(of: "DURATION=", with: "")) ?? d["DURATION"].flatMap(Double.init)
                if inAd, let s0 = adStart { r.problem(.warning, i, "A second CUE-OUT before the CUE-IN of the break on line \(s0.line + 1)") }
                inAd = true
                adStart = (i, planned, 0)
                marker = "out"
                // A SCTE-35 tag just before (#EXT-OATCLS-SCTE35) describes this same break.
                var label = "CUE-OUT"
                if let lastS = scte.last, i - lastS.line <= 2, lastS.decoded.error == nil {
                    label += " · " + lastS.decoded.commandName
                    if let k = breaks.lastIndex(where: { $0.line == lastS.line }) { breaks.remove(at: k) }
                }
                breaks.append(.init(time: elapsed, position: StreamKit.clock(elapsed, short: true, ms: false), label: label, duration: planned, line: i, kind: elapsed == 0 ? .pre : .mid))
            case "#EXT-X-CUE-OUT-CONT":
                if !inAd { r.problem(.warning, i, "CUE-OUT-CONT outside an ad break") }
                if let x = a.first(where: { $0.name == "SCTE35" }) { addSCTE(x.value, line: i, x.valueRange) }
            case "#EXT-X-CUE-IN":
                if !inAd { r.problem(.warning, i, "CUE-IN with no CUE-OUT before it") }
                else if let s0 = adStart, let planned = s0.planned, abs(s0.accumulated - planned) > 0.5 {
                    r.problem(.warning, i, String(format: "The break that started on line %d was announced as %.3f s but its segments add up to %.3f s (%+.3f s): ad insertion will over- or under-fill it", s0.line + 1, planned, s0.accumulated, s0.accumulated - planned))
                }
                inAd = false
                adStart = nil
                marker = "in"
            case "#EXT-OATCLS-SCTE35", "#EXT-X-SCTE35", "#EXT-X-SPLICEPOINT-SCTE35":
                if tag == "#EXT-X-SCTE35", let x = a.first(where: { $0.name == "CUE" }) { addSCTE(x.value, line: i, x.valueRange) }
                else {
                    let v = rest.trimmingCharacters(in: .whitespaces)
                    addSCTE(v, line: i, NSRange(location: base + (rest.count - rest.drop { $0 == " " }.count), length: (v as NSString).length))
                }
                if let last = scte.last?.decoded, last.isBreakStart, !inAd {
                    breaks.append(.init(time: elapsed, position: StreamKit.clock(elapsed, short: true, ms: false), label: last.commandName, duration: last.duration, line: i, kind: .mid))
                }
            case "#EXT-X-MEDIA", "#EXT-X-STREAM-INF", "#EXT-X-I-FRAME-STREAM-INF": break
            default: break
            }
        }
        if pendingDuration != nil { r.problem(.error, pendingLine, "The last #EXTINF has no segment URI after it") }
        if let s0 = adStart, endList { r.problem(.warning, s0.line, "The ad break that starts here never ends (no #EXT-X-CUE-IN before #EXT-X-ENDLIST)") }
        if target == nil && !segments.isEmpty { r.problem(.error, 0, "No #EXT-X-TARGETDURATION: it's required in every media playlist") }
        if playlistType == "VOD" && !endList { r.problem(.error, L.count - 1, "PLAYLIST-TYPE VOD needs #EXT-X-ENDLIST at the end") }
        if let (v, vl) = ver {
            if floatDurations && v < 3 { r.problem(.warning, vl, "Decimal #EXTINF durations need EXT-X-VERSION 3 or later") }
            if usesByterange && v < 4 { r.problem(.warning, vl, "#EXT-X-BYTERANGE needs EXT-X-VERSION 4 or later") }
            if !maps.isEmpty && !iframesOnly && v < 6 { r.problem(.warning, vl, "#EXT-X-MAP outside I-frame playlists needs EXT-X-VERSION 6 or later") }
            if keys.contains(where: { $0.1["KEYFORMAT"] != nil }) && v < 5 { r.problem(.warning, vl, "KEYFORMAT needs EXT-X-VERSION 5 or later") }
        } else if floatDurations || usesByterange || !maps.isEmpty {
            r.problem(.warning, 0, "No #EXT-X-VERSION, but the playlist uses features from version \(maps.isEmpty ? (usesByterange ? 4 : 3) : 6)")
        }
        if let tg = target, segments.count > 2 {
            for s in segments.dropLast() where s.duration < tg * 0.5 && !s.discontinuity {
                r.problem(.info, s.line, String(format: "Short segment (%.3f s, under half the target duration): check the encoder's GOP / keyframe interval", s.duration))
            }
        }
        if !endList, let tg = target {
            let window = segments.reduce(0) { $0 + $1.duration }
            if window < tg * 3 { r.problem(.warning, targetLine, String(format: "Live window is %.1f s, under three target durations: players can't keep a safe distance from the live edge", window)) }
        }
        if let sc = serverControl, sc["CAN-BLOCK-RELOAD"] == "YES", partTarget == nil { r.problem(.warning, 0, "CAN-BLOCK-RELOAD=YES without #EXT-X-PART-INF") }

        // Headline.
        let total = segments.reduce(0) { $0 + $1.duration }
        let live = !endList && playlistType != "VOD"
        r.title = iframesOnly ? "HLS I-frame Playlist" : "HLS Media Playlist"
        r.subtitle = "\(segments.count) segment\(segments.count == 1 ? "" : "s") · \(StreamKit.humanDuration(total))" + (live ? " window" : "")
        r.badges.append(.init(text: live ? (playlistType == "EVENT" ? "EVENT" : "LIVE") : "VOD", tone: live ? .bad : .good))
        if let (v, _) = ver { r.badges.append(.init(text: "v\(v)", tone: .neutral)) }
        if partTarget != nil || parts > 0 { r.badges.append(.init(text: "Low-Latency", tone: .accent)) }
        if !maps.isEmpty { r.badges.append(.init(text: "fMP4 / CMAF", tone: .neutral)) }
        else if r.links.contains(where: { $0.kind == .media && ($0.raw.lowercased().hasSuffix(".ts") || $0.raw.lowercased().contains(".ts?")) }) { r.badges.append(.init(text: "MPEG-TS", tone: .neutral)) }
        let methods = Set(keys.compactMap { $0.1["METHOD"] }.filter { $0 != "NONE" })
        for m in methods.sorted() { r.badges.append(.init(text: m, tone: .warn)) }
        let discs = segments.filter(\.discontinuity).count
        if discs > 0 { r.badges.append(.init(text: "\(discs) discontinuit\(discs == 1 ? "y" : "ies")", tone: .neutral)) }
        if !breaks.isEmpty { r.badges.append(.init(text: "\(breaks.count) ad marker\(breaks.count == 1 ? "" : "s")", tone: .accent)) }

        var facts: [StreamReport.Fact] = [
            .init(label: "Segments", value: "\(segments.count)"),
            .init(label: live ? "Window" : "Duration", value: StreamKit.humanDuration(total) + "  (" + StreamKit.clock(total) + ")"),
        ]
        if let tg = target { facts.append(.init(label: "Target duration", value: "\(Int(tg)) s", line: targetLine)) }
        if !segments.isEmpty {
            let ds = segments.map(\.duration)
            facts.append(.init(label: "Segment lengths", value: String(format: "%.3f – %.3f s · mean %.3f s", ds.min()!, ds.max()!, total / Double(ds.count))))
        }
        facts.append(.init(label: "Media sequence", value: "\(mediaSequence)" + (live ? " → \(mediaSequence + segments.count - 1)" : "")))
        if let f = pdtFirst {
            let fmt = ISO8601DateFormatter()
            fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            facts.append(.init(label: "Program date", value: fmt.string(from: f) + (live ? "" : " → " + fmt.string(from: f.addingTimeInterval(total)))))
            if live { facts.append(.init(label: "Live edge", value: String(format: "%.1f s behind wall clock", Date().timeIntervalSince(f.addingTimeInterval(total))))) }
        }
        if let pt = partTarget { facts.append(.init(label: "Part target", value: String(format: "%.3f s · %d parts · %d preload hints", pt, parts, preloads))) }
        if let sc = serverControl {
            facts.append(.init(label: "Server control", value: sc.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: " · ")))
        }
        if let m = map { facts.append(.init(label: "Init segment", value: m["URI"] ?? "")) }
        r.cards.append(.player)
        r.cards.append(.facts("Overview", facts))
        if !segments.isEmpty { r.cards.append(.segments(title: "Segments", segments: segments, target: target ?? (segments.map(\.duration).max() ?? 1))) }
        if !breaks.isEmpty { r.cards.append(.breaks(title: "Ad breaks", total: total, breaks: breaks)) }
        if !scte.isEmpty { r.cards.append(.scte(title: "SCTE-35", items: scte)) }
        if !keys.isEmpty {
            let rows = keys.map { k in
                StreamReport.Row(cells: [k.1["METHOD"] ?? "", k.1["KEYFORMAT"].map { StreamKit.drmName($0) ?? $0 } ?? "identity", k.1["URI"] ?? "", k.1["IV"] ?? ""],
                                 line: k.0, open: (k.1["URI"]?.hasPrefix("skd://") ?? true) || (k.1["URI"]?.hasPrefix("data:") ?? true) ? nil : k.1["URI"],
                                 tone: k.1["METHOD"] == "NONE" ? .neutral : .warn)
            }
            r.cards.append(.table(title: "Encryption", columns: ["Method", "System", "URI", "IV"], rows: rows, note: nil))
        }
        if !dateranges.isEmpty {
            let rows = dateranges.map { (l, d) in
                StreamReport.Row(cells: [d["ID"] ?? "", d["CLASS"] ?? "", d["START-DATE"] ?? "", d["DURATION"] ?? d["PLANNED-DURATION"] ?? ""], line: l)
            }
            r.cards.append(.table(title: "Date ranges", columns: ["ID", "Class", "Start", "Duration"], rows: rows, note: nil))
        }
    }
}
