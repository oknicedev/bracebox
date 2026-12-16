import AppKit
import AVKit

/// The preview player: plays the playlist being edited (edits included), a variant, an audio
/// rendition or an ad's media file, and shows what the player is really doing: the variant it
/// chose, indicated vs. observed bitrate, buffer, stalls and the errors from its error log.
final class PlayerCard: InspectorCard, AVPlayerItemLegibleOutputPushDelegate {
    let playerView = AVPlayerView()
    /// Subtitles and closed captions the playlist offers (AVFoundation renders them).
    let subsPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private var legibleGroup: AVMediaSelectionGroup?
    private var legibleOutput: AVPlayerItemLegibleOutput?
    /// What the selected subtitle or caption track shows now.
    private(set) var currentCue = ""
    var selectedSubtitle: String? { subsPopup.indexOfSelectedItem > 0 ? subsPopup.titleOfSelectedItem : nil }
    let statsLabel = NSTextField(wrappingLabelWithString: "")
    let playButton = NSButton(title: "Play", target: nil, action: nil)
    let stopButton = NSButton(title: "Stop", target: nil, action: nil)
    private(set) var player: AVPlayer?
    private var statsTimer: Timer?
    private var itemObservation: NSKeyValueObservation?
    var sourceLabel = "Nothing playing"
    var hint = ""
    /// Plays the document itself (set by the session).
    var onPlayDocument: (() -> Void)?
    /// The variant playlist the player is on (from its access log), for the ladder's ▶ mark.
    var onVariant: ((String?) -> Void)?
    var canPlayDocument = true { didSet { playButton.isEnabled = canPlayDocument } }
    private var lastVariant: String?

    init() {
        super.init(title: "Preview")
        playerView.controlsStyle = .inline
        playerView.showsFullScreenToggleButton = true
        playerView.wantsLayer = true
        playerView.layer?.cornerRadius = 6
        playerView.layer?.masksToBounds = true
        playerView.layer?.backgroundColor = NSColor.black.cgColor
        statsLabel.font = IC.digits(10.5)
        statsLabel.textColor = IC.dim
        statsLabel.isSelectable = true
        statsLabel.maximumNumberOfLines = 0
        for b in [playButton, stopButton] { b.controlSize = .small; b.bezelStyle = .rounded; b.target = self }
        playButton.action = #selector(playDocument)
        playButton.image = NSImage(systemSymbolName: "play.fill", accessibilityDescription: nil)
        playButton.imagePosition = .imageLeading
        playButton.toolTip = "Play the text as it is now, edits included (⌥⌘P)"
        stopButton.action = #selector(stop)
        subsPopup.controlSize = .small
        subsPopup.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        subsPopup.target = self
        subsPopup.action = #selector(pickSubtitle)
        subsPopup.toolTip = "Subtitles and closed captions in the playlist"
        subsPopup.isHidden = true
        for v in [playerView, statsLabel, playButton, stopButton, subsPopup] as [NSView] { addSubview(v) }
    }
    required init?(coder: NSCoder) { fatalError() }

    private var statsHeight: CGFloat = 0

    override func render(_ width: CGFloat, drawing: Bool) -> CGFloat {
        var y: CGFloat = 10
        drawTitle(&y, width, drawing: drawing, trailing: player == nil ? nil : "playing")
        let w = width - 2 * Self.pad
        y += w * 9 / 16 + 8
        y += text(str(sourceLabel, IC.font(11.5, .medium), IC.fg), x: Self.pad, y: y, width: w - 130 - (subsPopup.isHidden ? 0 : subsPopup.frame.width + 6), drawing: drawing, maxLines: 2)
        y += 4
        statsLabel.preferredMaxLayoutWidth = w
        let s = statsLabel.stringValue.isEmpty ? hint : statsLabel.stringValue
        statsHeight = s.isEmpty ? 0 : ceil((s as NSString).boundingRect(with: NSSize(width: w, height: 1000), options: [.usesLineFragmentOrigin], attributes: [.font: statsLabel.font!]).height) + 4
        return y + statsHeight + 10
    }

