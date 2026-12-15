import Foundation

/// MPEG-DASH manifests: periods, adaptation sets and representations, SegmentTemplate and
/// SegmentTimeline expanded into real segment URLs, content protection decoded, SCTE-35 events,
/// and a linter for the mistakes that make players fail.
enum DASHAnalyzer {
    struct Template {
        var media: String?, initialization: String?, index: String?
        var timescale = 1.0, duration: Double?, startNumber = 1, pto = 0.0
        var timeline: [(t: Double?, d: Double, r: Int, line: Int)] = []
        var line = 0
        var node: XNode?
    }

    static func report(_ ns: NSString) -> StreamReport {
        var r = StreamReport()
        let doc = MiniXML.parse(ns)
        r.problems += doc.problems
        guard let mpd = doc.root, mpd.local == "MPD" else {
            r.title = "DASH Manifest"
            r.problem(.error, 0, "No <MPD> root element")
            return r
        }
        let L = TextLines(ns)
        let type = mpd["type"] ?? "static"
        let dynamic = type == "dynamic"
        func dur(_ node: XNode, _ name: String) -> Double? {
            guard let a = node.attr(name) else { return nil }
            if let d = StreamKit.isoDuration(a.value) { return d }
            r.problem(.error, L.line(of: a.valueRange.location), "\(name)=\"\(a.value)\" isn't an ISO 8601 duration (like PT1H2M3.5S)", a.valueRange)
            return nil
        }
        // MPD-level checks.
        if !(mpd["xmlns"] ?? "").contains("urn:mpeg:dash:schema:mpd:2011") { r.problem(.warning, mpd.line, "The MPD should declare xmlns=\"urn:mpeg:dash:schema:mpd:2011\"", mpd.tagRange) }
        if mpd["profiles"] == nil { r.problem(.error, mpd.line, "profiles is required on <MPD>", mpd.tagRange) }
        if mpd["minBufferTime"] == nil { r.problem(.error, mpd.line, "minBufferTime is required on <MPD>", mpd.tagRange) }
        if type != "static" && type != "dynamic" { r.problem(.error, mpd.line, "type must be static or dynamic") }
        let mpdDuration = dur(mpd, "mediaPresentationDuration")
        let minBuffer = dur(mpd, "minBufferTime")
        let maxSegDur = dur(mpd, "maxSegmentDuration")
        let tsbd = dur(mpd, "timeShiftBufferDepth")
        let mup = dur(mpd, "minimumUpdatePeriod")
        let spd = dur(mpd, "suggestedPresentationDelay")
        if dynamic && mpd["availabilityStartTime"] == nil { r.problem(.error, mpd.line, "A dynamic MPD needs availabilityStartTime", mpd.tagRange) }
        if !dynamic && mpdDuration == nil && !(mpd.all("Period").last.map { $0["duration"] != nil } ?? false) {
            r.problem(.error, mpd.line, "A static MPD needs mediaPresentationDuration (or a duration on its last Period)", mpd.tagRange)
        }
        if dynamic && mup != nil && mpd["publishTime"] == nil { r.problem(.warning, mpd.line, "A dynamic MPD that updates should carry publishTime") }

        // Links outside periods.
        func textLink(_ n: XNode, _ kind: StreamLink.Kind) {
            if let tr = n.textRange, !n.text.isEmpty { r.links.append(StreamLink(range: tr, raw: n.text, kind: kind)) }
        }
        for n in mpd.all("BaseURL") { textLink(n, .other) }
        for n in mpd.all("Location") { textLink(n, .manifest) }
        for n in mpd.all("PatchLocation") { textLink(n, .other) }
        for u in mpd.all("UTCTiming") {
            if let a = u.attr("value"), a.value.hasPrefix("http") { r.links.append(StreamLink(range: a.valueRange, raw: a.value, kind: .other)) }
        }
        // xlink:href anywhere.
        func walkXlink(_ n: XNode) {
            if let a = n.attr("href"), n.attrs.contains(where: { $0.name.hasSuffix("href") }) {
                r.links.append(StreamLink(range: a.valueRange, raw: a.value, kind: n.local == "Period" ? .manifest : .other))
            }
            n.children.forEach(walkXlink)
        }
        walkXlink(mpd)

        let mpdBase = mpd.child("BaseURL")?.text

        // Periods.
        let periods = mpd.all("Period")
        if periods.isEmpty { r.problem(.error, mpd.line, "No <Period>: the MPD describes no media") }
        var periodStarts: [Double] = []
        var running = 0.0
        var rungs: [StreamReport.Rung] = []
        var asRows: [StreamReport.Row] = []
        var drmRows: [StreamReport.Row] = []
        var drmSystems: Set<String> = []
        var breaks: [StreamReport.Break] = []
        var scte: [(line: Int, text: String, decoded: SCTE35)] = []
        var firstSegments: [StreamReport.Segment] = []
        var firstSegmentTitle = ""
        var urlRows: [StreamReport.Row] = []
        var maxSeen = 0.0
        var lowLatency = false
        for (pi, p) in periods.enumerated() {
            let start = dur(p, "start") ?? (pi == 0 ? 0 : running)
            if pi > 0, let s = dur(p, "start"), abs(s - running) > 0.01, running > 0 {
                r.problem(.warning, p.line, String(format: "Period starts at %.3f s, but the previous one ends at %.3f s (%@)", s, running, s > running ? "a gap" : "an overlap"), p.tagRange)
            }
            var pdur = dur(p, "duration")
            if pdur == nil {
                if pi + 1 < periods.count, let ns = dur(periods[pi + 1], "start") { pdur = ns - start }
                else if let md = mpdDuration { pdur = md - start }
            }
            periodStarts.append(start)
            running = start + (pdur ?? 0)
            let pid = p["id"] ?? "#\(pi + 1)"
            if periods.count > 1 || pi > 0 {
                breaks.append(.init(time: start, position: StreamKit.clock(start, short: true, ms: false), label: "Period \(pid)" + (pdur.map { " · " + StreamKit.humanDuration($0) } ?? ""),
                                    duration: pdur, line: p.line, kind: pi == 0 ? .pre : .mid))
            }
            if dynamic && p["id"] == nil { r.problem(.error, p.line, "Periods of a dynamic MPD need an id", p.tagRange) }
            for n in p.all("BaseURL") { textLink(n, .other) }
            let periodBase = p.child("BaseURL")?.text

            // Event streams (SCTE-35 and others).
            for es in p.all("EventStream") {
                let scheme = es["schemeIdUri"] ?? ""
                let ts = Double(es["timescale"] ?? "1") ?? 1
                for ev in es.all("Event") {
                    let t = (Double(ev["presentationTime"] ?? "0") ?? 0) / ts
                    let d = ev["duration"].flatMap(Double.init).map { $0 / ts }
                    var label = scheme.replacingOccurrences(of: "urn:scte:scte35:", with: "SCTE-35 ")
                    if let bin = ev.descendants("Binary").first ?? (scheme.contains("scte35") && !ev.text.isEmpty ? ev : nil), !bin.text.isEmpty {
                        let dec = SCTE35(text: bin.text)
                        scte.append((bin.line, bin.text, dec))
                        label = dec.error == nil ? dec.summary : label
                        if let e = dec.error { r.problem(.error, bin.line, "SCTE-35 can't be decoded: \(e)", bin.textRange) }
                    } else if let sig = ev.descendants("SpliceInsert").first {
                        label = "SpliceInsert · " + (sig["outOfNetworkIndicator"] == "true" ? "OUT" : "IN")
                    } else if ev.descendants("TimeSignal").first != nil {
                        label = "TimeSignal"
                        if let seg = ev.descendants("SegmentationDescriptor").first, let tid = seg["segmentationTypeId"].flatMap(Int.init) {
                            label += " · " + (SCTE35.segmentationTypeNames[tid] ?? "type \(tid)")
                        }
                    }
                    breaks.append(.init(time: start + t, position: StreamKit.clock(start + t, short: true, ms: false), label: label, duration: d, line: ev.line, kind: .mid))
                }
            }

            let sets = p.all("AdaptationSet")
            if sets.isEmpty && p["href"] == nil { r.problem(.warning, p.line, "Period \(pid) has no AdaptationSet") }
            var repIDs: [String: Int] = [:]
            for a in sets {
                for n in a.all("BaseURL") { textLink(n, .other) }
                let contentType = a["contentType"] ?? kind(of: a)
                let reps = a.all("Representation")
                if reps.isEmpty { r.problem(.error, a.line, "AdaptationSet has no Representation", a.tagRange) }
                if a["mimeType"] == nil && reps.contains(where: { $0["mimeType"] == nil }) {
                    r.problem(.error, a.line, "mimeType is missing (on the AdaptationSet or each Representation)", a.tagRange)
                }
                if (contentType == "audio" || contentType == "text") && a["lang"] == nil {
                    r.problem(.warning, a.line, "No lang on a \(contentType) AdaptationSet: players can't pick it by language", a.tagRange)
                }
                if let lang = a["lang"], StreamKit.languageName(lang) == nil { r.problem(.warning, a.line, "lang=\"\(lang)\" isn't a recognised language tag", a.tagRange) }
                if contentType == "video" && reps.count > 1 && a["segmentAlignment"] != "true" && a["subsegmentAlignment"] != "true" {
                    r.problem(.info, a.line, "segmentAlignment isn't true: players may not switch bitrates cleanly", a.tagRange)
                }
                let roles = a.all("Role").compactMap { $0["value"] }
                let access = a.all("Accessibility").compactMap { $0["value"] }
                if a.child("EssentialProperty")?["schemeIdUri"] == "http://dashif.org/guidelines/trickmode" { r.badges.append(.init(text: "Trick-mode set", tone: .neutral)) }
                // Content protection.
                var protections: [String] = []
                for cp in a.all("ContentProtection") + reps.flatMap({ $0.all("ContentProtection") }) {
                    let scheme = cp["schemeIdUri"] ?? ""
                    let name = StreamKit.drmName(scheme) ?? scheme
                    protections.append(name)
                    if name != "Common Encryption (CENC)" { drmSystems.insert(name) }
                    var detail: [String] = []
                    if let kid = cp["default_KID"] { detail.append("KID \(kid)") }
                    if let v = cp["value"] { detail.append(v) }
                    if let pssh = cp.descendants("pssh").first, let d = StreamKit.describePSSH(pssh.text) { detail.append(d) }
                    for la in cp.children where ["laurl", "Laurl", "LA_URL"].contains(la.local) || la.local.lowercased() == "laurl" {
                        if let tr = la.textRange { r.links.append(StreamLink(range: tr, raw: la.text, kind: .key)) }
                        detail.append("license \(la.text)")
                    }
                    if let pro = cp.descendants("pro").first { detail.append("PlayReady header \(pro.text.count) chars") }
                    if scheme.lowercased() == "urn:mpeg:dash:mp4protection:2011" && cp["default_KID"] == nil {
                        r.problem(.warning, cp.line, "mp4protection ContentProtection without cenc:default_KID", cp.tagRange)
                    }
                    if StreamKit.drmName(scheme) == nil { r.problem(.info, cp.line, "Unknown DRM scheme \(scheme)", cp.tagRange) }
                    drmRows.append(.init(cells: [name, detail.joined(separator: " · ")], line: cp.line))
                }
                let codecs = Set(reps.compactMap { $0["codecs"] } + [a["codecs"]].compactMap { $0 })
                asRows.append(.init(cells: [contentType, a["mimeType"] ?? reps.first?["mimeType"] ?? "", codecs.sorted().joined(separator: ", "),
                                            a["lang"].map { l in StreamKit.languageName(l).map { "\($0) (\(l))" } ?? l } ?? "",
                                            "\(reps.count)", (roles + access).joined(separator: ", "), Array(Set(protections)).sorted().joined(separator: ", ")],
                                    line: a.line))
                let asTemplate = template(a.child("SegmentTemplate"), inherit: template(p.child("SegmentTemplate"), inherit: nil))
                for (ri, rep) in reps.enumerated() {
                    for n in rep.all("BaseURL") { textLink(n, contentType == "text" ? .subtitle : .media) }
                    let rid = rep["id"]
                    if rid == nil { r.problem(.error, rep.line, "Representation needs an id", rep.tagRange) }
                    else if let f = repIDs[rid!] { r.problem(.error, rep.line, "Duplicate Representation id \"\(rid!)\" in this Period (first on line \(f + 1))", rep.tagRange) }
                    else { repIDs[rid!] = rep.line }
                    let bw = Double(rep["bandwidth"] ?? "")
                    if bw == nil { r.problem(.error, rep.line, "Representation needs bandwidth", rep.tagRange) }
                    let codec = rep["codecs"] ?? a["codecs"]
                    let mimeHere = (rep["mimeType"] ?? a["mimeType"] ?? "").lowercased()
                    if codec == nil && contentType != "image" && mimeHere != "text/vtt" && !mimeHere.contains("ttml") { r.problem(.warning, rep.line, "No codecs on the Representation or its AdaptationSet", rep.tagRange) }
                    if let c = codec, StreamKit.describeCodec(c) == nil, !c.contains(",") { r.problem(.info, rep.line, "Unrecognised codec \"\(c)\"", rep.tagRange) }
                    let w = Int(rep["width"] ?? a["width"] ?? ""), h = Int(rep["height"] ?? a["height"] ?? "")
                    if contentType == "video" && (w == nil || h == nil) { r.problem(.warning, rep.line, "A video Representation without width and height", rep.tagRange) }
                    if pi == 0, let bw {
                        var detail = codec.map(StreamKit.shortCodec) ?? ""
                        if let fr = rep["frameRate"] ?? a["frameRate"] { detail += " · \(fr) fps" }
                        if let sr = rep["audioSamplingRate"] ?? a["audioSamplingRate"] { detail += " · \(sr) Hz" }
                        if let ch = (rep.child("AudioChannelConfiguration") ?? a.child("AudioChannelConfiguration"))?["value"] { detail += " · \(ch) ch" }
                        detail += " · id \(rid ?? "?")"
                        let label = w != nil && h != nil ? "\(min(w!, h!))p · \(StreamKit.bitrate(bw))" : "\(contentType) · \(StreamKit.bitrate(bw))"
                        rungs.append(.init(bandwidth: bw, label: label, detail: detail, line: rep.line, uri: nil,
                                           kind: contentType == "video" ? .video : contentType == "audio" ? .audio : .text))
                    }
                    // Segments.
                    var tpl = template(rep.child("SegmentTemplate"), inherit: asTemplate)
                    if rep.child("SegmentTemplate") == nil && a.child("SegmentTemplate") == nil && p.child("SegmentTemplate") == nil { tpl = nil }
                    let hasBase = rep.child("SegmentBase") != nil || a.child("SegmentBase") != nil || rep.child("BaseURL") != nil
                    let hasList = rep.child("SegmentList") != nil || a.child("SegmentList") != nil
                    if tpl == nil && !hasBase && !hasList {
                        r.problem(.error, rep.line, "No SegmentTemplate, SegmentList, SegmentBase or BaseURL: the player can't find this Representation's media", rep.tagRange)
                    }
                    if let list = rep.child("SegmentList") ?? a.child("SegmentList") {
                        for su in list.all("SegmentURL") { if let m = su.attr("media") { r.links.append(StreamLink(range: m.valueRange, raw: m.value, kind: .media)) } }
                        if let ini = list.child("Initialization")?.attr("sourceURL") { r.links.append(StreamLink(range: ini.valueRange, raw: ini.value, kind: .media)) }
                    }
                    guard let t = tpl else { continue }
                    if t.availabilityLL { lowLatency = true }
                    let base = [mpdBase, periodBase, a.child("BaseURL")?.text, rep.child("BaseURL")?.text].compactMap { $0 }.reduce("") { joinBase($0, $1) }
                    let ctx = (rid ?? "", Int(bw ?? 0))
                    if let m = t.media {
                        let ids = templateIdentifiers(m)
                        for id in ids where !["RepresentationID", "Number", "Time", "Bandwidth", "SubNumber", ""].contains(id) {
                            r.problem(.error, t.line, "Unknown template identifier $\(id)$", t.node?.attr("media")?.valueRange)
                        }
                        if ids.contains("Time") && t.timeline.isEmpty { r.problem(.error, t.line, "$Time$ needs a SegmentTimeline", t.node?.attr("media")?.valueRange) }
                        if ids.contains("Time") && ids.contains("Number") { r.problem(.error, t.line, "$Number$ and $Time$ can't be used together", t.node?.attr("media")?.valueRange) }
                        if !ids.contains("Time") && !ids.contains("Number") && contentType != "image" { r.problem(.warning, t.line, "The media template has neither $Number$ nor $Time$: every segment gets the same URL", t.node?.attr("media")?.valueRange) }
                        if t.duration == nil && t.timeline.isEmpty { r.problem(.error, t.line, "SegmentTemplate needs a duration or a SegmentTimeline", t.node?.tagRange) }
                    }
                    // Expand: durations and URLs.
                    let (segs, times, numbers) = expand(t, periodDuration: pdur, problems: &r, line: t.line)
                    maxSeen = max(maxSeen, segs.map(\.duration).max() ?? 0)
                    if ri == 0 && firstSegments.isEmpty && !segs.isEmpty && (contentType == "video" || sets.count == 1) {
                        firstSegments = Array(segs.prefix(3000))
                        firstSegmentTitle = "Segments · \(contentType) \(rid ?? "")"
                    }
                    if ri == 0, let m = t.media {
                        // Links: the template attributes, expanded for this representation.
                        if let ini = t.initialization, let a = t.node?.attr("initialization") ?? asNode(a, p)?.attr("initialization") {
                            r.links.append(StreamLink(range: a.valueRange, raw: joinBase(base, fill(ini, ctx, number: t.startNumber, time: 0)), kind: .media))
                        }
                        if let a = t.node?.attr("media") ?? asNode(a, p)?.attr("media"), let n0 = numbers.first {
                            r.links.append(StreamLink(range: a.valueRange, raw: joinBase(base, fill(m, ctx, number: n0, time: times.first ?? 0)), kind: .media))
                        }
                        var picks: [Int] = Array(0..<min(2, numbers.count))
                        if numbers.count > 2 { picks.append(numbers.count - 1) }
                        if let ini = t.initialization {
                            urlRows.append(.init(cells: ["\(contentType) \(rid ?? "")", "init", joinBase(base, fill(ini, ctx, number: t.startNumber, time: 0))], line: t.line))
                        }
                        for k in picks {
                            urlRows.append(.init(cells: ["\(contentType) \(rid ?? "")", "#\(numbers[k])", joinBase(base, fill(m, ctx, number: numbers[k], time: times.indices.contains(k) ? times[k] : 0))], line: t.line))
                        }
                    }
                }
            }
        }
        if let msd = maxSegDur, maxSeen > msd + 0.001 { r.problem(.warning, mpd.line, String(format: "A segment of %.3f s is longer than maxSegmentDuration (%.3f s)", maxSeen, msd)) }
        if mpd.descendants("ServiceDescription").first?.child("Latency") != nil { lowLatency = true }

        // Headline.
        let total = mpdDuration ?? (running > 0 ? running : nil)
        r.title = "DASH Manifest"
        r.subtitle = "\(periods.count) period\(periods.count == 1 ? "" : "s")" + (total.map { " · " + StreamKit.humanDuration($0) } ?? "")
            + " · \(asRows.count) adaptation set\(asRows.count == 1 ? "" : "s")"
        r.badges.append(.init(text: dynamic ? "LIVE (dynamic)" : "VOD (static)", tone: dynamic ? .bad : .good))
        for prof in (mpd["profiles"] ?? "").split(separator: ",") {
            let p = prof.trimmingCharacters(in: .whitespaces)
            let short = p.contains("isoff-live") ? "isoff-live" : p.contains("isoff-on-demand") ? "on-demand" : p.contains("cmaf") ? "CMAF" : p.contains("dash-if") ? "DASH-IF" : p.contains("isoff-ext-live") ? "ext-live" : p.contains("hbbtv") ? "HbbTV" : nil
            if let short { r.badges.append(.init(text: short, tone: .neutral)) }
        }
        if lowLatency { r.badges.append(.init(text: "Low-Latency", tone: .accent)) }
        for d in drmSystems.sorted() { r.badges.append(.init(text: d, tone: .warn)) }
        if periods.count > 1 { r.badges.append(.init(text: "Multi-period", tone: .accent)) }

        var facts: [StreamReport.Fact] = [.init(label: "Type", value: type, line: mpd.line)]
        if let d = mpdDuration { facts.append(.init(label: "Duration", value: StreamKit.humanDuration(d) + "  (" + StreamKit.clock(d) + ")")) }
        if let b = minBuffer { facts.append(.init(label: "Min buffer", value: StreamKit.humanDuration(b))) }
        if let d = maxSegDur { facts.append(.init(label: "Max segment", value: StreamKit.humanDuration(d))) }
        if let a = mpd["availabilityStartTime"] { facts.append(.init(label: "Availability start", value: a)) }
        if let p = mpd["publishTime"] { facts.append(.init(label: "Published", value: p)) }
        if let m = mup { facts.append(.init(label: "Update every", value: StreamKit.humanDuration(m))) }
        if let t = tsbd { facts.append(.init(label: "DVR window", value: StreamKit.humanDuration(t))) }
        if let s = spd { facts.append(.init(label: "Suggested delay", value: StreamKit.humanDuration(s))) }
        if let lat = mpd.descendants("Latency").first { facts.append(.init(label: "Target latency", value: "\(lat["target"] ?? "?") ms (min \(lat["min"] ?? "?"), max \(lat["max"] ?? "?"))", line: lat.line)) }
        if let u = mpd.child("UTCTiming") { facts.append(.init(label: "UTC timing", value: (u["schemeIdUri"] ?? "").replacingOccurrences(of: "urn:mpeg:dash:utc:", with: "") + " " + (u["value"] ?? ""), line: u.line)) }
        if let b = mpdBase { facts.append(.init(label: "BaseURL", value: b)) }
        if let title = mpd.descendants("Title").first?.text { facts.append(.init(label: "Title", value: title)) }
        r.cards.append(.player)
        r.cards.append(.facts("Overview", facts))
        if !rungs.isEmpty { r.cards.append(.ladder("Bitrate ladder", rungs.sorted { ($0.kind == .video ? 2 : $0.kind == .audio ? 1 : 0, $0.bandwidth) > ($1.kind == .video ? 2 : $1.kind == .audio ? 1 : 0, $1.bandwidth) })) }
        if !breaks.isEmpty { r.cards.append(.breaks(title: periods.count > 1 ? "Periods and events" : "Events", total: total, breaks: breaks)) }
        if !asRows.isEmpty { r.cards.append(.table(title: "Adaptation sets", columns: ["Type", "MIME", "Codecs", "Language", "Reps", "Roles", "Protection"], rows: asRows, note: nil)) }
        CaptionInfo.dash(mpd, &r)
        if !firstSegments.isEmpty {
            let target = maxSegDur ?? firstSegments.map(\.duration).max() ?? 1
            r.cards.append(.segments(title: firstSegmentTitle, segments: firstSegments, target: target))
        }
        if !urlRows.isEmpty { r.cards.append(.table(title: "Segment URLs (first, second, last)", columns: ["Representation", "Segment", "URL"], rows: urlRows, note: "Resolved from SegmentTemplate and BaseURL. ⌘-click a template in the text to open the first segment's URL.")) }
        if !drmRows.isEmpty { r.cards.append(.table(title: "Content protection", columns: ["System", "Details"], rows: drmRows, note: nil)) }
        if !scte.isEmpty { r.cards.append(.scte(title: "SCTE-35", items: scte)) }
        r.problems.sort { ($0.line, -$0.severity.rawValue) < ($1.line, -$1.severity.rawValue) }
        return r
    }

