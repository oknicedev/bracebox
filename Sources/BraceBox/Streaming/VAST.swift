import Foundation

/// VAST ad responses (2.0–4.3: inline, wrappers, pods, no-fill) and VMAP schedules: what the ad
/// is, which media a player would pick, when each tracking beacon fires, which macros are used,
/// and a linter for the IAB's required elements and the usual CTV/SSAI pitfalls.
enum AdAnalyzer {
    static let macros: [String: String] = [
        "CACHEBUSTING": "Random 8-digit number, new on every request",
        "TIMESTAMP": "ISO 8601 time of the event",
        "ADPLAYHEAD": "Time into the ad (HH:MM:SS.mmm)",
        "MEDIAPLAYHEAD": "Time into the content (HH:MM:SS.mmm)",
        "CONTENTPLAYHEAD": "Time into the content (deprecated in VAST 4.1: use [MEDIAPLAYHEAD])",
        "ASSETURI": "URI of the ad media being played",
        "ERRORCODE": "VAST error code (100–999)",
        "REASON": "Why a verification wasn't executed",
        "ADCOUNT": "How many ads have played in this break",
        "ADSERVINGID": "The response's AdServingId",
        "ADTYPE": "video, audio or hybrid",
        "BREAKPOSITION": "1 pre-roll, 2 mid-roll, 3 post-roll, 4 standalone",
        "BREAKMAXDURATION": "Longest break the player accepts (s)",
        "BREAKMINDURATION": "Shortest break the player accepts (s)",
        "BREAKMAXADS": "Most ads the break can hold",
        "BREAKMINADLENGTH": "Shortest ad accepted (s)",
        "BREAKMAXADLENGTH": "Longest ad accepted (s)",
        "PODSEQUENCE": "This ad's sequence in the pod",
        "UNIVERSALADID": "The creative's UniversalAdId",
        "PLAYERSIZE": "Player width,height in CSS pixels",
        "PLAYERSTATE": "fullscreen, muted, autoplayed…",
        "PLAYERCAPABILITIES": "skip, mute, autoplay, fullscreen, icon…",
        "CLICKPOS": "Click position x,y",
        "CLICKTYPE": "0 not clickable, 1 full-ad, 2 link button, 3 deep link",
        "PLACEMENTTYPE": "1 linear, 2 companion, 3 display, 4 native…",
        "INVENTORYSTATE": "skippable, autoplayed, mautoplayed, optin",
        "APIFRAMEWORKS": "Supported API frameworks (2 VPAID 2.0, 7 OMID-1…)",
        "VASTVERSIONS": "VAST versions the player supports",
        "VERIFICATIONVENDORS": "Verification vendors the player supports",
        "OMIDPARTNER": "OM SDK partner name/version",
        "MEDIAMIME": "MIME types the player can play",
        "DEVICEUA": "Device user agent",
        "CLIENTUA": "Player name/version and SDK",
        "SERVERUA": "User agent of the server making the request (SSAI)",
        "SERVERSIDE": "0 client, 1 server-side with client details, 2 server only",
        "DEVICEIP": "Device IP address",
        "IFA": "Advertising ID (IDFA/AAID/…)",
        "IFATYPE": "Advertising ID type (aaid, idfa, rida…)",
        "LIMITADTRACKING": "1 when the user opted out of tracking",
        "LATLONG": "Latitude,longitude",
        "DOMAIN": "Site domain",
        "PAGEURL": "Page URL",
        "APPBUNDLE": "App bundle or store ID",
        "CONTENTID": "Content ID",
        "CONTENTURI": "Content URI",
        "CONTENTCAT": "Content categories",
        "ADCATEGORIES": "Ad categories",
        "BLOCKEDADCATEGORIES": "Blocked categories",
        "TRANSACTIONID": "Unique ID for the whole ad request chain",
        "GDPRCONSENT": "TCF consent string",
        "REGULATIONS": "Regulations in force (gdpr, coppa…)",
        "US_PRIVACY": "CCPA US Privacy string",
        "GPPSTRING": "IAB Global Privacy Platform string",
        "GPPSECTIONID": "GPP section IDs in force",
        "EXTENSIONS": "Supported VAST extensions",
        "STOREID": "App store ID",
        "STOREURL": "App store URL",
    ]

