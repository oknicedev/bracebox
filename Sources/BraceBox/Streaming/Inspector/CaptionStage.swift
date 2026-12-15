import AppKit
import AVFoundation

/// Turns cue text into what a player shows: italics, bold, underline, WebVTT classes and
/// colours, `<font color>`, ASS `{\i1}` overrides, `\N` line breaks; speaker names come back apart.
enum CueRenderer {
    static let colors: [String: NSColor] = [
        "white": .white, "lime": NSColor(srgbRed: 0, green: 1, blue: 0, alpha: 1), "cyan": .cyan, "red": .red,
        "yellow": .yellow, "magenta": .magenta, "blue": NSColor(srgbRed: 0.3, green: 0.5, blue: 1, alpha: 1), "black": .black,
    ]

    static func attributed(_ raw: String, fontSize: CGFloat, align: NSTextAlignment) -> (NSAttributedString, String?) {
        var text = raw.replacingOccurrences(of: "\\N", with: "\n").replacingOccurrences(of: "\\n", with: "\n").replacingOccurrences(of: "\\h", with: "\u{00A0}")
        text = text.replacingOccurrences(of: "{\\i1}", with: "<i>").replacingOccurrences(of: "{\\i0}", with: "</i>")
        text = text.replacingOccurrences(of: "{\\b1}", with: "<b>").replacingOccurrences(of: "{\\b0}", with: "</b>")
        text = text.replacingOccurrences(of: "{\\u1}", with: "<u>").replacingOccurrences(of: "{\\u0}", with: "</u>")
        text = text.replacingOccurrences(of: "\\{[^}]*\\}", with: "", options: .regularExpression)
        let out = NSMutableAttributedString()
        var italic = 0, bold = 0, underline = 0
        var colorStack: [NSColor] = []
        var speaker: String?
        let para = NSMutableParagraphStyle()
        para.alignment = align
        para.lineBreakMode = .byWordWrapping
        func font() -> NSFont {
            var f = NSFont.systemFont(ofSize: fontSize, weight: bold > 0 ? .bold : .medium)
            if italic > 0 { f = NSFontManager.shared.convert(f, toHaveTrait: .italicFontMask) }
            return f
        }
        func append(_ s: String) {
            guard !s.isEmpty else { return }
            var a: [NSAttributedString.Key: Any] = [.font: font(), .foregroundColor: colorStack.last ?? NSColor.white, .paragraphStyle: para]
            if underline > 0 { a[.underlineStyle] = NSUnderlineStyle.single.rawValue }
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.9)
            shadow.shadowBlurRadius = fontSize * 0.12
            shadow.shadowOffset = NSSize(width: 0, height: -fontSize * 0.04)
            a[.shadow] = shadow
            out.append(NSAttributedString(string: MiniXML.decode(s), attributes: a))
        }
        var i = text.startIndex
        var buf = ""
        while i < text.endIndex {
            let c = text[i]
            if c == "<", let close = text[i...].firstIndex(of: ">") {
                append(buf); buf = ""
                let tag = String(text[text.index(after: i)..<close])
                let closing = tag.hasPrefix("/")
                let name = (closing ? String(tag.dropFirst()) : tag).split(whereSeparator: { $0 == " " || $0 == "." }).first.map { $0.lowercased() } ?? ""
                switch name {
                case "i": italic += closing ? -1 : 1
                case "b": bold += closing ? -1 : 1
                case "u": underline += closing ? -1 : 1
                case "v": if !closing { speaker = String(tag.dropFirst(1)).trimmingCharacters(in: .whitespaces).components(separatedBy: ".").last?.trimmingCharacters(in: .whitespaces) }
                case "c":
                    if closing { _ = colorStack.popLast() } else {
                        let classes = tag.split(separator: ".").dropFirst().map(String.init)
                        colorStack.append(classes.compactMap { colors[$0] }.first ?? colorStack.last ?? .white)
                    }
                case "font":
                    if closing { _ = colorStack.popLast() } else if let r = tag.range(of: "color=\"") ?? tag.range(of: "color=") {
                        let v = tag[r.upperBound...].prefix { $0 != "\"" && $0 != " " }
                        colorStack.append(hexColor(String(v)) ?? colors[v.lowercased()] ?? .white)
                    } else { colorStack.append(colorStack.last ?? .white) }
                default: break
                }
                i = text.index(after: close)
                continue
            }
            buf.append(c)
            i = text.index(after: i)
        }
        append(buf)
        return (out, speaker)
    }

    static func hexColor(_ s: String) -> NSColor? {
        var h = s.trimmingCharacters(in: CharacterSet(charactersIn: "#\" "))
        if h.count == 3 { h = h.map { "\($0)\($0)" }.joined() }
        guard h.count == 6, let v = UInt32(h, radix: 16) else { return nil }
        return Theme.c(v)
    }
}

