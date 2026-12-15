import Foundation

/// Every Representation of an MPD with its real segments: URLs (BaseURLs and templates resolved),
/// byte ranges, and presentation times in seconds from the start of their Period. Built from the
/// text alone, except SegmentBase, whose segment index (sidx) is fetched by `resolveIndexes()`.
/// The rendition alignment check and the inline DASH player both work from this.
struct DASHPlan {
    struct Seg {
        var url: URL
        var range: Range<Int>?
        var start: Double            // seconds from the period start
        var duration: Double
        var number: Int?
    }
    struct Rep {
        var id: String
        var bandwidth: Int
        var codecs: String
        var mime: String
        var kind: StreamKit.Media
        var width = 0, height = 0
        var lang: String?
        var line: Int
        var initURL: URL?
        var initRange: Range<Int>?
        var segments: [Seg] = []
        var index: (url: URL, range: Range<Int>?)?   // SegmentBase: sidx still to fetch
        var pto = 0.0                                  // presentationTimeOffset in seconds
        var error: String?
        var label: String {
            switch kind {
            case .video: return (height > 0 ? "\(height)p " : "") + StreamKit.bitrate(Double(bandwidth))
            case .audio: return "Audio " + (lang.map { "(\($0)) " } ?? "") + StreamKit.bitrate(Double(bandwidth))
            case .text: return "Text " + (lang ?? id)
            case .other: return id
            }
        }
    }
    struct Adaptation {
        var id: String?
        var kind: StreamKit.Media
        var lang: String?
        var segmentAlignment: Bool?
        var protected = false
        var line: Int
        var reps: [Rep] = []
        var contentType = ""                         // as declared or inferred: video, audio, text, image
        var roles: [String] = []
        var label: String?
        var cea608: [(channel: String, lang: String?)] = []   // Accessibility: captions in the video
        var tiles: (cols: Int, rows: Int)?           // thumbnail_tile: an image AdaptationSet's grid
    }
    struct Period {
        var id: String?
        var start: Double
        var duration: Double?
        var line: Int
        var adaptations: [Adaptation] = []
    }

    var dynamic = false
    var periods: [Period] = []
    var duration: Double?
    var availabilityStart: Date?
    var timeShiftBuffer: Double?
    var problems: [StreamProblem] = []

    var allReps: [Rep] { periods.flatMap { $0.adaptations.flatMap(\.reps) } }