    static let trackingEvents: Set<String> = [
        "creativeView", "start", "firstQuartile", "midpoint", "thirdQuartile", "complete", "mute", "unmute", "pause", "resume",
        "rewind", "skip", "playerExpand", "playerCollapse", "fullscreen", "exitFullscreen", "expand", "collapse", "acceptInvitation",
        "acceptInvitationLinear", "closeLinear", "close", "progress", "timeSpentViewing", "otherAdInteraction", "interactiveStart",
        "loaded", "notUsed", "adExpand", "adCollapse", "minimize", "overlayViewDuration", "verificationNotExecuted",
        "breakStart", "breakEnd", "error",
    ]

    static func report(_ ns: NSString) -> StreamReport {
        var r = StreamReport()
        let doc = MiniXML.parse(ns)
        r.problems += doc.problems
        guard let root = doc.root else {
            r.title = "Ad response"
            r.problem(.error, 0, "No root element")
            return r
        }
        if root.local == "VMAP" { vmap(root, &r) }
        else if root.local == "VAST" { vast(root, &r, context: nil, primary: true) }
        else { r.title = "Ad response"; r.problem(.error, root.line, "Root element is <\(root.name)>, not <VAST> or <vmap:VMAP>", root.tagRange) }
        lintMacros(ns, &r)
        r.problems.sort { ($0.line, -$0.severity.rawValue) < ($1.line, -$1.severity.rawValue) }
        return r
    }

    private static func textLink(_ n: XNode, _ kind: StreamLink.Kind, _ r: inout StreamReport) {
        guard let tr = n.textRange, !n.text.isEmpty else { return }
        r.links.append(StreamLink(range: tr, raw: n.text, kind: kind))
        if n.text.hasPrefix("http://") { r.problem(.info, n.line, "Plain http:// in <\(n.local)>: blocked as mixed content on https players", tr) }
    }

    // MARK: VAST

