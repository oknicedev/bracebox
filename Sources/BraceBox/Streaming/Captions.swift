import Foundation

/// The subtitles and captions a manifest offers: sidecar and segmented text tracks, and captions
/// carried inside the video (CEA-608/708), with what's wrong with how they're declared.
enum CaptionInfo {

    // MARK: HLS

    static func hls(variants: [(line: Int, attrs: [String: String])], media: [(line: Int, attrs: [String: String])], _ r: inout StreamReport) {
        let subs = media.filter { $0.attrs["TYPE"] == "SUBTITLES" }
        let ccs = media.filter { $0.attrs["TYPE"] == "CLOSED-CAPTIONS" }
        let video = variants.filter { v in v.attrs["RESOLUTION"] != nil || (v.attrs["CODECS"] ?? "").contains("avc") || (v.attrs["CODECS"] ?? "").contains("hvc") || (v.attrs["CODECS"] ?? "").contains("hev") }

        var rows: [StreamReport.Row] = []
        func users(_ type: String, _ group: String?) -> Int { variants.filter { $0.attrs[type] == group }.count }
        for m in subs + ccs {
            let d = m.attrs
            let isCC = d["TYPE"] == "CLOSED-CAPTIONS"
            let chars = (d["CHARACTERISTICS"] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            let sdh = chars.contains("public.accessibility.transcribes-spoken-dialog") && chars.contains("public.accessibility.describes-music-and-sound")
            var kind: String
            if isCC {
                let id = d["INSTREAM-ID"] ?? "?"
                kind = (id.hasPrefix("SERVICE") ? "CEA-708 " : "CEA-608 ") + id
            } else {
                kind = d["FORCED"] == "YES" ? "Forced subtitles" : sdh ? "SDH" : "Subtitles"
            }
            var flags: [String] = []
            if d["DEFAULT"] == "YES" { flags.append("default") }
            if d["AUTOSELECT"] == "YES" { flags.append("auto") }
            for c in chars where !c.hasPrefix("public.accessibility.transcribes") && !c.hasPrefix("public.accessibility.describes-music") {
                flags.append(c.replacingOccurrences(of: "public.accessibility.", with: "").replacingOccurrences(of: "public.", with: ""))
            }
            if sdh && isCC { flags.append("SDH") }
            let n = users(d["TYPE"] ?? "", d["GROUP-ID"])
            rows.append(.init(cells: [kind, lang(d["LANGUAGE"]), d["NAME"] ?? "", d["GROUP-ID"] ?? "", n == 0 ? "none" : n == variants.count ? "all" : "\(n) of \(variants.count)", flags.joined(separator: ", ")],
                              line: m.line, open: isCC ? nil : d["URI"]))

            if isCC, let id = d["INSTREAM-ID"], !validInstream(id) {
                r.problem(.error, m.line, "INSTREAM-ID \"\(id)\" isn't one of CC1…CC4 or SERVICE1…SERVICE63")
            }
            if !isCC, !sdh, let name = d["NAME"], name.range(of: #"\b(SDH|CC)\b"#, options: .regularExpression) != nil {
                r.problem(.info, m.line, "\"\(name)\" reads as SDH, but players only show it as SDH with CHARACTERISTICS=\"public.accessibility.transcribes-spoken-dialog,public.accessibility.describes-music-and-sound\"")
            }
            if d["FORCED"] == "YES", d["AUTOSELECT"] != "YES" {
                r.problem(.warning, m.line, "Forced subtitles need AUTOSELECT=YES, or players never select them on their own")
            }
            if d["FORCED"] == "YES", let l = d["LANGUAGE"],
               !subs.contains(where: { $0.attrs["LANGUAGE"] == l && $0.attrs["FORCED"] != "YES" && $0.attrs["GROUP-ID"] == d["GROUP-ID"] }) {
                r.problem(.info, m.line, "Forced subtitles in \(lang(l)) with no full subtitles in that language in the same group")
            }
        }

        // CLOSED-CAPTIONS: NONE everywhere or nowhere.
        let ccValues = variants.map { $0.attrs["CLOSED-CAPTIONS"] }
        if let none = variants.first(where: { $0.attrs["CLOSED-CAPTIONS"] == "NONE" }), ccValues.contains(where: { $0 != "NONE" }) {
            r.problem(.error, none.line, "CLOSED-CAPTIONS=NONE on one variant means every variant must say NONE (RFC 8216 4.3.4.2)")
        }
        if ccs.isEmpty, !video.isEmpty, let v = video.first(where: { $0.attrs["CLOSED-CAPTIONS"] == nil }) {
            r.problem(.info, v.line, "No CLOSED-CAPTIONS attribute: say CLOSED-CAPTIONS=NONE if the video carries no 608/708 captions, so players don't look for them")
        }
        // Subtitles on some variants but not others disappear when the player switches.
        let withSubs = variants.filter { $0.attrs["SUBTITLES"] != nil }
        if !withSubs.isEmpty, let v = variants.first(where: { $0.attrs["SUBTITLES"] == nil }) {
            r.problem(.warning, v.line, "This variant has no SUBTITLES group while \(withSubs.count) other\(withSubs.count == 1 ? "" : "s") do: subtitles vanish when the player switches to it")
        }
        // Subtitle groups that offer different languages.
        var groupLangs: [String: Set<String>] = [:]
        for m in subs { groupLangs[m.attrs["GROUP-ID"] ?? "", default: []].insert((m.attrs["LANGUAGE"] ?? "?") + (m.attrs["FORCED"] == "YES" ? " forced" : "")) }
        if groupLangs.count > 1, Set(groupLangs.values).count > 1, let first = subs.first {
            let desc = groupLangs.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value.sorted().joined(separator: ", "))" }.joined(separator: "; ")
            r.problem(.warning, first.line, "Subtitle groups offer different languages (\(desc)): the choice changes as the player switches variants")
        }

        guard !rows.isEmpty || !video.isEmpty else { return }
        let langs = Set(subs.compactMap { $0.attrs["LANGUAGE"] })
        var note: [String] = []
        if !subs.isEmpty { note.append("\(subs.count) subtitle rendition\(subs.count == 1 ? "" : "s") in \(langs.count) language\(langs.count == 1 ? "" : "s")") }
        if !ccs.isEmpty { note.append(ccs.compactMap { $0.attrs["INSTREAM-ID"] }.joined(separator: ", ") + " captions in the video") }
        if rows.isEmpty { note.append("No subtitles or captions declared") }
        else { note.append("Open a subtitle playlist to see its segments; inspect a segment to see its cues") }
        r.cards.append(.table(title: "Subtitles & captions", columns: ["Kind", "Language", "Name", "Group", "Variants", "Flags"], rows: rows, note: note.joined(separator: ". ") + "."))
    }

