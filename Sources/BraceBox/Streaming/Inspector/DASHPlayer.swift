import AppKit
import WebKit

/// The inline DASH preview: AVFoundation doesn't play DASH, so a web view runs a small Media
/// Source Extensions player (DASHPlayerPage) on the segments BraceBox works out from the MPD in
/// the editor, edits included. Segments are fetched by Swift through the `bbdash:` scheme.
final class DASHPlayerCard: InspectorCard, WKScriptMessageHandler {
    /// The player. A web view is a process of its own, so it's there only while something plays.
    private(set) var web: WKWebView?
    /// Stands in for the player until then: click it to play.
    private let screen = NSButton(title: "", target: nil, action: nil)
    private let loader = SegmentSchemeHandler()
    let playButton = NSButton(title: "Play", target: nil, action: nil)
    let stopButton = NSButton(title: "Stop", target: nil, action: nil)
    let referenceButton = NSButton(title: "dash.js ↗", target: nil, action: nil)
    var hint = "Plays the MPD as it is now (edits included) with BraceBox's own MSE player: clear (unencrypted) fMP4/CMAF, H.264, HEVC and AAC."
    var sourceLabel = "Nothing playing"
    var onPlayDocument: (() -> Void)?
    var onReference: (() -> Void)? { didSet { referenceButton.isHidden = onReference == nil } }
    private(set) var playing = false
    /// The page's time and rate, from its last stats message.
    private(set) var time: Double = 0
    private(set) var rate: Double = 1
    private var ready = false
    private var pending: String?
    private var lastStats = ""
    var onNeedMore: (() -> Void)?
    var onError: ((String) -> Void)?
    let text = DASHTextFeeder()