    static func vast(_ root: XNode, _ r: inout StreamReport, context: String?, primary: Bool) {
        let version = root["version"]
        if version == nil { r.problem(.error, root.line, "<VAST> needs a version attribute", root.tagRange) }
        let v = Double(version ?? "") ?? 4
        let ads = root.all("Ad")
        var mediaRows: [StreamReport.Row] = []
        var trackRows: [StreamReport.Row] = []
        var podRows: [StreamReport.Row] = []
        var companionRows: [StreamReport.Row] = []
        var verifRows: [StreamReport.Row] = []
        var facts: [StreamReport.Fact] = []
        var tracking: [StreamReport.TrackingEvent] = []
        var firstDuration: Double?
        var hasVPAID = false, hasSIMID = false, hasOMID = false, isWrapper = false
        var skip: String?
        for e in root.all("Error") { textLink(e, .tracking, &r) }
        if ads.isEmpty {
            if primary {
                r.title = "VAST \(version ?? "") · no ad"
                r.subtitle = "Empty response (no fill)"
                r.badges.append(.init(text: "No fill", tone: .warn))
                r.cards.append(.note("No ads", "An empty <VAST> is the standard \"no fill\" answer. Players fire the root <Error> URL with [ERRORCODE] 303."))
            }
            return
        }
        var sequences: [Int: Int] = [:]
        for (ai, ad) in ads.enumerated() {
            let prefix = context.map { "\($0) · " } ?? (ads.count > 1 ? "Ad \(ai + 1) · " : "")
            if let s = ad["sequence"].flatMap(Int.init) {
                if let f = sequences[s] { r.problem(.warning, ad.line, "Two ads with sequence=\(s) in one pod (first on line \(f + 1))", ad.tagRange) }
                sequences[s] = ad.line
            }
            guard let body = ad.child("InLine") ?? ad.child("Wrapper") else {
                r.problem(.error, ad.line, "<Ad> needs an <InLine> or a <Wrapper>", ad.tagRange); continue
            }
            let inline = body.local == "InLine"
            if !inline { isWrapper = true }
            let sys = body.child("AdSystem")
            if sys == nil { r.problem(.error, body.line, "<\(body.local)> needs <AdSystem>", body.tagRange) }
            if inline && body.child("AdTitle") == nil { r.problem(.error, body.line, "<InLine> needs <AdTitle>", body.tagRange) }
            if inline && v >= 4 && body.child("AdServingId") == nil { r.problem(.warning, body.line, "VAST 4 requires <AdServingId> in <InLine>", body.tagRange) }
            let imps = body.all("Impression")
            if imps.isEmpty { r.problem(.error, body.line, "No <Impression>: the ad will play but nobody gets paid", body.tagRange) }
            for i in imps {
                textLink(i, .tracking, &r)
                if i.text.isEmpty { r.problem(.warning, i.line, "Empty <Impression>", i.tagRange) }
            }
            for e in body.all("Error") { textLink(e, .tracking, &r) }
            if !inline {
                if let tag = body.child("VASTAdTagURI") {
                    textLink(tag, .ad, &r)
                    if tag.text.isEmpty { r.problem(.error, tag.line, "Empty <VASTAdTagURI>", tag.tagRange) }
                    facts.append(.init(label: prefix + "Wrapper of", value: tag.text, line: tag.line))
                    podRows.append(.init(cells: [ad["sequence"] ?? "", ad["id"] ?? "", "Wrapper", sys?.text ?? "", ""], line: ad.line, open: tag.text))
                } else {
                    r.problem(.error, body.line, "A <Wrapper> needs <VASTAdTagURI>", body.tagRange)
                }
                if body["followAdditionalWrappers"] == "false" { facts.append(.init(label: prefix + "Wrappers", value: "no further wrappers allowed")) }
            }
            if let t = body.child("AdTitle") { facts.append(.init(label: prefix + "Title", value: t.text, line: t.line)) }
            if let s = sys { facts.append(.init(label: prefix + "Ad system", value: s.text + (s["version"].map { " \($0)" } ?? ""), line: s.line)) }
            if let a = body.child("Advertiser") { facts.append(.init(label: prefix + "Advertiser", value: a.text, line: a.line)) }
            if let p = body.child("Pricing") { facts.append(.init(label: prefix + "Pricing", value: "\(p.text) \(p["currency"] ?? "") \(p["model"] ?? "")", line: p.line)) }
            if let s = body.child("AdServingId") { facts.append(.init(label: prefix + "AdServingId", value: s.text, line: s.line)) }
            for c in body.all("Category") { facts.append(.init(label: prefix + "Category", value: "\(c.text) (\(c["authority"] ?? "?"))", line: c.line)) }
            if let ad2 = ad["adType"] { facts.append(.init(label: prefix + "Ad type", value: ad2)) }

            // Verification (OMID).
            for ver in body.descendants("Verification") {
                hasOMID = true
                let js = ver.child("JavaScriptResource")
                if let js { textLink(js, .web, &r) }
                for t in ver.descendants("Tracking") { textLink(t, .tracking, &r) }
                verifRows.append(.init(cells: [ver["vendor"] ?? "", js?["apiFramework"] ?? "", js?.text ?? ""], line: ver.line, open: nil))
                if ver["vendor"] == nil { r.problem(.warning, ver.line, "<Verification> without vendor", ver.tagRange) }
            }

            let creatives = body.child("Creatives")?.all("Creative") ?? []
            if inline && creatives.isEmpty { r.problem(.error, body.line, "<InLine> has no <Creatives>", body.tagRange) }
            var adDuration: Double?
            for cr in creatives {
                if inline && v >= 4 && cr.child("UniversalAdId") == nil && cr.child("Linear") != nil {
                    r.problem(.warning, cr.line, "VAST 4 requires <UniversalAdId> on each creative", cr.tagRange)
                }
                if let lin = cr.child("Linear") {
                    var dur: Double?
                    if let d = lin.child("Duration") {
                        dur = StreamKit.timestamp(d.text)
                        if dur == nil { r.problem(.error, d.line, "Duration must be HH:MM:SS or HH:MM:SS.mmm", d.textRange ?? d.tagRange) }
                        adDuration = dur
                        if firstDuration == nil { firstDuration = dur }
                    } else if inline { r.problem(.error, lin.line, "<Linear> needs <Duration>", lin.tagRange) }
                    if let so = lin.attr("skipoffset") {
                        skip = so.value
                        let secs: Double? = so.value.hasSuffix("%") ? Double(so.value.dropLast()).flatMap { p in dur.map { $0 * p / 100 } } : StreamKit.timestamp(so.value)
                        if secs == nil && !so.value.hasSuffix("%") { r.problem(.error, lin.line, "skipoffset must be HH:MM:SS(.mmm) or n%", so.valueRange) }
                        if let s = secs, let d = dur, s >= d { r.problem(.warning, lin.line, "skipoffset is at or after the end of the ad", so.valueRange) }
                    }
                    let files = lin.child("MediaFiles")?.all("MediaFile") ?? []
                    if inline && files.isEmpty && lin.child("MediaFiles")?.child("InteractiveCreativeFile") == nil {
                        r.problem(.error, lin.line, "<Linear> without <MediaFile>: nothing to play", lin.tagRange)
                    }
                    var hasMP4 = false
                    for f in files {
                        textLink(f, .media, &r)
                        let type = f["type"] ?? ""
                        let api = f["apiFramework"] ?? ""
                        if type == "video/mp4" { hasMP4 = true }
                        if api == "VPAID" || type == "application/javascript" || type == "application/x-shockwave-flash" { hasVPAID = true }
                        for req in ["delivery", "type", "width", "height"] where f[req] == nil {
                            r.problem(.error, f.line, "<MediaFile> needs \(req)", f.tagRange)
                        }
                        if type == "application/x-shockwave-flash" { r.problem(.warning, f.line, "Flash media: no current player can play it", f.tagRange) }
                        if let br = f["bitrate"].flatMap(Double.init), br > 50_000 { r.problem(.warning, f.line, "bitrate is in kbps: \(Int(br)) kbps looks too high", f.tagRange) }
                        if f.text.isEmpty { r.problem(.error, f.line, "Empty <MediaFile>", f.tagRange) }
                        let res = f["width"].flatMap { w in f["height"].map { "\(w)×\($0)" } } ?? ""
                        let br = f["bitrate"] ?? (f["minBitrate"].map { "\($0)–\(f["maxBitrate"] ?? "")" } ?? "")
                        let playable = type.hasPrefix("video/") || type.hasPrefix("audio/") || type.contains("mpegurl") || type.contains("mpegURL")
                        mediaRows.append(.init(cells: [f["id"] ?? cr["id"] ?? "—", type, f["delivery"] ?? "", res, br.isEmpty ? "" : br + " kbps", f["codec"] ?? api],
                                               line: f.line, open: playable ? nil : f.text, play: playable ? f.text : nil, detail: f.text))
                    }
                    if inline && !files.isEmpty && !hasMP4 { r.problem(.warning, lin.line, "No video/mp4 media file: many players (especially CTV and SSAI) only take MP4/H.264", lin.tagRange) }
                    if inline && !files.isEmpty && files.allSatisfy({ ($0["apiFramework"] ?? "") == "VPAID" || $0["type"] == "application/javascript" }) {
                        r.problem(.warning, lin.line, "Only VPAID media files: VPAID is deprecated and CTV/SSAI can't run it", lin.tagRange)
                    }
                    for cc in lin.descendants("ClosedCaptionFile") { textLink(cc, .subtitle, &r) }
                    for ic in lin.descendants("InteractiveCreativeFile") {
                        textLink(ic, .web, &r)
                        if ic["apiFramework"] == "SIMID" { hasSIMID = true }
                    }
                    if let m = lin.child("MediaFiles")?.child("Mezzanine") { textLink(m, .media, &r) }
                    for t in lin.child("TrackingEvents")?.all("Tracking") ?? [] {
                        trackEvent(t, duration: dur, skip: skip, prefix: prefix, &tracking, &trackRows, &r)
                    }
                    if let clicks = lin.child("VideoClicks") {
                        for c in clicks.children {
                            textLink(c, c.local == "ClickThrough" ? .web : .tracking, &r)
                            trackRows.append(.init(cells: [prefix + c.local, "on click", c.text], line: c.line, detail: c.text))
                        }
                    }
                    for icon in lin.descendants("Icon") {
                        for res in icon.children where res.local.hasSuffix("Resource") { textLink(res, .image, &r) }
                        for c in icon.descendants("IconClickThrough") + icon.descendants("IconClickTracking") + icon.descendants("IconViewTracking") { textLink(c, .tracking, &r) }
                    }
                    if inline && v >= 3 {
                        let have = Set((lin.child("TrackingEvents")?.all("Tracking") ?? []).compactMap { $0["event"] })
                        let missing = ["start", "firstQuartile", "midpoint", "thirdQuartile", "complete"].filter { !have.contains($0) }
                        if !missing.isEmpty && !have.isEmpty { r.problem(.info, lin.line, "No tracking for \(missing.joined(separator: ", ")): those quartiles won't be measured", lin.tagRange) }
                    }
                    if let p = lin.child("AdParameters") { facts.append(.init(label: prefix + "AdParameters", value: String(p.text.prefix(80)) + (p.text.count > 80 ? "…" : ""), line: p.line)) }
                }
                for nl in cr.descendants("NonLinear") {
                    for res in nl.children where res.local.hasSuffix("Resource") { textLink(res, res.local == "StaticResource" ? .image : .web, &r) }
                    for c in nl.descendants("NonLinearClickThrough") + nl.descendants("NonLinearClickTracking") { textLink(c, .tracking, &r) }
                    companionRows.append(.init(cells: ["non-linear", "\(nl["width"] ?? "?")×\(nl["height"] ?? "?")", nl.children.first { $0.local.hasSuffix("Resource") }?.local ?? ""], line: nl.line))
                }
                for comp in cr.descendants("Companion") {
                    let res = comp.children.first { $0.local.hasSuffix("Resource") }
                    for x in comp.children where x.local.hasSuffix("Resource") { textLink(x, x.local == "StaticResource" ? .image : .web, &r) }
                    for c in comp.descendants("CompanionClickThrough") + comp.descendants("CompanionClickTracking") + comp.descendants("Tracking") { textLink(c, .tracking, &r) }
                    if comp["width"] == nil || comp["height"] == nil { r.problem(.error, comp.line, "<Companion> needs width and height", comp.tagRange) }
                    companionRows.append(.init(cells: ["companion", "\(comp["width"] ?? "?")×\(comp["height"] ?? "?")", (res?.local ?? "") + (res?["creativeType"].map { " · \($0)" } ?? "")],
                                               line: comp.line, open: res?.local == "StaticResource" ? nil : nil, detail: res?.text))
                }
                // Wrapper creatives carry tracking only.
                if !inline, let lin = cr.child("Linear") {
                    for t in lin.child("TrackingEvents")?.all("Tracking") ?? [] {
                        trackEvent(t, duration: nil, skip: nil, prefix: prefix, &tracking, &trackRows, &r)
                    }
                }
            }
            for x in body.descendants("Extension") {
                for c in x.descendants("Tracking") { textLink(c, .tracking, &r) }
            }
            if inline {
                podRows.append(.init(cells: [ad["sequence"] ?? "", ad["id"] ?? "", "InLine", body.child("AdTitle")?.text ?? "", adDuration.map { StreamKit.clock($0, short: true) } ?? ""], line: ad.line))
            }
        }

        // Cards.
        guard primary || context != nil else { return }
        if primary {
            let podSize = ads.filter { $0["sequence"] != nil }.count
            r.title = "VAST \(version ?? "")" + (isWrapper && ads.count == 1 ? " Wrapper" : podSize > 1 ? " Ad Pod" : " InLine")
            r.subtitle = "\(ads.count) ad\(ads.count == 1 ? "" : "s")" + (firstDuration.map { " · " + StreamKit.humanDuration($0) } ?? "")
                + (mediaRows.isEmpty ? "" : " · \(mediaRows.count) media file\(mediaRows.count == 1 ? "" : "s")")
            r.badges.append(.init(text: "VAST \(version ?? "?")", tone: .accent))
            r.badges.append(.init(text: isWrapper ? "Wrapper" : "InLine", tone: isWrapper ? .warn : .good))
            if podSize > 1 { r.badges.append(.init(text: "Pod of \(podSize)", tone: .accent)) }
            if let s = skip { r.badges.append(.init(text: "Skippable at \(s)", tone: .neutral)) }
            if hasVPAID { r.badges.append(.init(text: "VPAID", tone: .bad)) }
            if hasSIMID { r.badges.append(.init(text: "SIMID", tone: .neutral)) }
            if hasOMID { r.badges.append(.init(text: "OM SDK", tone: .good)) }
            r.playable = mediaRows.contains { $0.play != nil }
            r.cards.append(.player)
        }
        if !facts.isEmpty { r.cards.append(.facts(context ?? "Ad", facts)) }
        if podRows.count > 1 || isWrapper { r.cards.append(.table(title: context.map { "\($0) · ads" } ?? "Ads", columns: ["Seq", "ID", "Kind", "Title / system", "Duration"], rows: podRows, note: nil)) }
        if !mediaRows.isEmpty {
            r.cards.append(.table(title: context.map { "\($0) · media files" } ?? "Media files", columns: ["Media file", "Type", "Delivery", "Size", "Bitrate", "Codec"], rows: mediaRows,
                                  note: "▶ plays a file in the preview. A player picks the file closest to its size and bandwidth that it can play."))
        }
        if let d = firstDuration, !tracking.isEmpty {
            r.cards.append(.tracking(title: context.map { "\($0) · beacons" } ?? "When beacons fire", duration: d, events: tracking))
        }
        if !trackRows.isEmpty { r.cards.append(.table(title: context.map { "\($0) · tracking" } ?? "Tracking URLs", columns: ["Event", "When", "URL"], rows: trackRows, note: nil)) }
        if !companionRows.isEmpty { r.cards.append(.table(title: "Companions and overlays", columns: ["Kind", "Size", "Resource"], rows: companionRows, note: nil)) }
        if !verifRows.isEmpty { r.cards.append(.table(title: "Verification (OM SDK)", columns: ["Vendor", "API", "Script"], rows: verifRows, note: nil)) }
    }