/// The 16:9 screen: video (if one is attached) with the cues on screen at the current time drawn
/// over it, where and how a player would put them, inside title-safe guides.
final class CueOverlay: NSView {
    var cues: [SubCue] = []
    var active: [SubCue] = []
    var time: Double = 0
    var hasVideo = false
    var limits = SubtitleAnalyzer.limits
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        let b = bounds
        if !hasVideo {
            NSGradient(starting: NSColor(white: 0.13, alpha: 1), ending: NSColor(white: 0.05, alpha: 1))?.draw(in: b, angle: 90)
            let a: [NSAttributedString.Key: Any] = [.font: IC.font(10, .medium), .foregroundColor: NSColor.white.withAlphaComponent(0.18)]
            let s = "drop a video here, or click Video…" as NSString
            let sz = s.size(withAttributes: a)
            s.draw(at: NSPoint(x: b.midX - sz.width / 2, y: b.midY - sz.height / 2), withAttributes: a)
        }
        // Title-safe (90%) and action-safe (93%) guides.
        let safe = b.insetBy(dx: b.width * 0.05, dy: b.height * 0.05)
        let g = NSBezierPath(rect: safe)
        g.setLineDash([2, 3], count: 2, phase: 0)
        g.lineWidth = 0.5
        NSColor.white.withAlphaComponent(0.18).setStroke()
        g.stroke()
        // HUD.
        let hud: [NSAttributedString.Key: Any] = [.font: IC.digits(10, .semibold), .foregroundColor: NSColor.white.withAlphaComponent(0.75)]
        (StreamKit.clock(time) as NSString).draw(at: NSPoint(x: 8, y: 6), withAttributes: hud)
        if let c = active.first {
            let chars = Double(c.plain.replacingOccurrences(of: "\n", with: "").count)
            let cps = c.duration > 0 ? chars / c.duration : 0
            let info = String(format: "cue %d · %.1f cps", c.index, cps) as NSString
            var a = hud
            a[.foregroundColor] = cps > limits.maxCPS ? NSColor.systemOrange : NSColor.white.withAlphaComponent(0.75)
            let w = info.size(withAttributes: a).width
            info.draw(at: NSPoint(x: b.maxX - 8 - w, y: 6), withAttributes: a)
        }
        // Cues: later ones stack above earlier ones in the same place.
        var bottomStack = safe.maxY, topStack = safe.minY
        let fontSize = max(9, b.height * 0.052)
        for c in active {
            let (place, align) = placement(c, in: safe)
            let (text, speaker) = CueRenderer.attributed(c.text, fontSize: fontSize, align: align)
            let maxW = place.width
            let size = text.boundingRect(with: NSSize(width: maxW, height: 10_000), options: [.usesLineFragmentOrigin]).size
            let w = min(maxW, ceil(size.width) + fontSize * 0.6), h = ceil(size.height) + fontSize * 0.25
            var x: CGFloat
            switch align {
            case .left: x = place.minX
            case .right: x = place.maxX - w
            default: x = place.midX - w / 2
            }
            x = min(max(x, b.minX + 2), b.maxX - w - 2)
            var y: CGFloat
            switch place.anchor {
            case .top: y = max(place.minY, topStack); topStack = y + h + 4
            case .middle: y = place.midY - h / 2
            case .bottom: y = min(place.maxY, bottomStack) - h; bottomStack = y - 4
            case .exact(let yy): y = yy
            }
            let box = NSRect(x: x, y: y, width: w, height: h)
            NSColor.black.withAlphaComponent(0.62).setFill()
            NSBezierPath(roundedRect: box, xRadius: 3, yRadius: 3).fill()
            text.draw(with: box.insetBy(dx: fontSize * 0.3, dy: fontSize * 0.1), options: [.usesLineFragmentOrigin])
            if let sp = speaker {
                let a: [NSAttributedString.Key: Any] = [.font: IC.font(max(8, fontSize * 0.45), .bold), .foregroundColor: NSColor.white.withAlphaComponent(0.85)]
                let s = sp.uppercased() as NSString
                let sw = s.size(withAttributes: a)
                let pill = NSRect(x: box.minX, y: box.minY - sw.height - 3, width: sw.width + 8, height: sw.height + 2)
                IC.accent.withAlphaComponent(0.85).setFill()
                NSBezierPath(roundedRect: pill, xRadius: 3, yRadius: 3).fill()
                s.draw(at: NSPoint(x: pill.minX + 4, y: pill.minY + 1), withAttributes: a)
            }
        }
    }

    struct Place {
        enum Anchor { case top, middle, bottom, exact(CGFloat) }
        var rect: NSRect
        var anchor: Anchor
        var minX: CGFloat { rect.minX }; var maxX: CGFloat { rect.maxX }; var midX: CGFloat { rect.midX }
        var minY: CGFloat { rect.minY }; var maxY: CGFloat { rect.maxY }; var midY: CGFloat { rect.midY }
        var width: CGFloat { rect.width }
    }

    /// Where a cue goes: WebVTT line/position/size/align, ASS/SRT `{\anN}`, TTML regions.
    private func placement(_ c: SubCue, in safe: NSRect) -> (Place, NSTextAlignment) {
        let b = bounds
        var rect = safe
        var anchor = Place.Anchor.bottom
        var align: NSTextAlignment = .center
        let s = c.settings
        func pct(_ v: String?) -> CGFloat? { v.flatMap { Double($0.replacingOccurrences(of: "%", with: "").split(separator: ",").first ?? "") }.map { CGFloat($0) / 100 } }
        if let a = s["align"] {
            align = ["start": .left, "left": .left, "end": .right, "right": .right].first { $0.key == a }?.value ?? .center
        }
        if let size = pct(s["size"]) { rect.size.width = b.width * size; rect.origin.x = b.midX - rect.width / 2 }
        if let pos = pct(s["position"]) {
            let x = b.width * pos
            switch align {
            case .left: rect.origin.x = x
            case .right: rect.origin.x = x - rect.width
            default: rect.origin.x = x - rect.width / 2
            }
            rect.size.width = min(rect.width, align == .left ? b.maxX - x : align == .right ? x : 2 * min(x, b.width - x))
            if align == .left { rect.origin.x = x }
        }
        if let line = s["line"] {
            let v = line.split(separator: ",").first.map(String.init) ?? line
            if v.hasSuffix("%"), let p = pct(v) { anchor = .exact(b.height * p) }
            else if let n = Double(v) {
                let lh = b.height * 0.052 * 1.3
                anchor = n >= 0 ? .exact(safe.minY + CGFloat(n) * lh) : .exact(safe.maxY + CGFloat(n + 1) * lh - lh)
            }
        }
        if let an = s["an"].flatMap(Int.init) {
            anchor = an >= 7 ? .top : an >= 4 ? .middle : .bottom
            align = [1, 4, 7].contains(an) ? .left : [3, 6, 9].contains(an) ? .right : .center
        }
        if let o = s["origin"], let e = s["extent"] {
            let op = o.split(separator: " ").compactMap { Double($0.replacingOccurrences(of: "%", with: "")) }
            let ep = e.split(separator: " ").compactMap { Double($0.replacingOccurrences(of: "%", with: "")) }
            if op.count == 2, ep.count == 2 {
                rect = NSRect(x: b.width * op[0] / 100, y: b.height * op[1] / 100, width: b.width * ep[0] / 100, height: b.height * ep[1] / 100)
                anchor = s["displayAlign"] == "before" ? .top : s["displayAlign"] == "center" ? .middle : .bottom
            }
        } else if s["displayAlign"] == "before" { anchor = .top }
        if let ta = s["textAlign"] { align = ta == "left" || ta == "start" ? .left : ta == "right" || ta == "end" ? .right : .center }
        return (Place(rect: rect, anchor: anchor), align)
    }
}

