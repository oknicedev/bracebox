import Foundation

/// Explains what's under the cursor in the status bar: a codec string, an ISO duration, a
/// timestamp, a bandwidth, a DRM system ID, a language, a SCTE-35 message, an ad macro, an HLS
/// tag, or where a relative URI really points.
enum StreamLens {
    static let hlsTags: [String: String] = [
        "#EXTM3U": "Marks the file as an extended M3U playlist (must be the first line)",
        "#EXT-X-VERSION": "Compatibility version: the lowest player version that can read this playlist",
        "#EXT-X-TARGETDURATION": "Longest segment duration, rounded to whole seconds; live players reload about this often",
        "#EXT-X-MEDIA-SEQUENCE": "Sequence number of the first segment in this playlist",
        "#EXT-X-DISCONTINUITY-SEQUENCE": "How many discontinuities came before the first segment (keeps renditions in step)",
        "#EXT-X-DISCONTINUITY": "The next segment changes timestamps, encoding or format (ad in/out, encoder restart)",
        "#EXT-X-ENDLIST": "No more segments will be added: the playlist is complete (VOD)",
        "#EXT-X-PLAYLIST-TYPE": "VOD: never changes; EVENT: segments only added at the end",
        "#EXTINF": "Duration of the next segment, in seconds, and an optional title",
        "#EXT-X-BYTERANGE": "The next segment is a byte range of its resource: length[@offset]",
        "#EXT-X-KEY": "How the following segments are encrypted (METHOD, key URI, IV, KEYFORMAT)",
        "#EXT-X-MAP": "Initialization section (fMP4 init segment) for the following segments",
        "#EXT-X-PROGRAM-DATE-TIME": "Wall-clock time of the first sample of the next segment",
        "#EXT-X-GAP": "The next segment is missing: players skip it rather than fail",
        "#EXT-X-BITRATE": "Approximate bitrate of the following segments, in kbps",
        "#EXT-X-DATERANGE": "A date range with metadata (ad breaks via SCTE35-OUT/IN, interstitials via CLASS)",
        "#EXT-X-I-FRAMES-ONLY": "Each segment is a single I-frame (trick play)",
        "#EXT-X-PART": "Low-Latency HLS partial segment",
        "#EXT-X-PART-INF": "Low-Latency HLS: PART-TARGET, the longest partial segment",
        "#EXT-X-SERVER-CONTROL": "Low-Latency HLS: what the server supports (blocking reload, skipping, hold-back)",
        "#EXT-X-PRELOAD-HINT": "Low-Latency HLS: a resource the player can request before it's announced",
        "#EXT-X-RENDITION-REPORT": "Low-Latency HLS: where other renditions' live edges are",
        "#EXT-X-SKIP": "Delta update: this many older segments were left out",
        "#EXT-X-MEDIA": "An alternative rendition: audio track, subtitles, captions or video angle",
        "#EXT-X-STREAM-INF": "A variant stream; the next line is its playlist URI",
        "#EXT-X-I-FRAME-STREAM-INF": "An I-frame playlist for trick play and thumbnails",
        "#EXT-X-SESSION-DATA": "Arbitrary session data (DATA-ID with VALUE or URI)",
        "#EXT-X-SESSION-KEY": "Encryption keys a player can preload from the master playlist",
        "#EXT-X-CONTENT-STEERING": "Content steering: a server that tells players which CDN pathway to use",
        "#EXT-X-INDEPENDENT-SEGMENTS": "Every segment starts with a key frame and can be decoded on its own",
        "#EXT-X-START": "Where to start playing (TIME-OFFSET, PRECISE)",
        "#EXT-X-DEFINE": "Variable for {$name} substitution",
        "#EXT-X-CUE-OUT": "Ad break starts here (duration in seconds) — the common SSAI form",
        "#EXT-X-CUE-OUT-CONT": "Still in an ad break: elapsed time / duration, for players joining mid-break",
        "#EXT-X-CUE-IN": "Ad break ends: back to the program",
        "#EXT-OATCLS-SCTE35": "The SCTE-35 message (base64) behind the cue that follows",
        "#EXT-X-SCTE35": "SCTE-35 cue (CUE= base64)",
    ]