    init() {
        super.init(title: "Preview (DASH)")
        screen.wantsLayer = true
        screen.layer?.backgroundColor = NSColor.black.cgColor
        screen.layer?.cornerRadius = 6
        screen.isBordered = false
        screen.image = NSImage(systemSymbolName: "play.fill", accessibilityDescription: "Play")?.withSymbolConfiguration(.init(pointSize: 24, weight: .regular))
        screen.imagePosition = .imageOnly
        screen.contentTintColor = .white
        screen.target = self
        screen.action = #selector(playDocument)
        for b in [playButton, stopButton, referenceButton] { b.controlSize = .small; b.bezelStyle = .rounded; b.target = self }
        playButton.action = #selector(playDocument)
        playButton.image = NSImage(systemSymbolName: "play.fill", accessibilityDescription: nil)
        playButton.imagePosition = .imageLeading
        playButton.toolTip = "Play the MPD as it is now, edits included (⌥⌘P)"
        stopButton.action = #selector(stop)
        referenceButton.action = #selector(openReference)
        referenceButton.toolTip = "Open this MPD in the DASH-IF reference player (dash.js) in your browser"
        referenceButton.isHidden = true
        for v in [screen, playButton, stopButton, referenceButton] as [NSView] { addSubview(v) }
        text.send = { [weak self] key, cues in
            guard let self, self.playing, let d = try? JSONSerialization.data(withJSONObject: cues.map(\.json)),
                  let k = try? JSONSerialization.data(withJSONObject: [key]) else { return }
            self.web?.evaluateJavaScript("bb.cues(\(String(decoding: k, as: UTF8.self))[0], \(String(decoding: d, as: UTF8.self)))")
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    private func makeWeb() {
        let config = WKWebViewConfiguration()
        config.mediaTypesRequiringUserActionForPlayback = []
        config.preferences.isElementFullscreenEnabled = true
        config.setURLSchemeHandler(loader, forURLScheme: SegmentSchemeHandler.scheme)
        config.userContentController.add(WeakHandler(self), name: "bb")
        let w = WKWebView(frame: .zero, configuration: config)
        w.setValue(false, forKey: "drawsBackground")
        w.loadHTMLString(DASHPlayerPage.html, baseURL: URL(string: "\(SegmentSchemeHandler.scheme)://local/player"))
        addSubview(w)
        web = w
        needsLayout = true
    }

    /// Video, then the page's quality/audio menus and stats.
    private var webHeight: CGFloat { (bounds.width - 2 * Self.pad) * 9 / 16 + (playing ? 96 : 2) }

    override func render(_ width: CGFloat, drawing: Bool) -> CGFloat {
        var y: CGFloat = 10
        drawTitle(&y, width, drawing: drawing, trailing: playing ? "playing" : nil)
        let w = width - 2 * Self.pad
        y += w * 9 / 16 + (playing ? 96 : 2) + 6
        y += text(str(sourceLabel, IC.font(11.5, .medium), IC.fg), x: Self.pad, y: y, width: w - 190, drawing: drawing, maxLines: 2) + 4
        if !playing {
            y += text(str(hint, IC.font(10.5), IC.dim), x: Self.pad, y: y, width: w, drawing: drawing) + 4
        }
        return y + 8
    }

    override func layoutContent() {
        let w = bounds.width - 2 * Self.pad
        let frame = NSRect(x: Self.pad, y: 30, width: w, height: webHeight)
        screen.frame = NSRect(x: frame.minX, y: frame.minY, width: w, height: w * 9 / 16)
        web?.frame = frame
        screen.isHidden = web != nil
        let by = frame.maxY + 6
        for b in [stopButton, playButton, referenceButton] { b.sizeToFit() }
        stopButton.frame.origin = NSPoint(x: bounds.width - Self.pad - stopButton.frame.width, y: by)
        playButton.frame.origin = NSPoint(x: stopButton.frame.minX - playButton.frame.width - 4, y: by)
        referenceButton.frame.origin = NSPoint(x: playButton.frame.minX - referenceButton.frame.width - 4, y: by)
        stopButton.isEnabled = playing
    }

    @objc func playDocument() { onPlayDocument?() }
    @objc func openReference() { onReference?() }

    /// Plays a plan (from DASHPlan.json).
    func play(_ plan: DASHPlan, label: String) {
        loader.reset()
        text.reset()
        text.plan = plan
        let json = plan.playerJSON(register: loader.register)
        let js = "bb.load(\(json))"
        playing = true
        sourceLabel = label
        if ready { web?.evaluateJavaScript(js) } else { pending = js }
        if web == nil { makeWeb() }
        needsLayout = true
        inspector?.relayout()
    }

    /// New segments for a live stream (the MPD refetched or the live edge moved on).
    func update(_ plan: DASHPlan) {
        guard playing else { return }
        text.plan = plan
        web?.evaluateJavaScript("bb.update(\(plan.playerJSON(register: loader.register)))")
    }

    @objc func stop() {
        web?.configuration.userContentController.removeScriptMessageHandler(forName: "bb")
        web?.removeFromSuperview()
        web = nil
        ready = false
        pending = nil
        loader.reset()
        playing = false
        time = 0; rate = 1
        sourceLabel = "Nothing playing"
        needsLayout = true
        inspector?.relayout()
    }

    func seek(_ t: Double) { time = t; web?.evaluateJavaScript("v.currentTime = \(t)") }
    func trick(_ r: Float) { rate = Double(r); web?.evaluateJavaScript("bb.trick(\(r))") }

    /// Shows the first text track whose label or key contains `match` ("" for off), for tests.
    func selectText(_ match: String) {
        let k = try? JSONSerialization.data(withJSONObject: [match])
        web?.evaluateJavaScript("bb.selectText(\(String(decoding: k ?? Data("[\"\"]".utf8), as: UTF8.self))[0])")
    }

    /// The player's state (time, buffer, Representation, errors), for tests.
    func state(_ done: @escaping ([String: Any]) -> Void) {
        guard let web else { done([:]); return }
        web.evaluateJavaScript("bb.state()") { v, _ in done(v as? [String: Any] ?? [:]) }
    }

    func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
        switch type {
        case "ready":
            ready = true
            if let js = pending { pending = nil; web?.evaluateJavaScript(js) }
        case "needMore": onNeedMore?()
        case "stats":
            if let t = body["time"] as? Double { time = t }
            if let r = body["rate"] as? Double { rate = r }
        case "textNeed": if let k = body["key"] as? String, let t = body["t"] as? Double { text.need(k, at: t) }
        case "error": if let m = body["message"] as? String { onError?(m) }
        default: break
        }
    }

    private final class WeakHandler: NSObject, WKScriptMessageHandler {
        weak var target: WKScriptMessageHandler?
        init(_ t: WKScriptMessageHandler) { target = t }
        func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) { target?.userContentController(c, didReceive: m) }
    }
}

/// Serves `bbdash://local/seg/<n>` (segments the plan registered) by fetching them with
/// Remote.fetch: http(s) or local files, byte ranges included. Nothing else is served.
final class SegmentSchemeHandler: NSObject, WKURLSchemeHandler {
    static let scheme = "bbdash"
    private var table: [(url: URL, range: Range<Int>?)] = []
    private var index: [String: Int] = [:]
    private var live: Set<ObjectIdentifier> = []