    override func layoutContent() {
        let w = bounds.width - 2 * Self.pad
        playerView.frame = NSRect(x: Self.pad, y: 30, width: w, height: w * 9 / 16)
        let by = playerView.frame.maxY + 6
        stopButton.sizeToFit(); playButton.sizeToFit()
        stopButton.frame.origin = NSPoint(x: bounds.width - Self.pad - stopButton.frame.width, y: by)
        playButton.frame.origin = NSPoint(x: stopButton.frame.minX - playButton.frame.width - 4, y: by)
        subsPopup.sizeToFit()
        let pw = min(subsPopup.frame.width, max(80, playButton.frame.minX - Self.pad - 8 - 120))
        subsPopup.frame = NSRect(x: playButton.frame.minX - pw - 6, y: by - 1, width: pw, height: subsPopup.frame.height)
        stopButton.isEnabled = player != nil
        let sy = bounds.height - 10 - statsHeight
        statsLabel.frame = NSRect(x: Self.pad, y: sy, width: w, height: statsHeight)
        if statsLabel.stringValue.isEmpty { statsLabel.placeholderString = hint }
    }

    @objc func playDocument() { onPlayDocument?() }

    func play(_ url: URL, label: String) {
        stop()
        let item = AVPlayerItem(url: url)
        let p = AVPlayer(playerItem: item)
        player = p
        playerView.player = p
        sourceLabel = label
        itemObservation = item.observe(\.status) { [weak self] it, _ in
            DispatchQueue.main.async {
                if it.status == .failed { self?.updateStats() }
                if it.status == .readyToPlay { self?.loadSubtitles(it) }
            }
        }
        let out = AVPlayerItemLegibleOutput()
        out.setDelegate(self, queue: .main)
        item.add(out)
        legibleOutput = out
        p.play()
        statsTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.updateStats() }
        updateStats()
        inspector?.relayout()
    }

    private func loadSubtitles(_ item: AVPlayerItem) {
        Task { @MainActor [weak self] in
            guard let group = try? await item.asset.loadMediaSelectionGroup(for: .legible), let self, self.player?.currentItem === item else { return }
            self.legibleGroup = group
            self.subsPopup.removeAllItems()
            self.subsPopup.addItem(withTitle: "Subtitles off")
            for o in group.options {
                var name = o.displayName
                if o.mediaType == .closedCaption { name += " · CEA-608" }
                if o.hasMediaCharacteristic(.containsOnlyForcedSubtitles) { name += " · forced" }
                if o.hasMediaCharacteristic(.describesMusicAndSoundForAccessibility) && o.mediaType != .closedCaption { name += " · SDH" }
                self.subsPopup.addItem(withTitle: name)
            }
            if let sel = item.currentMediaSelection.selectedMediaOption(in: group), let i = group.options.firstIndex(of: sel) { self.subsPopup.selectItem(at: i + 1) }
            else { self.subsPopup.selectItem(at: 0) }
            self.subsPopup.isHidden = group.options.isEmpty
            self.needsLayout = true
            self.inspector?.relayout()
        }
    }

    @objc func pickSubtitle() {
        guard let item = player?.currentItem, let group = legibleGroup else { return }
        let i = subsPopup.indexOfSelectedItem
        item.select(i > 0 && i - 1 < group.options.count ? group.options[i - 1] : nil, in: group)
        currentCue = ""
        updateStats()
    }

    /// Shows the first subtitle or caption option whose name contains `match` ("" turns them off).
    func selectSubtitle(_ match: String) {
        guard subsPopup.numberOfItems > 1 else { return }
        let i = match.isEmpty ? 0 : (1..<subsPopup.numberOfItems).first { subsPopup.item(at: $0)?.title.localizedCaseInsensitiveContains(match) == true } ?? 0
        subsPopup.selectItem(at: i)
        pickSubtitle()
    }

    func legibleOutput(_ output: AVPlayerItemLegibleOutput, didOutputAttributedStrings strings: [NSAttributedString], nativeSampleBuffers: [Any], forItemTime itemTime: CMTime) {
        currentCue = strings.map(\.string).joined(separator: " | ")
    }

    @objc func stop() {
        statsTimer?.invalidate(); statsTimer = nil
        itemObservation = nil
        if let o = legibleOutput { player?.currentItem?.remove(o) }
        legibleOutput = nil; legibleGroup = nil; currentCue = ""
        subsPopup.isHidden = true
        subsPopup.removeAllItems()
        player?.pause()
        player = nil
        playerView.player = nil
        statsLabel.stringValue = ""
        sourceLabel = "Nothing playing"
        if lastVariant != nil { lastVariant = nil; onVariant?(nil) }
        inspector?.relayout()
    }

    private func updateStats() {
        guard let p = player, let item = p.currentItem else { return }
        var lines: [String] = []
        if item.status == .failed, let e = item.error as NSError? {
            let under = (e.userInfo[NSUnderlyingErrorKey] as? NSError).map { " (\($0.domain) \($0.code))" } ?? ""
            lines.append("✗ \(e.localizedDescription)\(under)")
            if let r = e.localizedFailureReason { lines.append(r) }
        }
        let size = item.presentationSize
        let buffered = item.loadedTimeRanges.map(\.timeRangeValue).first { $0.containsTime(item.currentTime()) }.map { CMTimeGetSeconds(CMTimeRangeGetEnd($0)) - CMTimeGetSeconds(item.currentTime()) } ?? 0
        var head = [String]()
        if size.width > 0 { head.append("\(Int(size.width))×\(Int(size.height))") }
        head.append(String(format: "%@ / %@", StreamKit.clock(max(0, item.currentTime().seconds), short: true, ms: false),
                           item.duration.isIndefinite ? "live" : StreamKit.clock(max(0, item.duration.seconds.isNaN ? 0 : item.duration.seconds), short: true, ms: false)))
        head.append(String(format: "buffer %.1f s", buffered))
        lines.append(head.joined(separator: "  ·  "))
        if let ev = item.accessLog()?.events.last {
            var s: [String] = []
            if ev.indicatedBitrate > 0 { s.append("variant " + StreamKit.bitrate(ev.indicatedBitrate)) }
            if ev.observedBitrate > 0 { s.append("network " + StreamKit.bitrate(ev.observedBitrate)) }
            s.append("\(ev.numberOfStalls) stall\(ev.numberOfStalls == 1 ? "" : "s")")
            if ev.numberOfDroppedVideoFrames > 0 { s.append("\(ev.numberOfDroppedVideoFrames) dropped frames") }
            if let count = item.accessLog()?.events.count, count > 1 { s.append("\(count - 1) switch\(count == 2 ? "" : "es")") }
            lines.append(s.joined(separator: "  ·  "))
            if let uri = ev.uri {
                if uri != lastVariant { lastVariant = uri; onVariant?(uri) }
                lines.append("on " + uri)
            }
            if let server = ev.serverAddress { lines.append("server " + server) }
        }
        if let name = selectedSubtitle {
            lines.append("subtitles " + name + (currentCue.isEmpty ? "" : " · “" + currentCue.replacingOccurrences(of: "\n", with: " / ") + "”"))
        }
        if let errs = item.errorLog()?.events, !errs.isEmpty {
            for e in errs.suffix(3) {
                lines.append("⚠︎ \(e.errorStatusCode) \(e.errorDomain)" + (e.errorComment.map { ": \($0)" } ?? "") + (e.uri.map { " — \($0)" } ?? ""))
            }
        }
        let text = lines.joined(separator: "\n")
        if text != statsLabel.stringValue {
            statsLabel.stringValue = text
            statsLabel.textColor = item.status == .failed ? IC.bad : IC.dim
            inspector?.relayout()
        }
    }
}