    static let attributes: [String: String] = [
        "HDCP-LEVEL": "Output protection: TYPE-0 (HDCP any), TYPE-1 (HDCP 2.2), NONE",
        "VIDEO-RANGE": "SDR, PQ (HDR10 / Dolby Vision) or HLG",
        "CHANNELS": "Audio channel count (and /JOC for Dolby Atmos in E-AC-3)",
        "AUTOSELECT": "Players may choose this rendition by the user's language settings",
        "DEFAULT": "Played when the user hasn't chosen",
        "FORCED": "Only translates foreign dialogue and signs: shown even with subtitles off",
        "INSTREAM-ID": "Which caption channel in the video: CC1–CC4 (608) or SERVICE1–63 (708)",
        "CHARACTERISTICS": "Accessibility: describes-music-and-sound (SDH), describes-video (AD)…",
        "PATHWAY-ID": "Content-steering pathway (CDN) this variant belongs to",
        "SCORE": "Preference among variants (higher is better)",
        "SUPPLEMENTAL-CODECS": "Codecs a capable player can use instead (e.g. Dolby Vision over HEVC)",
        "REQ-VIDEO-LAYOUT": "Stereo/spatial video layout required to play this variant",
        "CAN-BLOCK-RELOAD": "Players can ask the server to hold the reload until the next segment exists",
        "PART-HOLD-BACK": "How far from the live edge LL-HLS players should stay",
        "HOLD-BACK": "How far from the live edge players should start",
        "minBufferTime": "How much media a player must buffer before it starts",
        "timeShiftBufferDepth": "DVR window: how far back viewers can seek",
        "suggestedPresentationDelay": "How far behind the live edge players should play",
        "availabilityTimeOffset": "Segments are available this many seconds before they're complete (low-latency)",
        "presentationTimeOffset": "Media time that maps to the start of the period",
        "startWithSAP": "Segments start with a stream access point of this type (1 = IDR)",
        "skipoffset": "When the Skip button appears",
    ]

