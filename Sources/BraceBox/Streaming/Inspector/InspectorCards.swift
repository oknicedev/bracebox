import AppKit

/// What clicking something in the inspector does.
enum InspectorAction {
    case jump(Int)          // go to a line
    case open(String)       // open a reference in a tab (or the browser)
    case play(String)       // play a reference in the preview
    case copy(String)
    case toggle(Int)        // expand/collapse something in the card
    case custom(() -> Void)
}

/// The inspector's colours and fonts, from the editor theme.
enum IC {
    static var t: Theme { RowRenderer.shared.theme }
    static var fg: NSColor { t.foreground }
    static var dim: NSColor { t.dim == .tertiaryLabelColor ? .secondaryLabelColor : t.dim.blended(withFraction: 0.35, of: t.foreground) ?? t.dim }
    static var faint: NSColor { t.foreground.withAlphaComponent(0.08) }
    static var accent: NSColor { t.key }
    static var good: NSColor { t.string }
    static var warn: NSColor { t.number }
    static var bad: NSColor { NSColor.systemRed }
    static var purple: NSColor { t.literal }
    static var card: NSColor { t.isTranslucent ? t.foreground.withAlphaComponent(0.05) : t.wash(0.045) }
    static var panel: NSColor { t.isTranslucent ? .clear : t.background }
    static func tone(_ tone: StreamReport.Tone) -> NSColor {
        switch tone {
        case .neutral: return dim
        case .accent: return accent
        case .good: return good
        case .warn: return warn
        case .bad: return bad
        }
    }
    static func severity(_ s: StreamProblem.Severity) -> NSColor { s == .error ? bad : s == .warning ? warn : accent }
    static func font(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont { .systemFont(ofSize: size, weight: weight) }
    static func mono(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont { .monospacedSystemFont(ofSize: size, weight: weight) }
    static func digits(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont { .monospacedDigitSystemFont(ofSize: size, weight: weight) }
}

/// A card in the inspector: measures and draws itself in one pass (`render`), remembers where
/// its clickable parts are, and highlights them on hover.
class InspectorCard: NSView {
    weak var inspector: StreamInspector?
    var title: String
    var count: Int?
    var hits: [(rect: NSRect, action: InspectorAction, tip: String?)] = []
    private var hover: Int?
    private var hoverPoint: NSPoint?
    private var relayoutPending = false
    static let pad: CGFloat = 12

    init(title: String) {
        self.title = title
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }

    func height(for width: CGFloat) -> CGFloat { render(width, drawing: false) }

    /// Lays out (and draws, when `drawing`) the card; returns its height.
    func render(_ width: CGFloat, drawing: Bool) -> CGFloat { 0 }

    /// Subclasses lay out real subviews here (players, stages).
    func layoutContent() {}

    override func layout() { super.layout(); layoutContent() }

    override func draw(_ dirtyRect: NSRect) {
        hits = []
        IC.card.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 10, yRadius: 10).fill()
        let rendered = render(bounds.width, drawing: true)
        // Grew or shrank since the last layout (a picture decoded, playback started): lay out again
        // rather than spill over the card below.
        if abs(rendered - bounds.height) > 0.5, !relayoutPending {
            relayoutPending = true
            DispatchQueue.main.async { [weak self] in self?.relayoutPending = false; self?.inspector?.relayout() }
        }
        if let h = hover, h < hits.count {
            IC.accent.withAlphaComponent(0.12).setFill()
            NSBezierPath(roundedRect: hits[h].rect.insetBy(dx: -3, dy: -1), xRadius: 5, yRadius: 5).fill()
        }
        if let h = hover, h < hits.count, let tip = hits[h].tip, let p = hoverPoint {
            drawTip(tip, near: p)
        }
    }

    /// Card title in small capitals, with a count.
    func drawTitle(_ y: inout CGFloat, _ width: CGFloat, drawing: Bool, trailing: String? = nil) {
        let s = title.uppercased() + (count.map { "  \($0)" } ?? "")
        let attrs: [NSAttributedString.Key: Any] = [.font: IC.font(10, .semibold), .foregroundColor: IC.dim, .kern: 0.6]
        if drawing { (s as NSString).draw(at: NSPoint(x: Self.pad, y: y), withAttributes: attrs) }
        if let trailing, drawing {
            let a: [NSAttributedString.Key: Any] = [.font: IC.font(10), .foregroundColor: IC.dim]
            let w = (trailing as NSString).size(withAttributes: a).width
            (trailing as NSString).draw(at: NSPoint(x: width - Self.pad - w, y: y), withAttributes: a)
        }
        y += 20
    }

    /// Wrapped text; returns its height.
    @discardableResult
    func text(_ s: NSAttributedString, x: CGFloat, y: CGFloat, width: CGFloat, drawing: Bool, maxLines: Int = 0) -> CGFloat {
        guard width > 4 else { return 0 }
        let opts: NSString.DrawingOptions = maxLines == 1 ? [.usesLineFragmentOrigin, .truncatesLastVisibleLine] : [.usesLineFragmentOrigin]
        var r = s.boundingRect(with: NSSize(width: width, height: 10_000), options: opts)
        if maxLines > 0, let f = s.attribute(.font, at: 0, effectiveRange: nil) as? NSFont {
            r.size.height = min(r.height, ceil(f.ascender - f.descender + f.leading) * CGFloat(maxLines) + 1)
        }
        if drawing { s.draw(with: NSRect(x: x, y: y, width: width, height: ceil(r.height)), options: opts.union(.truncatesLastVisibleLine)) }
        return ceil(r.height)
    }

    func str(_ s: String, _ font: NSFont, _ color: NSColor) -> NSAttributedString {
        let p = NSMutableParagraphStyle()
        p.lineBreakMode = .byWordWrapping
        return NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: p])
    }