/// Cues as bars on a strip around the current time, with a playhead; drag to scrub, click a cue
/// to go to it in the text.
final class CueTimeline: NSView {
    var cues: [SubCue] = []
    var time: Double = 0 { didSet { needsDisplay = true } }
    var window_: Double = 30
    var onScrub: ((Double) -> Void)?
    var onPick: ((SubCue) -> Void)?
    var current: Int?
    override var isFlipped: Bool { true }

    private var start: Double {
        let total = cues.map(\.end).max() ?? window_
        return max(0, min(time - window_ * 0.3, max(0, total - window_ * 0.9)))
    }

    override func draw(_ dirtyRect: NSRect) {
        let b = bounds
        IC.faint.setFill()
        NSBezierPath(roundedRect: b, xRadius: 6, yRadius: 6).fill()
        let s = start
        func x(_ t: Double) -> CGFloat { CGFloat((t - s) / window_) * b.width }
        // Seconds ticks.
        let a: [NSAttributedString.Key: Any] = [.font: IC.digits(9), .foregroundColor: IC.dim]
        var t = (s / 5).rounded(.up) * 5
        while t < s + window_ {
            let xx = x(t)
            IC.dim.withAlphaComponent(0.3).setFill()
            NSRect(x: xx, y: b.maxY - 12, width: 0.5, height: 4).fill()
            (StreamKit.clock(t, short: true, ms: false) as NSString).draw(at: NSPoint(x: xx + 2, y: b.maxY - 13), withAttributes: a)
            t += 5
        }
        // Cues in lanes (overlaps go to the next lane).
        var laneEnds: [Double] = [-1, -1, -1]
        for c in cues where c.end >= s && c.start <= s + window_ {
            let lane = laneEnds.firstIndex { $0 <= c.start + 0.0005 } ?? 2
            laneEnds[lane] = c.end
            let r = NSRect(x: x(c.start), y: 5 + CGFloat(lane) * 9, width: max(2, x(c.end) - x(c.start) - 1), height: 7)
            let on = c.start <= time && time < c.end
            let chars = Double(c.plain.replacingOccurrences(of: "\n", with: "").count)
            let fast = c.duration > 0 && chars / c.duration > SubtitleAnalyzer.limits.maxCPS
            (fast ? IC.warn : lane > 0 ? IC.purple : IC.accent).withAlphaComponent(on || c.index == current ? 1 : 0.5).setFill()
            NSBezierPath(roundedRect: r, xRadius: 2, yRadius: 2).fill()
        }
        // Playhead.
        let px = x(time)
        IC.bad.setFill()
        NSRect(x: px - 0.75, y: 0, width: 1.5, height: b.height).fill()
        let tri = NSBezierPath()
        tri.move(to: NSPoint(x: px - 4, y: 0)); tri.line(to: NSPoint(x: px + 4, y: 0)); tri.line(to: NSPoint(x: px, y: 5)); tri.close()
        tri.fill()
    }