    private static func trackEvent(_ t: XNode, duration: Double?, skip: String?, prefix: String, _ tracking: inout [StreamReport.TrackingEvent],
                                   _ rows: inout [StreamReport.Row], _ r: inout StreamReport) {
        textLink(t, .tracking, &r)
        let ev = t["event"] ?? ""
        if ev.isEmpty { r.problem(.error, t.line, "<Tracking> needs an event", t.tagRange) }
        else if !trackingEvents.contains(ev) { r.problem(.warning, t.line, "\"\(ev)\" isn't a VAST tracking event", t.attr("event")?.valueRange) }
        var at: Double?
        var when = "on interaction"
        switch ev {
        case "creativeView", "start", "loaded": at = 0; when = "0 s"
        case "firstQuartile": at = duration.map { $0 * 0.25 }; when = "25%"
        case "midpoint": at = duration.map { $0 * 0.5 }; when = "50%"
        case "thirdQuartile": at = duration.map { $0 * 0.75 }; when = "75%"
        case "complete": at = duration; when = "100%"
        case "progress":
            guard let off = t["offset"] else { r.problem(.error, t.line, "progress tracking needs an offset", t.tagRange); break }
            if off.hasSuffix("%"), let p = Double(off.dropLast()) { at = duration.map { $0 * p / 100 } }
            else { at = StreamKit.timestamp(off) }
            when = off
        case "skip": when = skip.map { "after \($0), if skipped" } ?? "if skipped"
        default: break
        }
        if let a = at, when.hasSuffix("%") || ev == "progress" { when += " · " + StreamKit.clock(a, short: true) }
        rows.append(.init(cells: [prefix + ev, when, t.text], line: t.line, detail: t.text))
        if let i = tracking.firstIndex(where: { $0.event == ev && $0.at == at }) {
            tracking[i].count += 1; tracking[i].urls.append(t.text)
        } else {
            tracking.append(.init(event: ev, at: at, count: 1, line: t.line, urls: [t.text]))
        }
    }