    func icon(_ name: String, in r: NSRect, color: NSColor, drawing: Bool) {
        guard drawing, let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 11, weight: .semibold)) else { return }
        let tinted = NSImage(size: img.size, flipped: false) { rect in
            img.draw(in: rect)
            color.set()
            rect.fill(using: .sourceAtop)
            return true
        }
        let s = tinted.size
        tinted.draw(in: NSRect(x: r.midX - s.width / 2, y: r.midY - s.height / 2, width: s.width, height: s.height))
    }

    func hit(_ r: NSRect, _ a: InspectorAction, tip: String? = nil) { hits.append((r, a, tip)) }

    private func drawTip(_ tip: String, near p: NSPoint) {
        let a: [NSAttributedString.Key: Any] = [.font: IC.font(10.5, .medium), .foregroundColor: NSColor.white]
        // Wrap a long tip to the card's width instead of running off its left edge.
        let maxW = max(40, min(360, bounds.width - 20))
        let s = (tip as NSString).boundingRect(with: NSSize(width: maxW, height: 10_000), options: [.usesLineFragmentOrigin], attributes: a).size
        let tw = ceil(s.width), th = ceil(s.height)
        var r = NSRect(x: p.x + 10, y: p.y - th - 12, width: tw + 12, height: th + 6)
        if r.maxX > bounds.maxX - 4 { r.origin.x = bounds.maxX - 4 - r.width }
        if r.minX < bounds.minX + 4 { r.origin.x = bounds.minX + 4 }
        if r.minY < 2 { r.origin.y = p.y + 14 }
        NSColor.black.withAlphaComponent(0.82).setFill()
        NSBezierPath(roundedRect: r, xRadius: 5, yRadius: 5).fill()
        (tip as NSString).draw(with: NSRect(x: r.minX + 6, y: r.minY + 3, width: tw, height: th), options: [.usesLineFragmentOrigin], attributes: a)
    }

    // MARK: Mouse

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    override func mouseMoved(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        let h = hits.lastIndex { $0.rect.insetBy(dx: -2, dy: -1).contains(p) }
        if h != hover || (h != nil && hits[h!].tip != nil) { hover = h; hoverPoint = p; needsDisplay = true }
        (h != nil ? NSCursor.pointingHand : NSCursor.arrow).set()
    }

    override func mouseExited(with e: NSEvent) {
        if hover != nil { hover = nil; needsDisplay = true }
        NSCursor.arrow.set()
    }

    override func mouseDown(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        guard let h = hits.lastIndex(where: { $0.rect.insetBy(dx: -2, dy: -1).contains(p) }) else { return }
        inspector?.perform(hits[h].action, from: self)
    }

    /// Whether `line` (the cursor's) belongs to an item at `itemLine` spanning `span` lines.
    func isCurrent(_ itemLine: Int?, span: Int = 1) -> Bool {
        guard let l = itemLine, let c = inspector?.cursorLine else { return false }
        return c >= l && c < l + span
    }

    func currentMark(_ r: NSRect, drawing: Bool) {
        guard drawing else { return }
        IC.accent.setFill()
        NSBezierPath(roundedRect: NSRect(x: 4, y: r.minY + 2, width: 3, height: max(4, r.height - 4)), xRadius: 1.5, yRadius: 1.5).fill()
    }
}

// MARK: - Header

