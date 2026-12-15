import AppKit

// MARK: - Tool header (segment inspector, alignment check)

/// Heads a pinned tool result in the inspector: what ran, on what, and buttons to re-run it, open
/// its full text in a tab, or dismiss it. Pinned results stay while the document is re-analysed.
final class ToolHeaderCard: InspectorCard {
    let kind: String
    let report: StreamReport
    var buttons: [(title: String, action: InspectorAction)] = []
    var onClose: (() -> Void)?

    init(kind: String, report: StreamReport) {
        self.kind = kind
        self.report = report
        super.init(title: kind)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 10, yRadius: 10)
        IC.accent.withAlphaComponent(0.07).setFill()
        path.fill()
        IC.accent.withAlphaComponent(0.45).setStroke()
        path.lineWidth = 1
        path.stroke()
        super.draw(dirtyRect)
    }

    override func render(_ width: CGFloat, drawing: Bool) -> CGFloat {
        var y: CGFloat = 10
        let p = Self.pad
        let attrs: [NSAttributedString.Key: Any] = [.font: IC.font(10, .bold), .foregroundColor: IC.accent, .kern: 0.6]
        if drawing { (kind.uppercased() as NSString).draw(at: NSPoint(x: p, y: y), withAttributes: attrs) }
        let close = NSRect(x: width - p - 18, y: y - 3, width: 20, height: 20)
        icon("xmark", in: close, color: IC.dim, drawing: drawing)
        hit(close, .custom { [weak self] in self?.onClose?() }, tip: "Dismiss")
        y += 20
        y += text(str(report.title, IC.font(15, .bold), IC.fg), x: p, y: y, width: width - 2 * p, drawing: drawing) + 2
        if !report.subtitle.isEmpty {
            y += text(str(report.subtitle, IC.font(11.5), IC.dim), x: p, y: y, width: width - 2 * p, drawing: drawing) + 8
        }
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
        if !report.badges.isEmpty { y += h + 8 }
        x = p
        for b in buttons {
            let at: [NSAttributedString.Key: Any] = [.font: IC.font(11.5, .semibold), .foregroundColor: IC.accent]
            let w = (b.title as NSString).size(withAttributes: at).width + 20
            if x + w > width - p, x > p { x = p; y += 28 }
            let r = NSRect(x: x, y: y, width: w, height: 22)
            if drawing {
                IC.accent.withAlphaComponent(0.14).setFill()
                NSBezierPath(roundedRect: r, xRadius: 11, yRadius: 11).fill()
                (b.title as NSString).draw(at: NSPoint(x: r.minX + 10, y: r.minY + 3.5), withAttributes: at)
            }
            hit(r, b.action)
            x += w + 6
        }
        if !buttons.isEmpty { y += 30 }
        return y + 2
    }
}

// MARK: - Rendition lanes

/// Every rendition on one timeline, its segment boundaries as ticks: ticks that don't line up with
/// the reference rendition are red, discontinuities amber. When something is off, a second strip
/// zooms in on the first mismatch.
final class LanesCard: InspectorCard {
    let lanes: [StreamReport.Lane]
    let focus: Double?
    init(title: String, lanes: [StreamReport.Lane], focus: Double?) {
        self.lanes = lanes
        self.focus = focus
        super.init(title: title)
        count = lanes.count
    }
    required init?(coder: NSCoder) { fatalError() }

    override func render(_ width: CGFloat, drawing: Bool) -> CGFloat {
        var y: CGFloat = 10
        drawTitle(&y, width, drawing: drawing, trailing: "◆ reference")
        let usable = lanes.filter { $0.end > $0.start }
        guard let lo = usable.map(\.start).min(), let hi = usable.map(\.end).max(), hi > lo else {
            y += text(str("No timing to compare.", IC.font(11.5), IC.dim), x: Self.pad, y: y, width: width - 2 * Self.pad, drawing: drawing) + 10
            return y
        }
        y = strip(lo...hi, y: y, width: width, labels: true, drawing: drawing)
        if let f = focus {
            let span = min(hi - lo, 24)
            let a = max(lo, min(f - span / 2, hi - span))
            y += 4
            y += text(str("Around \(StreamKit.clock(f)): the first boundary that doesn't line up", IC.font(10.5, .semibold), IC.bad), x: Self.pad, y: y, width: width - 2 * Self.pad, drawing: drawing) + 6
            y = strip(a...(a + span), y: y, width: width, labels: false, drawing: drawing)
        }
        return y + 4
    }