/// Flipped container for the cards.
final class InspectorContent: NSView { override var isFlipped: Bool { true } }

/// The Stream Inspector: a panel beside the editor that explains the manifest, ad response or
/// subtitles being edited, live, as you type: headline and badges, problems (click to jump),
/// cards for everything the analyzers found, a player and a caption stage. The cursor and the
/// inspector follow each other.
final class StreamInspector: NSView {
    let scroll = NSScrollView()
    let content = InspectorContent()
    private let bg = TintView(color: .clear)
    private(set) var cards: [InspectorCard] = []
    /// The HLS player, the caption stage and the thumbnails: each made when a document first needs
    /// it (a system video player takes a few MB, whether it plays or not).
    private(set) var playerIfMade: PlayerCard?
    var playerCard: PlayerCard { playerIfMade ?? made(PlayerCard()) { playerIfMade = $0; onMakePlayer?($0) } }
    private(set) var stageIfMade: CaptionStageCard?
    var stageCard: CaptionStageCard { stageIfMade ?? made(CaptionStageCard()) { stageIfMade = $0; onMakeStage?($0) } }
    private(set) var thumbsIfMade: ThumbnailsCard?
    /// Kept while the document is re-analysed, so decoding isn't redone.
    var thumbsCard: ThumbnailsCard { thumbsIfMade ?? made(ThumbnailsCard()) { thumbsIfMade = $0 } }
    var onMakePlayer: ((PlayerCard) -> Void)?
    var onMakeStage: ((CaptionStageCard) -> Void)?