final class HeaderCard: InspectorCard {
    var report: StreamReport
    var live: String?
    var liveActive = false
    init(report: StreamReport) { self.report = report; super.init(title: "") }
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        hits = []
        _ = render(bounds.width, drawing: true)
    }

    override func render(_ width: CGFloat, drawing: Bool) -> CGFloat {
        var y: CGFloat = 4
        let p: CGFloat = 4
        y += text(str(report.title, IC.font(17, .bold), IC.fg), x: p, y: y, width: width - 2 * p, drawing: drawing) + 2
        if !report.subtitle.isEmpty {
            y += text(str(report.subtitle, IC.font(12), IC.dim), x: p, y: y, width: width - 2 * p, drawing: drawing) + 8
        }
        if let live {
            let dot = NSRect(x: p, y: y + 4, width: 8, height: 8)
            if drawing {
                (liveActive ? IC.bad : IC.dim).setFill()
                NSBezierPath(ovalIn: dot).fill()
            }
            y += text(str(live, IC.font(11.5, .medium), liveActive ? IC.bad : IC.dim), x: p + 14, y: y, width: width - 2 * p - 14, drawing: drawing) + 8
        }
        // Badges, wrapping.
        var x = p
        let h: CGFloat = 20
        for b in report.badges {
            let a: [NSAttributedString.Key: Any] = [.font: IC.font(10.5, .semibold), .foregroundColor: IC.tone(b.tone)]
            let w = ceil((b.text as NSString).size(withAttributes: a).width) + 14
            if x + w > width - p, x > p { x = p; y += h + 5 }
            if drawing {
                let r = NSRect(x: x, y: y, width: w, height: h)
                IC.tone(b.tone).withAlphaComponent(0.14).setFill()
                NSBezierPath(roundedRect: r, xRadius: h / 2, yRadius: h / 2).fill()
                (b.text as NSString).draw(at: NSPoint(x: x + 7, y: y + 3), withAttributes: a)
            }
            x += w + 5
        }
        if !report.badges.isEmpty { y += h + 4 }
        return y + 2
    }
}

// MARK: - Problems

final class ProblemsCard: InspectorCard {
    let problems: [StreamProblem]
    var expanded = false
    static let shown = 6
    init(problems: [StreamProblem]) {
        self.problems = problems
        super.init(title: "Problems")
        count = problems.count
    }
    required init?(coder: NSCoder) { fatalError() }

    override func render(_ width: CGFloat, drawing: Bool) -> CGFloat {
        var y: CGFloat = 10
        let e = problems.filter { $0.severity == .error }.count, w = problems.filter { $0.severity == .warning }.count
        let n = problems.count - e - w
        let summary = [e > 0 ? "\(e) error\(e == 1 ? "" : "s")" : nil, w > 0 ? "\(w) warning\(w == 1 ? "" : "s")" : nil, n > 0 ? "\(n) note\(n == 1 ? "" : "s")" : nil].compactMap { $0 }.joined(separator: " · ")
        drawTitle(&y, width, drawing: drawing, trailing: summary)
        if problems.isEmpty {
            y += text(str("✓  Nothing to report: this looks right to BraceBox.", IC.font(12, .medium), IC.good), x: Self.pad, y: y, width: width - 2 * Self.pad, drawing: drawing) + 12
            return y
        }
        let list = expanded ? problems : Array(problems.prefix(Self.shown))
        for p in list {
            let top = y
            let c = IC.severity(p.severity)
            let sym = p.severity == .error ? "xmark.octagon.fill" : p.severity == .warning ? "exclamationmark.triangle.fill" : "info.circle.fill"
            icon(sym, in: NSRect(x: Self.pad, y: y + 1, width: 14, height: 14), color: c, drawing: drawing)
            let lineLabel = "\(p.line + 1)"
            let la: [NSAttributedString.Key: Any] = [.font: IC.digits(10.5, .medium), .foregroundColor: IC.dim]
            if drawing { (lineLabel as NSString).draw(at: NSPoint(x: width - Self.pad - (lineLabel as NSString).size(withAttributes: la).width, y: y + 1), withAttributes: la) }
            let h = text(str(p.message, IC.font(11.5), IC.fg), x: Self.pad + 20, y: y, width: width - 2 * Self.pad - 20 - 30, drawing: drawing)
            y += h + 7
            hit(NSRect(x: Self.pad - 4, y: top - 2, width: width - 2 * Self.pad + 8, height: y - top - 3), .jump(p.line))
        }
        if problems.count > Self.shown {
            let label = expanded ? "Show fewer" : "Show all \(problems.count)"
            let r = NSRect(x: Self.pad, y: y, width: width - 2 * Self.pad, height: 18)
            text(str(label, IC.font(11.5, .medium), IC.accent), x: Self.pad + 20, y: y, width: r.width, drawing: drawing)
            hit(r, .toggle(0))
            y += 22
        }
        return y + 4
    }
}

// MARK: - Facts

final class FactsCard: InspectorCard {
    let facts: [StreamReport.Fact]
    init(title: String, facts: [StreamReport.Fact]) { self.facts = facts; super.init(title: title) }
    required init?(coder: NSCoder) { fatalError() }

