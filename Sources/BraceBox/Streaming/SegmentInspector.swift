import Foundation

/// What the document says about a segment, to check the segment against: its EXTINF, byte range,
/// init segment, the manifest's CODECS and key IDs.
struct SegmentContext {
    var line: Int?
    var expectedDuration: Double?
    var targetDuration: Double?
    var range: Range<Int>?
    var initURL: URL?
    var initRange: Range<Int>?
    var manifestCodecs: [String] = []
    var manifestKIDs: [String] = []
    var independentSegments = false
    var encryptedInManifest = false
    /// The manifest declares in-band captions (HLS CLOSED-CAPTIONS, DASH cea-608/708 Accessibility).
    var closedCaptionsDeclared = false
    var captionsKnown = false            // the document is where they'd be declared (an MPD, a master playlist)

    /// Reads the context of a segment reference on `line` of a playlist or manifest.
    static func from(_ ns: NSString, syntax: Syntax?, line: Int, segmentURL: URL, base: URL?, links: [StreamLink]) -> SegmentContext {
        var c = SegmentContext(line: line)
        let text = ns as String
        c.manifestCodecs = matches(text, "(?i)\\bcodecs=\"([^\"]+)\"").flatMap { $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } }
        c.manifestKIDs = (matches(text, "(?i)default_KID=\"([0-9a-f-]{32,36})\"") + matches(text, "(?i)KEYID=0x([0-9a-f]{32})")).map(normalKID)
        c.captionsKnown = syntax == .dash
        c.closedCaptionsDeclared = text.contains("cea-608") || text.contains("cea-708") || text.contains("TYPE=CLOSED-CAPTIONS")
        c.encryptedInManifest = text.contains("ContentProtection") || text.range(of: "#EXT-X-(SESSION-)?KEY:METHOD=(?!NONE)", options: .regularExpression) != nil
        if syntax == .m3u8 {
            let L = TextLines(ns)
            c.independentSegments = text.contains("#EXT-X-INDEPENDENT-SEGMENTS")
            var nextOffset: [String: Int] = [:]
            var pendingRange: (Int, Int?)?
            var pendingDuration: Double?
            for i in 0..<min(L.ranges.count, line + 1) {
                let s = ns.substring(with: L.ranges[i]).trimmingCharacters(in: .whitespaces)
                if s.hasPrefix("#EXT-X-TARGETDURATION:") { c.targetDuration = Double(s.dropFirst(22)) }
                else if s.hasPrefix("#EXTINF:") { pendingDuration = Double(s.dropFirst(8).prefix { $0 != "," }) }
                else if s.hasPrefix("#EXT-X-BYTERANGE:") { pendingRange = byteRange(String(s.dropFirst(17))) }
                else if s.hasPrefix("#EXT-X-MAP:") {
                    let attrs = HLSAnalyzer.attributes(String(s.dropFirst(11)), base: 0)
                    if let u = attrs.first(where: { $0.name == "URI" })?.value { c.initURL = StreamKit.resolve(u, base: base) }
                    c.initRange = attrs.first(where: { $0.name == "BYTERANGE" }).flatMap { r in byteRange(r.value).map { $0.0..<($0.0 + 0) } }
                    if let r = attrs.first(where: { $0.name == "BYTERANGE" }), let (len, off) = byteRange(r.value).map({ ($0.0, $0.1 ?? 0) }) {
                        c.initRange = off..<(off + len)
                    }
                } else if !s.isEmpty && !s.hasPrefix("#") {
                    if let (len, off) = pendingRange {
                        let start = off ?? nextOffset[s] ?? 0
                        nextOffset[s] = start + len
                        if i == line { c.range = start..<(start + len) }
                    }
                    if i == line { c.expectedDuration = pendingDuration }
                    pendingRange = nil
                    pendingDuration = nil
                }
                if i == line && s.hasPrefix("#EXT-X-MAP:") { c.initURL = nil; c.initRange = nil }   // the link is the init segment itself
            }
        } else if syntax == .dash {
            // The init segment: the initialization URL sharing the longest prefix with the segment's.
            // The init segment: the nearest initialization link at or above the segment's line (the
            // same SegmentTemplate), else the one sharing the longest URL prefix.
            let target = segmentURL.absoluteString
            let L = TextLines(ns)
            let lineEnd = line < L.ranges.count ? NSMaxRange(L.ranges[line]) : ns.length
            let inits = links.filter { $0.raw.lowercased().contains("init") && StreamKit.resolve($0.raw, base: base) != segmentURL }
            if let above = inits.filter({ $0.range.location <= lineEnd }).max(by: { $0.range.location < $1.range.location }) {
                c.initURL = StreamKit.resolve(above.raw, base: base)
            } else {
                c.initURL = inits.compactMap { StreamKit.resolve($0.raw, base: base) }
                    .max { commonPrefix($0.absoluteString, target) < commonPrefix($1.absoluteString, target) }
            }
            if target.lowercased().contains("init") { c.initURL = nil }
            // The codecs of this segment's Representation (or AdaptationSet): the nearest above.
            if let re = try? NSRegularExpression(pattern: "(?i)\\bcodecs=\"([^\"]+)\"") {
                let all = re.matches(in: text, range: NSRange(location: 0, length: ns.length))
                if let m = all.last(where: { $0.range.location <= lineEnd }) ?? all.first {
                    c.manifestCodecs = ns.substring(with: m.range(at: 1)).split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                }
            }
        }
        return c
    }

    private static func byteRange(_ s: String) -> (Int, Int?)? {
        let parts = s.split(separator: "@")
        guard let len = Int(parts[0]) else { return nil }
        return (len, parts.count > 1 ? Int(parts[1]) : nil)
    }

    private static func commonPrefix(_ a: String, _ b: String) -> Int { zip(a, b).prefix { $0 == $1 }.count }

    static func normalKID(_ s: String) -> String { s.lowercased().filter { $0.isHexDigit } }

    private static func matches(_ s: String, _ pattern: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = s as NSString
        return re.matches(in: s, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range(at: 1)) }
    }
}

