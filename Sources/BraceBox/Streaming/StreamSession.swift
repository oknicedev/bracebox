import AppKit
import AVFoundation

/// The streaming side of one document window: keeps the Stream Inspector in step with the
/// text, underlines links and problems, explains what's under the cursor, opens and plays what
/// the text refers to, and reloads or follows documents that came from a URL.
@MainActor
final class StreamSession: NSObject {
    unowned let wc: DocWindowController
    let inspector = StreamInspector(frame: NSRect(x: 0, y: 0, width: 380, height: 500))
    private(set) var report: StreamReport?
    private var work: DispatchWorkItem?
    private(set) var links: [StreamLink] = []
    private var decorated: [NSRange] = []
    /// A short message for the status bar (opening, fetching, copied…), cleared after a while.
    private(set) var statusNote: String?
    private var noteWork: DispatchWorkItem?
    /// The inspector is in the window (per window; ⌘I).
    var inspectorShown = false
    var inspectorWidth: CGFloat = 400

    // Live follow.
    private(set) var following = false
    private var followTimer: Timer?
    private var followTicker: Timer?
    private var lastChange: Date?
    private var lastDelta = ""
    private var applyingRemote = false
    private var fetching = false

    init(_ wc: DocWindowController) {
        self.wc = wc
        super.init()
        inspector.onJump = { [weak self] l in self?.jump(toLine: l) }
        inspector.onOpen = { [weak self] r in self?.open(ref: r, kind: nil) }
        inspector.onPlay = { [weak self] r in self?.play(ref: r) }
        inspector.onCopy = { [weak self] s in
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(s, forType: .string)
            self?.note("Copied “\(s.count > 60 ? String(s.prefix(60)) + "…" : s)”")
        }
        inspector.resolve = { [weak self] r in StreamKit.resolve(r, base: self?.doc.baseURL)?.absoluteString }
        inspector.onMakePlayer = { [weak self] card in
            card.onPlayDocument = { [weak self] in self?.playDocument() }
            card.onVariant = { [weak self] uri in
                self?.inspector.playingVariant = uri.flatMap { LocalServer.shared.file(forServed: $0)?.absoluteString } ?? uri
            }
        }
        inspector.onMakeStage = { [weak self] card in
            card.onCue = { [weak self] cue, fromPlayback in self?.cueChosen(cue, fromPlayback: fromPlayback) }
        }
    }

    var doc: JSONDocument { wc.doc }
    /// False once the document has closed (late timers and async work then do nothing).
    var alive: Bool { wc.document != nil }
    var syntax: Syntax? { alive ? doc.syntax : nil }
    var isStreaming: Bool { StreamAnalyzer.handles(syntax) }
    private var tv: NSTextView { wc.textView }

    // MARK: Analysis

    /// The document's language or text was replaced: start over.
    func documentChanged() {
        guard alive else { return }
        if !inspectorShown && isStreaming && Settings.streamInspector { wc.setInspector(shown: true) }
        if !inspectorShown && previewKind != nil && Settings.preview { wc.setInspector(shown: true) }
        if isStreaming, report == nil, syntax.map({ [.webvtt, .srt, .sbv, .ass, .ttml].contains($0) }) == true,
           inspector.stageCard.videoURL == nil, let v = CaptionStageCard.siblingVideo(for: doc.fileURL) {
            inspector.stageCard.attach(v)
        }
        analyzeNow()
    }

    func textChanged() {
        guard alive else { return }
        if following && !applyingRemote {
            stopFollowing(reason: "Following paused: you edited the text")
        }
        if previewKind != nil, inspectorShown { previewSoon() }
        analyzeSoon()
    }