    func reset() { table = []; index = [:] }

    /// The page's URL for a segment.
    func register(_ url: URL, _ range: Range<Int>?) -> String {
        let key = url.absoluteString + (range.map { "#\($0.lowerBound)-\($0.upperBound)" } ?? "")
        if let k = index[key] { return "\(Self.scheme)://local/seg/\(k)" }
        table.append((url, range))
        index[key] = table.count - 1
        return "\(Self.scheme)://local/seg/\(table.count - 1)"
    }

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        let id = ObjectIdentifier(task)
        live.insert(id)
        guard let u = task.request.url, u.pathComponents.count == 3, u.pathComponents[1] == "seg", let k = Int(u.pathComponents[2]), k < table.count else {
            respond(task, id, status: 404, data: Data(), reason: "unknown segment")
            return
        }
        let (url, range) = table[k]
        Task { @MainActor in
            do {
                let (data, _) = try await Remote.fetch(url, range: range)
                var body = data
                if let range, body.count > range.count, range.upperBound <= body.count { body = body.subdata(in: range) }   // the server ignored Range
                self.respond(task, id, status: 200, data: body, reason: nil)
            } catch {
                let status = (error as? Remote.Failure)?.info?.status ?? 502
                self.respond(task, id, status: status, data: Data(), reason: ((error as? Remote.Failure)?.message ?? error.localizedDescription).components(separatedBy: "\n").first)
            }
        }
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) { live.remove(ObjectIdentifier(task)) }

    private func respond(_ task: WKURLSchemeTask, _ id: ObjectIdentifier, status: Int, data: Data, reason: String?) {
        guard live.contains(id), let u = task.request.url else { return }
        live.remove(id)
        var headers = ["Content-Type": "application/octet-stream", "Content-Length": "\(data.count)", "Access-Control-Allow-Origin": "*"]
        if let reason { headers["X-BB-Reason"] = reason.replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ") }
        let resp = HTTPURLResponse(url: u, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        task.didReceive(resp)
        task.didReceive(data)
        task.didFinish()
    }
}

extension DASHPlan {
    /// The plan as the page wants it, with segment URLs registered with the scheme handler.
    func playerJSON(register: (URL, Range<Int>?) -> String) -> String {
        var periodsOut: [[String: Any]] = []
        var anyProtected = false
        for p in periods {
            var video: [[String: Any]] = [], audio: [[String: Any]] = []
            for a in p.adaptations where a.kind == .video || a.kind == .audio {
                if a.protected { anyProtected = true }
                for r in a.reps where r.error == nil && !r.segments.isEmpty {
                    var o: [String: Any] = ["id": r.id, "bw": r.bandwidth, "codecs": r.codecs, "mime": r.mime, "kind": a.kind == .video ? "video" : "audio",
                                            "w": r.width, "h": r.height, "pto": r.pto]
                    if let l = r.lang { o["lang"] = l }
                    if let i = r.initURL { o["init"] = register(i, r.initRange) }
                    o["segs"] = r.segments.map { [register($0.url, $0.range), $0.start, $0.duration] as [Any] }
                    if a.kind == .video { video.append(o) } else { audio.append(o) }
                }
            }
            var po: [String: Any] = ["start": p.start, "video": video, "audio": audio]
            if let d = p.duration { po["duration"] = d }
            periodsOut.append(po)
        }
        var out: [String: Any] = ["dynamic": dynamic, "periods": periodsOut, "protected": anyProtected,
                                  "text": DASHTextFeeder.tracks(of: self).map { ["key": $0.key, "kind": $0.kind, "lang": $0.lang ?? "", "label": $0.label] }]
        if let d = duration ?? periods.last.flatMap({ p in p.duration.map { p.start + $0 } }) { out["duration"] = d }
        if dynamic {
            // Start a few segments behind the newest one every video Representation has.
            let edges = periods.flatMap { p in p.adaptations.filter { $0.kind == .video }.flatMap(\.reps).compactMap { r in r.segments.last.map { p.start + $0.start } } }
            let seg = allReps.compactMap { $0.segments.last?.duration }.max() ?? 2
            out["liveStart"] = max(0, (edges.min() ?? 0) - 2 * seg)
        }
        let data = (try? JSONSerialization.data(withJSONObject: out)) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self)
    }
}