    override func render(_ width: CGFloat, drawing: Bool) -> CGFloat {
        var y: CGFloat = 10
        drawTitle(&y, width, drawing: drawing)
        let labelW = min(130, (width - 2 * Self.pad) * 0.38)
        for f in facts {
            let top = y
            let lh = text(str(f.label, IC.font(11.5), IC.dim), x: Self.pad, y: y, width: labelW - 6, drawing: drawing)
            let vh = text(str(f.value, IC.font(11.5, .medium), IC.fg), x: Self.pad + labelW, y: y, width: width - 2 * Self.pad - labelW, drawing: drawing)
            y += max(lh, vh) + 5
            if let l = f.line {
                if isCurrent(l) { currentMark(NSRect(x: 0, y: top, width: width, height: y - top), drawing: drawing) }
                hit(NSRect(x: Self.pad - 4, y: top - 1, width: width - 2 * Self.pad + 8, height: y - top - 2), .jump(l))
            } else {
                hit(NSRect(x: Self.pad + labelW - 4, y: top - 1, width: width - 2 * Self.pad - labelW + 8, height: y - top - 2), .copy(f.value), tip: "Click to copy")
            }
        }
        return y + 7
    }
}

// MARK: - Table (rows as wrapped list items)

final class TableCard: InspectorCard {
    let columns: [String]
    let rows: [StreamReport.Row]
    let note: String?
    var expanded = false
    static let shown = 40
    init(title: String, columns: [String], rows: [StreamReport.Row], note: String?) {
        self.columns = columns; self.rows = rows; self.note = note
        super.init(title: title)
        count = rows.count
    }
    required init?(coder: NSCoder) { fatalError() }

    override func render(_ width: CGFloat, drawing: Bool) -> CGFloat {
        var y: CGFloat = 10
        drawTitle(&y, width, drawing: drawing)
        let list = expanded ? rows : Array(rows.prefix(Self.shown))
        for row in list {
            let top = y
            let actions = (row.play != nil ? 1 : 0) + (row.open != nil ? 1 : 0)
            let textW = width - 2 * Self.pad - CGFloat(actions) * 22 - 6
            let m = NSMutableAttributedString()
            let first = row.cells.first ?? ""
            let firstColor = row.tone == .neutral ? IC.fg : IC.tone(row.tone)
            m.append(str(first, IC.font(11.5, .semibold), firstColor))
            let rest = row.cells.dropFirst().filter { !$0.isEmpty }
            if !rest.isEmpty { m.append(str("   " + rest.joined(separator: "  ·  "), IC.font(11.5), IC.dim)) }
            var h = text(m, x: Self.pad + 4, y: y, width: textW, drawing: drawing)
            if let d = row.detail, !row.cells.contains(d) {
                h += 2 + text(str(d, IC.mono(10), IC.dim.withAlphaComponent(0.85)), x: Self.pad + 4, y: y + h + 2, width: textW, drawing: drawing, maxLines: 2)
            }
            let rowH = max(h, 18)
            var ax = width - Self.pad - 20
            if let p = row.play {
                let r = NSRect(x: ax, y: y - 1, width: 20, height: 18)
                icon("play.fill", in: r, color: IC.accent, drawing: drawing)
                hit(r, .play(p), tip: "Play in preview")
                ax -= 22
            }
            if let o = row.open {
                let r = NSRect(x: ax, y: y - 1, width: 20, height: 18)
                icon("arrow.up.forward.square", in: r, color: IC.accent, drawing: drawing)
                hit(r, .open(o), tip: "Open in a new tab")
            }
            y += rowH + 6
            if isCurrent(row.line) { currentMark(NSRect(x: 0, y: top, width: width, height: y - top), drawing: drawing) }
            if let l = row.line { hit(NSRect(x: Self.pad, y: top - 2, width: textW + 6, height: rowH + 3), .jump(l)) }
            else if let d = row.detail { hit(NSRect(x: Self.pad, y: top - 2, width: textW + 6, height: rowH + 3), .copy(d), tip: "Click to copy") }
            if drawing, row.cells.count > 0, list.last.map({ $0.cells != row.cells || $0.line != row.line }) ?? false {
                IC.faint.setFill()
                NSRect(x: Self.pad + 4, y: y - 3.5, width: width - 2 * Self.pad - 4, height: 0.5).fill()
            }
        }
        if rows.count > Self.shown {
            let r = NSRect(x: Self.pad, y: y, width: width - 2 * Self.pad, height: 18)
            text(str(expanded ? "Show fewer" : "Show all \(rows.count)", IC.font(11.5, .medium), IC.accent), x: Self.pad + 4, y: y, width: r.width, drawing: drawing)
            hit(r, .toggle(0))
            y += 22
        }
        if let note {
            y += 2
            y += text(str(note, IC.font(10.5), IC.dim), x: Self.pad + 4, y: y, width: width - 2 * Self.pad - 4, drawing: drawing) + 4
        }
        return y + 6
    }
}

// MARK: - Bitrate ladder