    /// Draws the lanes over `range`; returns the new y.
    private func strip(_ range: ClosedRange<Double>, y start: CGFloat, width: CGFloat, labels: Bool, drawing: Bool) -> CGFloat {
        var y = start
        let x0 = Self.pad + 4, x1 = width - Self.pad
        let scale = Double(x1 - x0) / max(0.001, range.upperBound - range.lowerBound)
        func px(_ t: Double) -> CGFloat { x0 + CGFloat((t - range.lowerBound) * scale) }
        let zoomed = !labels
        for lane in lanes {
            let top = y
            if labels {
                let m = NSMutableAttributedString()
                let color = lane.tone == .neutral ? IC.fg : IC.tone(lane.tone)
                m.append(str((lane.reference ? "◆ " : "") + lane.label, IC.font(11, .semibold), color))
                if !lane.detail.isEmpty { m.append(str("   " + lane.detail, IC.font(10.5), IC.dim)) }
                let tw = width - 2 * Self.pad - (lane.uri != nil ? 24 : 0)
                let th = text(m, x: x0, y: y, width: tw, drawing: drawing, maxLines: 2)
                if let l = lane.line { hit(NSRect(x: x0 - 2, y: y - 1, width: tw, height: th + 2), .jump(l)) }
                if let u = lane.uri {
                    let r = NSRect(x: width - Self.pad - 20, y: y - 2, width: 20, height: 18)
                    icon("arrow.up.forward.square", in: r, color: IC.accent, drawing: drawing)
                    hit(r, .open(u), tip: "Open the playlist in a new tab")
                }
                y += th + 3
            } else {
                if drawing {
                    let a: [NSAttributedString.Key: Any] = [.font: IC.font(9.5), .foregroundColor: IC.dim]
                    (lane.label as NSString).draw(with: NSRect(x: x0, y: y, width: x1 - x0, height: 13), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: a)
                }
                y += 13
            }
            let barH: CGFloat = zoomed ? 16 : 12
            let bar = NSRect(x: px(max(lane.start, range.lowerBound)), y: y, width: max(0, px(min(lane.end, range.upperBound)) - px(max(lane.start, range.lowerBound))), height: barH)
            if drawing {
                NSGraphicsContext.saveGraphicsState()
                NSRect(x: x0, y: y - 2, width: x1 - x0, height: barH + 4).clip()
                let base = lane.kind == .audio ? IC.tone(.good) : lane.kind == .text ? IC.tone(.warn) : IC.accent
                base.withAlphaComponent(lane.reference ? 0.32 : 0.2).setFill()
                NSBezierPath(roundedRect: bar, xRadius: 3, yRadius: 3).fill()
                IC.fg.withAlphaComponent(zoomed ? 0.55 : 0.28).setFill()
                let bad = Set(lane.bad)
                var lastX: CGFloat = -10
                for b in lane.boundaries where range.contains(b) && !bad.contains(b) {
                    let x = px(b)
                    if !zoomed && x - lastX < 1.5 { continue }
                    lastX = x
                    NSRect(x: x - 0.5, y: y + 2, width: 1, height: barH - 4).fill()
                }
                IC.warn.setFill()
                for d in lane.discontinuities where range.contains(d) { NSRect(x: px(d) - 1, y: y - 2, width: 2, height: barH + 4).fill() }
                IC.bad.setFill()
                for b in lane.bad where range.contains(b) { NSRect(x: px(b) - 1, y: y - 2, width: 2, height: barH + 4).fill() }
                NSGraphicsContext.restoreGraphicsState()
            }
            y += barH + (zoomed ? 6 : 10)
            if isCurrent(lane.line) { currentMark(NSRect(x: 0, y: top, width: width, height: y - top - 4), drawing: drawing) }
        }
        // Time axis.
        if drawing {
            let a: [NSAttributedString.Key: Any] = [.font: IC.digits(9.5), .foregroundColor: IC.dim]
            let short = range.upperBound - range.lowerBound < 120
            let l = StreamKit.clock(range.lowerBound, short: true, ms: short) as NSString
            let r = StreamKit.clock(range.upperBound, short: true, ms: short) as NSString
            l.draw(at: NSPoint(x: x0, y: y - 4), withAttributes: a)
            let w = r.size(withAttributes: a).width
            r.draw(at: NSPoint(x: x1 - w, y: y - 4), withAttributes: a)
        }
        return y + 12
    }
}