    static func build(_ text: String, base: URL?, now: Date = Date()) -> DASHPlan {
        var plan = DASHPlan()
        let doc = MiniXML.parse(text as NSString)
        guard let mpd = doc.root, mpd.local == "MPD" else {
            plan.problems.append(StreamProblem(severity: .error, line: 0, message: "No <MPD> root element", range: nil))
            return plan
        }
        plan.dynamic = mpd["type"] == "dynamic"
        plan.duration = mpd["mediaPresentationDuration"].flatMap(StreamKit.isoDuration)
        plan.timeShiftBuffer = mpd["timeShiftBufferDepth"].flatMap(StreamKit.isoDuration)
        if let a = mpd["availabilityStartTime"] { plan.availabilityStart = date(a) }
        func baseOf(_ n: XNode, _ parent: URL?) -> URL? {
            guard let b = n.child("BaseURL")?.text.trimmingCharacters(in: .whitespacesAndNewlines), !b.isEmpty else { return parent }
            return URL(string: b, relativeTo: parent)?.absoluteURL ?? parent
        }
        let mpdBase = baseOf(mpd, base)
        let periods = mpd.all("Period")
        var cursor = 0.0
        for (pi, p) in periods.enumerated() {
            let start = p["start"].flatMap(StreamKit.isoDuration) ?? cursor
            var dur = p["duration"].flatMap(StreamKit.isoDuration)
            if dur == nil, pi + 1 < periods.count, let ns = periods[pi + 1]["start"].flatMap(StreamKit.isoDuration) { dur = ns - start }
            if dur == nil, pi == periods.count - 1, let total = plan.duration { dur = total - start }
            cursor = start + (dur ?? 0)
            var period = Period(id: p["id"], start: start, duration: dur, line: p.line)
            let pBase = baseOf(p, mpdBase)
            let pTpl = DASHAnalyzer.template(p.child("SegmentTemplate"), inherit: nil)
            for a in p.all("AdaptationSet") {
                let aBase = baseOf(a, pBase)
                let aTpl = DASHAnalyzer.template(a.child("SegmentTemplate"), inherit: pTpl)
                var ad = Adaptation(id: a["id"], kind: kind(a["contentType"], a["mimeType"] ?? a.child("Representation")?["mimeType"], a["codecs"] ?? a.child("Representation")?["codecs"]),
                                    lang: a["lang"], segmentAlignment: a["segmentAlignment"].map { $0 == "true" || $0 != "false" && Int($0) != nil },
                                    protected: a.child("ContentProtection") != nil, line: a.line)
                let firstRep = a.child("Representation")
                let mimeA = (a["mimeType"] ?? firstRep?["mimeType"] ?? "").lowercased()
                ad.contentType = a["contentType"] ?? (mimeA.hasPrefix("image") ? "image" : ad.kind == .video ? "video" : ad.kind == .audio ? "audio" : ad.kind == .text ? "text" : "")
                ad.roles = (a.all("Role") + (firstRep?.all("Role") ?? [])).compactMap { $0["value"] }
                ad.label = a.child("Label")?.text ?? a["label"]
                for acc in a.all("Accessibility") + (firstRep?.all("Accessibility") ?? []) where (acc["schemeIdUri"] ?? "").contains("cea-608") {
                    ad.cea608 += CaptionInfo.parseCEA(acc["value"] ?? "", is708: false)
                }
                for ep in a.all("EssentialProperty") + a.all("SupplementalProperty") + (firstRep?.all("EssentialProperty") ?? []) + (firstRep?.all("SupplementalProperty") ?? [])
                where (ep["schemeIdUri"] ?? "").contains("thumbnail_tile") {
                    let g = (ep["value"] ?? "").lowercased().split(separator: "x").compactMap { Int($0) }
                    if g.count == 2, g[0] > 0, g[1] > 0 { ad.tiles = (g[0], g[1]) }
                }
                for r in a.all("Representation") {
                    let rBase = baseOf(r, aBase)
                    let codecs = r["codecs"] ?? a["codecs"] ?? ""
                    let mime = r["mimeType"] ?? a["mimeType"] ?? ""
                    var rep = Rep(id: r["id"] ?? "?", bandwidth: Int(r["bandwidth"] ?? "") ?? 0, codecs: codecs, mime: mime,
                                  kind: ad.kind == .other ? kind(r["contentType"], mime, codecs) : ad.kind, line: r.line)
                    rep.width = Int(r["width"] ?? a["width"] ?? "") ?? 0
                    rep.height = Int(r["height"] ?? a["height"] ?? "") ?? 0
                    rep.lang = ad.lang
                    if r.child("ContentProtection") != nil { ad.protected = true }
                    let ctx = (id: rep.id, bandwidth: rep.bandwidth)
                    if let t = DASHAnalyzer.template(r.child("SegmentTemplate"), inherit: aTpl) {
                        fillTemplate(t, ctx: ctx, base: rBase, period: period, plan: plan, now: now, into: &rep)
                    } else if let list = r.child("SegmentList") ?? a.child("SegmentList") ?? p.child("SegmentList") {
                        let ts = Double(list["timescale"] ?? "") ?? 1
                        let d = (Double(list["duration"] ?? "") ?? 0) / ts
                        rep.pto = (Double(list["presentationTimeOffset"] ?? "") ?? 0) / ts
                        if let i = list.child("Initialization") {
                            rep.initURL = i["sourceURL"].flatMap { URL(string: $0, relativeTo: rBase)?.absoluteURL } ?? rBase
                            rep.initRange = i["range"].flatMap(byteRange)
                        }
                        // Times from a SegmentTimeline, or the nominal duration (the last segment
                        // ends with the period).
                        let urls = list.all("SegmentURL")
                        var times: [(start: Double, duration: Double)] = []
                        if let lt = DASHAnalyzer.template(list, inherit: nil), !lt.timeline.isEmpty {
                            var scratch = StreamReport()
                            let (segs, starts, _) = DASHAnalyzer.expand(lt, periodDuration: period.duration, problems: &scratch, line: r.line)
                            times = zip(starts, segs).map { ((($0 - lt.pto) / lt.timescale), $1.duration) }
                        } else {
                            times = (0..<urls.count).map { k in
                                let start = Double(k) * d
                                return (start, period.duration.map { max(0, min(d, $0 + rep.pto - start)) } ?? d)
                            }
                        }
                        for (k, s) in urls.enumerated() where k < times.count {
                            guard let u = s["media"].flatMap({ URL(string: $0, relativeTo: rBase)?.absoluteURL }) ?? rBase else { continue }
                            rep.segments.append(Seg(url: u, range: s["mediaRange"].flatMap(byteRange), start: times[k].start, duration: times[k].duration, number: k + 1))
                        }
                    } else if let sb = r.child("SegmentBase") ?? a.child("SegmentBase") ?? p.child("SegmentBase"), let u = rBase {
                        rep.index = (u, sb["indexRange"].flatMap(byteRange))
                        rep.initURL = u
                        rep.initRange = sb.child("Initialization")?["range"].flatMap(byteRange)
                        let ts = Double(sb["timescale"] ?? "") ?? 1
                        rep.pto = (Double(sb["presentationTimeOffset"] ?? "") ?? 0) / ts
                    } else if let u = rBase {
                        // A single file with no index: one segment covering the period.
                        rep.segments = [Seg(url: u, range: nil, start: 0, duration: period.duration ?? 0, number: nil)]
                    }
                    ad.reps.append(rep)
                }
                period.adaptations.append(ad)
            }
            plan.periods.append(period)
        }
        return plan
    }

