import AppKit

/// The toolbar's saved-state pill. Nothing while the document matches its file; "● Edited · 3
/// changes" (amber) once it doesn't; on save it turns teal, "✓ Saved", and fades away. Click it
/// for Save, the next and previous change, and Revert to Saved.
final class SaveStatePill: NSView {
    enum State: Equatable { case clean, edited(changes: Int, untitled: Bool), saved }

    private(set) var state: State = .clean
    var onClick: ((SaveStatePill) -> Void)?
    /// The pill has something to show (true) or has faded out (false): its toolbar item is shown or
    /// hidden with it, so an empty slot doesn't sit in the toolbar (or widen a neighbour's capsule).
    var onVisibilityChange: ((Bool) -> Void)?
    private var hideWork: DispatchWorkItem?
    private var hovering = false
    private var dotScale: CGFloat = 1

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        alphaValue = 0
        setAccessibilityRole(.button)
        setAccessibilityLabel("Saved state")
    }
    required init?(coder: NSCoder) { fatalError() }

    static let margin: CGFloat = 6

    override var intrinsicContentSize: NSSize {
        // `margin` on each side: room between the pill and the toolbar's own capsule around it.
        NSSize(width: ceil(textSize.width) + 30 + 2 * Self.margin, height: 22)
    }

    private var title: String {
        switch state {
        case .clean: return ""
        case .saved: return "Saved"
        case let .edited(n, untitled):
            if untitled { return "Not Saved" }
            return n > 0 ? "Edited · \(n.formatted()) \(n == 1 ? "change" : "changes")" : "Edited"
        }
    }

    private var tint: NSColor {
        if case .saved = state { return AboutPane.teal }
        return AboutPane.amber
    }

    private var textAttrs: [NSAttributedString.Key: Any] {
        [.font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: NSColor.labelColor.withAlphaComponent(0.8)]
    }
    private var textSize: NSSize { (title as NSString).size(withAttributes: textAttrs) }

    func set(_ new: State, animated: Bool = true) {
        let old = state
        guard new != old else { return }
        hideWork?.cancel()
        state = new
        invalidateIntrinsicContentSize()
        toolTip = {
            switch new {
            case .clean: return nil
            case .saved: return "All changes saved"
            case .edited(_, true): return "This document hasn't been saved yet. Click for options."
            case .edited: return "Changes since you last saved, marked in the gutter. Click for options."
            }
        }()
        let show: CGFloat = new == .clean ? 0 : 1
        if new != .clean { onVisibilityChange?(true) }
        let hideIfClean = { [weak self] in
            guard let self, self.state == .clean else { return }
            self.onVisibilityChange?(false)
        }
        if animated {
            NSAnimationContext.runAnimationGroup({ c in
                c.duration = new == .clean ? 0.45 : 0.18
                animator().alphaValue = show
            }, completionHandler: new == .clean ? hideIfClean : nil)
        } else {
            alphaValue = show
            if new == .clean { hideIfClean() }
        }
        // The dot pops when the document first gets edited.
        if animated, case .edited = new, old == .clean || old == .saved { pop() }
        if new == .saved {
            let w = DispatchWorkItem { [weak self] in self?.set(.clean) }
            hideWork = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6, execute: w)
        }
        needsDisplay = true
    }

    private func pop() {
        let start = Date()
        Timer.scheduledTimer(withTimeInterval: 1 / 60, repeats: true) { [weak self] t in
            guard let self else { t.invalidate(); return }
            let p = min(1, Date().timeIntervalSince(start) / 0.35)
            self.dotScale = 1 + 0.6 * sin(.pi * p) * (1 - p)
            self.needsDisplay = true
            if p >= 1 { t.invalidate(); self.dotScale = 1 }
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard state != .clean || alphaValue > 0, !title.isEmpty else { return }
        let r = bounds.insetBy(dx: Self.margin + 0.5, dy: max(0.5, (bounds.height - 22) / 2 + 0.5))
        // Shown again from a hidden toolbar slot, AppKit can ask for a drawing before the slot has a
        // size: the inset rect is then null (infinite/NaN coordinates), and stroking the check mark
        // through NaN points throws. Draw nothing until there's room; the next layout redraws.
        guard !r.isNull, r.width >= 20, r.height >= 10, r.origin.x.isFinite, r.origin.y.isFinite else { return }
        let capsule = NSBezierPath(roundedRect: r, xRadius: r.height / 2, yRadius: r.height / 2)
        tint.withAlphaComponent(hovering ? 0.24 : 0.15).setFill()
        capsule.fill()
        tint.withAlphaComponent(0.45).setStroke()
        capsule.lineWidth = 1
        capsule.stroke()

        let cy = r.midY, cx = r.minX + 12
        if state == .saved {   // a check mark
            let p = NSBezierPath()
            // Flipped view: y grows downward, so the short stroke goes down and the long one up.
            p.move(to: NSPoint(x: cx - 3.5, y: cy))
            p.line(to: NSPoint(x: cx - 1, y: cy + 2.8))
            p.line(to: NSPoint(x: cx + 3.8, y: cy - 3))
            p.lineWidth = 1.8; p.lineCapStyle = .round; p.lineJoinStyle = .round
            tint.setStroke(); p.stroke()
        } else {
            let d = 7 * dotScale
            tint.setFill()
            NSBezierPath(ovalIn: NSRect(x: cx - d / 2, y: cy - d / 2, width: d, height: d)).fill()
        }
        let ts = textSize
        (title as NSString).draw(at: NSPoint(x: r.minX + 21, y: cy - ts.height / 2), withAttributes: textAttrs)
    }

    override var isFlipped: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovering = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovering = false; needsDisplay = true }
    override func mouseDown(with event: NSEvent) {
        guard case .edited = state else { return }
        onClick?(self)
    }
    override func hitTest(_ point: NSPoint) -> NSView? { state == .clean ? nil : super.hitTest(point) }
}