    private func timeAt(_ e: NSEvent) -> Double {
        let p = convert(e.locationInWindow, from: nil)
        return max(0, start + Double(p.x / max(bounds.width, 1)) * window_)
    }

    private var dragged = false
    override func mouseDown(with e: NSEvent) { dragged = false; onScrub?(timeAt(e)) }
    override func mouseDragged(with e: NSEvent) { dragged = true; onScrub?(timeAt(e)) }
    override func mouseUp(with e: NSEvent) {
        guard !dragged else { return }
        let t = timeAt(e)
        if let c = cues.first(where: { $0.start <= t && t < $0.end }) { onPick?(c) }
    }
    override func scrollWheel(with e: NSEvent) {
        if abs(e.scrollingDeltaY) > abs(e.scrollingDeltaX) {   // zoom
            window_ = min(600, max(5, window_ * (e.scrollingDeltaY > 0 ? 0.9 : 1.1)))
            needsDisplay = true
        } else {
            onScrub?(max(0, time - Double(e.scrollingDeltaX) * window_ / Double(max(bounds.width, 1))))
        }
    }
}

/// The subtitle preview card: stage, timeline and transport. Follows the cursor (the cue you're
/// editing is on screen), plays (with an attached video, or against the clock) and can move the
/// cursor along with playback.
/// The caption stage's video area: takes a dropped video (or audio) file.
final class StageDropView: NSView {
    var onDrop: ((URL) -> Void)?
    private func media(_ info: NSDraggingInfo) -> URL? {
        let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        return urls?.first { u in
            let ext = u.pathExtension.lowercased()
            return ["mp4", "m4v", "mov", "m3u8", "ts", "mkv", "webm", "mp3", "m4a", "wav", "aac"].contains(ext)
        }
    }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { media(sender) != nil ? .copy : [] }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { media(sender) != nil ? .copy : [] }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let u = media(sender) else { return false }
        onDrop?(u)
        return true
    }
}