    func analyzeSoon() {
        work?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.analyzeNow() }
        work = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: w)
    }

    func analyzeNow() {
        work?.cancel()
        guard alive, wc.textLoaded else { return }
        let ns = tv.string as NSString
        let r = isStreaming ? StreamAnalyzer.report(for: ns, syntax: syntax) : nil
        report = r
        links = (r?.links ?? []).sorted { $0.range.location < $1.range.location }
        if inspectorShown { showReport() }
        decorate()
        wc.textRuler.diagnostics = Dictionary((r?.problems ?? []).map { ($0.line, $0.severity) }, uniquingKeysWith: { max($0, $1) })
        wc.textRuler.needsDisplay = true
        wc.updateStatus()
    }

    // MARK: Preview

    /// What the right pane previews, for documents that have a look of their own.
    var previewKind: PreviewPane.Kind? { syntax == .svg ? .svg : syntax == .markdown ? .markdown : nil }

    private var previewWork: DispatchWorkItem?

    private func previewSoon() {
        previewWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.updatePreview() }
        previewWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: w)
    }

    private func updatePreview() {
        previewWork?.cancel()
        guard alive, inspectorShown, !wc.asleep, wc.textLoaded, let kind = previewKind else { return }
        let p = inspector.showPreview(kind, text: tv.string, base: doc.baseURL)
        defer { editorScrolled() }
        guard p.onJump == nil else { return }
        p.onJump = { [weak self] l in self?.jump(toLine: l - 1) }
        p.onOpen = { [weak self] u in self?.openFromPreview(u) }
        NotificationCenter.default.addObserver(self, selector: #selector(editorScrolled), name: NSView.boundsDidChangeNotification, object: wc.textScroll.contentView)
        NotificationCenter.default.addObserver(self, selector: #selector(editorScrolled), name: NSTextView.didChangeSelectionNotification, object: tv)
    }

    /// Where on the editor's screen the preview lines up with it, from 0 (top) to 1 (bottom): the
    /// cursor's height while it's in sight, and where it was last seen once it's scrolled away.
    private var focus: CGFloat = 0

    /// The preview scrolls along with the editor: the line with the cursor sits as high in the
    /// preview as it does in the editor, so what's being edited is in sight in both.
    @objc func editorScrolled() {
        guard alive, inspector.showsPreview, previewKind == .markdown, wc.textLoaded, !wc.textScroll.isHidden,
              let lm = tv.layoutManager, let tc = tv.textContainer, lm.numberOfGlyphs > 0 else { return }
        let clip = wc.textScroll.contentView.bounds, inset = wc.textScroll.contentInsets.top
        let top = clip.minY + inset - tv.textContainerOrigin.y, height = max(1, clip.height - inset)
        // The cursor's line, in the text container.
        let caret = min(tv.selectedRange().location, (tv.string as NSString).length)
        let caretY: CGFloat
        if caret >= (tv.string as NSString).length, !lm.extraLineFragmentRect.isEmpty {
            caretY = lm.extraLineFragmentRect.minY
        } else {
            caretY = lm.lineFragmentRect(forGlyphAt: lm.glyphIndexForCharacter(at: min(caret, max(0, (tv.string as NSString).length - 1))), effectiveRange: nil).minY
        }
        let caretSeen = caretY >= top - 1 && caretY <= top + height - 4
        if caretSeen { focus = min(1, max(0, (caretY - top) / height)) }
        let atTop = clip.minY <= -inset + 1
        let frac = caretSeen ? focus : atTop ? 0 : focus
        let y = caretSeen ? caretY : top + frac * height
        let g = lm.glyphIndex(for: NSPoint(x: 0, y: max(0, y)), in: tc)
        let at = lm.characterIndexForGlyph(at: g), line = wc.textRuler.lineIndex(of: at)
        // How far into the line the anchor is, counting wrapped lines.
        let r = (tv.string as NSString).lineRange(for: NSRange(location: at, length: 0))
        let box = lm.boundingRect(forGlyphRange: lm.glyphRange(forCharacterRange: r, actualCharacterRange: nil), in: tc)
        let part = box.height > 0 ? min(1, max(0, (y - box.minY) / box.height)) : 0
        let atEnd = !caretSeen && !atTop && clip.maxY >= tv.frame.maxY - 2
        inspector.preview?.follow(line: Double(line + 1) + Double(part), at: Double(frac), atEnd: atEnd)
    }

    /// A link in the preview: text files open here, the web in the browser, others are shown in the Finder.
    private func openFromPreview(_ u: URL) {
        guard u.isFileURL else { NSWorkspace.shared.open(u); return }
        var folder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: u.path, isDirectory: &folder) else { note("No such file: \(u.path)"); NSSound.beep(); return }
        let ext = u.pathExtension.lowercased()
        if !folder.boolValue, ext.isEmpty || JSONDocument.plainTextExtensions.contains(ext) || FileNode.looksLikeJSON(u) {
            NSDocumentController.shared.openDocument(withContentsOf: u, display: true) { _, _, _ in }
        } else { NSWorkspace.shared.activateFileViewerSelecting([u]) }
    }

    func showReport() {
        guard alive else { return }
        if previewKind != nil { updatePreview() } else { inspector.hidePreview() }
        guard var r = report else { inspector.show(nil, extra: [], live: nil, liveActive: false); return }
        var extra: [InspectorCard] = []
        if let info = doc.remoteInfo { extra.append(httpCard(info, liveAge: following ? 0 : nil)) }
        if syntax == .dash {
            r.cards.removeAll { if case .player = $0 { return true }; return false }
            let card = inspector.dashCard
            card.onPlayDocument = { [weak self] in self?.playDASH() }
            card.onNeedMore = { [weak self] in self?.refreshLiveDASH() }
            if let u = doc.remoteURL, u.scheme?.hasPrefix("http") == true {
                card.onReference = {
                    var c = URLComponents(string: "https://reference.dashif.org/dash.js/latest/samples/dash-if-reference-player/index.html")!
                    c.queryItems = [URLQueryItem(name: "url", value: u.absoluteString)]
                    if let link = c.url { NSWorkspace.shared.open(link) }
                }
            } else {
                card.onReference = nil
            }
            card.hint = doc.baseURL == nil
                ? "Relative segment URLs need a base: save the MPD next to its media, or open it with Stream › Open URL…"
                : "Plays the MPD as it is now (edits included) with BraceBox's own MSE player, fetching segments relative to \(doc.baseURL!.isFileURL ? "its folder" : doc.baseURL!.host ?? "its URL"). Clear (unencrypted) fMP4/CMAF: H.264, HEVC, AAC."
            extra.insert(card, at: 0)
        }
        if let thumbs = thumbnailsCard() { extra.append(thumbs) }
        if canCheckAlignment {
            let n = NoteCard(title: "Rendition alignment", body: syntax == .dash
                ? "Work out every Representation's segments (fetching the segment index of SegmentBase files) and check that they line up within each AdaptationSet and cover their Period, so players can switch cleanly."
                : "Fetch every variant and rendition and check that their segment boundaries, discontinuities and timelines line up, so players can switch between them cleanly.")
            n.buttonTitle = "Check Rendition Alignment"
            n.buttonAction = .custom { [weak self] in self?.checkAlignment() }
            extra.append(n)
        }
        if syntax == .m3u8 {
            inspector.playerCard.hint = doc.baseURL == nil ? "Relative URIs need a base: save the playlist next to its media, or open it with Stream › Open URL…" : "Plays the text as it is now (edits included), resolving URIs against \(doc.baseURL!.isFileURL ? "its folder" : doc.baseURL!.host ?? "its URL")."
        } else if syntax == .vast || syntax == .vmap {
            inspector.playerCard.hint = "▶ a media file below to preview it."
        }
        inspector.show(r, extra: extra, live: liveText, liveActive: following)
        inspector.cursorLine = currentLine
    }

    /// The thumbnails card for a playlist or MPD with video (or thumbnails) to show.
    private func thumbnailsCard() -> ThumbnailsCard? {
        guard syntax == .m3u8 || syntax == .dash, wc.textLoaded else { return nil }
        let text = tv.string, base = doc.baseURL
        let card = inspector.thumbsCard
        var key: String
        var load: () async throws -> ThumbSource?
        if syntax == .dash {
            let plan = DASHPlan.build(text, base: base)
            guard plan.periods.contains(where: { $0.adaptations.contains { $0.kind == .video || $0.contentType == "image" } }) else { return nil }
            let items = ThumbnailSources.dash(plan)?.items ?? []
            key = (base?.absoluteString ?? "") + "|" + items.prefix(400).map { $0.url.absoluteString + ($0.range.map { "\($0)" } ?? "") }.joined(separator: ",")
            load = {   // works the plan out again: kept, its addresses take several MB per manifest
                var p = DASHPlan.build(text, base: base)
                await p.resolveIndexes()
                return ThumbnailSources.dash(p)
            }
        } else {
            let lines = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
            let master = lines.contains { $0.hasPrefix("#EXT-X-STREAM-INF") || $0.hasPrefix("#EXT-X-I-FRAME-STREAM-INF") }
            let uris = lines.filter { !$0.isEmpty && !$0.hasPrefix("#") }
            if !master {
                // Subtitle and audio playlists have no pictures.
                let exts = Set(uris.map { (URL(string: $0)?.pathExtension ?? "").lowercased() })
                guard !uris.isEmpty, exts.isDisjoint(with: ["ts", "m4s", "mp4", "m4v", "cmfv", "jpg", "jpeg", "fmp4"]) == false || exts.contains("") else { return nil }
            }
            key = (base?.absoluteString ?? "") + "|" + (master ? lines.filter { $0.contains("I-FRAME-STREAM-INF") || $0.contains("IMAGE-STREAM-INF") || $0.hasPrefix("#EXT-X-STREAM-INF") }.joined() + uris.joined() : uris.joined(separator: ",") + lines.filter { $0.hasPrefix("#EXT-X-BYTERANGE") || $0.hasPrefix("#EXT-X-MAP") }.joined())
            load = { try await ThumbnailSources.hls(text, base: base) }
        }
        card.configure(key: key, auto: base?.isFileURL == true, load: load)
        let dash = syntax == .dash
        card.currentTime = { [weak self] in
            guard let self else { return nil }
            if dash { return self.inspector.dashCard.playing ? self.inspector.dashCard.time : nil }
            guard let p = self.inspector.playerIfMade?.player, p.currentItem != nil else { return nil }
            let t = p.currentTime().seconds
            return t.isFinite ? t : nil
        }
        card.onSeek = { [weak self] t in
            guard let self else { return false }
            if dash {
                guard self.inspector.dashCard.playing else { return false }
                self.inspector.dashCard.seek(t)
                return true
            }
            guard let p = self.inspector.playerIfMade?.player else { return false }
            p.seek(to: CMTime(seconds: t, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            return true
        }
        card.onRate = { [weak self] r in
            guard let self else { return }
            if dash { if self.inspector.dashCard.playing { self.inspector.dashCard.trick(r) } }
            else { self.inspector.playerIfMade?.player?.rate = r }
        }
        card.rateInfo = { [weak self] in
            guard let self else { return nil }
            if dash {
                guard self.inspector.dashCard.playing else { return nil }
                return (Float(self.inspector.dashCard.rate), "The inline player fast-forwards by playback rate (it fetches every segment) and rewinds by stepping back a quarter second at a time.")
            }
            guard let p = self.inspector.playerIfMade?.player, let item = p.currentItem else { return nil }
            func yes(_ b: Bool) -> String { b ? "✓" : "✗" }
            return (p.rate, "AVPlayer: fast-forward \(yes(item.canPlayFastForward)) · rewind \(yes(item.canPlayFastReverse)) · reverse \(yes(item.canPlayReverse)). Above 2× and in reverse it plays the I-frame playlist.")
        }
        return card
    }

    private var currentLine: Int? {
        guard wc.textLoaded else { return nil }
        return wc.textRuler.lineIndex(of: tv.selectedRange().location)
    }

    // MARK: Decorations: links and problems

    /// Dotted underlines under links, wavy-looking red/amber ones under problems with a range.
    func decorate() {
        guard alive, wc.textLoaded, let lm = tv.layoutManager else { return }
        let len = (tv.string as NSString).length
        for r in decorated where NSMaxRange(r) <= len {
            lm.removeTemporaryAttribute(.underlineStyle, forCharacterRange: r)
            lm.removeTemporaryAttribute(.underlineColor, forCharacterRange: r)
        }
        decorated = []
        guard let r = report, len <= 2_000_000 else { return }
        let t = RowRenderer.shared.theme
        let linkStyle = NSUnderlineStyle([.single, .patternDot]).rawValue
        for l in links.prefix(20_000) where NSMaxRange(l.range) <= len && l.range.length > 0 {
            lm.addTemporaryAttributes([.underlineStyle: linkStyle, .underlineColor: t.key.withAlphaComponent(0.55)], forCharacterRange: l.range)
            decorated.append(l.range)
        }
        for p in r.problems where p.severity != .info {
            guard let pr = p.range, pr.length > 0, NSMaxRange(pr) <= len else { continue }
            lm.addTemporaryAttributes([.underlineStyle: NSUnderlineStyle([.thick, .patternDash]).rawValue,
                                       .underlineColor: (p.severity == .error ? NSColor.systemRed : t.number).withAlphaComponent(0.85)], forCharacterRange: pr)
            decorated.append(pr)
        }
    }

    func link(at loc: Int) -> StreamLink? {
        var lo = 0, hi = links.count - 1
        while lo <= hi {
            let mid = (lo + hi) / 2
            let r = links[mid].range
            if loc < r.location { hi = mid - 1 } else if loc >= NSMaxRange(r) { lo = mid + 1 } else { return links[mid] }
        }
        return nil
    }

    /// ⌘-click in the text: open the link there. Returns whether there was one.
    func clickLink(at loc: Int) -> Bool {
        guard let l = link(at: loc) else { return false }
        if l.kind == .media, syntax == .m3u8 || syntax == .dash, let u = resolve(l.raw, kind: .media) {
            inspectSegment(u, line: wc.textRuler.lineIndex(of: l.range.location))
        } else {
            open(ref: l.raw, kind: l.kind)
        }
        return true
    }

    // MARK: Cursor

    func selectionChanged() {
        guard alive else { return }
        guard let line = currentLine else { return }
        inspector.cursorLine = line
        if syntax.map({ [.webvtt, .srt, .sbv, .ass, .ttml].contains($0) }) == true, !followingPlayback {
            inspector.stageCard.show(cueAtLine: line)
        }
    }

    func lens() -> String? {
        guard alive, isStreaming || syntax == .xml, wc.textLoaded else { return nil }
        let sel = tv.selectedRange()
        guard sel.length < 2000 else { return nil }
        let ns = tv.string as NSString
        if sel.length > 8 {
            let s = ns.substring(with: sel)
            if SCTE35.looksLike(s) { return "SCTE-35: " + SCTE35(text: s).summary }
            return nil
        }
        return StreamLens.describe(ns, at: sel.location, syntax: syntax, base: doc.baseURL, links: links)
    }

    private var followingPlayback = false

    private func cueChosen(_ cue: SubCue, fromPlayback: Bool) {
        let line = fromPlayback ? cue.textLine : cue.line
        guard wc.textLoaded, let count = wc.textRuler.lineCount, line < count else { return }
        if !fromPlayback { jump(toLine: line); return }
        followingPlayback = true
        let loc = wc.textRuler.lineStart(line)
        tv.setSelectedRange(NSRange(location: loc, length: 0))
        tv.scrollRangeToVisible(NSRange(location: loc, length: 0))
        DispatchQueue.main.async { self.followingPlayback = false }
    }

    func jump(toLine l: Int) { wc.goTo(line: l + 1) }

    // MARK: Status notes

    func note(_ s: String?, for seconds: Double = 4) {
        statusNote = s
        noteWork?.cancel()
        wc.updateStatus()
        guard s != nil else { return }
        let w = DispatchWorkItem { [weak self] in self?.statusNote = nil; self?.wc.updateStatus() }
        noteWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: w)
    }

    // MARK: Opening references

    func resolve(_ ref: String, kind: StreamLink.Kind?) -> URL? {
        var r = ref
        if r.contains("[") || r.contains("%%") { r = AdAnalyzer.fillMacros(r) }
        return StreamKit.resolve(r, base: doc.baseURL)
    }

    func open(ref: String, kind k: StreamLink.Kind?) {
        let kind = k ?? links.first { $0.raw == ref }?.kind ?? StreamLink.Kind.guess(ref)
        guard let url = resolve(ref, kind: kind) else {
            note("Can't resolve “\(ref)”: the document has no base URL (save it, or open it with Stream › Open URL…)"); NSSound.beep(); return
        }
        switch kind {
        case .tracking:
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(url.absoluteString, forType: .string)
            note("Copied the beacon URL (BraceBox doesn't fire tracking beacons)")
        case .web, .image:
            NSWorkspace.shared.open(url)
        case .media where syntax == .m3u8 || syntax == .dash:
            inspectSegment(url, line: links.first { $0.raw == ref }.map { wc.textRuler.lineIndex(of: $0.range.location) })
        case .media:
            play(url: url, label: url.lastPathComponent)
        default:
            if url.isFileURL {
                guard FileManager.default.fileExists(atPath: url.path) else { note("No such file: \(url.path)"); NSSound.beep(); return }
                NSDocumentController.shared.openDocument(withContentsOf: url, display: true) { _, _, _ in }
            } else {
                Self.fetchAndOpen(url, from: wc.window, kind: kind, session: self)
            }
        }
    }

    /// Fetches a URL and opens it as a document in a new tab (text), or explains what came back.
    static func fetchAndOpen(_ url: URL, from window: NSWindow?, kind: StreamLink.Kind? = nil, session: StreamSession? = nil) {
        session?.note("Fetching \(url.host ?? "")\(url.path)…", for: 30)
        Task { @MainActor in
            do {
                let (data, info) = try await Remote.fetch(url)
                session?.note(nil)
                if Remote.isText(data) {
                    openFetched(data, info: info, in: window)
                } else if let s = session, MP4Info.looksLike([UInt8](data.prefix(16))) || TSInfo.looksLike([UInt8](data.prefix(400))) {
                    s.inspectSegment(info.finalURL, line: nil)
                } else if let ct = info.header("Content-Type"), ct.hasPrefix("video/") || ct.hasPrefix("audio/"), let s = session {
                    s.play(url: info.finalURL, label: info.finalURL.lastPathComponent)
                } else {
                    let a = NSAlert()
                    a.messageText = "\(info.finalURL.lastPathComponent): \(ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file)) of binary data"
                    a.informativeText = (info.header("Content-Type").map { "Content-Type: \($0)\n" } ?? "") + (data.count == 16 ? "A 16-byte value: probably an AES-128 key.\n" : "") + "\n" + Remote.hexDump(data)
                    a.addButton(withTitle: "OK")
                    a.addButton(withTitle: "Copy Hex")
                    if a.runModal() == .alertSecondButtonReturn {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(data.map { String(format: "%02x", $0) }.joined(), forType: .string)
                    }
                }
            } catch {
                session?.note(nil)
                let a = NSAlert()
                a.messageText = "Couldn't open \(url.lastPathComponent.isEmpty ? url.absoluteString : url.lastPathComponent)"
                var info = error.localizedDescription
                if let f = error as? Remote.Failure, let i = f.info {
                    info += "\n\n" + i.headers.prefix(12).map { "\($0.0): \($0.1)" }.joined(separator: "\n")
                }
                a.informativeText = url.absoluteString + "\n\n" + info
                a.runModal()
            }
        }
    }

    static func openFetched(_ data: Data, info: RemoteInfo, in window: NSWindow?) {
        let d = JSONDocument()
        d.loadRemote(data, url: info.finalURL, info: info)
        NSDocumentController.shared.addDocument(d)
        d.makeWindowControllers()
        guard let nwc = d.controller, let nw = nwc.window else { return }
        if let w = window, Settings.openInTabs, w.isVisible { w.addTabbedWindow(nw, ordered: .above) }
        nw.makeKeyAndOrderFront(nil)
    }

    // MARK: Playing

    func play(ref: String) {
        guard let url = resolve(ref, kind: .media) else { note("Can't resolve “\(ref)”"); NSSound.beep(); return }
        play(url: url, label: url.lastPathComponent.isEmpty ? url.absoluteString : url.lastPathComponent)
    }

    func play(url: URL, label: String) {
        if !inspectorShown { wc.setInspector(shown: true) }
        if report?.cards.contains(where: { if case .player = $0 { return true }; return false }) != true || syntax == .dash {
            // No player card in this document (subtitles: the stage plays video; DASH: none) —
            // for subtitles, attach it to the stage instead.
            if syntax.map({ [.webvtt, .srt, .sbv, .ass, .ttml].contains($0) }) == true { inspector.stageCard.attach(url); return }
        }
        var url = url
        if url.isFileURL, ["m3u8", "m3u"].contains(url.pathExtension.lowercased()) {
            let docDir = doc.baseURL?.isFileURL == true ? doc.baseURL!.deletingLastPathComponent() : nil
            let root = docDir.flatMap { url.standardizedFileURL.path.hasPrefix($0.standardizedFileURL.path + "/") ? $0 : nil } ?? url.deletingLastPathComponent()
            if let served = LocalServer.shared.url(for: url, root: root) { url = served }
        }
        inspector.playerCard.play(url, label: label)
        if let card = inspector.cards.first(where: { $0 === inspector.playerCard }) { inspector.reveal(card) }
    }

    /// ⌥⌘P: plays the document as it is now.
    /// Plays the MPD in the editor in the inline DASH player.
    func playDASH() {
        guard alive, wc.textLoaded, syntax == .dash else { return }
        let text = tv.string, base = doc.baseURL
        let label = doc.displayName ?? "manifest.mpd"
        note("Working out the segments…", for: 20)
        Task { @MainActor [weak self] in
            var plan = DASHPlan.build(text, base: base)
            await plan.resolveIndexes()
            guard let self, self.alive else { return }
            self.note(nil)
            if plan.allReps.allSatisfy({ $0.segments.isEmpty }) {
                self.note("No playable segments in this MPD" + (base == nil ? " (relative URLs need a base: save it, or open it from its URL)" : ""), for: 6)
                NSSound.beep()
                return
            }
            self.inspector.dashCard.play(plan, label: label + (plan.dynamic ? " (live)" : ""))
            self.inspector.reveal(self.inspector.dashCard)
        }
    }

    /// Live: the player wants segments past the ones it has. Refetch the MPD when it came from
    /// the web; otherwise work the text out again (the live edge has moved on with the clock).
    private var refreshingDASH = false
    func refreshLiveDASH() {
        guard alive, !refreshingDASH, wc.textLoaded else { return }
        refreshingDASH = true
        let remote = doc.remoteURL, base = doc.baseURL, text = tv.string
        Task { @MainActor [weak self] in
            var current = text
            if let remote, let (data, _) = try? await Remote.fetch(remote) { current = String(decoding: data, as: UTF8.self) }
            let plan = DASHPlan.build(current, base: remote ?? base)
            guard let self else { return }
            self.refreshingDASH = false
            guard self.alive else { return }
            self.inspector.dashCard.update(plan)
        }
    }

    func playDocument() {
        if syntax == .dash { playDASH(); return }
        switch syntax {
        case .m3u8:
            let base = doc.baseURL
            if let u = base, u.isFileURL {
                // AVFoundation plays HLS over HTTP only: serve the folder from 127.0.0.1, the
                // playlist itself as edited.
                let edited = doc.isDocumentEdited || wc.hasUnsavedText
                guard let served = LocalServer.shared.url(for: u, root: u.deletingLastPathComponent(), text: edited ? tv.string : nil) else {
                    note("Couldn't start the local preview server"); NSSound.beep(); return
                }
                play(url: served, label: u.lastPathComponent + (edited ? " (as edited)" : ""))
                return
            }
            if !doc.isDocumentEdited, let u = base, !wc.hasUnsavedText {
                play(url: u, label: (doc.remoteURL != nil ? "" : "") + u.lastPathComponent)
                return
            }
            // Edited (or never saved): write the text with every URI made absolute, play that.
            let text = absolutized(tv.string, base: base)
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("BraceBox-preview", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let f = dir.appendingPathComponent(UUID().uuidString + ".m3u8")
            do { try text.write(to: f, atomically: true, encoding: .utf8) } catch { note("Couldn't write the preview: \(error.localizedDescription)"); return }
            play(url: f, label: doc.displayName + " (as edited)")
        case .vast, .vmap:
            let rows = report?.cards.compactMap { c -> [StreamReport.Row]? in if case .table(_, _, let rows, _) = c { return rows }; return nil }.flatMap { $0 } ?? []
            let playable = rows.filter { $0.play != nil }
            let pick = playable.first { $0.cells.contains("video/mp4") } ?? playable.first
            if let p = pick?.play { play(ref: p) } else { note("No playable media file"); NSSound.beep() }
        case .webvtt, .srt, .sbv, .ass, .ttml:
            inspector.stageCard.togglePlay()
        default:
            NSSound.beep()
        }
    }

    /// The playlist with relative URIs (lines and URI="…") resolved against the base.
    func absolutized(_ text: String, base: URL?) -> String {
        guard let base else { return text }
        let ns = text as NSString
        let r = HLSAnalyzer.report(ns)
        let out = NSMutableString(string: text)
        for l in r.links.sorted(by: { $0.range.location > $1.range.location }) {
            guard let u = StreamKit.resolve(l.raw, base: base), u.absoluteString != l.raw else { continue }
            out.replaceCharacters(in: l.range, with: u.absoluteString)
        }
        return out as String
    }

    // MARK: Reload and follow

    var canReload: Bool { doc.remoteURL != nil }

    func reload(quiet: Bool = false) {
        guard alive, let url = doc.remoteURL, !fetching else { NSSound.beep(); return }
        fetching = true
        if !quiet { note("Reloading \(url.lastPathComponent)…", for: 20) }
        Task { @MainActor in
            defer { fetching = false }
            do {
                let (data, info) = try await Remote.fetch(url)
                guard alive else { return }
                let new = String(decoding: data, as: UTF8.self)
                let old = tv.string
                doc.remoteInfo = info
                if new == old {
                    if !quiet { note("No change") }
                    if inspectorShown { showReport() }
                    return
                }
                lastDelta = delta(old: old, new: new)
                lastChange = Date()
                replaceText(with: data, info: info, keepEnd: following)
                if !quiet { note("Reloaded · \(lastDelta)") }
                if following, new.contains("#EXT-X-ENDLIST") { stopFollowing(reason: "The playlist ended (#EXT-X-ENDLIST)") }
            } catch {
                guard alive else { return }
                note("Reload failed: \(error.localizedDescription)", for: 8)
                if following { lastDelta = "⚠︎ " + error.localizedDescription }
            }
        }
    }

    private func replaceText(with data: Data, info: RemoteInfo, keepEnd: Bool) {
        let oldLines = Set(tv.string.components(separatedBy: "\n"))
        let clip = wc.textScroll.contentView
        let atEnd = clip.bounds.maxY >= (tv.frame.height - 40)
        let origin = clip.bounds.origin
        let sel = tv.selectedRange()
        applyingRemote = true
        let url = doc.remoteURL ?? info.finalURL
        doc.loadRemote(data, url: url, info: info)
        wc.documentReloaded()
        doc.updateChangeCount(.changeCleared)
        applyingRemote = false
        let len = (tv.string as NSString).length
        tv.setSelectedRange(NSRange(location: min(sel.location, len), length: 0))
        if keepEnd && atEnd {
            tv.scrollToEndOfDocument(nil)
        } else {
            clip.scroll(to: origin)
            wc.textScroll.reflectScrolledClipView(clip)
        }
        // Flash the lines that are new.
        guard let lm = tv.layoutManager else { return }
        let ns = tv.string as NSString
        var flashed: [NSRange] = []
        var pos = 0
        while pos < ns.length && flashed.count < 400 {
            let lr = ns.lineRange(for: NSRange(location: pos, length: 0))
            let line = ns.substring(with: lr).trimmingCharacters(in: .newlines)
            if !line.isEmpty && !oldLines.contains(line) { flashed.append(lr) }
            pos = NSMaxRange(lr)
        }
        let color = RowRenderer.shared.theme.string.withAlphaComponent(0.22)
        for r in flashed { lm.addTemporaryAttribute(.backgroundColor, value: color, forCharacterRange: r) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
            guard let self, self.wc.document != nil else { return }
            let len = (self.tv.string as NSString).length
            for r in flashed where NSMaxRange(r) <= len { lm.removeTemporaryAttribute(.backgroundColor, forCharacterRange: r) }
        }
    }

    /// "+2 segments · media sequence 48215 → 48217".
    private func delta(old: String, new: String) -> String {
        func count(_ s: String) -> Int { s.components(separatedBy: "#EXTINF").count - 1 }
        func seq(_ s: String) -> Int? {
            guard let r = s.range(of: "#EXT-X-MEDIA-SEQUENCE:") else { return nil }
            return Int(s[r.upperBound...].prefix { $0.isNumber })
        }
        var parts: [String] = []
        if let a = seq(old), let b = seq(new), a != b { parts.append("+\(b - a) segment\(b - a == 1 ? "" : "s") (sequence \(b))") }
        else if count(new) != count(old) { parts.append("\(count(new) - count(old) >= 0 ? "+" : "")\(count(new) - count(old)) segments") }
        if parts.isEmpty { parts.append("changed") }
        return parts.joined(separator: " · ")
    }

    var canFollow: Bool {
        guard doc.remoteURL != nil else { return false }
        let s = tv.string
        if syntax == .m3u8 { return !s.contains("#EXT-X-ENDLIST") && s.contains("#EXTINF") }
        if syntax == .dash { return s.contains("type=\"dynamic\"") }
        return false
    }

    func toggleFollow() {
        if following { stopFollowing(reason: nil); return }
        guard canFollow else { NSSound.beep(); note("Follow Live needs a live playlist or dynamic MPD opened from a URL"); return }
        following = true
        lastChange = Date()
        lastDelta = "following"
        followTicker = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.inspector.setLive(self?.liveText, active: true) }
        }
        scheduleFollow()
        if !inspectorShown { wc.setInspector(shown: true) }
        showReport()
    }

    private var refreshInterval: Double {
        let s = tv.string
        if syntax == .m3u8, let r = s.range(of: "#EXT-X-TARGETDURATION:"), let t = Double(s[r.upperBound...].prefix { $0.isNumber || $0 == "." }) {
            return max(1, t / 2)   // RFC 8216: on no change, retry after half the target duration
        }
        if syntax == .dash, let r = s.range(of: "minimumUpdatePeriod=\""), let d = StreamKit.isoDuration(String(s[r.upperBound...].prefix { $0 != "\"" })) {
            return max(1, d)
        }
        return 2
    }

    private func scheduleFollow() {
        followTimer?.invalidate()
        followTimer = Timer.scheduledTimer(withTimeInterval: refreshInterval, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.following, self.wc.document != nil else { return }
                self.reload(quiet: true)
                self.scheduleFollow()
            }
        }
    }

    func stopFollowing(reason: String?) {
        following = false
        followTimer?.invalidate(); followTimer = nil
        followTicker?.invalidate(); followTicker = nil
        if let reason { note(reason, for: 6) }
        inspector.setLive(nil, active: false)
    }

    private var liveText: String? {
        guard following else { return nil }
        let ago = lastChange.map { Int(Date().timeIntervalSince($0)) } ?? 0
        return String(format: "Following live · refresh every %g s · last change %d s ago · %@", refreshInterval, ago, lastDelta)
    }

    // MARK: Segment inspector and rendition alignment

    /// Fetches the segment and shows what's in it, checked against what the document says about
    /// it on `line` (its EXTINF, byte range, init segment, CODECS and key IDs).
    func inspectSegment(_ url: URL, line: Int?) {
        guard alive else { return }
        var ctx = SegmentContext()
        if let line, wc.textLoaded {
            ctx = SegmentContext.from(tv.string as NSString, syntax: syntax, line: line, segmentURL: url, base: doc.baseURL, links: links)
        }
        runSegment(url, ctx)
    }

    /// The segment link on the cursor's line (or the cursor's link).
    var segmentAtCursor: (url: URL, line: Int)? {
        guard alive, wc.textLoaded, syntax == .m3u8 || syntax == .dash else { return nil }
        let loc = tv.selectedRange().location
        let line = wc.textRuler.lineIndex(of: loc)
        let candidates = links.filter { $0.kind == .media }
        let l = link(at: loc).flatMap { $0.kind == .media ? $0 : nil } ?? candidates.first { wc.textRuler.lineIndex(of: $0.range.location) == line }
        guard let l, let u = resolve(l.raw, kind: .media) else { return nil }
        return (u, wc.textRuler.lineIndex(of: l.range.location))
    }

    func inspectSegmentAtCursor() {
        guard let s = segmentAtCursor else { NSSound.beep(); note("Put the cursor on a segment (or init segment) line"); return }
        inspectSegment(s.url, line: s.line)
    }

    private func runSegment(_ url: URL, _ ctx: SegmentContext) {
        note("Inspecting \(url.lastPathComponent)…", for: 30)
        if !inspectorShown { wc.setInspector(shown: true) }
        Task { @MainActor [weak self] in
            let res = await SegmentProbe.run(url, context: ctx)
            guard let self, self.alive else { return }
            self.note(nil)
            self.inspector.showTool("Segment inspector", report: res.report, buttons: [
                ("Re-fetch", .custom { [weak self] in self?.runSegment(url, ctx) }),
                ("Open as Text", .custom { [weak self] in self?.wc.openInNewTab(res.dump, syntax: nil) }),
                ("Copy URL", .copy(url.isFileURL ? url.path : url.absoluteString)),
            ])
        }
    }

    var isMasterPlaylist: Bool { alive && syntax == .m3u8 && wc.textLoaded && (tv.string.contains("#EXT-X-STREAM-INF") || tv.string.contains("#EXT-X-MEDIA:")) }
    var canCheckAlignment: Bool { isMasterPlaylist || (alive && syntax == .dash && wc.textLoaded) }

    /// Fetches every variant and rendition and checks their segments line up.
    func checkAlignment() {
        guard canCheckAlignment else { NSSound.beep(); note("Rendition alignment needs an HLS master playlist or a DASH MPD"); return }
        let text = tv.string
        let base = doc.baseURL
        note("Fetching every rendition…", for: 60)
        if !inspectorShown { wc.setInspector(shown: true) }
        Task { @MainActor [weak self] in
            let r = await RenditionAlignment.run(text, base: base)
            guard let self, self.alive else { return }
            self.note(nil)
            let name = self.doc.displayName ?? "manifest"
            self.inspector.showTool("Rendition alignment", report: r, buttons: [
                ("Check Again", .custom { [weak self] in self?.checkAlignment() }),
                ("Open as Text", .custom { [weak self] in self?.wc.openInNewTab(CLI.describe(r, name: name), syntax: nil) }),
            ])
        }
    }

    func validate(_ item: NSMenuItem) -> Bool {
        guard alive else { return false }
        switch item.action {
        case #selector(DocWindowController.reloadRemote(_:)): return canReload
        case #selector(DocWindowController.toggleFollowLive(_:)):
            item.state = following ? .on : .off
            return following || canFollow
        case #selector(DocWindowController.openLinkAtCursor(_:)): return wc.textLoaded && link(at: tv.selectedRange().location) != nil
        case #selector(DocWindowController.playStreamDocument(_:)): return isStreaming
        case #selector(DocWindowController.inspectSegmentAtCursor(_:)): return segmentAtCursor != nil
        case #selector(DocWindowController.checkRenditionAlignment(_:)): return canCheckAlignment
        default: return true
        }
    }

    func close() {
        work?.cancel()
        noteWork?.cancel()
        previewWork?.cancel()
        NotificationCenter.default.removeObserver(self)
        stopFollowing(reason: nil)
        inspector.playerIfMade?.stop()
        inspector.stageIfMade?.detachVideo()
        if inspector.cards.contains(where: { $0 is DASHPlayerCard }) { inspector.dashCard.stop() }
    }
}