/// Fetches a segment (and its init segment) and explains it: an fMP4/CMAF box tree with tracks,
/// timing, encryption and in-band events, or an MPEG-TS stream map with PTS, keyframes, SCTE-35
/// and ID3 — checked against what the playlist or manifest says about it.
enum SegmentProbe {
    struct Result {
        var report: StreamReport
        var dump: String
        var name: String
    }

    static func run(_ url: URL, context c: SegmentContext) async -> Result {
        let name = url.lastPathComponent.isEmpty ? (url.host ?? url.absoluteString) : url.lastPathComponent
        var r = StreamReport()
        r.title = "Segment"
        let line = c.line ?? 0
        let data: Data, info: RemoteInfo
        // Whole MP4 files (progressive downloads, DASH on-demand): the first 4 MB hold the boxes
        // worth seeing, unless the moov is at the end.
        let limit = 4 << 20
        let progressive = c.range == nil && ["mp4", "m4v", "mov", "m4a", "3gp"].contains(url.pathExtension.lowercased())
        var partial = false
        do {
            (data, info) = try await Remote.fetch(url, range: c.range ?? (progressive ? 0..<limit : nil))
            partial = progressive && data.count >= limit
        } catch {
            r.subtitle = name
            r.problems = [StreamProblem(severity: .error, line: line, message: "Couldn't fetch \(name): \(error.localizedDescription)", range: nil)]
            return Result(report: r, dump: "", name: name)
        }
        var bytes = [UInt8](data)
        if progressive && bytes.count > limit { bytes = Array(bytes.prefix(limit)); partial = true }
        if let range = c.range, info.status == 200, !url.isFileURL, bytes.count > range.count, range.upperBound <= bytes.count {
            bytes = Array(bytes[range])   // the server ignored the Range header
            r.problems.append(StreamProblem(severity: .warning, line: line, message: "The server ignored the byte range and sent the whole file (\(ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file))): players requesting byte ranges will waste bandwidth.", range: nil))
        }
        var initInfo: MP4Info?
        var initNote: String?
        if MP4Info.looksLike(bytes), let iu = c.initURL {
            let first = MP4Info.parse(bytes)
            if first.hasMoof && !first.hasMoov {
                do {
                    let (idata, _) = try await Remote.fetch(iu, range: c.initRange)
                    initInfo = MP4Info.parse([UInt8](idata))
                    initNote = iu.lastPathComponent
                } catch {
                    r.problems.append(StreamProblem(severity: .warning, line: line, message: "Couldn't fetch the init segment \(iu.lastPathComponent): \(error.localizedDescription)", range: nil))
                }
            }
        }
        var facts: [StreamReport.Fact] = [
            .init(label: "URL", value: url.isFileURL ? url.path : url.absoluteString),
            .init(label: "Size", value: ByteCountFormatter.string(fromByteCount: Int64(bytes.count), countStyle: .file) + " (\(bytes.count.formatted()) bytes)"),
        ]
        if let range = c.range { facts.append(.init(label: "Byte range", value: "\(range.count)@\(range.lowerBound)")) }
        if !url.isFileURL {
            facts.append(.init(label: "HTTP", value: info.statusText + String(format: " · %.0f ms", info.milliseconds)))
            if let ct = info.header("Content-Type") { facts.append(.init(label: "Content-Type", value: ct)) }
            if let cc = info.header("Cache-Control") { facts.append(.init(label: "Cache-Control", value: cc)) }
        }
        var dump = "\(name)\n\(facts.map { "\($0.label): \($0.value)" }.joined(separator: "\n"))\n\n"
        if MP4Info.looksLike(bytes) {
            let m = MP4Info.parse(bytes, initTracks: initInfo?.tracks ?? [], initTrex: initInfo?.trex ?? [:])
            mp4Report(m, initInfo: initInfo, initName: initNote, context: c, line: line, facts: facts, partial: partial, into: &r)
            let base0 = c.range?.lowerBound ?? 0
            dump += m.boxes.map { String(repeating: "  ", count: $0.depth) + "\($0.type)  \($0.size) bytes @\($0.offset + base0)" + ($0.detail.isEmpty ? "" : "  " + $0.detail) }.joined(separator: "\n")
            for e in m.events { dump += "\n\nemsg \(e.scheme) \(e.value) id \(e.id)\n" + eventText(e) }
            for f in CaptionExtract.fromMP4(m, bytes: bytes) { captionCards(f, context: c, line: line, into: &r, dump: &dump) }
        } else if TSInfo.looksLike(bytes) {
            let t = TSInfo.parse(bytes)
            tsReport(t, context: c, line: line, facts: facts, into: &r)
            for s in t.streams.values.sorted(by: { $0.pid < $1.pid }) {
                dump += String(format: "PID 0x%04X  %@  %d packets", s.pid, s.label, s.packets) + (s.codec.map { "  " + $0 } ?? "")
                    + (s.firstPTS.map { String(format: "  PTS %.3f", Double($0) / 90_000) } ?? "") + (s.duration.map { String(format: "  %.3f s", $0) } ?? "") + "\n"
            }
            for e in t.events { dump += "\n\(e.kind)" + (e.pts.map { String(format: " @%.3f", Double($0) / 90_000) } ?? "") + "\n" + e.detail + "\n" }
            if let f = CaptionExtract.fromTS(bytes) { captionCards(f, context: c, line: line, into: &r, dump: &dump) }
        } else if bytes.count >= 3, bytes[0] == 0x49, bytes[1] == 0x44, bytes[2] == 0x33 || (bytes.count >= 2 && bytes[0] == 0xFF && bytes[1] & 0xF0 == 0xF0) {
            packedAudioReport(bytes, context: c, line: line, facts: facts, into: &r)
            dump += r.cards.compactMap { if case .facts(_, let f) = $0 { return f.map { "\($0.label): \($0.value)" }.joined(separator: "\n") }; return nil }.joined(separator: "\n\n")
        } else if bytes.count < 4 << 20, let text = String(bytes: bytes, encoding: .utf8), let f = CaptionExtract.fromText(text) {
            r.title = f.format + (c.expectedDuration != nil ? " segment" : " file")
            var tf = facts
            tf.append(.init(label: "Cues", value: "\(f.cues.count)"))
            if let first = f.cues.map(\.start).min(), let last = f.cues.map(\.end).max() {
                tf.append(.init(label: "Cue times", value: StreamKit.clock(first) + " – " + StreamKit.clock(last)))
            }
            if let map = f.timestampMap {
                tf.append(.init(label: "Timestamp map", value: map.replacingOccurrences(of: "X-TIMESTAMP-MAP=", with: "")))
                if let off = CaptionExtract.timestampOffset(map) { tf.append(.init(label: "Media time", value: String(format: "cue time %+.3f s", off))) }
            } else if f.format == "WebVTT" && c.expectedDuration != nil {
                r.problems.append(StreamProblem(severity: .info, line: line, message: "No X-TIMESTAMP-MAP: players take cue time 0 as media time 0. Segments cut from MPEG-TS need it to line up with the video's PTS.", range: nil))
            }
            r.cards.append(.facts("Segment", tf))
            if f.cues.isEmpty { r.problems.append(StreamProblem(severity: .info, line: line, message: "No cues: nothing to show during this segment (normal for a quiet stretch).", range: nil)) }
            captionCards(f, context: c, line: line, into: &r, dump: &dump, facts: false)
            r.subtitle = "\(f.cues.count) cue\(f.cues.count == 1 ? "" : "s")"
        } else {
            r.title = "Unrecognised data"
            r.cards = [.facts("Segment", facts), .note("Bytes", Remote.hexDump(Data(bytes.prefix(256))))]
            r.problems.append(StreamProblem(severity: .warning, line: line, message: "Not fMP4/CMAF, MPEG-TS or packed audio: \(name) may be encrypted as a whole (AES-128), an error page, or another format.", range: nil))
            dump += Remote.hexDump(Data(bytes.prefix(1024)))
        }
        r.subtitle = name + " · " + ByteCountFormatter.string(fromByteCount: Int64(bytes.count), countStyle: .file) + (r.subtitle.isEmpty ? "" : " · " + r.subtitle)
        r.problems.sort { ($0.severity.rawValue, 0) > ($1.severity.rawValue, 0) }
        return Result(report: r, dump: dump, name: name)
    }