    private static func fillTemplate(_ t: DASHAnalyzer.Template, ctx: (id: String, bandwidth: Int), base: URL?, period: Period, plan: DASHPlan, now: Date, into rep: inout Rep) {
        func url(_ s: String) -> URL? { URL(string: s, relativeTo: base)?.absoluteURL }
        rep.pto = t.pto / t.timescale
        if let i = t.initialization { rep.initURL = url(DASHAnalyzer.fill(i, ctx, number: t.startNumber, time: 0)) }
        guard let media = t.media else { rep.error = "SegmentTemplate without media"; return }
        if t.timeline.isEmpty, let d = t.duration, d > 0, plan.dynamic, let ast = plan.availabilityStart {
            // Live, numbered: the segments available now, back to the time-shift buffer.
            let segDur = d / t.timescale
            let elapsed = now.timeIntervalSince(ast) - period.start
            guard elapsed > 0 else { rep.error = "The stream hasn't started yet (availabilityStartTime is in the future)"; return }
            let last = Int(floor(elapsed / segDur)) - 1
            let window = Int(((plan.timeShiftBuffer ?? 30) / segDur).rounded(.down))
            for k in max(0, last - window + 1)...max(0, last) {
                let n = t.startNumber + k
                guard let u = url(DASHAnalyzer.fill(media, ctx, number: n, time: Double(k) * d + t.pto)) else { continue }
                rep.segments.append(Seg(url: u, range: nil, start: Double(k) * segDur, duration: segDur, number: n))
            }
            return
        }
        var scratch = StreamReport()
        let (segs, times, numbers) = DASHAnalyzer.expand(t, periodDuration: period.duration, problems: &scratch, line: rep.line)
        for k in 0..<segs.count {
            guard let u = url(DASHAnalyzer.fill(media, ctx, number: numbers[k], time: times[k])) else { continue }
            rep.segments.append(Seg(url: u, range: nil, start: (times[k] - t.pto) / t.timescale, duration: segs[k].duration, number: numbers[k]))
        }
    }