final class LadderCard: InspectorCard {
    let rungs: [StreamReport.Rung]
    /// The resolved URI of the variant the preview is playing (marked ▶).
    var playingURI: String?
    var resolve: ((String) -> String?)?
    init(title: String, rungs: [StreamReport.Rung]) {
        self.rungs = rungs.sorted { $0.bandwidth > $1.bandwidth }
        super.init(title: title)
        count = rungs.count
    }
    required init?(coder: NSCoder) { fatalError() }

    override func render(_ width: CGFloat, drawing: Bool) -> CGFloat {
        var y: CGFloat = 10
        drawTitle(&y, width, drawing: drawing, trailing: "▶ plays a variant · ↗ opens it")
        let maxBW = rungs.map(\.bandwidth).max() ?? 1
        let actionsW: CGFloat = rungs.contains { $0.uri != nil } ? 46 : 0
        let trackW = width - 2 * Self.pad - actionsW
        for r in rungs {
            let top = y
            let barH: CGFloat = 20
            let frac = max(0.06, CGFloat(r.bandwidth / maxBW))
            let color = r.kind == .video ? IC.accent : r.kind == .audio ? IC.purple : IC.dim
            let playing = r.uri != nil && playingURI != nil && resolve?(r.uri!) == playingURI
            if drawing {
                color.withAlphaComponent(0.1).setFill()
                NSBezierPath(roundedRect: NSRect(x: Self.pad, y: y, width: trackW, height: barH), xRadius: 5, yRadius: 5).fill()
                color.withAlphaComponent(playing ? 0.75 : 0.38).setFill()
                NSBezierPath(roundedRect: NSRect(x: Self.pad, y: y, width: trackW * frac, height: barH), xRadius: 5, yRadius: 5).fill()
                if playing {
                    color.setStroke()
                    let p = NSBezierPath(roundedRect: NSRect(x: Self.pad + 0.5, y: y + 0.5, width: trackW - 1, height: barH - 1), xRadius: 5, yRadius: 5)
                    p.lineWidth = 1.2
                    p.stroke()
                }
            }
            let label = (playing ? "▶ " : "") + r.label
            text(str(label, IC.digits(11.5, .semibold), IC.fg), x: Self.pad + 7, y: y + 3, width: trackW - 10, drawing: drawing, maxLines: 1)
            if let u = r.uri {
                let pr = NSRect(x: width - Self.pad - 44, y: y + 1, width: 20, height: 18)
                icon("play.fill", in: pr, color: IC.accent, drawing: drawing)
                hit(pr, .play(u), tip: "Play this variant")
                let orr = NSRect(x: width - Self.pad - 20, y: y + 1, width: 20, height: 18)
                icon("arrow.up.forward.square", in: orr, color: IC.accent, drawing: drawing)
                hit(orr, .open(u), tip: "Open its playlist in a tab")
            }
            y += barH + 3
            y += text(str(r.detail, IC.font(10.5), IC.dim), x: Self.pad + 2, y: y, width: trackW, drawing: drawing, maxLines: 2) + 7
            if isCurrent(r.line, span: 2) { currentMark(NSRect(x: 0, y: top, width: width, height: y - top), drawing: drawing) }
            hit(NSRect(x: Self.pad, y: top, width: trackW, height: y - top - 4), .jump(r.line))
        }
        return y + 4
    }
}

// MARK: - Segment chart

final class SegmentsCard: InspectorCard {
    let segments: [StreamReport.Segment]
    let target: Double
    private var starts: [Double] = []
    private let total: Double
    init(title: String, segments: [StreamReport.Segment], target: Double) {
        self.segments = segments
        self.target = max(target, 0.001)
        var t = 0.0
        for s in segments { starts.append(t); t += s.duration }
        total = max(t, 0.001)
        super.init(title: title)
        count = segments.count
    }
    required init?(coder: NSCoder) { fatalError() }