    private func made<C: InspectorCard>(_ c: C, _ keep: (C) -> Void) -> C {
        c.inspector = self
        keep(c)
        return c
    }

    /// The inline DASH player (a web view), made the first time a DASH manifest is shown.
    private var dashCardIfMade: DASHPlayerCard?
    var dashCard: DASHPlayerCard {
        if let d = dashCardIfMade { return d }
        let d = DASHPlayerCard()
        d.inspector = self
        dashCardIfMade = d
        return d
    }
    private var header: HeaderCard?
    private let empty = NSStackView()
    var cursorLine: Int? { didSet { if cursorLine != oldValue { (toolCards + cards).forEach { $0.needsDisplay = true } } } }
    private(set) var report: StreamReport?

    /// The preview of an SVG or markdown document, in place of the cards. Made when first needed.
    private(set) var preview: PreviewPane?
    private var previewing = false
    var showsPreview: Bool { preview?.isHidden == false && superview != nil }

    var onJump: ((Int) -> Void)?
    var onOpen: ((String) -> Void)?
    var onPlay: ((String) -> Void)?
    var onCopy: ((String) -> Void)?
    var resolve: ((String) -> String?)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        bg.frame = bounds
        bg.autoresizingMask = [.width, .height]
        addSubview(bg)
        scroll.frame = bounds
        scroll.autoresizingMask = [.width, .height]
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.documentView = content
        scroll.contentView.postsFrameChangedNotifications = true
        addSubview(scroll)
        NotificationCenter.default.addObserver(self, selector: #selector(clipResized), name: NSView.frameDidChangeNotification, object: scroll.contentView)
        buildEmpty()
        applyTheme()
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { NotificationCenter.default.removeObserver(self) }

    @objc private func clipResized() { relayout() }

    /// The cards start below the (transparent) toolbar and scroll under it, as the editor does.
    override func layout() {
        super.layout()
        let top = safeAreaInsets.top
        if abs(scroll.contentInsets.top - top) > 0.5 {
            scroll.automaticallyAdjustsContentInsets = false
            let atTop = scroll.contentView.bounds.minY <= -scroll.contentInsets.top + 0.5
            scroll.contentInsets = NSEdgeInsets(top: top, left: 0, bottom: 0, right: 0)
            if atTop {
                scroll.contentView.scroll(to: NSPoint(x: 0, y: -top))
                scroll.reflectScrolledClipView(scroll.contentView)
            }
        }
    }

    func applyTheme() {
        let t = RowRenderer.shared.theme
        bg.color = t.isTranslucent ? .clear : t.background
        appearance = t.appearance.flatMap(NSAppearance.init(named:))
        (toolCards + cards).forEach { $0.needsDisplay = true }
        stageIfMade?.refresh()
        preview?.applyTheme()
    }

    private func buildEmpty() {
        let title = NSTextField(labelWithString: "Stream Inspector")
        title.font = IC.font(15, .bold)
        let body = NSTextField(wrappingLabelWithString: "Open an HLS playlist, a DASH manifest, a VAST or VMAP response, or subtitles (WebVTT, SRT, SBV, ASS, TTML) to see it explained, checked and previewed here.\n\nStream › Open URL… (⇧⌘O) fetches one from the web; Stream › New from Template starts one.\n\nSVG images and markdown documents are previewed here as you type.")
        body.font = IC.font(12)
        body.textColor = .secondaryLabelColor
        empty.orientation = .vertical
        empty.alignment = .leading
        empty.spacing = 8
        empty.addArrangedSubview(title)
        empty.addArrangedSubview(body)
        empty.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
    }

    func showPreview(_ kind: PreviewPane.Kind, text: String, base: URL?) -> PreviewPane {
        let p = preview ?? PreviewPane(frame: bounds)
        if preview == nil {
            p.autoresizingMask = [.width, .height]
            addSubview(p)
            preview = p
        }
        p.frame = bounds
        previewing = true
        syncPreview()
        p.show(kind, text: text, base: base)
        return p
    }

    func hidePreview() {
        guard previewing else { return }
        previewing = false
        preview?.sleep()
        syncPreview()
    }

    /// Something here plays, so the window has to stay as it is.
    var isPlaying: Bool { playerIfMade?.player != nil || stageIfMade?.playing == true || dashCardIfMade?.playing == true }

    /// A tool's result is shown over the preview until it's dismissed.
    private func syncPreview() {
        preview?.isHidden = !previewing || !toolCards.isEmpty
        scroll.isHidden = preview?.isHidden == false
    }

    /// Shows a report (nil: the empty state). `extra` cards (the HTTP response) go after the problems.
    func show(_ report: StreamReport?, extra: [InspectorCard], live: String?, liveActive: Bool) {
        self.report = report
        for c in cards where c !== playerIfMade && c !== stageIfMade && c !== dashCardIfMade && c !== thumbsIfMade { c.removeFromSuperview() }
        cards = []
        empty.removeFromSuperview()
        guard let r = report else {
            playerIfMade?.removeFromSuperview()
            stageIfMade?.removeFromSuperview()
            if let d = dashCardIfMade, d.superview != nil { d.stop(); d.removeFromSuperview() }
            thumbsIfMade?.removeFromSuperview()
            if toolCards.isEmpty { content.addSubview(empty) }
            relayout()
            return
        }
        let h = HeaderCard(report: r)
        h.live = live
        h.liveActive = liveActive
        header = h
        cards.append(h)
        cards.append(ProblemsCard(problems: r.problems))
        var placedExtra = false
        for card in r.cards {
            switch card {
            case .player:
                playerCard.canPlayDocument = r.playable
                cards.append(playerCard)
            case .stage:
                stageCard.cues = r.cues ?? []
                cards.append(stageCard)
            default:
                if let c = makeCard(card) { cards.append(c) }
            }
            if !placedExtra, case .facts = card { cards += extra; placedExtra = true }
        }
        if !placedExtra { cards += extra }
        if !r.cards.contains(where: { if case .player = $0 { return true }; return false }) { playerIfMade?.removeFromSuperview() }
        if !r.cards.contains(where: { if case .stage = $0 { return true }; return false }) { stageIfMade?.removeFromSuperview() }
        if let d = dashCardIfMade, !cards.contains(where: { $0 === d }), d.superview != nil { d.stop(); d.removeFromSuperview() }
        if !cards.contains(where: { $0 === thumbsIfMade }) { thumbsIfMade?.removeFromSuperview() }
        for c in cards {
            c.inspector = self
            if c.superview !== content { content.addSubview(c) }
        }
        relayout()
    }

    /// A card for a report card (not the shared player and stage).
    func makeCard(_ card: StreamReport.Card) -> InspectorCard? {
        switch card {
        case .player, .stage: return nil
        case .facts(let t, let f): return FactsCard(title: t, facts: f)
        case .table(let t, let cols, let rows, let note): return TableCard(title: t, columns: cols, rows: rows, note: note)
        case .ladder(let t, let rungs):
            let l = LadderCard(title: t, rungs: rungs)
            l.resolve = resolve
            l.playingURI = playingVariant
            return l
        case .segments(let t, let s, let target): return SegmentsCard(title: t, segments: s, target: target)
        case .breaks(let t, let total, let b): return BreaksCard(title: t, total: total, breaks: b)
        case .tracking(let t, let d, let e): return TrackingCard(title: t, duration: d, events: e)
        case .scte(let t, let items): return SCTECard(title: t, items: items)
        case .note(let t, let b): return NoteCard(title: t, body: b)
        case .lanes(let t, let lanes, let focus): return LanesCard(title: t, lanes: lanes, focus: focus)
        }
    }

    // MARK: Pinned tool results

    /// Cards of a tool's result (segment inspector, alignment check), shown above the document's
    /// own and kept while it's re-analysed, until dismissed or replaced.
    private(set) var toolCards: [InspectorCard] = []
    private(set) var toolKind: String?

    func showTool(_ kind: String, report r: StreamReport, buttons: [(title: String, action: InspectorAction)]) {
        clearTool(relayout: false)
        let h = ToolHeaderCard(kind: kind, report: r)
        h.buttons = buttons
        h.onClose = { [weak self] in self?.clearTool() }
        toolKind = kind
        toolCards = [h]
        toolCards.append(ProblemsCard(problems: r.problems))
        toolCards += r.cards.compactMap(makeCard)
        empty.removeFromSuperview()
        syncPreview()
        for c in toolCards {
            c.inspector = self
            content.addSubview(c)
        }
        relayout()
        content.scroll(NSPoint(x: 0, y: -scroll.contentInsets.top))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    func clearTool(relayout again: Bool = true) {
        toolCards.forEach { $0.removeFromSuperview() }
        toolCards = []
        toolKind = nil
        if again { syncPreview() }
        if report == nil && again { content.addSubview(empty) }
        if again { relayout() }
    }

    func setLive(_ text: String?, active: Bool) {
        guard let h = header else { return }
        h.live = text
        h.liveActive = active
        relayout()
    }

    var playingVariant: String? {
        didSet { for case let l as LadderCard in cards { l.playingURI = playingVariant; l.needsDisplay = true } }
    }

    func relayout() {
        let w = scroll.contentView.bounds.width
        guard w > 50 else { return }
        if empty.superview != nil && toolCards.isEmpty {
            let s = empty.fittingSize
            empty.frame = NSRect(x: 0, y: 0, width: w, height: max(s.height, 200))
            empty.arrangedSubviews.compactMap { $0 as? NSTextField }.forEach { $0.preferredMaxLayoutWidth = w - 32 }
            content.frame = NSRect(x: 0, y: 0, width: w, height: max(scroll.contentView.bounds.height, empty.fittingSize.height))
            return
        }
        var y: CGFloat = 10
        let cw = w - 20
        for c in toolCards + cards {
            let h = c.height(for: cw)
            c.frame = NSRect(x: 10, y: y, width: cw, height: h)
            c.needsLayout = true
            c.needsDisplay = true
            y += h + (c is HeaderCard ? 6 : c === toolCards.last ? 18 : 10)
        }
        content.frame = NSRect(x: 0, y: 0, width: w, height: max(y, scroll.contentView.bounds.height - scroll.contentInsets.top))
    }

    func perform(_ action: InspectorAction, from card: InspectorCard) {
        switch action {
        case .jump(let l): onJump?(l)
        case .open(let ref): onOpen?(ref)
        case .play(let ref): onPlay?(ref)
        case .copy(let s): onCopy?(s)
        case .custom(let f): f()
        case .toggle(let k):
            if let p = card as? ProblemsCard { p.expanded.toggle() }
            else if let t = card as? TableCard { t.expanded.toggle() }
            else if let s = card as? SCTECard { if s.open.contains(k) { s.open.remove(k) } else { s.open.insert(k) } }
            relayout()
        }
    }

    /// Scrolls the card for the cursor's line into view (used after jumping from the text).
    func reveal(_ card: InspectorCard) {
        content.scrollToVisible(card.frame)
    }
}

/// The HTTP response of a fetched document, with CDN and CORS hints.
func httpCard(_ info: RemoteInfo, liveAge: Double? = nil) -> InspectorCard {
    var facts: [StreamReport.Fact] = [
        .init(label: "Status", value: info.statusText),
        .init(label: "Fetched", value: String(format: "%@ · %.0f ms", ByteCountFormatter.string(fromByteCount: Int64(info.bytes), countStyle: .file), info.milliseconds)),
    ]
    if info.redirected { facts.append(.init(label: "Redirected to", value: info.finalURL.absoluteString)) }
    for h in ["Content-Type", "Cache-Control", "Age", "Expires", "Last-Modified", "ETag", "Server", "Via", "X-Cache", "CF-Cache-Status", "X-Served-By", "X-Amz-Cf-Pop", "Content-Encoding", "Access-Control-Allow-Origin"] {
        if let v = info.header(h) { facts.append(.init(label: h, value: v)) }
    }
    if info.header("Access-Control-Allow-Origin") == nil, info.status < 400 {
        facts.append(.init(label: "CORS", value: "⚠︎ No Access-Control-Allow-Origin: browser players on another origin can't load this"))
    }
    if let cc = info.header("Cache-Control"), cc.contains("max-age"), let ma = cc.components(separatedBy: "max-age=").last.flatMap({ Int($0.prefix { $0.isNumber }) }) {
        facts.append(.init(label: "Cached for", value: "\(ma) s" + (ma > 10 && liveAge != nil ? " ⚠︎ long for a live playlist" : "")))
    }
    let card = FactsCard(title: "HTTP response", facts: facts)
    return card
}