    // MARK: VMAP

    static func vmap(_ root: XNode, _ r: inout StreamReport) {
        if root["version"] == nil { r.problem(.error, root.line, "<vmap:VMAP> needs a version", root.tagRange) }
        let breaksN = root.all("AdBreak")
        var breaks: [StreamReport.Break] = []
        var rows: [StreamReport.Row] = []
        var ids: [String: Int] = [:]
        var lastTime = -1.0
        for (bi, b) in breaksN.enumerated() {
            let off = b["timeOffset"] ?? ""
            if off.isEmpty { r.problem(.error, b.line, "<vmap:AdBreak> needs a timeOffset", b.tagRange) }
            if b["breakType"] == nil { r.problem(.error, b.line, "<vmap:AdBreak> needs a breakType (linear, nonlinear, display)", b.tagRange) }
            if let id = b["breakId"] {
                if let f = ids[id] { r.problem(.warning, b.line, "Duplicate breakId \"\(id)\" (first on line \(f + 1))", b.tagRange) }
                ids[id] = b.line
            }
            var time: Double?
            var kind = StreamReport.Break.Kind.mid
            var position = off
            switch off {
            case "start": time = 0; kind = .pre; position = "pre-roll"
            case "end": kind = .post; position = "post-roll"
            default:
                if off.hasSuffix("%") { position = off }
                else if off.hasPrefix("#") { position = "position " + off.dropFirst() }
                else if let t = StreamKit.timestamp(off) { time = t; position = StreamKit.clock(t, short: true, ms: false); if t == 0 { kind = .pre } }
                else if !off.isEmpty { r.problem(.error, b.line, "timeOffset must be start, end, HH:MM:SS(.mmm), n% or #n", b.attr("timeOffset")?.valueRange) }
            }
            if let t = time {
                if t < lastTime { r.problem(.info, b.line, "Ad breaks are out of time order", b.tagRange) }
                lastTime = t
            }
            let src = b.child("AdSource")
            var sourceText = ""
            var open: String?
            let label = b["breakId"] ?? "Break \(bi + 1)"
            if let src {
                if let tag = src.child("AdTagURI") {
                    textLink(tag, .ad, &r)
                    sourceText = "Ad tag (\(tag["templateType"] ?? "vast"))"
                    open = tag.text
                    if tag.text.isEmpty { r.problem(.error, tag.line, "Empty <vmap:AdTagURI>", tag.tagRange) }
                } else if let data = src.child("VASTAdData") ?? src.child("VASTData") {
                    if let vastNode = data.child("VAST") {
                        let ads = vastNode.all("Ad").count
                        sourceText = "Inline VAST · \(ads) ad\(ads == 1 ? "" : "s")"
                        vast(vastNode, &r, context: label, primary: false)
                    } else { r.problem(.error, data.line, "<vmap:VASTAdData> doesn't contain a <VAST>", data.tagRange) }
                } else if src.child("CustomAdData") != nil {
                    sourceText = "Custom ad data"
                } else { r.problem(.error, src.line, "<vmap:AdSource> needs AdTagURI, VASTAdData or CustomAdData", src.tagRange) }
            } else { r.problem(.error, b.line, "<vmap:AdBreak> without <vmap:AdSource>", b.tagRange) }
            for t in b.descendants("Tracking") where t.parent?.local == "TrackingEvents" && t.parent?.parent === b {
                textLink(t, .tracking, &r)
                if !["breakStart", "breakEnd", "error"].contains(t["event"] ?? "") { r.problem(.warning, t.line, "VMAP tracking events are breakStart, breakEnd and error", t.attr("event")?.valueRange) }
            }
            breaks.append(.init(time: time, position: position, label: label + " · " + (b["breakType"] ?? ""), duration: nil, line: b.line, kind: kind))
            rows.append(.init(cells: [position, b["breakType"] ?? "", b["breakId"] ?? "", sourceText, b["repeatAfter"] ?? ""], line: b.line, open: open))
        }
        r.title = "VMAP Ad Schedule"
        r.subtitle = "\(breaksN.count) ad break\(breaksN.count == 1 ? "" : "s")"
        r.badges.append(.init(text: "VMAP \(root["version"] ?? "?")", tone: .accent))
        let pre = breaks.filter { $0.kind == .pre }.count, post = breaks.filter { $0.kind == .post }.count
        let mid = breaks.count - pre - post
        if pre > 0 { r.badges.append(.init(text: "\(pre) pre-roll", tone: .neutral)) }
        if mid > 0 { r.badges.append(.init(text: "\(mid) mid-roll", tone: .neutral)) }
        if post > 0 { r.badges.append(.init(text: "\(post) post-roll", tone: .neutral)) }
        r.playable = false
        var cards: [StreamReport.Card] = [.breaks(title: "Ad breaks on the content timeline", total: nil, breaks: breaks),
                                          .table(title: "Ad breaks", columns: ["When", "Type", "ID", "Source", "Repeat"], rows: rows, note: "↗ opens an ad tag in a new tab (macros filled with test values).")]
        cards += r.cards
        r.cards = cards
        if r.cards.contains(where: { if case .table(let t, _, _, _) = $0 { return t.contains("media files") }; return false }) {
            r.playable = true
            r.cards.insert(.player, at: 0)
        }
    }