final class CaptionStageCard: InspectorCard {
    let stage = StageDropView()
    let overlay = CueOverlay()
    let timeline = CueTimeline()
    let playButton = NSButton()
    let videoButton = NSButton(title: "Video…", target: nil, action: nil)
    let followBox = NSButton(checkboxWithTitle: "Cursor follows", target: nil, action: nil)
    let timeLabel = NSTextField(labelWithString: "")
    private var playerLayer: AVPlayerLayer?
    private(set) var player: AVPlayer?
    private var observer: Any?
    private var clock: Timer?
    private var clockStart: (wall: Double, media: Double) = (0, 0)
    private(set) var videoURL: URL?
    var cues: [SubCue] = [] { didSet { overlay.cues = cues; timeline.cues = cues; refresh() } }
    var time: Double = 0 { didSet { refresh() } }
    var playing: Bool { player.map { $0.rate != 0 } ?? (clock != nil) }
    /// Moves the editor's cursor to a cue (playback with "Cursor follows", or a click on the strip).
    var onCue: ((SubCue, _ fromPlayback: Bool) -> Void)?
    private var lastFollowed: Int?

    init() {
        super.init(title: "Caption preview")
        stage.wantsLayer = true
        stage.layer?.backgroundColor = NSColor.black.cgColor
        stage.layer?.cornerRadius = 6
        stage.layer?.masksToBounds = true
        overlay.frame = stage.bounds
        overlay.autoresizingMask = [.width, .height]
        stage.addSubview(overlay)
        stage.registerForDraggedTypes([.fileURL])
        stage.onDrop = { [weak self] in self?.attach($0) }
        for v in [stage, timeline, playButton, videoButton, followBox, timeLabel] as [NSView] { addSubview(v) }
        playButton.bezelStyle = .texturedRounded
        playButton.isBordered = false
        playButton.image = NSImage(systemSymbolName: "play.fill", accessibilityDescription: "Play")
        playButton.target = self
        playButton.action = #selector(togglePlay)
        playButton.toolTip = "Play / pause (⌥Space in the editor)"
        videoButton.target = self
        videoButton.action = #selector(chooseVideo)
        videoButton.controlSize = .small
        videoButton.bezelStyle = .rounded
        videoButton.toolTip = "Play the cues over a video file or stream URL"
        followBox.controlSize = .small
        followBox.font = IC.font(11)
        followBox.state = .on
        followBox.toolTip = "While playing, move the editor's cursor to the cue on screen"
        timeLabel.font = IC.digits(11, .medium)
        timeLabel.textColor = IC.dim
        timeline.onScrub = { [weak self] t in self?.seek(t) }
        timeline.onPick = { [weak self] c in self?.seek(c.start + 0.001); self?.onCue?(c, false) }
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { stopClock(); if let o = observer { player?.removeTimeObserver(o) } }

    override func render(_ width: CGFloat, drawing: Bool) -> CGFloat {
        var y: CGFloat = 10
        drawTitle(&y, width, drawing: drawing, trailing: videoURL.map { $0.lastPathComponent } ?? "no video")
        let w = width - 2 * Self.pad
        return y + w * 9 / 16 + 8 + 40 + 6 + 24 + 10
    }

    override func layoutContent() {
        let w = bounds.width - 2 * Self.pad
        let y: CGFloat = 30
        stage.frame = NSRect(x: Self.pad, y: y, width: w, height: w * 9 / 16)
        playerLayer?.frame = stage.bounds
        timeline.frame = NSRect(x: Self.pad, y: stage.frame.maxY + 8, width: w, height: 40)
        let cy = timeline.frame.maxY + 6
        playButton.frame = NSRect(x: Self.pad - 4, y: cy, width: 28, height: 24)
        timeLabel.frame = NSRect(x: Self.pad + 26, y: cy + 4, width: 110, height: 16)
        videoButton.sizeToFit()
        videoButton.frame.origin = NSPoint(x: bounds.width - Self.pad - videoButton.frame.width, y: cy + 1)
        followBox.sizeToFit()
        followBox.frame.origin = NSPoint(x: videoButton.frame.minX - followBox.frame.width - 10, y: cy + 3)
    }

    func refresh() {
        overlay.time = time
        overlay.active = cues.filter { $0.start <= time && time < $0.end }
        overlay.needsDisplay = true
        timeline.time = time
        timeline.current = overlay.active.first?.index
        timeLabel.stringValue = StreamKit.clock(time)
        timeLabel.textColor = IC.dim
        playButton.image = NSImage(systemSymbolName: playing ? "pause.fill" : "play.fill", accessibilityDescription: nil)
        playButton.contentTintColor = IC.accent
        if playing, followBox.state == .on, let c = overlay.active.last, c.index != lastFollowed {
            lastFollowed = c.index
            onCue?(c, true)
        }
    }

    /// The editor's cursor moved into a cue: show it (pausing nothing; seeking a paused video).
    func show(cueAtLine line: Int) {
        guard !playing, let c = cues.last(where: { $0.line <= line && line < $0.line + max(2, $0.text.components(separatedBy: "\n").count + 2) }) ?? cues.last(where: { $0.line <= line }) else { return }
        if c.start <= time && time < c.end { return }
        seek(c.start + min(0.001, c.duration / 2), user: false)
    }

    func seek(_ t: Double, user: Bool = true) {
        time = max(0, t)
        if let p = player { p.seek(to: CMTime(seconds: time, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) }
        if clock != nil { clockStart = (CFAbsoluteTimeGetCurrent(), time) }
        if user { lastFollowed = nil }
    }

    @objc func togglePlay() {
        if let p = player {
            if p.rate != 0 { p.pause() } else { p.play() }
        } else if clock != nil {
            stopClock()
        } else {
            clockStart = (CFAbsoluteTimeGetCurrent(), time)
            clock = Timer.scheduledTimer(withTimeInterval: 1 / 30, repeats: true) { [weak self] _ in
                guard let self else { return }
                self.time = self.clockStart.media + (CFAbsoluteTimeGetCurrent() - self.clockStart.wall)
                if self.time > (self.cues.map(\.end).max() ?? 0) + 2 { self.stopClock() }
            }
        }
        refresh()
    }

    private func stopClock() { clock?.invalidate(); clock = nil }

    @objc func chooseVideo() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie, .video, .mpeg4Movie, .quickTimeMovie, .audiovisualContent]
        panel.message = "Choose a video to play the subtitles over (or cancel to enter a stream URL)."
        if panel.runModal() == .OK, let u = panel.url { attach(u); return }
        let a = NSAlert()
        a.messageText = "Play the subtitles over a stream"
        a.informativeText = "An HLS playlist or MP4 URL."
        let f = NSTextField(frame: NSRect(x: 0, y: 0, width: 360, height: 24))
        f.placeholderString = "https://…/master.m3u8"
        if let s = NSPasteboard.general.string(forType: .string), s.hasPrefix("http") { f.stringValue = s }
        a.accessoryView = f
        a.addButton(withTitle: "Attach"); a.addButton(withTitle: "Cancel")
        if a.runModal() == .alertFirstButtonReturn, let u = URL(string: f.stringValue.trimmingCharacters(in: .whitespaces)), u.scheme != nil { attach(u) }
    }