    override func render(_ width: CGFloat, drawing: Bool) -> CGFloat {
        var y: CGFloat = 10
        drawTitle(&y, width, drawing: drawing, trailing: String(format: "target %g s", target))
        let chartH: CGFloat = 70
        let x0 = Self.pad, w = width - 2 * Self.pad
        let maxD = max(target * 1.25, segments.map(\.duration).max() ?? target)
        let base = y + chartH
        if drawing {
            IC.faint.setFill()
            NSRect(x: x0, y: base, width: w, height: 0.5).fill()
            // Target duration line.
            let ty = base - CGFloat(target / maxD) * chartH
            let dash = NSBezierPath()
            dash.move(to: NSPoint(x: x0, y: ty)); dash.line(to: NSPoint(x: x0 + w, y: ty))
            dash.setLineDash([3, 3], count: 2, phase: 0)
            dash.lineWidth = 1
            IC.warn.withAlphaComponent(0.7).setStroke()
            dash.stroke()
        }
        // Group thin bars when there are more segments than pixels.
        let perPixel = Double(segments.count) / Double(max(w, 1))
        let curIdx = inspector?.cursorLine.flatMap { c in segments.lastIndex { $0.line <= c } }
        for (i, s) in segments.enumerated() {
            let sx = x0 + CGFloat(starts[i] / total) * w
            let sw = max(perPixel > 1 ? 1 : 1.5, CGFloat(s.duration / total) * w - (perPixel > 0.25 ? 0 : 1.5))
            let h = CGFloat(min(s.duration, maxD) / maxD) * chartH
            let r = NSRect(x: sx, y: base - h, width: sw, height: h)
            let over = s.duration.rounded() > target
            var color = s.inAd ? IC.purple : IC.accent
            if over { color = IC.bad }
            if s.gap { color = IC.dim }
            if drawing {
                if s.inAd {
                    IC.purple.withAlphaComponent(0.1).setFill()
                    NSRect(x: sx, y: y, width: max(sw, 1), height: chartH).fill()
                }
                color.withAlphaComponent(i == curIdx ? 1 : 0.6).setFill()
                NSBezierPath(roundedRect: r, xRadius: min(2, sw / 2), yRadius: min(2, sw / 2)).fill()
                if s.discontinuity {
                    IC.warn.setFill()
                    NSRect(x: sx - 0.5, y: y - 2, width: 1.5, height: chartH + 4).fill()
                }
                if let m = s.marker {
                    let tri = NSBezierPath()
                    tri.move(to: NSPoint(x: sx - 4, y: y - 3)); tri.line(to: NSPoint(x: sx + 4, y: y - 3)); tri.line(to: NSPoint(x: sx, y: y + 3)); tri.close()
                    (m == "out" ? IC.purple : IC.good).setFill()
                    tri.fill()
                }
            }
            if perPixel < 2 || i % Int(perPixel) == 0 {
                hit(NSRect(x: sx, y: y, width: max(sw, 2), height: chartH), .jump(s.line),
                    tip: String(format: "#%d · %.3f s · starts %@%@%@", i + 1, s.duration, StreamKit.clock(starts[i], short: true), s.inAd ? " · ad" : "", s.discontinuity ? " · discontinuity" : ""))
            }
        }
        y = base + 4
        // Axis and legend.
        let axis: [NSAttributedString.Key: Any] = [.font: IC.digits(10), .foregroundColor: IC.dim]
        if drawing {
            ("0:00" as NSString).draw(at: NSPoint(x: x0, y: y), withAttributes: axis)
            let end = StreamKit.clock(total, short: true, ms: false) as NSString
            end.draw(at: NSPoint(x: x0 + w - end.size(withAttributes: axis).width, y: y), withAttributes: axis)
        }
        y += 16
        var lx = x0
        for (label, color) in [("segment", IC.accent), ("ad", IC.purple), ("over target", IC.bad), ("discontinuity", IC.warn)] {
            if label == "ad" && !segments.contains(where: \.inAd) { continue }
            if label == "discontinuity" && !segments.contains(where: \.discontinuity) { continue }
            if label == "over target" && !segments.contains(where: { $0.duration.rounded() > target }) { continue }
            if drawing {
                color.withAlphaComponent(0.7).setFill()
                NSBezierPath(roundedRect: NSRect(x: lx, y: y + 3, width: 8, height: 8), xRadius: 2, yRadius: 2).fill()
                (label as NSString).draw(at: NSPoint(x: lx + 11, y: y), withAttributes: axis)
            }
            lx += 11 + (label as NSString).size(withAttributes: axis).width + 12
        }
        return y + 22
    }
}

// MARK: - Ad breaks / periods / events on a timeline

final class BreaksCard: InspectorCard {
    let breaks: [StreamReport.Break]
    let total: Double?
    init(title: String, total: Double?, breaks: [StreamReport.Break]) {
        self.breaks = breaks; self.total = total
        super.init(title: title)
        count = breaks.count
    }
    required init?(coder: NSCoder) { fatalError() }