    // MARK: Macros

    private static func lintMacros(_ ns: NSString, _ r: inout StreamReport) {
        guard let re = try? NSRegularExpression(pattern: "\\[([A-Z][A-Z0-9_]{2,40})\\]") else { return }
        let L = TextLines(ns)
        var used: [String: (count: Int, line: Int)] = [:]
        for m in re.matches(in: ns as String, range: NSRange(location: 0, length: ns.length)) {
            let name = ns.substring(with: m.range(at: 1))
            // Not inside CDATA markers.
            if name == "CDATA" { continue }
            let line = L.line(of: m.range.location)
            used[name, default: (0, line)].count += 1
            if macros[name] == nil { r.problem(.info, line, "[\(name)] isn't a standard VAST macro: the player will leave it as is unless your ad server knows it", m.range) }
            if name == "CONTENTPLAYHEAD" { r.problem(.info, line, "[CONTENTPLAYHEAD] is deprecated since VAST 4.1: use [MEDIAPLAYHEAD]", m.range) }
        }
        guard !used.isEmpty else { return }
        let rows = used.sorted { $0.value.line < $1.value.line }.map { (k, v) in
            StreamReport.Row(cells: ["[\(k)]", "\(v.count)×", macros[k] ?? "non-standard"], line: v.line, tone: macros[k] == nil ? .warn : .neutral)
        }
        r.cards.append(.table(title: "Macros", columns: ["Macro", "Uses", "Meaning"], rows: rows, note: "Stream › Ads › Fill Macros with Test Values replaces them, for trying URLs by hand."))
    }

