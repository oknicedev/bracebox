import Foundation

/// Fetches every rendition of an HLS master playlist and checks that they line up: same segment
/// boundaries (so a player can switch bitrates at any boundary without skipping or repeating
/// content), same discontinuities, same total duration (VOD) or the same media sequence and
/// program date times at the live edge (live).
enum RenditionAlignment {
    struct MediaPlaylist {
        var target: Double = 0
        var mediaSequence = 0
        var discontinuitySequence = 0
        var durations: [Double] = []
        var discontinuityAt: Set<Int> = []
        var pdt: [Int: Date] = [:]          // segment index → program date time
        var endList = false
        var type: String?
        var hasMap = false
        var encrypted = false
        var partTarget: Double?
        var isMaster = false

        var total: Double { durations.reduce(0, +) }

        static func parse(_ text: String) -> MediaPlaylist {
            var m = MediaPlaylist()
            var pendingDisc = false
            var pendingPDT: Date?
            var pendingDuration: Double?
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let isoPlain = ISO8601DateFormatter()
            for raw in text.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline) {
                let s = raw.trimmingCharacters(in: .whitespaces)
                if s.hasPrefix("#EXTINF:") { pendingDuration = Double(s.dropFirst(8).prefix { $0 != "," }) ?? 0 }
                else if s.hasPrefix("#EXT-X-TARGETDURATION:") { m.target = Double(s.dropFirst(22)) ?? 0 }
                else if s.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") { m.mediaSequence = Int(s.dropFirst(22)) ?? 0 }
                else if s.hasPrefix("#EXT-X-DISCONTINUITY-SEQUENCE:") { m.discontinuitySequence = Int(s.dropFirst(30)) ?? 0 }
                else if s == "#EXT-X-DISCONTINUITY" { pendingDisc = true }
                else if s.hasPrefix("#EXT-X-PROGRAM-DATE-TIME:") {
                    let v = String(s.dropFirst(25))
                    pendingPDT = iso.date(from: v) ?? isoPlain.date(from: v)
                }
                else if s == "#EXT-X-ENDLIST" { m.endList = true }
                else if s.hasPrefix("#EXT-X-PLAYLIST-TYPE:") { m.type = String(s.dropFirst(21)) }
                else if s.hasPrefix("#EXT-X-MAP:") { m.hasMap = true }
                else if s.hasPrefix("#EXT-X-KEY:") { m.encrypted = !s.contains("METHOD=NONE") }
                else if s.hasPrefix("#EXT-X-PART-INF:") { m.partTarget = Double(s.components(separatedBy: "PART-TARGET=").last?.prefix { $0 != "," } ?? "") }
                else if s.hasPrefix("#EXT-X-STREAM-INF:") { m.isMaster = true }
                else if !s.hasPrefix("#"), let d = pendingDuration {
                    let i = m.durations.count
                    m.durations.append(d)
                    if pendingDisc { m.discontinuityAt.insert(i) }
                    if let p = pendingPDT { m.pdt[i] = p }
                    pendingDisc = false; pendingPDT = nil; pendingDuration = nil
                }
            }
            return m
        }