    override func render(_ width: CGFloat, drawing: Bool) -> CGFloat {
        var y: CGFloat = 10
        drawTitle(&y, width, drawing: drawing)
        let known = breaks.compactMap(\.time)
        let span = total ?? max(60, (known.max() ?? 0) * 1.25)
        let x0 = Self.pad + 6, w = width - 2 * Self.pad - 12
        let trackY = y + 14
        func xFor(_ b: StreamReport.Break) -> CGFloat? {
            switch b.kind {
            case .pre: return x0
            case .post: return x0 + w
            default:
                if let t = b.time { return x0 + CGFloat(min(t / span, 1)) * w }
                if b.position.hasSuffix("%"), let p = Double(b.position.dropLast()) { return x0 + CGFloat(p / 100) * w }
                return nil
            }
        }
        if drawing {
            IC.dim.withAlphaComponent(0.35).setFill()
            NSBezierPath(roundedRect: NSRect(x: x0, y: trackY - 2, width: w, height: 4), xRadius: 2, yRadius: 2).fill()
        }
        for b in breaks {
            guard let x = xFor(b) else { continue }
            let color = b.kind == .pre || b.kind == .post ? IC.accent : IC.purple
            if let d = b.duration, let t = b.time, d > 0, drawing {
                let bw = max(3, CGFloat(d / span) * w)
                color.withAlphaComponent(0.45).setFill()
                NSBezierPath(roundedRect: NSRect(x: x0 + CGFloat(t / span) * w, y: trackY - 5, width: min(bw, x0 + w - x), height: 10), xRadius: 3, yRadius: 3).fill()
            }
            if drawing {
                let d = NSBezierPath()
                d.move(to: NSPoint(x: x, y: trackY - 8)); d.line(to: NSPoint(x: x + 6, y: trackY)); d.line(to: NSPoint(x: x, y: trackY + 8)); d.line(to: NSPoint(x: x - 6, y: trackY)); d.close()
                color.setFill()
                d.fill()
            }
            hit(NSRect(x: x - 7, y: trackY - 9, width: 14, height: 18), .jump(b.line), tip: b.position + " · " + b.label)
        }
        y = trackY + 12
        let axis: [NSAttributedString.Key: Any] = [.font: IC.digits(10), .foregroundColor: IC.dim]
        if drawing {
            ("start" as NSString).draw(at: NSPoint(x: x0 - 4, y: y), withAttributes: axis)
            let end = (total.map { StreamKit.clock($0, short: true, ms: false) } ?? "end") as NSString
            end.draw(at: NSPoint(x: x0 + w - end.size(withAttributes: axis).width + 4, y: y), withAttributes: axis)
        }
        y += 20
        for b in breaks {
            let top = y
            let m = NSMutableAttributedString(attributedString: str(b.position, IC.digits(11.5, .semibold), IC.fg))
            m.append(str("   " + b.label + (b.duration.map { String(format: " · %.3f s", $0) } ?? ""), IC.font(11.5), IC.dim))
            y += text(m, x: Self.pad + 4, y: y, width: width - 2 * Self.pad - 8, drawing: drawing) + 6
            if isCurrent(b.line) { currentMark(NSRect(x: 0, y: top, width: width, height: y - top), drawing: drawing) }
            hit(NSRect(x: Self.pad, y: top - 2, width: width - 2 * Self.pad, height: y - top - 2), .jump(b.line))
        }
        return y + 4
    }
}

// MARK: - When VAST beacons fire

final class TrackingCard: InspectorCard {
    let duration: Double
    let events: [StreamReport.TrackingEvent]
    init(title: String, duration: Double, events: [StreamReport.TrackingEvent]) {
        self.duration = max(duration, 0.001); self.events = events
        super.init(title: title)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func render(_ width: CGFloat, drawing: Bool) -> CGFloat {
        var y: CGFloat = 10
        drawTitle(&y, width, drawing: drawing, trailing: StreamKit.clock(duration, short: true) + " ad")
        let x0 = Self.pad + 8, w = width - 2 * Self.pad - 16
        let trackY = y + 6
        if drawing {
            IC.accent.withAlphaComponent(0.25).setFill()
            NSBezierPath(roundedRect: NSRect(x: x0, y: trackY, width: w, height: 8), xRadius: 4, yRadius: 4).fill()
        }
        let timed = events.filter { $0.at != nil }.sorted { $0.at! < $1.at! }
        var lane = 0
        var lastX: [CGFloat] = [-100, -100, -100]
        let la: [NSAttributedString.Key: Any] = [.font: IC.font(10, .medium), .foregroundColor: IC.fg]
        for e in timed {
            let x = x0 + CGFloat(min(e.at! / duration, 1)) * w
            let label = e.event + (e.count > 1 ? " ×\(e.count)" : "")
            let lw = (label as NSString).size(withAttributes: la).width
            lane = (0..<3).first { x - lw / 2 > lastX[$0] + 4 } ?? 2
            lastX[lane] = x + lw / 2
            let ly = trackY + 16 + CGFloat(lane) * 15
            if drawing {
                IC.accent.setFill()
                NSRect(x: x - 0.75, y: trackY - 3, width: 1.5, height: ly - trackY + 3).fill()
                NSBezierPath(ovalIn: NSRect(x: x - 4, y: trackY, width: 8, height: 8)).fill()
                var lx = x - lw / 2
                lx = min(max(lx, Self.pad), width - Self.pad - lw)
                (label as NSString).draw(at: NSPoint(x: lx, y: ly), withAttributes: la)
            }
            hit(NSRect(x: x - 6, y: trackY - 4, width: 12, height: ly - trackY + 18), .jump(e.line),
                tip: String(format: "%@ at %.2f s · %d URL%@", e.event, e.at!, e.count, e.count == 1 ? "" : "s"))
        }
        y = trackY + 16 + 3 * 15 + 4
        let other = events.filter { $0.at == nil }
        if !other.isEmpty {
            y += text(str("On interaction", IC.font(10.5, .semibold), IC.dim), x: Self.pad, y: y, width: w, drawing: drawing) + 4
            var x = Self.pad
            for e in other {
                let a: [NSAttributedString.Key: Any] = [.font: IC.font(10.5, .medium), .foregroundColor: IC.fg]
                let s = e.event + (e.count > 1 ? " ×\(e.count)" : "")
                let cw = (s as NSString).size(withAttributes: a).width + 14
                if x + cw > width - Self.pad { x = Self.pad; y += 24 }
                let r = NSRect(x: x, y: y, width: cw, height: 20)
                if drawing {
                    IC.faint.setFill()
                    NSBezierPath(roundedRect: r, xRadius: 10, yRadius: 10).fill()
                    (s as NSString).draw(at: NSPoint(x: x + 7, y: y + 3), withAttributes: a)
                }
                hit(r, .jump(e.line))
                x += cw + 5
            }
            y += 26
        }
        return y + 6
    }
}

// MARK: - SCTE-35 messages, decoded

final class SCTECard: InspectorCard {
    let items: [(line: Int, text: String, decoded: SCTE35)]
    var open: Set<Int> = []
    init(title: String, items: [(line: Int, text: String, decoded: SCTE35)]) {
        self.items = items
        super.init(title: title)
        count = items.count
        if items.count == 1 { open = [0] }
    }
    required init?(coder: NSCoder) { fatalError() }