    static func validInstream(_ id: String) -> Bool {
        if ["CC1", "CC2", "CC3", "CC4"].contains(id) { return true }
        if id.hasPrefix("SERVICE"), let n = Int(id.dropFirst(7)), (1...63).contains(n) { return true }
        return false
    }

    // MARK: DASH

    /// A text track or embedded caption service in an MPD.
    struct DASHText {
        var kind: String          // Subtitles, Captions, Forced subtitles, CEA-608 CC1…
        var lang: String?
        var format: String
        var label: String?
        var roles: [String]
        var line: Int
        var period: String
        var open: String?
    }

    static let roles: Set<String> = ["caption", "subtitle", "main", "alternate", "supplementary", "commentary", "dub", "description", "sign", "metadata", "enhanced-audio-intelligibility", "emergency", "forced-subtitle", "easyreader", "karaoke"]

    static func dash(_ mpd: XNode, _ r: inout StreamReport) {
        var items: [DASHText] = []
        let periods = mpd.all("Period")
        var langsByPeriod: [[String]] = []
        for (pi, p) in periods.enumerated() {
            let pid = p["id"] ?? "\(pi + 1)"
            var langs: [String] = []
            for a in p.all("AdaptationSet") {
                let reps = a.all("Representation")
                let mime = (a["mimeType"] ?? reps.first?["mimeType"] ?? "").lowercased()
                let codecs = (a["codecs"] ?? reps.first?["codecs"] ?? "").lowercased()
                let ct = a["contentType"] ?? (mime.hasPrefix("video") ? "video" : mime.hasPrefix("audio") ? "audio" : mime.hasPrefix("image") ? "image"
                    : (mime.hasPrefix("text") || mime.contains("ttml") || codecs.hasPrefix("wvtt") || codecs.hasPrefix("stpp")) ? "text" : "?")
                let roleNodes = a.all("Role") + (reps.first?.all("Role") ?? [])
                let roleValues = roleNodes.compactMap { $0["value"] }
                let label = a.child("Label")?.text ?? a["label"]

                if ct == "video" {
                    for acc in a.all("Accessibility") + (reps.first?.all("Accessibility") ?? []) {
                        let scheme = acc["schemeIdUri"] ?? ""
                        guard scheme.contains("cea-608") || scheme.contains("cea-708") else { continue }
                        let services = parseCEA(acc["value"] ?? "", is708: scheme.contains("708"))
                        if services.isEmpty {
                            r.problem(.warning, acc.line, "Can't read the caption services in value=\"\(acc["value"] ?? "")\" (like \(scheme.contains("708") ? "1=lang:eng;2=lang:deu" : "CC1=eng;CC3=deu"))", acc.tagRange)
                        }
                        for s in services {
                            items.append(.init(kind: (scheme.contains("708") ? "CEA-708 service " : "CEA-608 ") + s.channel, lang: s.lang, format: "in the video", label: nil, roles: [], line: acc.line, period: pid, open: nil))
                            if let l = s.lang { langs.append("cc:" + l) }
                        }
                    }
                    continue
                }
                guard ct == "text" else { continue }

                let segmented = a.child("SegmentTemplate") != nil || reps.contains { $0.child("SegmentTemplate") != nil || $0.child("SegmentList") != nil } || p.child("SegmentTemplate") != nil
                let format: String
                if codecs.hasPrefix("wvtt") { format = "WebVTT in fMP4" }
                else if codecs.hasPrefix("stpp") { format = "TTML in fMP4" + (codecs.contains("im1t") ? " (IMSC1 text)" : codecs.contains("im1i") ? " (IMSC1 image)" : "") }
                else if mime == "text/vtt" { format = segmented ? "WebVTT segments" : "WebVTT file" }
                else if mime.contains("ttml") { format = segmented ? "TTML segments" : "TTML file" }
                else if mime == "application/mp4" { format = "fMP4 (codecs?)" }
                else { format = mime.isEmpty ? "?" : mime }

                let kind = roleValues.contains("forced-subtitle") ? "Forced subtitles"
                    : roleValues.contains("caption") ? "Captions"
                    : roleValues.contains("description") ? "Descriptions"
                    : "Subtitles"
                let open = reps.first?.child("BaseURL")?.text ?? (segmented ? nil : a.child("BaseURL")?.text)
                items.append(.init(kind: kind, lang: a["lang"] ?? reps.first?["lang"], format: format, label: label, roles: roleValues, line: a.line, period: pid, open: open))
                langs.append(kind + ":" + (a["lang"] ?? "?"))

                if roleNodes.isEmpty {
                    r.problem(.info, a.line, "No Role on this text AdaptationSet: players can't tell subtitles from captions (Role schemeIdUri=\"urn:mpeg:dash:role:2011\" value=\"subtitle\" or \"caption\")", a.tagRange)
                }
                for rn in roleNodes where (rn["schemeIdUri"] ?? "") == "urn:mpeg:dash:role:2011" {
                    if let v = rn["value"], !roles.contains(v) { r.problem(.warning, rn.line, "\"\(v)\" isn't a role in urn:mpeg:dash:role:2011", rn.tagRange) }
                }
                if mime == "application/mp4" && codecs.isEmpty {
                    r.problem(.warning, a.line, "Text in fMP4 needs codecs: wvtt for WebVTT, or stpp.ttml.im1t for IMSC1 text", a.tagRange)
                }
                if mime == "text/vtt", !codecs.isEmpty, codecs != "wvtt" {
                    r.problem(.info, a.line, "codecs=\"\(codecs)\" on a text/vtt AdaptationSet: it's plain WebVTT, leave codecs out or say wvtt", a.tagRange)
                }
                if !segmented && mpd["type"] == "dynamic" {
                    r.problem(.warning, a.line, "A single subtitle file in a live MPD: it can't grow with the stream; use segmented text", a.tagRange)
                }
            }
            langsByPeriod.append(langs)
        }
        // Two text tracks the viewer can't tell apart.
        var seen: [String: Int] = [:]
        for t in items where !t.kind.hasPrefix("CEA") {
            let key = "\(t.period)|\(t.kind)|\(t.lang ?? "")|\(t.label ?? "")"
            if let first = seen[key] { r.problem(.info, t.line, "Same kind, language and label as line \(first + 1): players can't tell them apart (add a Label)") }
            seen[key] = t.line
        }
        // Tracks that come and go between Periods.
        if periods.count > 1 {
            let all = Set(langsByPeriod.flatMap { $0 })
            for (pi, langs) in langsByPeriod.enumerated() {
                let missing = all.subtracting(langs).filter { !$0.hasPrefix("cc:") }
                guard !missing.isEmpty, !langs.isEmpty || pi == 0 else { continue }
                let p = periods[pi]
                let names = missing.sorted().map { m -> String in let parts = m.split(separator: ":", maxSplits: 1); return "\(parts.first ?? "") \(lang(parts.count > 1 ? String(parts[1]) : nil))" }
                r.problem(.info, p.line, "Period \(p["id"] ?? "\(pi + 1)") has no \(names.joined(separator: ", ")): players drop the track there and may not pick it up again", p.tagRange)
            }
        }
        let hasVideo = periods.contains { $0.all("AdaptationSet").contains { a in (a["contentType"] ?? a["mimeType"] ?? a.child("Representation")?["mimeType"] ?? "").hasPrefix("video") } }
        guard !items.isEmpty || hasVideo else { return }
        let multi = periods.count > 1
        let rows = items.map { t in
            StreamReport.Row(cells: [t.kind, lang(t.lang), t.format, t.label ?? ""] + (multi ? [t.period] : []) + [t.roles.joined(separator: ", ")], line: t.line, open: t.open)
        }
        let text = items.filter { !$0.kind.hasPrefix("CEA") }
        var note: [String] = []
        if !text.isEmpty { note.append("\(text.count) text track\(text.count == 1 ? "" : "s") in \(Set(text.compactMap(\.lang)).count) language\(Set(text.compactMap(\.lang)).count == 1 ? "" : "s")") }
        let cea = items.filter { $0.kind.hasPrefix("CEA") }
        if !cea.isEmpty { note.append(cea.map(\.kind).joined(separator: ", ") + " in the video") }
        if items.isEmpty { note.append("No subtitles or captions declared (embedded CEA-608 needs an Accessibility descriptor on the video AdaptationSet)") }
        else { note.append("The inline player shows them; inspect a segment to see its cues") }
        r.cards.append(.table(title: "Subtitles & captions", columns: ["Kind", "Language", "Format", "Label"] + (multi ? ["Period"] : []) + ["Roles"], rows: rows, note: note.joined(separator: ". ") + "."))
    }

