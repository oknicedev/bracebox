import Foundation

/// Subtitles in one model (WebVTT, SRT, SBV, ASS/SSA, TTML/DFXP/IMSC): cues with timing, text,
/// settings and lines; quality checks with the limits subtitle style guides use; and the edits a
/// subtitler does all day (shift, change frame rate, renumber, convert).
enum SubtitleAnalyzer {
    /// Quality-check limits (Netflix-style defaults for adult content).
    struct Limits {
        var maxCPS = 20.0
        var maxLineLength = 42
        var maxLines = 2
        var minDuration = 0.833
        var maxDuration = 7.0
        var minGap = 0.083
    }
    static var limits = Limits()

    // MARK: Parsing

    static func cues(_ ns: NSString, syntax: Syntax, problems: inout [StreamProblem], meta: inout [String: String]) -> [SubCue] {
        switch syntax {
        case .webvtt: return vtt(ns, &problems, &meta)
        case .srt: return srt(ns, &problems)
        case .sbv: return sbv(ns, &problems)
        case .ass: return ass(ns, &problems, &meta)
        case .ttml: return ttml(ns, &problems, &meta)
        default: return []
        }
    }

    /// `00:01:02.345` (hours optional); `comma` accepts SRT's `,`.
    static func clock(_ s: Substring) -> Double? {
        let t = s.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return nil }
        let f = t.split(separator: ":", omittingEmptySubsequences: false)
        guard f.count == 2 || f.count == 3 else { return nil }
        let secPart = f.last!.replacingOccurrences(of: ",", with: ".")
        guard let sec = Double(secPart), f.dropLast().allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }) else { return nil }
        let nums = f.dropLast().map { Double($0)! }
        return nums.count == 2 ? nums[0] * 3600 + nums[1] * 60 + sec : nums[0] * 60 + sec
    }

    private static func vtt(_ ns: NSString, _ p: inout [StreamProblem], _ meta: inout [String: String]) -> [SubCue] {
        let L = TextLines(ns)
        var out: [SubCue] = []
        var i = 0
        guard L.count > 0 else { return [] }
        let first = L[0].replacingOccurrences(of: "\u{FEFF}", with: "")
        if !first.hasPrefix("WEBVTT") { p.append(.init(severity: .error, line: 0, message: "A WebVTT file must start with WEBVTT", range: L.ranges[0])) }
        else if first.count > 6, let c = first.dropFirst(6).first, c != " " && c != "\t" { p.append(.init(severity: .error, line: 0, message: "WEBVTT must be followed by a space, tab or line break")) }
        // Header lines until the first blank line.
        i = 1
        while i < L.count && !L[i].trimmingCharacters(in: .whitespaces).isEmpty {
            let s = L[i]
            if s.contains("-->") { p.append(.init(severity: .error, line: i, message: "A cue right after the header: WebVTT needs a blank line after WEBVTT and its header lines")); break }
            if let c = s.firstIndex(of: ":") { meta[String(s[..<c])] = String(s[s.index(after: c)...]).trimmingCharacters(in: .whitespaces) }
            i += 1
        }
        var index = 0
        while i < L.count {
            while i < L.count && L[i].trimmingCharacters(in: .whitespaces).isEmpty { i += 1 }
            guard i < L.count else { break }
            let s = L[i]
            if s.hasPrefix("NOTE") || s.hasPrefix("STYLE") || s.hasPrefix("REGION") {
                if s.hasPrefix("STYLE") && !out.isEmpty { p.append(.init(severity: .error, line: i, message: "STYLE blocks must come before the first cue")) }
                if s.hasPrefix("REGION"), let idLine = (i + 1..<min(L.count, i + 10)).first(where: { L[$0].hasPrefix("id:") }) {
                    meta["Region " + String(L[idLine].dropFirst(3))] = "line \(idLine + 1)"
                }
                while i < L.count && !L[i].trimmingCharacters(in: .whitespaces).isEmpty { i += 1 }
                continue
            }
            var id: String?
            var timing = i
            if !s.contains("-->") {
                id = s
                timing = i + 1
                guard timing < L.count, L[timing].contains("-->") else {
                    p.append(.init(severity: .error, line: i, message: "Expected a timing line (00:00:00.000 --> 00:00:00.000)", range: L.ranges[i]))
                    while i < L.count && !L[i].trimmingCharacters(in: .whitespaces).isEmpty { i += 1 }
                    continue
                }
            }
            let tl = L[timing]
            let arrow = tl.range(of: "-->")!
            let a = tl[..<arrow.lowerBound]
            let after = tl[arrow.upperBound...].trimmingCharacters(in: .whitespaces)
            let bParts = after.split(separator: " ", maxSplits: 1)
            let b = bParts.first.map(Substring.init) ?? ""
            if a.contains(",") || b.contains(",") { p.append(.init(severity: .error, line: timing, message: "WebVTT timestamps use a full stop before the milliseconds (00:00:01.000), not a comma (that's SRT)", range: L.ranges[timing])) }
            let start = clock(a), end = clock(b)
            if start == nil || end == nil { p.append(.init(severity: .error, line: timing, message: "Can't read this timing line", range: L.ranges[timing])) }
            var settings: [String: String] = [:]
            if bParts.count > 1 {
                for kv in bParts[1].split(separator: " ") {
                    let pr = kv.split(separator: ":", maxSplits: 1)
                    guard pr.count == 2 else { continue }
                    let k = String(pr[0])
                    settings[k] = String(pr[1])
                    if !["vertical", "line", "position", "size", "align", "region"].contains(k) {
                        p.append(.init(severity: .warning, line: timing, message: "Unknown cue setting \"\(k)\"", range: L.ranges[timing]))
                    }
                }
            }
            var j = timing + 1
            var lines: [String] = []
            while j < L.count && !L[j].trimmingCharacters(in: .whitespaces).isEmpty {
                if L[j].contains("-->") { p.append(.init(severity: .error, line: j, message: "A timing line inside a cue's text: is a blank line missing?")); break }
                lines.append(L[j]); j += 1
            }
            index += 1
            out.append(SubCue(index: index, id: id, start: start ?? 0, end: end ?? 0, text: lines.joined(separator: "\n"), settings: settings,
                              line: timing, textLine: timing + 1, timingRange: L.ranges[timing]))
            i = j
        }
        return out
    }

    private static func srt(_ ns: NSString, _ p: inout [StreamProblem]) -> [SubCue] {
        let L = TextLines(ns)
        var out: [SubCue] = []
        var i = 0
        var expected = 1
        while i < L.count {
            while i < L.count && L[i].trimmingCharacters(in: .whitespaces).isEmpty { i += 1 }
            guard i < L.count else { break }
            var timing = i
            var id: String?
            let s = L[i].trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "\u{FEFF}", with: "")
            if !s.contains("-->") {
                id = s
                if let n = Int(s) {
                    if n != expected { p.append(.init(severity: .info, line: i, message: "Cue number \(n), expected \(expected) (Stream › Subtitles › Renumber Cues fixes this)", range: L.ranges[i])) }
                    expected = n + 1
                } else { p.append(.init(severity: .error, line: i, message: "Expected a cue number", range: L.ranges[i])) }
                timing = i + 1
            } else {
                p.append(.init(severity: .warning, line: i, message: "Cue without a number before its timing"))
                expected += 1
            }
            guard timing < L.count, L[timing].contains("-->") else {
                p.append(.init(severity: .error, line: min(timing, L.count - 1), message: "Expected a timing line (00:00:00,000 --> 00:00:00,000)"))
                while i < L.count && !L[i].trimmingCharacters(in: .whitespaces).isEmpty { i += 1 }
                continue
            }
            let tl = L[timing]
            let arrow = tl.range(of: "-->")!
            let a = tl[..<arrow.lowerBound]
            let rest = tl[arrow.upperBound...].trimmingCharacters(in: .whitespaces)
            let b = rest.split(separator: " ").first.map(Substring.init) ?? ""
            if a.contains(".") || b.contains(".") { p.append(.init(severity: .warning, line: timing, message: "SRT timestamps use a comma before the milliseconds (00:00:01,000)", range: L.ranges[timing])) }
            let start = clock(a), end = clock(b)
            if start == nil || end == nil { p.append(.init(severity: .error, line: timing, message: "Can't read this timing line", range: L.ranges[timing])) }
            var j = timing + 1
            var lines: [String] = []
            while j < L.count && !L[j].trimmingCharacters(in: .whitespaces).isEmpty { lines.append(L[j]); j += 1 }
            var settings: [String: String] = [:]
            if let first = lines.first, first.hasPrefix("{\\an"), let d = first.dropFirst(4).first { settings["an"] = String(d) }
            out.append(SubCue(index: out.count + 1, id: id, start: start ?? 0, end: end ?? 0, text: lines.joined(separator: "\n"), settings: settings,
                              line: timing, textLine: timing + 1, timingRange: L.ranges[timing]))
            i = j
        }
        return out
    }

    private static func sbv(_ ns: NSString, _ p: inout [StreamProblem]) -> [SubCue] {
        let L = TextLines(ns)
        var out: [SubCue] = []
        var i = 0
        while i < L.count {
            while i < L.count && L[i].trimmingCharacters(in: .whitespaces).isEmpty { i += 1 }
            guard i < L.count else { break }
            let s = L[i]
            // 0:00:01.000,0:00:04.000 — split at the comma after the second colon.
            var comma: String.Index?
            var colons = 0
            for idx in s.indices { if s[idx] == ":" { colons += 1 }; if s[idx] == ",", colons >= 2 { comma = idx; break } }
            guard let c = comma, let a = clock(s[..<c]), let b = clock(s[s.index(after: c)...]) else {
                p.append(.init(severity: .error, line: i, message: "Expected an SBV timing line (0:00:01.000,0:00:04.000)", range: L.ranges[i]))
                while i < L.count && !L[i].trimmingCharacters(in: .whitespaces).isEmpty { i += 1 }
                continue
            }
            var j = i + 1
            var lines: [String] = []
            while j < L.count && !L[j].trimmingCharacters(in: .whitespaces).isEmpty { lines.append(L[j]); j += 1 }
            out.append(SubCue(index: out.count + 1, start: a, end: b, text: lines.joined(separator: "\n"), line: i, textLine: i + 1, timingRange: L.ranges[i]))
            i = j
        }
        return out
    }

    private static func ass(_ ns: NSString, _ p: inout [StreamProblem], _ meta: inout [String: String]) -> [SubCue] {
        let L = TextLines(ns)
        var out: [SubCue] = []
        var section = ""
        var format: [String] = ["Layer", "Start", "End", "Style", "Name", "MarginL", "MarginR", "MarginV", "Effect", "Text"]
        var styleFormat: [String] = []
        var styleAlign: [String: String] = [:]
        for i in 0..<L.count {
            let s = L[i].trimmingCharacters(in: .whitespaces)
            if s.hasPrefix("[") { section = s; continue }
            guard let colon = s.firstIndex(of: ":") else { continue }
            let key = String(s[..<colon]), value = String(s[s.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            if section == "[Script Info]" { meta[key] = value }
            if key == "Format" {
                let f = value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                if section.contains("Styles") { styleFormat = f } else if section == "[Events]" { format = f }
                continue
            }
            if key == "Style", let ni = styleFormat.firstIndex(of: "Name"), let ai = styleFormat.firstIndex(of: "Alignment") {
                let f = value.split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
                if f.count > max(ni, ai) { styleAlign[f[ni]] = f[ai] }
            }
            guard key == "Dialogue" else { continue }
            let fields = value.split(separator: ",", maxSplits: max(0, format.count - 1), omittingEmptySubsequences: false).map(String.init)
            func field(_ n: String) -> String? { format.firstIndex(of: n).flatMap { $0 < fields.count ? fields[$0] : nil } }
            guard let a = field("Start").flatMap({ clock(Substring($0)) }), let b = field("End").flatMap({ clock(Substring($0)) }) else {
                p.append(.init(severity: .error, line: i, message: "Can't read Start/End of this Dialogue line", range: L.ranges[i])); continue
            }
            var settings: [String: String] = [:]
            if let st = field("Style") { settings["style"] = st; if let al = styleAlign[st] { settings["an"] = al } }
            if let n = field("Name"), !n.isEmpty { settings["speaker"] = n }
            let text = field("Text") ?? ""
            if let r = text.range(of: "\\an"), let d = text[r.upperBound...].first, d.isNumber { settings["an"] = String(d) }
            out.append(SubCue(index: out.count + 1, start: a, end: b, text: text, settings: settings, line: i, textLine: i, timingRange: L.ranges[i]))
        }
        if out.isEmpty && meta.isEmpty { p.append(.init(severity: .warning, line: 0, message: "No [Script Info] or Dialogue lines found")) }
        return out
    }

    private static func ttml(_ ns: NSString, _ p: inout [StreamProblem], _ meta: inout [String: String]) -> [SubCue] {
        let doc = MiniXML.parse(ns)
        p += doc.problems
        guard let tt = doc.root, tt.local == "tt" else { p.append(.init(severity: .error, line: 0, message: "No <tt> root element")); return [] }
        let fps = Double(tt["frameRate"] ?? "30") ?? 30
        var mult = 1.0
        if let fm = tt["frameRateMultiplier"] {
            let v = fm.split(separator: " ").compactMap { Double($0) }
            if v.count == 2, v[1] != 0 { mult = v[0] / v[1] }
        }
        let tick = Double(tt["tickRate"] ?? "") ?? fps
        func time(_ s: String?) -> Double? {
            guard let s = s?.trimmingCharacters(in: .whitespaces), !s.isEmpty else { return nil }
            let units: [(String, Double)] = [("ms", 0.001), ("h", 3600.0), ("m", 60.0), ("s", 1.0), ("f", 1.0 / (fps * mult)), ("t", 1.0 / tick)]
            for (suffix, scale) in units where s.hasSuffix(suffix) {
                if let v = Double(String(s.dropLast(suffix.count))) { return v * scale }
            }
            let f = s.split(separator: ":")
            if f.count == 4, let h = Double(f[0]), let m = Double(f[1]), let sec = Double(f[2]), let fr = Double(f[3]) { return h * 3600 + m * 60 + sec + fr / (fps * mult) }
            return StreamKit.timestamp(s)
        }
        if let lang = tt["lang"] { meta["Language"] = lang }
        if let prof = tt["profile"] { meta["Profile"] = prof }
        var regions: [String: [String: String]] = [:]
        for reg in tt.descendants("region") {
            var d: [String: String] = [:]
            for a in reg.attrs { d[a.name.split(separator: ":").last.map(String.init) ?? a.name] = a.value }
            if let id = reg["id"] { regions[id] = d }
        }
        var out: [SubCue] = []
        func walk(_ n: XNode, offset: Double, region: String?) {
            let begin = time(n["begin"]) ?? 0
            let reg = n["region"] ?? region
            if n.local == "p" {
                let a = offset + begin
                let b = time(n["end"]).map { offset + $0 } ?? time(n["dur"]).map { a + $0 } ?? a
                if n["begin"] == nil { p.append(.init(severity: .warning, line: n.line, message: "<p> without begin", range: n.tagRange)) }
                let text = ttmlText(ns, n)
                var settings: [String: String] = [:]
                if let r = reg, let rd = regions[r] {
                    if let da = rd["displayAlign"] { settings["displayAlign"] = da }
                    if let o = rd["origin"] { settings["origin"] = o }
                    if let e = rd["extent"] { settings["extent"] = e }
                }
                if let ta = n["textAlign"] { settings["textAlign"] = ta }
                out.append(SubCue(index: out.count + 1, id: n["id"], start: a, end: b, text: text, settings: settings, line: n.line, textLine: n.line, timingRange: n.tagRange))
                return
            }
            for c in n.children { walk(c, offset: n.local == "body" || n.local == "div" ? offset + begin : offset, region: reg) }
        }
        if let body = tt.child("body") { walk(body, offset: 0, region: nil) } else { p.append(.init(severity: .error, line: tt.line, message: "No <body>")) }
        return out
    }

    /// A TTML <p>'s content as cue text: <br/> → line breaks, italic/bold spans → <i>/<b>, other tags dropped.
    private static func ttmlText(_ ns: NSString, _ n: XNode) -> String {
        let start = NSMaxRange(n.tagRange)
        // Find the matching </p> (or </tt:p>) from here.
        let rest = ns.substring(from: start) as NSString
        let close = rest.range(of: "</\(n.name)>")
        guard close.location != NSNotFound else { return n.text }
        let inner = rest.substring(to: close.location)
        // Walk the tags in order: <br/> → line break, italic/bold spans → <i>/<b> (closed with
        // their </span>), anything else dropped.
        var s = ""
        var spans: [String] = []
        var i = inner.startIndex
        while i < inner.endIndex {
            guard inner[i] == "<", let gt = inner[i...].firstIndex(of: ">") else { s.append(inner[i]); i = inner.index(after: i); continue }
            let tag = String(inner[inner.index(after: i)..<gt])
            let name = tag.split(whereSeparator: { $0 == " " || $0 == "/" }).first.map { String($0.split(separator: ":").last ?? $0) } ?? ""
            if tag.hasPrefix("/") {
                if tag.hasSuffix("span") || tag.hasSuffix(":span"), let closing = spans.popLast() { s += closing }
            } else if name == "br" {
                s += "\n"
            } else if name == "span" {
                var open = "", closing = ""
                if tag.contains("fontStyle=\"italic\"") { open += "<i>"; closing = "</i>" + closing }
                if tag.contains("fontWeight=\"bold\"") { open += "<b>"; closing = "</b>" + closing }
                s += open
                if !tag.hasSuffix("/") { spans.append(closing) }
            }
            i = inner.index(after: gt)
        }
        s = MiniXML.decode(s)
        let lines = s.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression) }
        return lines.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    // MARK: Report

    static func report(_ ns: NSString, syntax: Syntax) -> StreamReport {
        var r = StreamReport()
        var meta: [String: String] = [:]
        let cs = cues(ns, syntax: syntax, problems: &r.problems, meta: &meta)
        r.cues = cs
        r.title = syntax.label
        let span = (cs.map(\.end).max() ?? 0)
        r.subtitle = "\(cs.count) cue\(cs.count == 1 ? "" : "s") · \(StreamKit.humanDuration(span))"
        let lim = limits
        var cpsList: [Double] = []
        var speakers: [String: Int] = [:]
        var prev: SubCue?
        var outOfOrder = false
        for c in cs {
            let plain = c.plain
            let lines = plain.components(separatedBy: "\n")
            let chars = Double(plain.replacingOccurrences(of: "\n", with: "").count)
            if c.end <= c.start { r.problem(.error, c.line, String(format: "Ends (%@) before it starts (%@)", StreamKit.clock(c.end), StreamKit.clock(c.start)), c.timingRange) }
            else {
                let cps = chars / c.duration
                cpsList.append(cps)
                if cps > lim.maxCPS { r.problem(.warning, c.line, String(format: "Reading speed %.1f characters/s (limit %.0f): %d characters in %.2f s", cps, lim.maxCPS, Int(chars), c.duration), c.timingRange) }
                if c.duration < lim.minDuration { r.problem(.warning, c.line, String(format: "On screen for %.2f s: too short to read (minimum %.2f s)", c.duration, lim.minDuration), c.timingRange) }
                if c.duration > lim.maxDuration { r.problem(.info, c.line, String(format: "On screen for %.1f s (style guides cap at %.0f s)", c.duration, lim.maxDuration), c.timingRange) }
            }
            if plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { r.problem(.warning, c.line, "Empty cue") }
            if lines.count > lim.maxLines { r.problem(.warning, c.textLine, "\(lines.count) lines (limit \(lim.maxLines))") }
            for (k, l) in lines.enumerated() where l.count > lim.maxLineLength {
                r.problem(.warning, c.textLine + (syntax == .ass || syntax == .ttml ? 0 : k), "Line of \(l.count) characters (limit \(lim.maxLineLength))")
            }
            for tag in ["i", "b", "u"] {
                let opens = c.text.components(separatedBy: "<\(tag)>").count - 1, closes = c.text.components(separatedBy: "</\(tag)>").count - 1
                if opens != closes { r.problem(.warning, c.textLine, "<\(tag)> isn't closed in this cue") }
            }
            if let v = c.text.range(of: "<v ") {
                let name = c.text[v.upperBound...].prefix { $0 != ">" }
                speakers[String(name).trimmingCharacters(in: CharacterSet(charactersIn: " .")), default: 0] += 1
            }
            if let sp = c.settings["speaker"] { speakers[sp, default: 0] += 1 }
            if let pv = prev {
                if c.start < pv.start { outOfOrder = true }
                if c.start < pv.end - 0.0005 && c.start >= pv.start {
                    r.problem(.warning, c.line, String(format: "Overlaps the previous cue by %.3f s (both on screen at once)", pv.end - c.start), c.timingRange)
                } else if c.start > pv.end, c.start - pv.end < lim.minGap {
                    r.problem(.info, c.line, String(format: "%.0f ms gap after the previous cue: under 2 frames looks like a flicker; close the gap or widen it", (c.start - pv.end) * 1000), c.timingRange)
                }
            }
            prev = c
        }
        if outOfOrder { r.problem(.warning, 0, "Cues aren't in time order: some players show them late or not at all") }

        r.badges.append(.init(text: syntax.label.replacingOccurrences(of: " Subtitles", with: ""), tone: .accent))
        if let lang = meta["Language"] ?? meta["language"] { r.badges.append(.init(text: StreamKit.languageName(lang) ?? lang, tone: .neutral)) }
        let errs = r.problems.filter { $0.severity == .error }.count
        r.badges.append(errs == 0 ? .init(text: "Timing OK", tone: .good) : .init(text: "\(errs) timing error\(errs == 1 ? "" : "s")", tone: .bad))
        if !speakers.isEmpty { r.badges.append(.init(text: "\(speakers.count) speaker\(speakers.count == 1 ? "" : "s")", tone: .neutral)) }

        var facts: [StreamReport.Fact] = [
            .init(label: "Cues", value: "\(cs.count)"),
            .init(label: "First → last", value: cs.isEmpty ? "—" : StreamKit.clock(cs.map(\.start).min()!) + " → " + StreamKit.clock(span)),
        ]
        if !cpsList.isEmpty {
            let avg = cpsList.reduce(0, +) / Double(cpsList.count)
            let fast = cpsList.filter { $0 > lim.maxCPS }.count
            facts.append(.init(label: "Reading speed", value: String(format: "avg %.1f cps · max %.1f cps · %d over %.0f", avg, cpsList.max()!, fast, lim.maxCPS)))
            let onScreen = cs.reduce(0) { $0 + max(0, $1.duration) }
            facts.append(.init(label: "On screen", value: String(format: "%.0f%% of the running time", span > 0 ? onScreen / span * 100 : 0)))
        }
        for (k, v) in meta.sorted(by: { $0.key < $1.key }) where k.count < 40 { facts.append(.init(label: k, value: v)) }
        r.cards.append(.stage)
        r.cards.append(.facts("Overview", facts))
        if !speakers.isEmpty {
            r.cards.append(.table(title: "Speakers", columns: ["Name", "Cues"], rows: speakers.sorted { $0.value > $1.value }.map { .init(cells: [$0.key, "\($0.value)"], line: nil) }, note: nil))
        }
        r.problems.sort { ($0.line, -$0.severity.rawValue) < ($1.line, -$1.severity.rawValue) }
        return r
    }

    // MARK: Edits

    static func format(_ t: Double, for syntax: Syntax) -> String {
        let t = max(0, t)
        switch syntax {
        case .srt: return StreamKit.clock(t, comma: true)
        case .sbv:
            let s = StreamKit.clock(t)
            return s.hasPrefix("0") ? String(s.dropFirst()) : s
        case .ass:
            let cs = Int((t * 100).rounded())
            return String(format: "%d:%02d:%02d.%02d", cs / 360_000, (cs / 6000) % 60, (cs / 100) % 60, cs % 100)
        default: return StreamKit.clock(t)
        }
    }

    /// Rewrites every timestamp in timing lines (`transform` maps old seconds to new). Lines whose
    /// index isn't in `only` (when given) are left alone.
    static func retime(_ text: String, syntax: Syntax, only: Set<Int>? = nil, _ transform: (Double) -> Double) -> String {
        let ns = text as NSString
        var problems: [StreamProblem] = []
        var meta: [String: String] = [:]
        let cs = cues(ns, syntax: syntax, problems: &problems, meta: &meta)
        let L = TextLines(ns)
        var replacements: [(NSRange, String)] = []
        let stamp = try! NSRegularExpression(pattern: "\\d+:\\d{2}(:\\d{2})?([.,]\\d+)?")
        if syntax == .ttml {
            let attr = try! NSRegularExpression(pattern: "\\b(begin|end)=\"([^\"]+)\"")
            for c in cs where only == nil || only!.contains(c.line) {
                guard let tr = c.timingRange else { continue }
                for m in attr.matches(in: text, range: tr) {
                    let vr = m.range(at: 2)
                    let v = ns.substring(with: vr)
                    if let sec = StreamKit.timestamp(v) { replacements.append((vr, StreamKit.clock(transform(sec)))) }
                    else if v.hasSuffix("s"), let sec = Double(v.dropLast()) { replacements.append((vr, String(format: "%.3fs", transform(sec)))) }
                }
            }
        } else {
            for c in cs where only == nil || only!.contains(c.line) {
                let lr = L.ranges[c.line]
                var limit = lr
                if syntax == .ass {
                    // Only the Start and End fields (2nd and 3rd).
                    let line = ns.substring(with: lr) as NSString
                    let parts = line.components(separatedBy: ",")
                    guard parts.count > 3 else { continue }
                    let startOff = (parts[0] as NSString).length + 1
                    let len = (parts[1] as NSString).length + 1 + (parts[2] as NSString).length
                    limit = NSRange(location: lr.location + startOff, length: len)
                } else if syntax != .sbv, let arrowEnd = (ns.substring(with: lr) as NSString).range(of: "-->").location as Int?, arrowEnd != NSNotFound {
                    // Up to the end timestamp (cue settings after it can contain digits and colons).
                    let after = ns.substring(with: NSRange(location: lr.location + arrowEnd + 3, length: lr.length - arrowEnd - 3))
                    let firstSpace = after.trimmingCharacters(in: .whitespaces).firstIndex(of: " ")
                    let endLen = firstSpace.map { after.trimmingCharacters(in: .whitespaces).distance(from: after.trimmingCharacters(in: .whitespaces).startIndex, to: $0) } ?? after.trimmingCharacters(in: .whitespaces).count
                    let lead = after.prefix { $0 == " " }.count
                    limit = NSRange(location: lr.location, length: arrowEnd + 3 + lead + endLen)
                }
                for m in stamp.matches(in: text, range: limit) {
                    let v = ns.substring(with: m.range)
                    guard let sec = clock(Substring(v)) else { continue }
                    replacements.append((m.range, format(transform(sec), for: syntax)))
                }
            }
        }
        let out = NSMutableString(string: text)
        for (r, s) in replacements.sorted(by: { $0.0.location > $1.0.location }) { out.replaceCharacters(in: r, with: s) }
        return out as String
    }

    /// SRT with cue numbers 1, 2, 3… (timing lines and text untouched).
    static func renumber(_ text: String) -> String {
        let ns = text as NSString
        var problems: [StreamProblem] = []
        let cs = srt(ns, &problems)
        let L = TextLines(ns)
        let out = NSMutableString(string: text)
        for (k, c) in cs.enumerated().reversed() {
            if c.id != nil, c.line > 0 {
                out.replaceCharacters(in: L.ranges[c.line - 1], with: "\(k + 1)")
            } else {
                out.insert("\(k + 1)\n", at: L.ranges[c.line].location)
            }
        }
        return out as String
    }

    /// The cues written out in another format.
    static func convert(_ text: String, from: Syntax, to: Syntax) -> String {
        var problems: [StreamProblem] = []
        var meta: [String: String] = [:]
        let cs = cues(text as NSString, syntax: from, problems: &problems, meta: &meta).sorted { $0.start < $1.start }
        func body(_ c: SubCue) -> String {
            var t = c.text
            if from == .ass {
                t = t.replacingOccurrences(of: "\\N", with: "\n").replacingOccurrences(of: "\\n", with: "\n").replacingOccurrences(of: "\\h", with: " ")
                t = t.replacingOccurrences(of: "{\\i1}", with: "<i>").replacingOccurrences(of: "{\\i0}", with: "</i>")
                t = t.replacingOccurrences(of: "{\\b1}", with: "<b>").replacingOccurrences(of: "{\\b0}", with: "</b>")
                t = t.replacingOccurrences(of: "\\{[^}]*\\}", with: "", options: .regularExpression)
            }
            if to == .sbv { t = t.replacingOccurrences(of: "<[^>]*>", with: "", options: .regularExpression) }
            if to == .srt { t = t.replacingOccurrences(of: "<v ([^>]*)>", with: "$1: ", options: .regularExpression).replacingOccurrences(of: "</v>", with: "")
                t = t.replacingOccurrences(of: "<c[.a-zA-Z0-9_]*>|</c>", with: "", options: .regularExpression) }
            if to == .webvtt { t = t.replacingOccurrences(of: "\\{\\\\an\\d\\}", with: "", options: .regularExpression)
                t = t.replacingOccurrences(of: "<font[^>]*>|</font>", with: "", options: .regularExpression) }
            return t
        }
        func vttSettings(_ c: SubCue) -> String {
            if from == .webvtt, !c.settings.isEmpty { return " " + c.settings.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: " ") }
            if let an = c.settings["an"], let n = Int(an), n >= 7 { return " line:0" }   // {\an8} → top
            if c.settings["displayAlign"] == "before" { return " line:0" }
            return ""
        }
        switch to {
        case .srt:
            return cs.enumerated().map { k, c in "\(k + 1)\n\(format(c.start, for: .srt)) --> \(format(c.end, for: .srt))\n\(body(c))\n" }.joined(separator: "\n")
        case .sbv:
            return cs.map { "\(format($0.start, for: .sbv)),\(format($0.end, for: .sbv))\n\(body($0))\n" }.joined(separator: "\n")
        default:
            var s = "WEBVTT\n"
            if let lang = meta["Language"] { s += "Language: \(lang)\n" }
            s += "\n"
            s += cs.map { c in
                (from == .webvtt ? c.id.map { $0 + "\n" } ?? "" : "") + "\(format(c.start, for: .webvtt)) --> \(format(c.end, for: .webvtt))\(vttSettings(c))\n\(body(c))\n"
            }.joined(separator: "\n")
            return s
        }
    }
}