    // MARK: fMP4

    private static func mp4Report(_ m: MP4Info, initInfo: MP4Info?, initName: String?, context c: SegmentContext, line: Int, facts base: [StreamReport.Fact], partial: Bool, into r: inout StreamReport) {
        var facts = base
        if partial { facts.append(.init(label: "Read", value: "the first 4 MB (enough for the boxes before the media data)")) }
        let cmaf = (m.brands + m.segmentBrands + [m.majorBrand ?? ""]).contains { $0.hasPrefix("cmf") }
        let isInit = m.hasMoov && !m.hasMoof && !m.boxes.contains { $0.type == "mdat" }
        r.title = isInit ? (cmaf ? "CMAF header (init segment)" : "fMP4 init segment")
            : m.hasMoof ? (cmaf ? "CMAF media segment" : "fMP4 media segment") : "MP4 file"
        if let b = m.majorBrand { facts.append(.init(label: "Brands", value: ([b] + m.brands).joined(separator: " "))) }
        if !m.segmentBrands.isEmpty { facts.append(.init(label: "Segment brands", value: m.segmentBrands.joined(separator: " "))) }
        if let s = m.sequence { facts.append(.init(label: "Fragment sequence", value: "\(s)")) }
        if let p = m.producerTime { facts.append(.init(label: "Produced at (prft)", value: ISO8601DateFormatter().string(from: p))) }
        if let initName { facts.append(.init(label: "Init segment", value: initName)) }
        if cmaf { r.badges.append(.init(text: "CMAF", tone: .accent)) }
        r.badges.append(.init(text: isInit ? "init" : m.hasMoof ? "\(m.fragments.count) fragment\(m.fragments.count == 1 ? "" : "s")" : "progressive", tone: .neutral))

        let tracks = m.tracks
        func track(_ id: Int) -> MP4Info.Track? { tracks.first { $0.id == id } }
        var rows: [StreamReport.Row] = []
        var mainDuration: (Double, StreamKit.Media)?
        if isInit || !m.hasMoof {
            for t in tracks {
                var cells = ["Track \(t.id) · \(kindName(t.kind))", t.codec ?? t.entry]
                if let d = t.codec.flatMap(StreamKit.describeCodec) { cells.append(d) }
                if t.width > 0 { cells.append("\(t.width)×\(t.height)") }
                if t.channels > 0 { cells.append("\(t.channels) ch · \(t.sampleRate) Hz") }
                if let l = t.language { cells.append(StreamKit.languageName(l) ?? l) }
                if let ts = t.timescale { cells.append("timescale \(ts)") }
                if !m.hasMoof, let ts = t.timescale, let d = t.duration, ts > 0, d > 0, d != UInt64(UInt32.max) { cells.append(String(format: "%.3f s", Double(d) / Double(ts))) }
                rows.append(.init(cells: cells, line: nil, tone: .neutral, detail: t.scheme.map { "encrypted \($0)" + (t.defaultKID.map { " · KID " + $0 } ?? "") }))
            }
        } else {
            // One row per track: its fragments (CMAF chunks) summed.
            var order: [Int] = []
            var byTrack: [Int: [MP4Info.Fragment]] = [:]
            for f in m.fragments {
                if byTrack[f.track] == nil { order.append(f.track) }
                byTrack[f.track, default: []].append(f)
            }
            for id in order {
                let frags = byTrack[id]!
                let t = track(id)
                let ts = t?.timescale
                let ticks = frags.reduce(UInt64(0)) { $0 + $1.ticks }
                let known = frags.allSatisfy(\.durationsKnown)
                let base = frags.compactMap(\.baseTime).min()
                var cells = ["Track \(id)" + (t.map { " · " + kindName($0.kind) } ?? "")]
                if let codec = t?.codec { cells.append(codec) }
                if let ts, ts > 0 {
                    if let b = base { cells.append(String(format: "starts %.3f s", Double(b) / Double(ts))) }
                    if known {
                        let d = Double(ticks) / Double(ts)
                        cells.append(String(format: "%.3f s", d))
                        if mainDuration == nil || (t?.kind == .video && mainDuration?.1 != .video) { mainDuration = (d, t?.kind ?? .other) }
                    }
                } else {
                    if let b = base { cells.append("tfdt \(b)") }
                    cells.append("\(ticks) ticks")
                }
                cells.append("\(frags.reduce(0) { $0 + $1.samples }) samples")
                if frags.count > 1 { cells.append("\(frags.count) fragments") }
                let sync = frags.first?.firstSync
                if let s = sync, t?.kind == .video || t == nil { cells.append(s ? "starts on a keyframe" : "no keyframe at start") }
                // Gaps between fragments of the same track.
                var gap: String?
                if let ts, ts > 0, known {
                    for (a, b) in zip(frags, frags.dropFirst()) {
                        if let x = a.baseTime, let y = b.baseTime, y != x + a.ticks {
                            gap = String(format: "gap of %+.3f s between fragments", (Double(y) - Double(x + a.ticks)) / Double(ts)); break
                        }
                    }
                }
                if let gap { cells.append(gap) }
                rows.append(.init(cells: cells, line: nil, tone: (sync == false && t?.kind == .video) || gap != nil ? .bad : .neutral))
                if let gap { r.problems.append(StreamProblem(severity: .warning, line: line, message: "Track \(id) has a \(gap): the decode timeline isn't continuous inside the segment.", range: nil)) }
            }
            if tracks.isEmpty {
                r.problems.append(StreamProblem(severity: .info, line: line, message: "Without the init segment the timescale is unknown, so times are in ticks. Inspect from the playlist (after its #EXT-X-MAP) or the manifest to have it fetched.", range: nil))
            }
        }
        if let (d, kind) = mainDuration {
            facts.append(.init(label: "Duration", value: String(format: "%.3f s (%@)", d, kindName(kind))))
            r.subtitle = String(format: "%.3f s", d)
        }
        if let s = m.sidx {
            let total = s.durations.reduce(0) { $0 + Double($1) } / Double(max(s.timescale, 1))
            facts.append(.init(label: "Segment index", value: String(format: "%d reference%@ · %.3f s", s.durations.count, s.durations.count == 1 ? "" : "s", total)))
        }
        r.cards.append(.facts("Segment", facts))
        if !rows.isEmpty { r.cards.append(.table(title: "Tracks", columns: ["Track", "Codec", "Details"], rows: rows, note: nil)) }

        // Encryption.
        let protected = tracks.filter { $0.scheme != nil || $0.defaultKID != nil }
        if !protected.isEmpty || !m.pssh.isEmpty {
            var ef: [StreamReport.Fact] = []
            for t in protected {
                ef.append(.init(label: "Track \(t.id)", value: [t.scheme, t.originalFormat.map { "(\($0))" }, t.ivSize.map { $0 == 0 ? "constant IV" : "IV \($0) bytes" }].compactMap { $0 }.joined(separator: " ")))
                if let k = t.defaultKID { ef.append(.init(label: "Default KID", value: k)) }
            }
            for p in m.pssh { ef.append(.init(label: "PSSH", value: (StreamKit.drmName(p.system) ?? p.system) + (p.kids.isEmpty ? "" : " · KIDs " + p.kids.joined(separator: ", ")) + " · \(p.dataSize) bytes")) }
            r.cards.append(.facts("Encryption", ef))
            r.badges.append(.init(text: "encrypted " + (protected.compactMap(\.scheme).first ?? ""), tone: .warn))
        }

        // Events (emsg).
        if !m.events.isEmpty {
            let ts = tracks.first?.timescale
            let rows = m.events.map { e -> StreamReport.Row in
                var cells = [eventKind(e)]
                if let t = e.time { cells.append(String(format: "at %.3f s", Double(t) / Double(max(e.timescale, 1)))) }
                else if let dt = e.timeDelta { cells.append(String(format: "+%.3f s", Double(dt) / Double(max(e.timescale, 1)))) }
                if e.duration > 0 && e.duration != UInt32.max { cells.append(String(format: "%.3f s long", Double(e.duration) / Double(max(e.timescale, 1)))) }
                cells.append("id \(e.id)")
                _ = ts
                return .init(cells: cells, line: nil, tone: .accent, detail: eventText(e))
            }
            r.cards.append(.table(title: "In-band events (emsg)", columns: ["Event", "Time", "Duration", "ID"], rows: rows, note: nil))
            r.badges.append(.init(text: "emsg ×\(m.events.count)", tone: .accent))
        }

        // Box tree.
        let base0 = c.range?.lowerBound ?? 0
        let boxRows = m.boxes.map { b in
            StreamReport.Row(cells: [String(repeating: "   ", count: b.depth) + b.type, ByteCountFormatter.string(fromByteCount: Int64(b.size), countStyle: .file), "@\(b.offset + base0)", b.detail], line: nil)
        }
        r.cards.append(.table(title: "Boxes", columns: ["Box", "Size", "Offset", "Details"], rows: boxRows, note: nil))

        // Checks.
        if !partial {
            for e in m.errors { r.problems.append(StreamProblem(severity: .error, line: line, message: e, range: nil)) }
        }
        if !m.hasMoov && !m.hasMoof && m.mdatBytes > 0 || (partial && !m.hasMoov && !m.hasMoof) {
            r.problems.append(StreamProblem(severity: .warning, line: line, message: "The moov box isn't before the media data" + (partial ? " (not in the first 4 MB)" : "") + ": the file isn't fast-start, so progressive players (and ad SDKs playing it as a VAST media file) must download all of it before playback starts. Remux with `ffmpeg -c copy -movflags +faststart`.", range: nil))
        }
        if let (d, kind) = mainDuration { durationChecks(d, kind: kind, c, line: line, into: &r) }
        let video = m.fragments.filter { track($0.track)?.kind == .video }
        if let f = video.first, f.firstSync == false {
            r.problems.append(StreamProblem(severity: c.independentSegments ? .error : .warning, line: line,
                message: "The video doesn't start on a keyframe" + (c.independentSegments ? ", though the playlist says #EXT-X-INDEPENDENT-SEGMENTS" : "") + ": a player starting or switching variants here can't decode until the next keyframe.", range: nil))
        }
        codecChecks(tracks.compactMap(\.codec), c, line: line, into: &r)
        for t in protected {
            if let k = t.defaultKID, !c.manifestKIDs.isEmpty, !c.manifestKIDs.contains(SegmentContext.normalKID(k)) {
                r.problems.append(StreamProblem(severity: .error, line: line, message: "Key ID mismatch: the init segment's default KID \(k) isn't one the manifest names (\(c.manifestKIDs.map(prettyKID).joined(separator: ", "))). Licences will be for the wrong key.", range: nil))
            }
        }
        for p in m.pssh {
            for k in p.kids where !c.manifestKIDs.isEmpty && !c.manifestKIDs.contains(SegmentContext.normalKID(k)) {
                r.problems.append(StreamProblem(severity: .warning, line: line, message: "The \(StreamKit.drmName(p.system) ?? "PSSH") box lists KID \(k), which the manifest doesn't name.", range: nil))
            }
        }
        if !protected.isEmpty && !c.encryptedInManifest && c.line != nil {
            r.problems.append(StreamProblem(severity: .info, line: line, message: "The segment is encrypted, but the document has no ContentProtection or EXT-X-KEY for it.", range: nil))
        }
    }