    /// Test values for macros, for "Fill Macros" and for opening ad tags.
    static func testValue(_ macro: String) -> String {
        switch macro {
        case "CACHEBUSTING": return String(Int.random(in: 10_000_000...99_999_999))
        case "TIMESTAMP": return ISO8601DateFormatter().string(from: Date()).addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        case "ADPLAYHEAD", "MEDIAPLAYHEAD", "CONTENTPLAYHEAD": return "00%3A00%3A05.000"
        case "ERRORCODE": return "900"
        case "ADCOUNT", "PODSEQUENCE": return "1"
        case "BREAKPOSITION": return "1"
        case "PLAYERSIZE": return "1920,1080"
        case "LIMITADTRACKING": return "0"
        case "GDPRCONSENT", "US_PRIVACY", "GPPSTRING": return ""
        case "REGULATIONS": return ""
        case "DEVICEIP": return "192.0.2.1"
        case "IFA": return "00000000-0000-0000-0000-000000000000"
        case "IFATYPE": return "dpid"
        case "SERVERSIDE": return "0"
        case "VASTVERSIONS": return "2,3,5,6,7,8,11,12,13,14"
        case "APIFRAMEWORKS": return "7"
        case "MEDIAMIME": return "video%2Fmp4,application%2Fx-mpegURL"
        case "DOMAIN": return "example.com"
        case "PAGEURL": return "https%3A%2F%2Fexample.com%2Fwatch"
        case "TRANSACTIONID": return UUID().uuidString.lowercased()
        default: return ""
        }
    }

    /// Replaces `[MACRO]` and `%%MACRO%%` with test values.
    static func fillMacros(_ s: String) -> String {
        guard let re = try? NSRegularExpression(pattern: "\\[([A-Z][A-Z0-9_]{2,40})\\]|%%([A-Z][A-Z0-9_]{2,40})%%") else { return s }
        let ns = s as NSString
        var out = ""
        var last = 0
        for m in re.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            let name = m.range(at: 1).location != NSNotFound ? ns.substring(with: m.range(at: 1)) : ns.substring(with: m.range(at: 2))
            if name == "CDATA" { continue }
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            out += macros[name] != nil || name == "CACHEBUSTER" ? testValue(name == "CACHEBUSTER" ? "CACHEBUSTING" : name) : ns.substring(with: m.range)
            last = NSMaxRange(m.range)
        }
        out += ns.substring(from: last)
        return out
    }
}