    private static func asNode(_ a: XNode, _ p: XNode) -> XNode? { a.child("SegmentTemplate") ?? p.child("SegmentTemplate") }

    private static func kind(of a: XNode) -> String {
        let m = (a["mimeType"] ?? a.child("Representation")?["mimeType"] ?? "").lowercased()
        if m.hasPrefix("video") { return "video" }
        if m.hasPrefix("audio") { return "audio" }
        if m.hasPrefix("text") || m.contains("ttml") || m.contains("vtt") || (a["codecs"] ?? "").hasPrefix("stpp") || (a["codecs"] ?? "").hasPrefix("wvtt") { return "text" }
        if m.hasPrefix("image") { return "image" }
        return "?"
    }

    static func template(_ n: XNode?, inherit: Template?) -> Template? {
        guard let n else { return inherit }
        var t = inherit ?? Template()
        t.node = n
        t.line = n.line
        if let v = n["media"] { t.media = v }
        if let v = n["initialization"] { t.initialization = v }
        if let v = n["index"] { t.index = v }
        if let v = n["timescale"].flatMap(Double.init) { t.timescale = v }
        if let v = n["duration"].flatMap(Double.init) { t.duration = v }
        if let v = n["startNumber"].flatMap(Int.init) { t.startNumber = v }
        if let v = n["presentationTimeOffset"].flatMap(Double.init) { t.pto = v }
        if let tl = n.child("SegmentTimeline") {
            t.timeline = tl.all("S").map { s in (s["t"].flatMap(Double.init), Double(s["d"] ?? "") ?? -1, Int(s["r"] ?? "0") ?? 0, s.line) }
        }
        return t
    }