    override func render(_ width: CGFloat, drawing: Bool) -> CGFloat {
        var y: CGFloat = 10
        drawTitle(&y, width, drawing: drawing, trailing: "click to expand")
        for (k, it) in items.enumerated() {
            let top = y
            let d = it.decoded
            let color = d.error != nil ? IC.bad : d.isBreakStart ? IC.purple : d.isBreakEnd ? IC.good : IC.accent
            icon(open.contains(k) ? "chevron.down" : "chevron.right", in: NSRect(x: Self.pad - 2, y: y, width: 14, height: 15), color: IC.dim, drawing: drawing)
            let h = text(str(d.summary, IC.font(11.5, .medium), color), x: Self.pad + 14, y: y, width: width - 2 * Self.pad - 40, drawing: drawing)
            let jr = NSRect(x: width - Self.pad - 20, y: y - 1, width: 20, height: 17)
            icon("arrow.turn.down.left", in: jr, color: IC.dim, drawing: drawing)
            hit(jr, .jump(it.line), tip: "Line \(it.line + 1)")
            hit(NSRect(x: Self.pad - 4, y: top - 2, width: width - 2 * Self.pad - 20, height: h + 4), .toggle(k))
            y += h + 6
            if open.contains(k) {
                for f in d.fields {
                    let indent = CGFloat(f.depth) * 12
                    let m = NSMutableAttributedString(attributedString: str(f.name + "  ", IC.mono(10), IC.dim))
                    m.append(str(f.value, IC.mono(10, .medium), IC.fg))
                    y += text(m, x: Self.pad + 14 + indent, y: y, width: width - 2 * Self.pad - 14 - indent, drawing: drawing) + 2
                }
                y += 6
            }
            if isCurrent(it.line) { currentMark(NSRect(x: 0, y: top, width: width, height: y - top), drawing: drawing) }
        }
        return y + 4
    }
}

// MARK: - Note

final class NoteCard: InspectorCard {
    let body: String
    var buttonTitle: String?
    var buttonAction: InspectorAction?
    init(title: String, body: String) { self.body = body; super.init(title: title) }
    required init?(coder: NSCoder) { fatalError() }
    override func render(_ width: CGFloat, drawing: Bool) -> CGFloat {
        var y: CGFloat = 10
        drawTitle(&y, width, drawing: drawing)
        y += text(str(body, IC.font(11.5), IC.fg), x: Self.pad, y: y, width: width - 2 * Self.pad, drawing: drawing) + 8
        if let t = buttonTitle, let a = buttonAction {
            let at: [NSAttributedString.Key: Any] = [.font: IC.font(11.5, .semibold), .foregroundColor: IC.accent]
            let w = (t as NSString).size(withAttributes: at).width + 20
            let r = NSRect(x: Self.pad, y: y, width: w, height: 22)
            if drawing {
                IC.accent.withAlphaComponent(0.14).setFill()
                NSBezierPath(roundedRect: r, xRadius: 11, yRadius: 11).fill()
                (t as NSString).draw(at: NSPoint(x: r.minX + 10, y: r.minY + 3.5), withAttributes: at)
            }
            hit(r, a)
            y += 30
        }
        return y + 2
    }
}