    /// Fetches the segment index of every SegmentBase Representation and fills in its segments.
    mutating func resolveIndexes() async {
        var jobs: [(p: Int, a: Int, r: Int, url: URL, range: Range<Int>?)] = []
        for (pi, p) in periods.enumerated() {
            for (ai, a) in p.adaptations.enumerated() {
                for (ri, r) in a.reps.enumerated() { if let i = r.index { jobs.append((pi, ai, ri, i.url, i.range)) } }
            }
        }
        guard !jobs.isEmpty else { return }
        let results = await withTaskGroup(of: (Int, Result<SIDX, Error>).self) { g in
            for (k, j) in jobs.enumerated() {
                g.addTask {
                    do {
                        let (data, _) = try await Remote.fetch(j.url, range: j.range ?? 0..<(64 << 10))
                        guard let s = SIDX.find(in: [UInt8](data), at: j.range?.lowerBound ?? 0) else {
                            throw Remote.Failure(message: "No sidx box at " + (j.range.map { "bytes \($0.lowerBound)-\($0.upperBound - 1)" } ?? "the start of the file"), info: nil)
                        }
                        return (k, .success(s))
                    } catch { return (k, .failure(error)) }
                }
            }
            var out: [Int: Result<SIDX, Error>] = [:]
            for await (k, r) in g { out[k] = r }
            return out
        }
        for (k, j) in jobs.enumerated() {
            var rep = periods[j.p].adaptations[j.a].reps[j.r]
            switch results[k] {
            case .success(let s)?:
                var offset = s.firstByte
                var t = Double(s.earliest) / Double(max(s.timescale, 1)) - rep.pto
                for ref in s.refs {
                    let d = Double(ref.duration) / Double(max(s.timescale, 1))
                    rep.segments.append(Seg(url: j.url, range: offset..<(offset + ref.size), start: t, duration: d, number: nil))
                    offset += ref.size
                    t += d
                }
            case .failure(let e)?: rep.error = "Couldn't read the segment index: " + ((e as? Remote.Failure)?.message ?? e.localizedDescription)
            case nil: break
            }
            rep.index = nil
            periods[j.p].adaptations[j.a].reps[j.r] = rep
        }
    }

    static func kind(_ contentType: String?, _ mime: String?, _ codecs: String?) -> StreamKit.Media {
        let c = (contentType ?? "").lowercased(), m = (mime ?? "").lowercased(), k = (codecs ?? "").lowercased()
        if c == "video" || m.hasPrefix("video") { return .video }
        if c == "audio" || m.hasPrefix("audio") { return .audio }
        if c == "text" || m.hasPrefix("text") || m.contains("ttml") || m.contains("vtt") || k.hasPrefix("stpp") || k.hasPrefix("wvtt") { return .text }
        return .other
    }

    static func byteRange(_ s: String) -> Range<Int>? {
        let p = s.split(separator: "-")
        guard p.count == 2, let a = Int(p[0]), let b = Int(p[1]), b >= a else { return nil }
        return a..<(b + 1)
    }

    static func date(_ s: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s) ?? f.date(from: s + "Z")
    }
}

/// A segment index box: the byte ranges and durations of the subsegments of an on-demand file.
struct SIDX {
    struct Ref { var size: Int; var duration: UInt32; var sap: Bool }
    var timescale: UInt32
    var earliest: UInt64
    var firstByte: Int       // where the first subsegment starts in the file
    var refs: [Ref]

    /// Finds the sidx in `bytes`, which start at file offset `fileOffset`.
    static func find(in bytes: [UInt8], at fileOffset: Int) -> SIDX? {
        var p = 0
        while p + 8 <= bytes.count {
            var r = ByteReader(bytes, p)
            guard let size = r.u32().map(Int.init), let type = r.fourCC(), size >= 8 else { return nil }
            if type == "sidx" {
                guard let v = r.u8() else { return nil }
                r.skip(3); r.skip(4)
                guard let ts = r.u32() else { return nil }
                let earliest = (v == 0 ? r.u32().map(UInt64.init) : r.u64()) ?? 0
                let first = (v == 0 ? r.u32().map(UInt64.init) : r.u64()) ?? 0
                r.skip(2)
                let count = Int(r.u16() ?? 0)
                var refs: [Ref] = []
                for _ in 0..<count {
                    guard let a = r.u32(), let d = r.u32(), let s = r.u32() else { break }
                    refs.append(Ref(size: Int(a & 0x7FFF_FFFF), duration: d, sap: s >> 31 == 1))
                }
                return SIDX(timescale: ts, earliest: earliest, firstByte: fileOffset + p + size + Int(first), refs: refs)
            }
            p += size
        }
        return nil
    }
}