        /// Program date time of segment `i`, extrapolated from the nearest earlier tagged segment.
        func date(of i: Int) -> Date? {
            var j = i
            var offset = 0.0
            while j >= 0 {
                if let d = pdt[j] { return d.addingTimeInterval(offset) }
                if j == 0 || discontinuityAt.contains(j) { break }
                j -= 1
                offset += durations[j]
            }
            return nil
        }
    }

    struct Rendition {
        var name: String
        var kind: StreamKit.Media
        var group: String?
        var uri: String
        var line: Int            // in the master
        var bandwidth: Double = 0
        var iframe = false
        var url: URL?
        var playlist: MediaPlaylist?
        var error: String?
        var ms: Double = 0
    }

    /// The renditions a master playlist lists: variants (by their URI line), EXT-X-MEDIA renditions
    /// with a URI, and I-frame playlists.
    static func renditions(_ text: String, base: URL?) -> [Rendition] {
        let ns = text as NSString
        let L = TextLines(ns)
        var out: [Rendition] = []
        var pending: (line: Int, attrs: [String: String])?
        var seen: Set<String> = []
        for i in 0..<L.ranges.count {
            let s = ns.substring(with: L.ranges[i]).trimmingCharacters(in: .whitespaces)
            if s.hasPrefix("#EXT-X-STREAM-INF:") {
                pending = (i, attrs(String(s.dropFirst(18))))
            } else if s.hasPrefix("#EXT-X-MEDIA:") {
                let a = attrs(String(s.dropFirst(13)))
                guard let uri = a["URI"], !seen.contains(uri) else { continue }
                seen.insert(uri)
                let type = a["TYPE"] ?? ""
                let kind: StreamKit.Media = type == "AUDIO" ? .audio : type == "SUBTITLES" ? .text : type == "VIDEO" ? .video : .other
                guard kind != .other else { continue }
                let name = [a["NAME"], a["LANGUAGE"].map { "(\($0))" }].compactMap { $0 }.joined(separator: " ")
                out.append(Rendition(name: (type == "AUDIO" ? "Audio " : type == "SUBTITLES" ? "Subtitles " : "Video ") + (name.isEmpty ? uri : name),
                                     kind: kind, group: a["GROUP-ID"], uri: uri, line: i, url: StreamKit.resolve(uri, base: base)))
            } else if s.hasPrefix("#EXT-X-I-FRAME-STREAM-INF:") {
                let a = attrs(String(s.dropFirst(26)))
                guard let uri = a["URI"], !seen.contains(uri) else { continue }
                seen.insert(uri)
                var r = Rendition(name: "I-frames " + (a["RESOLUTION"] ?? ""), kind: .video, uri: uri, line: i, url: StreamKit.resolve(uri, base: base))
                r.iframe = true
                r.bandwidth = Double(a["BANDWIDTH"] ?? "") ?? 0
                out.append(r)
            } else if let p = pending, !s.isEmpty, !s.hasPrefix("#") {
                pending = nil
                guard !seen.contains(s) else { continue }
                seen.insert(s)
                let bw = Double(p.attrs["BANDWIDTH"] ?? "") ?? 0
                let res = p.attrs["RESOLUTION"]
                let label = [res.flatMap { r -> String? in
                    let wh = r.split(separator: "x").compactMap { Int($0) }
                    return wh.count == 2 ? "\(wh[1])p" : r
                }, bw > 0 ? StreamKit.bitrate(bw) : nil].compactMap { $0 }.joined(separator: " ")
                let audioOnly = res == nil && (p.attrs["CODECS"].map { !$0.contains("avc") && !$0.contains("hvc") && !$0.contains("hev") && !$0.contains("av01") && !$0.contains("vp09") && !$0.contains("dvh") } ?? false)
                var r = Rendition(name: label.isEmpty ? s : label, kind: audioOnly ? .audio : .video, uri: s, line: i, url: StreamKit.resolve(s, base: base))
                r.bandwidth = bw
                out.append(r)
            }
        }
        return out
    }

    private static func attrs(_ s: String) -> [String: String] {
        var d: [String: String] = [:]
        for a in HLSAnalyzer.attributes(s, base: 0) { d[a.name] = a.value }
        return d
    }

    // MARK: Check

    static func run(_ text: String, base: URL?) async -> StreamReport {
        if text.contains("<MPD") { return await runDASH(text, base: base) }
        var r = StreamReport()
        r.title = "Rendition alignment"
        var list = renditions(text, base: base)
        guard !list.isEmpty else {
            r.subtitle = "Nothing to compare"
            r.problems = [StreamProblem(severity: .info, line: 0, message: "This isn't a master playlist with variants or renditions to compare.", range: nil)]
            return r
        }
        let t0 = CFAbsoluteTimeGetCurrent()
        await withTaskGroup(of: (Int, MediaPlaylist?, String?, Double).self) { g in
            for (k, item) in list.enumerated() {
                g.addTask {
                    guard let u = item.url else { return (k, nil, "Can't resolve “\(item.uri)”: the playlist has no base URL. Save it, or open it with Stream › Open URL….", 0) }
                    let t = CFAbsoluteTimeGetCurrent()
                    do {
                        let (data, _) = try await Remote.fetch(u)
                        return (k, MediaPlaylist.parse(String(decoding: data, as: UTF8.self)), nil, (CFAbsoluteTimeGetCurrent() - t) * 1000)
                    } catch {
                        return (k, nil, error.localizedDescription, (CFAbsoluteTimeGetCurrent() - t) * 1000)
                    }
                }
            }
            for await (k, p, e, ms) in g { list[k].playlist = p; list[k].error = e; list[k].ms = ms }
        }
        let elapsed = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        for item in list {
            if let e = item.error { r.problems.append(StreamProblem(severity: .error, line: item.line, message: "\(item.name): couldn't fetch \(item.uri): \(e)", range: nil)) }
            else if let p = item.playlist, p.isMaster { r.problems.append(StreamProblem(severity: .error, line: item.line, message: "\(item.name): \(item.uri) is another master playlist, not a media playlist.", range: nil)) }
            else if let p = item.playlist, p.durations.isEmpty { r.problems.append(StreamProblem(severity: .error, line: item.line, message: "\(item.name): \(item.uri) has no segments.", range: nil)) }
        }
        let ok = list.filter { ($0.playlist?.durations.isEmpty == false) && $0.playlist?.isMaster == false }
        let live = ok.contains { !$0.playlist!.endList }
        let vod = !ok.isEmpty && !live
        r.subtitle = "\(list.count) rendition\(list.count == 1 ? "" : "s") · " + (ok.isEmpty ? "none fetched" : vod ? "VOD" : "live") + String(format: " · fetched in %.0f ms", elapsed)
        guard !ok.isEmpty else { return r }
        let compared = ok.filter { !$0.iframe }
        let videos = compared.filter { $0.kind == .video }
        let reference = videos.first ?? compared.first!

        if vod {
            vodChecks(compared, reference: reference, into: &r)
        } else {
            liveChecks(compared, reference: reference, into: &r)
        }

        // Things that should match everywhere.
        let targets = Set(videos.map { $0.playlist!.target })
        if targets.count > 1 {
            r.problems.append(StreamProblem(severity: .warning, line: reference.line, message: "Video variants have different target durations (\(targets.sorted().map { String(format: "%g s", $0) }.joined(separator: ", "))): segment boundaries can't all line up.", range: nil))
        }
        let keyed = compared.filter { $0.playlist!.encrypted }
        if !keyed.isEmpty && keyed.count < compared.filter({ $0.kind != .text }).count {
            for item in compared where item.kind != .text && !item.playlist!.encrypted {
                r.problems.append(StreamProblem(severity: .warning, line: item.line, message: "\(item.name) isn't encrypted, but \(keyed.count) other rendition\(keyed.count == 1 ? " is" : "s are"): the content leaks in the clear.", range: nil))
            }
        }
        let maps = Set(videos.map { $0.playlist!.hasMap })
        if maps.count > 1 {
            r.problems.append(StreamProblem(severity: .info, line: reference.line, message: "Some video variants are fMP4 (EXT-X-MAP) and some are MPEG-TS: players switch between them less smoothly.", range: nil))
        }
        let bad = r.problems.filter { $0.severity >= .warning }.count
        let off = Set(r.problems.filter { $0.severity >= .warning }.map(\.line)).count
        r.title = bad == 0 ? "All \(compared.count) renditions line up" : "\(off) of \(list.count) renditions don't line up"
        r.badges.insert(.init(text: bad == 0 ? "aligned" : "\(bad) issue\(bad == 1 ? "" : "s")", tone: bad == 0 ? .good : r.problems.contains { $0.severity == .error } ? .bad : .warn), at: 0)
        r.badges.append(.init(text: vod ? "VOD" : "live", tone: .neutral))

        // The renditions table.
        let rows = list.map { item -> StreamReport.Row in
            guard let p = item.playlist, !p.isMaster, !p.durations.isEmpty else {
                return .init(cells: [item.name, item.error.map { "✗ " + $0 } ?? "no segments"], line: item.line, open: item.uri, tone: .bad)
            }
            var cells = [item.name, kindName(item.kind) + (item.iframe ? " (I-frames)" : "")]
            cells.append("\(p.durations.count) segments")
            cells.append(vod ? StreamKit.humanDuration(p.total) : String(format: "%.1f s window", p.total))
            cells.append(String(format: "target %g s", p.target))
            if !vod { cells.append("MSN \(p.mediaSequence)–\(p.mediaSequence + p.durations.count - 1)") }
            if !p.discontinuityAt.isEmpty { cells.append("\(p.discontinuityAt.count) discontinuit\(p.discontinuityAt.count == 1 ? "y" : "ies")") }
            cells.append(String(format: "%.0f ms", item.ms))
            let issues = r.problems.filter { $0.line == item.line && $0.severity >= .warning }
            return .init(cells: cells, line: item.line, open: item.uri, tone: issues.isEmpty ? .neutral : .bad)
        }
        r.cards.append(.table(title: "Renditions", columns: ["Rendition", "Kind", "Segments", "Duration"], rows: rows, note: list.contains { $0.iframe } ? "I-frame playlists are listed but not compared: their segments are single frames." : nil))
        return r
    }

    // MARK: VOD

    private static func vodChecks(_ list: [Rendition], reference ref: Rendition, into r: inout StreamReport) {
        let refBounds = boundaries(ref.playlist!)
        var lanes: [StreamReport.Lane] = []
        var focus: Double?
        let refTotal = ref.playlist!.total
        for item in list {
            let p = item.playlist!
            let b = boundaries(p)
            let tol = item.kind == .audio ? 0.25 : 0.1
            var bad: [Double] = []
            if item.line != ref.line, item.kind != .text {
                for x in b where nearest(x, in: refBounds) > tol { bad.append(x) }
            }
            let discs = discontinuityTimes(p)
            let refDiscs = discontinuityTimes(ref.playlist!)
            var tone: StreamReport.Tone = .neutral
            if !bad.isEmpty {
                let first = bad[0]
                if focus == nil || first < focus! { focus = first }
                let refNear = refBounds.min { abs($0 - first) < abs($1 - first) } ?? 0
                if item.kind == .video {
                    r.problems.append(StreamProblem(severity: .error, line: item.line, message: String(format: "%@: %d of %d segment boundaries don't line up with %@. The first is at %@ (the reference has one at %@): switching bitrates there skips or repeats %.0f ms of content, or stalls.", item.name, bad.count, b.count, ref.name, StreamKit.clock(first), StreamKit.clock(refNear), abs(first - refNear) * 1000), range: nil))
                    tone = .bad
                } else {
                    r.problems.append(StreamProblem(severity: .info, line: item.line, message: String(format: "%@: %d segment boundaries differ from the video's (first at %@). Normal for audio with AAC frame-sized segments; it matters only if the player expects aligned audio and video segments.", item.name, bad.count, StreamKit.clock(first)), range: nil))
                }
            }
            let diff = p.total - refTotal
            let allowed = item.kind == .text ? max(p.target, 1) : item.kind == .audio ? 0.5 : 0.2
            if item.line != ref.line, abs(diff) > allowed {
                r.problems.append(StreamProblem(severity: item.kind == .video ? .error : .warning, line: item.line, message: String(format: "%@ is %@ long, %+.3f s against %@ (%@): the end of the content differs between renditions.", item.name, StreamKit.humanDuration(p.total), diff, ref.name, StreamKit.humanDuration(refTotal)), range: nil))
                if tone == .neutral { tone = .warn }
            }
            if item.line != ref.line, item.kind != .text, Set(discs.map { ($0 * 10).rounded() }) != Set(refDiscs.map { ($0 * 10).rounded() }) {
                let only = discs.filter { d in !refDiscs.contains { abs($0 - d) < 0.1 } }
                let missing = refDiscs.filter { d in !discs.contains { abs($0 - d) < 0.1 } }
                var parts: [String] = []
                if !only.isEmpty { parts.append("has " + only.prefix(3).map { StreamKit.clock($0) }.joined(separator: ", ") + " that \(ref.name) doesn't") }
                if !missing.isEmpty { parts.append("lacks " + missing.prefix(3).map { StreamKit.clock($0) }.joined(separator: ", ")) }
                r.problems.append(StreamProblem(severity: .error, line: item.line, message: "Discontinuities in \(item.name) differ from \(ref.name): it " + parts.joined(separator: " and ") + ". Ads and splices must be in every rendition at the same time.", range: nil))
                tone = .bad
            }
            if item.kind == .video, item.line != ref.line, p.durations.count != ref.playlist!.durations.count, bad.isEmpty {
                r.problems.append(StreamProblem(severity: .info, line: item.line, message: "\(item.name) has \(p.durations.count) segments and \(ref.name) \(ref.playlist!.durations.count), though their boundaries line up.", range: nil))
            }
            lanes.append(.init(label: item.name, detail: "\(p.durations.count) × ~" + String(format: "%.2f s", p.total / Double(max(1, p.durations.count))) + " · " + StreamKit.humanDuration(p.total),
                               kind: item.kind, start: 0, end: p.total, boundaries: b, bad: bad, discontinuities: discs, line: item.line, uri: item.uri,
                               tone: tone, reference: item.line == ref.line))
        }
        r.cards.insert(.lanes(title: "Timelines", lanes: lanes, focus: focus), at: 0)
    }

    /// Segment start times after the first.
    static func boundaries(_ p: MediaPlaylist) -> [Double] {
        var t = 0.0
        var out: [Double] = []
        for d in p.durations.dropLast() { t += d; out.append(t) }
        return out
    }

    private static func discontinuityTimes(_ p: MediaPlaylist) -> [Double] {
        var t = 0.0
        var out: [Double] = []
        for (i, d) in p.durations.enumerated() {
            if p.discontinuityAt.contains(i) { out.append(t) }
            t += d
        }
        return out
    }

    /// Distance to the nearest value in a sorted array.
    static func nearest(_ x: Double, in sorted: [Double]) -> Double {
        guard !sorted.isEmpty else { return .infinity }
        var lo = 0, hi = sorted.count - 1
        while lo < hi {
            let mid = (lo + hi) / 2
            if sorted[mid] < x { lo = mid + 1 } else { hi = mid }
        }
        var best = abs(sorted[lo] - x)
        if lo > 0 { best = min(best, abs(sorted[lo - 1] - x)) }
        return best
    }

    // MARK: Live

    private static func liveChecks(_ list: [Rendition], reference ref: Rendition, into r: inout StreamReport) {
        let rp = ref.playlist!
        let withPDT = list.filter { !$0.playlist!.pdt.isEmpty }
        let usePDT = withPDT.count == list.count
        // The shared timeline: wall-clock (seconds after the earliest window start) when every
        // rendition has PDT; otherwise media sequence numbers × the reference's average duration.
        let avg = rp.total / Double(max(1, rp.durations.count))
        func start(_ p: MediaPlaylist) -> Double? {
            if usePDT { return p.date(of: 0)?.timeIntervalSinceReferenceDate }
            return Double(p.mediaSequence) * avg
        }
        let origin = list.compactMap { start($0.playlist!) }.min() ?? 0
        var lanes: [StreamReport.Lane] = []
        var edges: [(Rendition, Double)] = []
        let refStarts: [Int: Double] = Dictionary(uniqueKeysWithValues: (0..<rp.durations.count).compactMap { i in
            rp.date(of: i).map { (rp.mediaSequence + i, $0.timeIntervalSinceReferenceDate) }
        })
        var focus: Double?
        for item in list {
            let p = item.playlist!
            guard let s0 = start(p) else { continue }
            var t = s0 - origin
            var b: [Double] = []
            var discs: [Double] = []
            for (i, d) in p.durations.enumerated() {
                if i > 0 { b.append(t) }
                if p.discontinuityAt.contains(i) { discs.append(t) }
                t += d
            }
            edges.append((item, t))
            var bad: [Double] = []
            var tone: StreamReport.Tone = .neutral
            // The same media sequence number should be the same moment in every rendition.
            if usePDT, item.line != ref.line, item.kind != .text {
                var worst: (msn: Int, off: Double)?
                for i in 0..<p.durations.count {
                    guard let mine = p.date(of: i)?.timeIntervalSinceReferenceDate, let theirs = refStarts[p.mediaSequence + i] else { continue }
                    let off = mine - theirs
                    if abs(off) > (item.kind == .audio ? 0.25 : 0.1) {
                        if i > 0 { bad.append(mine - origin) }
                        if worst == nil || abs(off) > abs(worst!.off) { worst = (p.mediaSequence + i, off) }
                    }
                }
                if let w = worst {
                    r.problems.append(StreamProblem(severity: item.kind == .video ? .error : .warning, line: item.line, message: String(format: "%@: segment %d is %+.3f s off the same segment in %@ (by PROGRAM-DATE-TIME). Players switching by media sequence number jump in time.", item.name, w.msn, w.off, ref.name), range: nil))
                    tone = .bad
                    if let f = bad.first, focus == nil || f < focus! { focus = f }
                }
            }
            if item.line != ref.line, item.kind != .text, p.discontinuitySequence != rp.discontinuitySequence, p.mediaSequence == rp.mediaSequence {
                r.problems.append(StreamProblem(severity: .error, line: item.line, message: "\(item.name) has DISCONTINUITY-SEQUENCE \(p.discontinuitySequence) and \(ref.name) \(rp.discontinuitySequence) at the same media sequence: players can't match their timelines.", range: nil))
                tone = .bad
            }
            lanes.append(.init(label: item.name, detail: "MSN \(p.mediaSequence)–\(p.mediaSequence + p.durations.count - 1) · " + String(format: "%.1f s window", p.total) + (p.partTarget.map { String(format: " · LL parts %g s", $0) } ?? ""),
                               kind: item.kind, start: s0 - origin, end: t, boundaries: b, bad: bad, discontinuities: discs, line: item.line, uri: item.uri, tone: tone, reference: item.line == ref.line))
        }
        // Media sequence spread (comparable when segment durations match).
        let sameTarget = list.filter { $0.kind == .video }.map { $0.playlist!.target }
        let msns = list.filter { $0.kind != .text }.map { $0.playlist!.mediaSequence }
        if let lo = msns.min(), let hi = msns.max(), hi - lo > 1, Set(sameTarget).count <= 1 {
            r.problems.append(StreamProblem(severity: usePDT ? .info : .warning, line: ref.line, message: "Media sequence numbers differ by up to \(hi - lo) across renditions (\(lo)…\(hi))" + (usePDT ? ". PROGRAM-DATE-TIME lets players align them anyway." : ": without PROGRAM-DATE-TIME, players align renditions by sequence number and will jump when switching."), range: nil))
        }
        // Live edge spread.
        let edgeTimes = edges.filter { $0.0.kind != .text }.map(\.1)
        if usePDT, let lo = edgeTimes.min(), let hi = edgeTimes.max(), hi - lo > max(rp.target, 1) {
            let behind = edges.filter { $0.0.kind != .text }.min { $0.1 < $1.1 }!
            r.problems.append(StreamProblem(severity: .warning, line: behind.0.line, message: String(format: "%@ is %.1f s behind the newest rendition at the live edge: its packager or CDN is lagging, and players switching to it rebuffer or jump back.", behind.0.name, hi - behind.1), range: nil))
        }
        if !usePDT && !withPDT.isEmpty {
            for item in list where item.playlist!.pdt.isEmpty {
                r.problems.append(StreamProblem(severity: .warning, line: item.line, message: "\(item.name) has no EXT-X-PROGRAM-DATE-TIME, though other renditions do.", range: nil))
            }
        }
        if !usePDT && withPDT.isEmpty {
            r.problems.append(StreamProblem(severity: .info, line: ref.line, message: "No rendition has EXT-X-PROGRAM-DATE-TIME, so they're compared by media sequence number only. Add PDT for time-accurate checks (and for players, DVR and ad insertion).", range: nil))
        }
        r.cards.insert(.lanes(title: usePDT ? "Live windows (by program date time)" : "Live windows (by media sequence)", lanes: lanes, focus: focus), at: 0)
    }

    static func kindName(_ k: StreamKit.Media) -> String {
        switch k { case .video: return "video"; case .audio: return "audio"; case .text: return "subtitles"; case .other: return "other" }
    }
}
