import AppKit

/// The toolbar's saved-state pill. Nothing while the document matches its file; "● Edited · 3
/// changes" (amber) once it doesn't; on save it turns teal, "✓ Saved", and fades away. Click it
/// for Save, the next and previous change, and Revert to Saved.
final class SaveStatePill: NSView {
    enum State: Equatable { case clean, edited(changes: Int, untitled: Bool), saved }

    private(set) var state: State = .clean
    /// What's drawn: the state, or while fading out to clean, the state it's leaving.
    private var look: State = .clean
    var onClick: ((SaveStatePill) -> Void)?
    /// The pill needs its toolbar slot (true), or has shrunk away to nothing (false): the item is
    /// shown or hidden with it, so no empty slot sits in the toolbar.
    var onVisibilityChange: ((Bool) -> Void)?
    private var hideWork: DispatchWorkItem?
    private var hovering = false
    private var dotScale: CGFloat = 1
    /// The width the toolbar gives the pill: animated with its opacity, so it grows in and shrinks
    /// away smoothly instead of the toolbar snapping around it.
    private var shownWidth: CGFloat = 0
    private var animation: Timer?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        alphaValue = 0
        setAccessibilityRole(.button)
        setAccessibilityLabel("Saved state")
    }
    required init?(coder: NSCoder) { fatalError() }

    static let margin: CGFloat = 6

    // At least 1 pt: the toolbar warns about (and mis-measures) a zero-width item view.
    override var intrinsicContentSize: NSSize { NSSize(width: max(1, shownWidth), height: 22) }

    /// The width that fits `s`, `margin` on each side (room inside the toolbar's capsule).
    private func fullWidth(_ s: State) -> CGFloat {
        s == .clean ? 0 : ceil((title(s) as NSString).size(withAttributes: textAttrs).width) + 30 + 2 * Self.margin
    }

    private func title(_ s: State) -> String {
        switch s {
        case .clean: return ""
        case .saved: return "Saved"
        case let .edited(n, untitled):
            if untitled { return "Not Saved" }
            return n > 0 ? "Edited · \(n.formatted()) \(n == 1 ? "change" : "changes")" : "Edited"
        }
    }

    private var tint: NSColor {
        if case .saved = look { return AboutPane.teal }
        return AboutPane.amber
    }

    private var textAttrs: [NSAttributedString.Key: Any] {
        [.font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: NSColor.labelColor.withAlphaComponent(0.8)]
    }

    func set(_ new: State, animated: Bool = true) {
        let old = state
        guard new != old else { return }
        hideWork?.cancel()
        state = new
        if new != .clean { look = new }
        toolTip = {
            switch new {
            case .clean: return nil
            case .saved: return "All changes saved"
            case .edited(_, true): return "This document hasn't been saved yet. Click for options."
            case .edited: return "Changes since you last saved, marked in the gutter. Click for options."
            }
        }()
        if new != .clean && old == .clean { onVisibilityChange?(true) }
        let target = fullWidth(new), alpha: CGFloat = new == .clean ? 0 : 1
        let finish = { [weak self] in
            guard let self, self.state == .clean else { return }
            self.look = .clean
            self.onVisibilityChange?(false)
        }
        if animated {
            // Growing in and shrinking away take a little longer than a change of text.
            let duration = new == .clean ? 0.38 : old == .clean ? 0.28 : 0.2
            animate(width: target, alpha: alpha, duration: duration, then: new == .clean ? finish : nil)
        } else {
            animation?.invalidate()
            shownWidth = target
            alphaValue = alpha
            invalidateIntrinsicContentSize()
            if new == .clean { finish() }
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

    /// Jumps to the end of any animation (snapshots and tests).
    func settle() {
        animation?.invalidate()
        animation = nil
        shownWidth = fullWidth(state)
        alphaValue = state == .clean ? 0 : 1
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    /// Width and opacity together, eased, a frame at a time (the toolbar lays out each frame).
    private func animate(width target: CGFloat, alpha targetAlpha: CGFloat, duration: TimeInterval, then done: (() -> Void)?) {
        animation?.invalidate()
        let w0 = shownWidth, a0 = alphaValue, start = Date()
        let t = Timer(timeInterval: 1 / 60, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            let p = min(1, Date().timeIntervalSince(start) / duration)
            let e = p < 0.5 ? 2 * p * p : 1 - pow(-2 * p + 2, 2) / 2   // ease in-out
            self.shownWidth = (w0 + (target - w0) * e).rounded()
            // Fading out, the text goes before the space it leaves; fading in, after.
            let ae = targetAlpha < a0 ? min(1, e * 1.4) : max(0, (e - 0.25) / 0.75)
            self.alphaValue = a0 + (targetAlpha - a0) * ae
            self.invalidateIntrinsicContentSize()
            self.needsDisplay = true
            if p >= 1 {
                timer.invalidate()
                self.animation = nil
                done?()
            }
        }
        RunLoop.main.add(t, forMode: .common)
        animation = t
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
        let title = self.title(look)
        guard !title.isEmpty else { return }
        let r = bounds.insetBy(dx: Self.margin + 0.5, dy: max(0.5, (bounds.height - 22) / 2 + 0.5))
        // Shown again from a hidden toolbar slot, AppKit can ask for a drawing before the slot has a
        // size: the inset rect is then null (infinite/NaN coordinates), and stroking the check mark
        // through NaN points throws. Draw nothing until there's room; the next layout redraws.
        guard !r.isNull, r.width >= 20, r.height >= 10, r.origin.x.isFinite, r.origin.y.isFinite else { return }
        let capsule = NSBezierPath(roundedRect: r, xRadius: r.height / 2, yRadius: r.height / 2)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        capsule.addClip()   // while it shrinks, the text is cut by the capsule, not drawn past it
        tint.withAlphaComponent(hovering ? 0.24 : 0.15).setFill()
        capsule.fill()

        let cy = r.midY, cx = r.minX + 12
        if look == .saved {   // a check mark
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
        let ts = (title as NSString).size(withAttributes: textAttrs)
        (title as NSString).draw(at: NSPoint(x: r.minX + 21, y: cy - ts.height / 2), withAttributes: textAttrs)
        NSGraphicsContext.restoreGraphicsState()
        NSGraphicsContext.saveGraphicsState()   // balanced by the deferred restore
        tint.withAlphaComponent(0.45).setStroke()
        capsule.lineWidth = 1
        capsule.stroke()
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