    /// Durations (seconds), start times (timescale units) and numbers of every segment.
    static func expand(_ t: Template, periodDuration: Double?, problems r: inout StreamReport, line: Int) -> ([StreamReport.Segment], [Double], [Int]) {
        var segs: [StreamReport.Segment] = []
        var times: [Double] = []
        var numbers: [Int] = []
        let cap = 200_000
        if !t.timeline.isEmpty {
            var cur: Double? = nil
            var n = t.startNumber
            for (k, s) in t.timeline.enumerated() {
                guard s.d > 0 else { r.problem(.error, s.line, "<S> needs a positive d (duration)"); continue }
                if let st = s.t {
                    if let c = cur {
                        if st < c - 0.5 { r.problem(.error, s.line, String(format: "SegmentTimeline goes back in time: t=%.0f, but the previous segment ends at %.0f", st, c)) }
                        else if st > c + 0.5 { r.problem(.warning, s.line, String(format: "Gap of %.3f s in the SegmentTimeline before this <S>", (st - c) / t.timescale)) }
                    }
                    cur = st
                } else if cur == nil { cur = 0 }
                var reps = s.r
                if reps < 0 {
                    // -1: repeat until the next S (or the period's end).
                    if k + 1 < t.timeline.count, let nt = t.timeline[k + 1].t { reps = Int(((nt - cur!) / s.d).rounded(.up)) - 1 }
                    else if let pd = periodDuration { reps = Int(((pd * t.timescale + t.pto - cur!) / s.d).rounded(.up)) - 1 }
                    else { reps = 0 }
                }
                for _ in 0...max(0, reps) where segs.count < cap {
                    segs.append(.init(duration: s.d / t.timescale, line: s.line))
                    times.append(cur!)
                    numbers.append(n)
                    cur! += s.d
                    n += 1
                }
            }
        } else if let d = t.duration, d > 0 {
            let segDur = d / t.timescale
            let count = periodDuration.map { Int(($0 / segDur).rounded(.up)) } ?? 10
            for k in 0..<min(max(count, 1), cap) {
                let last = periodDuration.map { min(segDur, $0 - Double(k) * segDur) } ?? segDur
                segs.append(.init(duration: last, line: line))
                times.append(Double(k) * d)
                numbers.append(t.startNumber + k)
            }
        }
        return (segs, times, numbers)
    }