    // MARK: MPEG-TS

    private static func tsReport(_ t: TSInfo, context c: SegmentContext, line: Int, facts base: [StreamReport.Fact], into r: inout StreamReport) {
        var facts = base
        r.title = "MPEG-TS segment"
        let streams = t.streams.values.sorted { $0.pid < $1.pid }
        facts.append(.init(label: "Packets", value: "\(t.packets.formatted()) × \(t.packetSize) bytes"))
        let patEarly = t.firstPacketPIDs.contains(0)
        facts.append(.init(label: "Starts with", value: t.firstPacketPIDs.prefix(3).map { $0 == 0 ? "PAT" : t.pmtPIDs.contains($0) ? "PMT" : $0 == 0x11 ? "SDT" : String(format: "PID 0x%X", $0) }.joined(separator: ", ")))
        if let pcr = t.pcrPID { facts.append(.init(label: "PCR", value: String(format: "PID 0x%X", pcr) + (t.firstPCR.map { String(format: " · from %.3f s", Double($0) / 90_000) } ?? ""))) }
        let video = streams.first { $0.kind == .video }
        let mainStream = video ?? streams.first { $0.kind == .audio }
        if let s = mainStream, let d = s.duration {
            facts.append(.init(label: "Duration", value: String(format: "%.3f s (%@)", d, s.kind == .video ? "video" : "audio")))
            r.subtitle = String(format: "%.3f s", d)
        }
        if let s = mainStream, let p = s.firstPTS { facts.append(.init(label: "First PTS", value: String(format: "%.3f s (%llu)", Double(p) / 90_000, p))) }
        r.cards.append(.facts("Segment", facts))
        var rows: [StreamReport.Row] = []
        for s in streams {
            var cells = [String(format: "PID 0x%X · %@", s.pid, s.label)]
            if let codec = s.codec { cells.append(codec) }
            if let p = s.firstPTS { cells.append(String(format: "PTS %.3f s", Double(p) / 90_000)) }
            if let d = s.duration, s.kind != .other { cells.append(String(format: "%.3f s", d)) }
            cells.append("\(s.packets) packet\(s.packets == 1 ? "" : "s")")
            if s.pesCount > 0 { cells.append("\(s.pesCount) PES") }
            if s.kind == .video, let k = s.firstKeyframe { cells.append(k ? "starts on a keyframe" : "no keyframe at start") }
            if s.ccErrors > 0 { cells.append("\(s.ccErrors) CC errors") }
            rows.append(.init(cells: cells, line: nil, tone: s.ccErrors > 0 || s.firstKeyframe == false ? .bad : .neutral, detail: s.codec.flatMap(StreamKit.describeCodec)))
        }
        for pid in t.pmtPIDs.sorted() { rows.insert(.init(cells: [String(format: "PID 0x%X · PMT", pid)], line: nil), at: 0) }
        rows.insert(.init(cells: ["PID 0x0 · PAT"], line: nil), at: 0)
        r.cards.append(.table(title: "Elementary streams", columns: ["PID", "Codec", "Timing"], rows: rows, note: nil))
        if !t.events.isEmpty {
            let erows = t.events.prefix(200).map { e in
                StreamReport.Row(cells: [e.kind, e.pts.map { String(format: "PTS %.3f s", Double($0) / 90_000) } ?? "", e.summary], line: nil, tone: .accent, detail: e.detail)
            }
            r.cards.append(.table(title: "SCTE-35 and timed metadata", columns: ["Kind", "Time", "Summary"], rows: Array(erows), note: nil))
            r.badges.append(.init(text: "\(t.events.count) event\(t.events.count == 1 ? "" : "s")", tone: .accent))
        }
        r.badges.append(.init(text: "\(streams.filter { $0.kind != .other }.count) streams", tone: .neutral))

        if !patEarly {
            r.problems.append(StreamProblem(severity: .warning, line: line, message: "The segment doesn't start with a PAT: HLS segments should each start with PAT and PMT so they decode on their own." + (t.packetsBeforePMT > 0 ? " The \(t.packetsBeforePMT) packets before the first PMT can't be decoded." : ""), range: nil))
        }
        if !t.patSeen || !t.pmtSeen { r.problems.append(StreamProblem(severity: .error, line: line, message: "No \(t.patSeen ? "PMT" : "PAT") in the segment: players can't find its streams.", range: nil)) }
        if t.syncLosses > 0 { r.problems.append(StreamProblem(severity: .error, line: line, message: "Lost packet sync \(t.syncLosses) time\(t.syncLosses == 1 ? "" : "s"): the segment is truncated or corrupt.", range: nil)) }
        for e in t.errors { r.problems.append(StreamProblem(severity: .warning, line: line, message: e, range: nil)) }
        if let v = video, v.firstKeyframe == false {
            r.problems.append(StreamProblem(severity: c.independentSegments ? .error : .warning, line: line,
                message: "The first video frame isn't a keyframe" + (c.independentSegments ? ", though the playlist says #EXT-X-INDEPENDENT-SEGMENTS" : "") + ": a player starting or switching variants here shows garbage or waits for the next keyframe.", range: nil))
        }
        if let v = video, let a = streams.first(where: { $0.kind == .audio }), let vp = v.firstPTS, let ap = a.firstPTS {
            let off = (Double(ap) - Double(vp)) / 90_000
            if abs(off) > 0.2 { r.problems.append(StreamProblem(severity: .info, line: line, message: String(format: "Audio starts %.3f s %@ video in this segment.", abs(off), off > 0 ? "after" : "before"), range: nil)) }
        }
        if let s = mainStream, let d = s.duration { durationChecks(d, kind: s.kind, c, line: line, into: &r) }
        codecChecks(streams.compactMap(\.codec), c, line: line, into: &r)
    }