    static func describe(_ ns: NSString, at loc: Int, syntax: Syntax?, base: URL?, links: [StreamLink]) -> String? {
        let n = ns.length
        guard n > 0 else { return nil }
        let lineR = ns.lineRange(for: NSRange(location: min(loc, n - 1), length: 0))
        let line = ns.substring(with: lineR).trimmingCharacters(in: .newlines)
        let col = loc - lineR.location

        // Links: where a relative reference really points.
        if let l = links.first(where: { NSLocationInRange(loc, $0.range) || NSMaxRange($0.range) == loc }) {
            if SCTE35.looksLike(l.raw) == false {
                let resolved = StreamKit.resolve(l.raw.contains("[") ? AdAnalyzer.fillMacros(l.raw) : l.raw, base: base)
                let verb: String
                switch l.kind {
                case .media: verb = syntax == .m3u8 || syntax == .dash ? "⌘-click to inspect the segment" : "⌘-click to play"
                case .tracking: verb = "⌘-click copies (beacons aren't fired)"
                case .web, .image: verb = "⌘-click opens in the browser"
                default: verb = "⌘-click opens in a tab"
                }
                if let r = resolved, r.absoluteString != l.raw { return "→ \(r.absoluteString)   ·   \(verb)" }
                return verb
            }
        }

        // The token under the cursor (stops at spaces, quotes, commas, = and markup).
        let stops = CharacterSet(charactersIn: " \t\"'<>,=;()[]{}").union(.newlines)
        let u = Array(line.utf16)
        var a = min(col, u.count), b = min(col, u.count)
        func stop(_ c: unichar) -> Bool { UnicodeScalar(c).map { stops.contains($0) } ?? false }
        while a > 0 && !stop(u[a - 1]) { a -= 1 }
        while b < u.count && !stop(u[b]) { b += 1 }
        let token = a < b ? String(utf16CodeUnits: Array(u[a..<b]), count: b - a) : ""
        // The attribute name the token is the value of (NAME=value, name="value").
        var attr = ""
        var k = a - 1
        while k >= 0 && (u[k] == 0x22 || u[k] == 0x27 || u[k] == 0x20) { k -= 1 }
        if k >= 0, u[k] == 0x3D {
            var e = k, s = k - 1
            while s >= 0 && !stop(u[s]) { s -= 1 }
            e = k
            attr = String(utf16CodeUnits: Array(u[(s + 1)..<e]), count: e - s - 1)
        }

        // Ad macros: [NAME] around the cursor.
        if let m = macroAround(line, col) { return "[\(m)] — " + (AdAnalyzer.macros[m] ?? "non-standard macro (left as is by players)") }

        // HLS tags and attribute names.
        if syntax == .m3u8 {
            let tag = String(line.prefix { $0 != ":" })
            if col <= (tag as NSString).length, let d = hlsTags[tag] { return d }
        }
        if let d = attributes[token] { return "\(token): \(d)" }
        if token.isEmpty { return nil }

        if SCTE35.looksLike(token) {
            let d = SCTE35(text: token)
            return d.error == nil ? "SCTE-35: " + d.summary + "   ·   ⇧⌘D decodes it in full" : nil
        }
        if token.hasPrefix("AAAA"), token.count > 40, let p = StreamKit.describePSSH(token) { return p }
        if let c = StreamKit.describeCodec(token), token.contains(".") || ["ac-3", "ec-3", "opus", "flac"].contains(token) { return "\(token) = \(c)" }
        if let d = StreamKit.drmName(token), token.count >= 32 { return "\(token) = \(d) DRM system" }
        if token.hasPrefix("P") || token.hasPrefix("-P"), let s = StreamKit.isoDuration(token) {
            return "\(token) = \(StreamKit.clock(s)) (\(StreamKit.humanDuration(abs(s))))"
        }
        if token.contains(":"), let s = StreamKit.timestamp(token), token.filter({ $0 == ":" }).count <= 2 {
            let frames = [23.976, 25, 29.97, 30, 50, 60].map { String(format: "%.0f@%g", (s * $0).rounded(.down), $0) }.joined(separator: " ")
            return String(format: "%@ = %.3f s   ·   frame %@", token, s, frames)
        }
        let upper = attr.uppercased()
        if let v = Double(token) {
            if upper.contains("BANDWIDTH") || upper == "BITRATE" { return "\(token) = " + StreamKit.bitrate(upper == "BITRATE" && syntax != .m3u8 ? v * 1000 : v) }
            if syntax == .vast, attr.lowercased().contains("bitrate") { return "\(token) kbps = " + StreamKit.bitrate(v * 1000) }
            if ["TIME-OFFSET", "DURATION", "PLANNED-DURATION"].contains(upper) { return "\(token) s = " + StreamKit.clock(v) }
            if ["t", "d", "presentationTime", "duration", "presentationTimeOffset"].contains(attr), let ts = timescale(ns, before: lineR.location) {
                return String(format: "%@ ÷ timescale %g = %.3f s (%@)", token, ts, v / ts, StreamKit.clock(v / ts))
            }
            if attr == "timescale" { return "\(token) ticks per second" + (v == 90000 ? " (MPEG-TS clock)" : v == 48000 || v == 44100 ? " (audio sample rate)" : "") }
            if attr.lowercased().contains("pts") || (v > 1_000_000 && attr.isEmpty == false && attr.lowercased().contains("time")) {
                return String(format: "%@ ÷ 90 kHz = %.3f s (%@)", token, v / 90000, StreamKit.clock(v / 90000))
            }
        }
        if upper == "RESOLUTION" || token.range(of: "^\\d{2,5}x\\d{2,5}$", options: .regularExpression) != nil {
            let p = token.split(separator: "x").compactMap { Int($0) }
            if p.count == 2 { return "\(token) = " + StreamKit.resolutionLabel(width: p[0], height: p[1]) }
        }
        if ["LANGUAGE", "ASSOC-LANGUAGE", "LANG", "LANGUAGE:"].contains(upper) || attr == "lang" || attr == "xml:lang" || line.hasPrefix("Language:") {
            if let name = StreamKit.languageName(token) { return "\(token) = \(name)" }
        }
        return nil
    }

    private static func macroAround(_ line: String, _ col: Int) -> String? {
        let u = Array(line.utf16)
        guard !u.isEmpty else { return nil }
        var a = min(col, u.count - 1)
        while a >= 0 && u[a] != 0x5B && u[a] != 0x5D && a > col - 42 { a -= 1 }
        guard a >= 0, u[a] == 0x5B else { return nil }
        var b = a + 1
        while b < u.count && ((u[b] >= 0x41 && u[b] <= 0x5A) || u[b] == 0x5F || (u[b] >= 0x30 && u[b] <= 0x39)) { b += 1 }
        guard b < u.count, u[b] == 0x5D, b >= col - 1, b > a + 2 else { return nil }
        let name = String(utf16CodeUnits: Array(u[(a + 1)..<b]), count: b - a - 1)
        return name == "CDATA" ? nil : name
    }

    /// The nearest `timescale="…"` above a position (DASH SegmentTemplate / EventStream).
    private static func timescale(_ ns: NSString, before loc: Int) -> Double? {
        let start = max(0, loc - 20_000)
        let chunk = ns.substring(with: NSRange(location: start, length: loc - start)) as NSString
        let r = chunk.range(of: "timescale=\"", options: .backwards)
        guard r.location != NSNotFound else { return nil }
        let rest = chunk.substring(from: NSMaxRange(r))
        return Double(rest.prefix { $0 != "\"" })
    }
}