    static func templateIdentifiers(_ s: String) -> [String] {
        var out: [String] = []
        let parts = s.components(separatedBy: "$")
        guard parts.count >= 3 else { return [] }
        for k in stride(from: 1, to: parts.count - 1, by: 2) {
            out.append(String(parts[k].split(separator: "%").first ?? ""))
        }
        return out
    }

    /// Fills `$RepresentationID$`, `$Number%05d$`, `$Time$`, `$Bandwidth$`, `$$`.
    static func fill(_ tpl: String, _ ctx: (id: String, bandwidth: Int), number: Int, time: Double) -> String {
        let parts = tpl.components(separatedBy: "$")
        guard parts.count >= 3 else { return tpl }
        var out = ""
        for (k, p) in parts.enumerated() {
            if k % 2 == 0 { out += p; continue }
            if k == parts.count - 1 { out += "$" + p; continue }
            let bits = p.split(separator: "%", maxSplits: 1)
            let name = bits.first.map(String.init) ?? ""
            let fmt = bits.count > 1 ? "%" + bits[1] : nil
            func f(_ v: Int) -> String { fmt.map { String(format: $0.replacingOccurrences(of: "d", with: "lld"), Int64(v)) } ?? String(v) }
            switch name {
            case "": out += "$"
            case "RepresentationID": out += ctx.id
            case "Number": out += f(number)
            case "Time": out += f(Int(time))
            case "Bandwidth": out += f(ctx.bandwidth)
            default: out += "$" + p + "$"
            }
        }
        return out
    }

    /// BaseURL joining: an absolute one replaces, a relative one appends to the folder.
    static func joinBase(_ base: String, _ next: String) -> String {
        if base.isEmpty || next.contains("://") || next.hasPrefix("/") && !base.contains("://") { return next }
        if next.hasPrefix("/"), let u = URL(string: base), let host = u.host, let scheme = u.scheme {
            return "\(scheme)://\(host)\(u.port.map { ":\($0)" } ?? "")\(next)"
        }
        let folder = base.hasSuffix("/") ? base : (base as NSString).deletingLastPathComponent + "/"
        return (folder == "/" ? "" : folder) + next
    }
}

private extension DASHAnalyzer.Template {
    /// Low-latency DASH: segments announced before they're complete.
    var availabilityLL: Bool { ((node?["availabilityTimeOffset"]).flatMap(Double.init) ?? 0) > 0 }
}