    func attach(_ url: URL) {
        stopClock()
        if let o = observer { player?.removeTimeObserver(o); observer = nil }
        let p = AVPlayer(url: url)
        p.isMuted = false
        player = p
        videoURL = url
        playerLayer?.removeFromSuperlayer()
        let l = AVPlayerLayer(player: p)
        l.videoGravity = .resizeAspect
        l.frame = stage.bounds
        stage.layer?.insertSublayer(l, at: 0)
        playerLayer = l
        overlay.hasVideo = true
        observer = p.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] t in
            guard let self, t.isNumeric else { return }
            self.time = t.seconds
        }
        p.seek(to: CMTime(seconds: time, preferredTimescale: 600))
        needsDisplay = true
        refresh()
    }

    func detachVideo() {
        player?.pause()
        if let o = observer { player?.removeTimeObserver(o); observer = nil }
        player = nil
        playerLayer?.removeFromSuperlayer()
        playerLayer = nil
        videoURL = nil
        overlay.hasVideo = false
        refresh()
    }

    /// A video with the subtitle file's name next to it (movie.mp4 for movie.en.srt).
    static func siblingVideo(for url: URL?) -> URL? {
        guard let url, url.isFileURL else { return nil }
        let dir = url.deletingLastPathComponent()
        var stem = url.deletingPathExtension().lastPathComponent
        let fm = FileManager.default
        for _ in 0..<3 {
            for ext in ["mp4", "mov", "m4v", "mkv", "webm"] {
                let c = dir.appendingPathComponent(stem + "." + ext)
                if fm.fileExists(atPath: c.path) { return c }
            }
            guard stem.contains(".") else { break }
            stem = (stem as NSString).deletingPathExtension
        }
        return nil
    }
}