    /// `CC1=eng;CC3=deu`, `eng;deu` (CC1, CC3 in order), or 708's `1=lang:eng;2=lang:deu,war:1`.
    static func parseCEA(_ value: String, is708: Bool) -> [(channel: String, lang: String?)] {
        let parts = value.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        var out: [(String, String?)] = []
        for (i, p) in parts.enumerated() {
            if let eq = p.firstIndex(of: "=") {
                let ch = String(p[..<eq]), rest = String(p[p.index(after: eq)...])
                if is708 {
                    let lang = rest.split(separator: ",").first { $0.hasPrefix("lang:") }.map { String($0.dropFirst(5)) }
                    guard Int(ch) != nil else { return [] }
                    out.append((ch, lang ?? (rest.contains(":") ? nil : rest)))
                } else {
                    guard validInstream(ch), !ch.hasPrefix("SERVICE") else { return [] }
                    out.append((ch, rest))
                }
            } else {
                guard p.count <= 8, p.allSatisfy({ $0.isLetter || $0 == "-" }) else { return [] }
                out.append((is708 ? "\(i + 1)" : (i == 0 ? "CC1" : i == 1 ? "CC3" : "CC\(i + 1)"), p))
            }
        }
        return out
    }

    static func lang(_ l: String?) -> String {
        guard let l, !l.isEmpty else { return "—" }
        return StreamKit.languageName(l).map { "\($0) (\(l))" } ?? l
    }
}