    // MARK: Packed audio

    private static func packedAudioReport(_ b: [UInt8], context c: SegmentContext, line: Int, facts base: [StreamReport.Fact], into r: inout StreamReport) {
        var facts = base
        r.title = "Packed audio segment"
        var p = 0
        if b.count >= 10, b[0] == 0x49, b[1] == 0x44, b[2] == 0x33 {
            let size = Int(b[6] & 0x7F) << 21 | Int(b[7] & 0x7F) << 14 | Int(b[8] & 0x7F) << 7 | Int(b[9] & 0x7F)
            for f in ID3.frames(b) { facts.append(.init(label: "ID3 \(f.id)", value: f.text)) }
            p = 10 + size
        }
        var frames = 0, rate = 0, codec: String?
        let rates = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350]
        while p + 7 <= b.count, b[p] == 0xFF, b[p + 1] & 0xF0 == 0xF0 {
            let len = Int(b[p + 3] & 0x03) << 11 | Int(b[p + 4]) << 3 | Int(b[p + 5] >> 5)
            if frames == 0 {
                codec = "mp4a.40.\(Int(b[p + 2] >> 6) + 1)"
                let idx = Int((b[p + 2] >> 2) & 0x0F)
                rate = idx < rates.count ? rates[idx] : 0
            }
            frames += 1
            guard len > 7 else { break }
            p += len
        }
        if let codec { facts.append(.init(label: "Codec", value: codec + (StreamKit.describeCodec(codec).map { " · " + $0 } ?? ""))) }
        if rate > 0 {
            let d = Double(frames * 1024) / Double(rate)
            facts.append(.init(label: "Duration", value: String(format: "%.3f s (%d ADTS frames at %d Hz)", d, frames, rate)))
            r.subtitle = String(format: "%.3f s", d)
            durationChecks(d, kind: .audio, c, line: line, into: &r)
        }
        r.cards.append(.facts("Segment", facts))
        if let codec { codecChecks([codec], c, line: line, into: &r) }
    }

    // MARK: Shared checks

    /// The cues decoded from a segment, as a table, with the checks they allow.
    private static func captionCards(_ f: CaptionExtract.Found, context c: SegmentContext, line: Int, into r: inout StreamReport, dump: inout String, facts: Bool = true) {
        let offset = f.timestampMap.flatMap(CaptionExtract.timestampOffset) ?? 0
        let multiChannel = Set(f.cues.compactMap(\.channel)).count > 1 || f.format.hasPrefix("CEA")
        let rows = f.cues.prefix(500).map { q -> StreamReport.Row in
            var cells = [StreamKit.clock(q.start + offset), StreamKit.clock(q.end + offset), q.text.replacingOccurrences(of: "\n", with: " / ")]
            if multiChannel { cells.insert(q.channel ?? "", at: 0) }
            var detail = q.text
            if let s = q.settings { detail += "\n\nsettings: " + s }
            if let row = q.row { detail += "\n\nrow \(row + 1) of 15" }
            return StreamReport.Row(cells: cells, line: nil, tone: q.channel == nil || q.channel == "CC1" ? .neutral : .accent, detail: detail)
        }
        let channels = Array(Set(f.cues.compactMap(\.channel))).sorted()
        var note = f.notes
        if f.format.hasPrefix("CEA") {
            note.insert(f.cues.isEmpty ? "Caption data is present but nothing is put on screen in this segment" : "Decoded from the SEI of each frame (ATSC A/53 GA94), in presentation order", at: 0)
            r.badges.append(.init(text: channels.isEmpty ? "CEA-608" : channels.joined(separator: " "), tone: .accent))
            if f.cea708Packets > 0 { r.badges.append(.init(text: "CEA-708", tone: .accent)) }
            // The manifest should say the captions are there.
            if c.captionsKnown, !c.closedCaptionsDeclared {
                r.problems.append(StreamProblem(severity: .warning, line: line, message: "The video carries \(channels.isEmpty ? "CEA-608" : channels.joined(separator: ", ")) captions the manifest doesn't declare (HLS: an EXT-X-MEDIA TYPE=CLOSED-CAPTIONS rendition; DASH: an Accessibility descriptor): players won't offer them", range: nil))
            }
        } else if facts {
            r.badges.append(.init(text: f.format, tone: .accent))
        }
        if offset != 0 { note.append(String(format: "Times include X-TIMESTAMP-MAP's %+.3f s", offset)) }
        r.cards.append(.table(title: (f.format.hasPrefix("CEA") ? "Captions (CEA-608)" : "Cues") + (f.trackID.map { " · track \($0)" } ?? ""),
                              columns: multiChannel ? ["Ch", "Start", "End", "Text"] : ["Start", "End", "Text"], rows: Array(rows),
                              note: note.isEmpty ? nil : note.joined(separator: ". ") + "."))
        dump += "\n\n\(f.format)" + (f.trackID.map { " (track \($0))" } ?? "") + ": \(f.cues.count) cue\(f.cues.count == 1 ? "" : "s")\n"
        for q in f.cues.prefix(2000) {
            dump += (q.channel.map { "[\($0)] " } ?? "") + StreamKit.clock(q.start + offset) + " --> " + StreamKit.clock(q.end + offset) + (q.settings.map { " " + $0 } ?? "") + "\n" + q.text + "\n\n"
        }
    }

    private static func durationChecks(_ d: Double, kind: StreamKit.Media, _ c: SegmentContext, line: Int, into r: inout StreamReport) {
        if let e = c.expectedDuration {
            let diff = d - e
            r.cards.insert(.facts("Against the playlist", [
                .init(label: "EXTINF", value: String(format: "%.3f s", e)),
                .init(label: "Actual", value: String(format: "%.3f s (%@)", d, kindName(kind))),
                .init(label: "Difference", value: String(format: "%+.3f s", diff)),
            ]), at: min(1, r.cards.count))
            if abs(diff) > max(0.1, e * 0.02) {
                r.problems.append(StreamProblem(severity: .warning, line: line, message: String(format: "EXTINF says %.3f s, but the segment holds %.3f s of %@ (%+.3f s): timelines drift and seeks land in the wrong place.", e, d, kindName(kind), diff), range: nil))
            }
        }
        if let t = c.targetDuration, d.rounded() > t {
            r.problems.append(StreamProblem(severity: .error, line: line, message: String(format: "%.3f s of media rounds to more than the target duration (%g s).", d, t), range: nil))
        }
    }

    private static func codecChecks(_ codecs: [String], _ c: SegmentContext, line: Int, into r: inout StreamReport) {
        guard !c.manifestCodecs.isEmpty else { return }
        let listed = Set(c.manifestCodecs.map { $0.lowercased() })
        for codec in codecs where !listed.contains(codec.lowercased()) {
            let kind = StreamKit.mediaKind(codec)
            guard kind != .other, c.manifestCodecs.contains(where: { StreamKit.mediaKind($0) == kind }) else { continue }
            let same = c.manifestCodecs.filter { StreamKit.mediaKind($0) == kind }
            r.problems.append(StreamProblem(severity: .warning, line: line, message: "The media says \(codec)" + (StreamKit.describeCodec(codec).map { " (\($0))" } ?? "") + ", but the document's CODECS list \(same.joined(separator: ", ")). Players pick variants by CODECS, and some refuse a mismatch.", range: nil))
        }
    }

    private static func kindName(_ k: StreamKit.Media) -> String {
        switch k { case .video: return "video"; case .audio: return "audio"; case .text: return "text"; case .other: return "data" }
    }

    private static func prettyKID(_ k: String) -> String {
        guard k.count == 32 else { return k }
        let a = Array(k)
        return [0..<8, 8..<12, 12..<16, 16..<20, 20..<32].map { String(a[$0]) }.joined(separator: "-")
    }

    private static func eventKind(_ e: MP4Info.Event) -> String {
        let s = e.scheme.lowercased()
        if s.contains("scte35") { return "SCTE-35" }
        if s.contains("id3") { return "ID3" }
        if s.contains("mpeg:dash:event") { return "DASH event" }
        return e.scheme
    }

    static func eventText(_ e: MP4Info.Event) -> String {
        let s = e.scheme.lowercased()
        if s.contains("scte35") {
            let cue = SCTE35(bytes: e.message)
            return cue.error == nil ? cue.summary + "\n" + cue.report : "SCTE-35 (\(e.message.count) bytes, \(cue.error ?? "unreadable"))"
        }
        if s.contains("id3") || (e.message.count >= 3 && e.message[0] == 0x49 && e.message[1] == 0x44 && e.message[2] == 0x33) {
            return ID3.frames(e.message).map { "\($0.id)  \($0.text)" }.joined(separator: "\n")
        }
        if let t = String(bytes: e.message, encoding: .utf8), t.allSatisfy({ !$0.isASCII || $0.isPrintableASCII }) { return t }
        return Remote.hexDump(Data(e.message), limit: 128)
    }
}

private extension Character {
    var isPrintableASCII: Bool { (asciiValue.map { $0 >= 0x20 && $0 < 0x7F } ?? false) || self == "\n" || self == "\t" }
}
