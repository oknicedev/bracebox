import AppKit

/// Line numbers for the plain-text editor. Line starts are scanned lazily and only as far as
/// needed, and an edit only invalidates lines after it, so huge files stay responsive.
final class TextRuler: NSRulerView {
    weak var textView: NSTextView?
    weak var folding: TextFolding?
    /// Lines changed since the last save: bars at the gutter's edge.
    weak var changes: ChangeTracker?
    /// Streaming problems by (zero-based) line: a coloured capsule behind the line number.
    var diagnostics: [Int: StreamProblem.Severity] = [:]
    private var starts: [Int] = [0]
    private var scanned = 0

    init(scrollView: NSScrollView, textView: NSTextView) {
        self.textView = textView
        super.init(scrollView: scrollView, orientation: .verticalRuler)
        clipsToBounds = true
        clientView = textView
        ruleThickness = 44
    }
    required init(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    func reset() {
        starts = [0]
        scanned = 0
        needsDisplay = true
    }

    func invalidate(from loc: Int) {
        var lo = 0, hi = starts.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if starts[mid] <= loc { lo = mid + 1 } else { hi = mid }
        }
        if lo < starts.count { starts.removeSubrange(lo...) }
        scanned = min(scanned, loc)
        needsDisplay = true
    }

    private func scan(to target: Int) {
        guard let s = textView?.textStorage?.mutableString else { return }
        let t = min(target, s.length)
        guard scanned < t else { return }
        let chunk = 1 << 16
        var buf = [unichar](repeating: 0, count: chunk)
        var pos = scanned
        while pos < t {
            let n = min(chunk, s.length - pos)
            buf.withUnsafeMutableBufferPointer { s.getCharacters($0.baseAddress!, range: NSRange(location: pos, length: n)) }
            for i in 0..<n where buf[i] == 10 { starts.append(pos + i + 1) }
            pos += n
        }
        scanned = pos
    }

    /// Zero-based line index containing UTF-16 offset `loc`.
    func lineIndex(of loc: Int) -> Int {
        scan(to: loc + 1)
        var lo = 0, hi = starts.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) >> 1
            if starts[mid] <= loc { lo = mid } else { hi = mid - 1 }
        }
        return lo
    }

    func lineStart(_ index: Int) -> Int { index < starts.count ? starts[index] : starts[starts.count - 1] }

    var lineCount: Int? {
        guard let s = textView?.textStorage?.mutableString else { return nil }
        scan(to: s.length)
        return starts.count
    }

    override func draw(_ dirtyRect: NSRect) {
        RowRenderer.shared.theme.canvas.setFill()
        bounds.intersection(dirtyRect).fill()
        RowRenderer.shared.theme.gutter.setFill()
        bounds.intersection(dirtyRect).fill(using: .sourceOver)
        drawHashMarksAndLabels(in: dirtyRect)
    }

    private func changedAttrs(_ font: NSFont) -> [NSAttributedString.Key: Any] {
        [.font: font, .foregroundColor: RowRenderer.shared.theme.foreground.withAlphaComponent(0.85)]
    }

    /// The bar for a changed line (as tall as the line, wrapped rows included), and a dot on a
    /// folded header whose inside has changes.
    private func drawChange(_ c: ChangeTracker, line li: Int, kind: ChangeTracker.Kind?, start st: Int, end lineEnd: Int,
                            frag: NSRect, y: CGFloat, in tv: NSTextView) {
        guard let lm = tv.layoutManager else { return }
        let x = ruleThickness - 4, a = c.opacity
        if let kind {
            var bottom = y + frag.height
            if lineEnd > st, lineEnd - 1 < (tv.textStorage?.length ?? 0), folding?.hiddenRange(containing: lineEnd - 1) == nil {
                let last = lm.lineFragmentRect(forGlyphAt: lm.glyphIndexForCharacter(at: lineEnd - 1), effectiveRange: nil)
                bottom = max(bottom, convert(NSPoint(x: 0, y: last.maxY + tv.textContainerOrigin.y), from: tv).y)
            }
            ChangeTracker.color(kind).withAlphaComponent(a).setFill()
            NSBezierPath(roundedRect: NSRect(x: x, y: y + 1, width: 3, height: max(3, bottom - y - 2)), xRadius: 1.5, yRadius: 1.5).fill()
        }
        // Deleted lines get no mark in the gutter (a notch between lines was hard to read): they
        // show in the status bar's "−N" and the side-by-side view.
        if let f = folding, let k = f.region(onLine: st, lineEnd), f.isFolded(f.range(ofRegion: k)) {
            let inside = f.range(ofRegion: k)
            let lastLine = lineIndex(of: max(st, NSMaxRange(inside) - 1))
            if lastLine > li, c.hasChange(in: (li + 1)...lastLine) {
                AboutPane.amber.withAlphaComponent(a).setFill()
                NSBezierPath(ovalIn: NSRect(x: x - 0.5, y: y + frag.height / 2 - 2, width: 4, height: 4)).fill()
            }
        }
    }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        guard let tv = textView, let lm = tv.layoutManager, let tc = tv.textContainer, let s = tv.textStorage?.mutableString else { return }
        let len = s.length
        let vis = tv.visibleRect
        let glyphs = lm.glyphRange(forBoundingRect: NSRect(x: 0, y: vis.minY, width: max(vis.maxX, 1), height: vis.height), in: tc)
        let chars = lm.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        let end = NSMaxRange(chars)
        scan(to: end + 1)
        let font = NSFont.monospacedDigitSystemFont(ofSize: max(8, (tv.font?.pointSize ?? 12) - 1), weight: .regular)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: RowRenderer.shared.theme.dim]
        let origin = tv.textContainerOrigin
        var li = lineIndex(of: chars.location)
        var widest: CGFloat = 0
        let R = RowRenderer.shared
        let chevronX = ruleThickness - 16
        while li < starts.count {
            let st = starts[li]
            if st > end || st > len { break }
            if let h = folding?.hiddenRange(containing: st) {   // a folded line: carry on after the fold
                li = lineIndex(of: NSMaxRange(h)) + 1
                continue
            }
            var frag: NSRect
            if st == len {
                frag = lm.extraLineFragmentRect
                if frag.height == 0 { break }
            } else {
                frag = lm.lineFragmentRect(forGlyphAt: lm.glyphIndexForCharacter(at: st), effectiveRange: nil)
            }
            let y = convert(NSPoint(x: 0, y: frag.minY + origin.y), from: tv).y
            let label = String(li + 1) as NSString
            let size = label.size(withAttributes: attrs)
            widest = max(widest, size.width)
            let lineEnd = li + 1 < starts.count ? starts[li + 1] - 1 : len
            let changed = changes?.kind(atLine: li)
            if let sev = diagnostics[li], sev != .info {
                let color: NSColor = sev == .error ? .systemRed : .systemOrange
                let pill = NSRect(x: chevronX - 6 - size.width, y: y + (frag.height - size.height) / 2 - 0.5, width: size.width + 6, height: size.height + 1)
                color.withAlphaComponent(0.22).setFill()
                NSBezierPath(roundedRect: pill, xRadius: pill.height / 2, yRadius: pill.height / 2).fill()
                color.setFill()
                NSBezierPath(ovalIn: NSRect(x: 3, y: y + frag.height / 2 - 2.5, width: 5, height: 5)).fill()
            }
            // A changed line's number stands out a little, in the text colour.
            label.draw(at: NSPoint(x: chevronX - 3 - size.width, y: y + (frag.height - size.height) / 2),
                       withAttributes: changed == nil ? attrs : changedAttrs(font))
            if let c = changes { drawChange(c, line: li, kind: changed, start: st, end: lineEnd, frag: frag, y: y, in: tv) }
            if let f = folding, let k = f.region(onLine: st, lineEnd) {
                let folded = f.isFolded(f.range(ofRegion: k))
                let cx = chevronX + 7, cy = y + frag.height / 2, s: CGFloat = 3.6
                let path = NSBezierPath()
                if folded {
                    path.move(to: NSPoint(x: cx - s * 0.6, y: cy - s)); path.line(to: NSPoint(x: cx + s * 0.8, y: cy)); path.line(to: NSPoint(x: cx - s * 0.6, y: cy + s))
                } else {
                    path.move(to: NSPoint(x: cx - s, y: cy - s * 0.6)); path.line(to: NSPoint(x: cx + s, y: cy - s * 0.6)); path.line(to: NSPoint(x: cx, y: cy + s * 0.8))
                }
                path.close()
                (folded ? R.theme.punctuation : R.theme.dim).setFill()
                path.fill()
            }
            li += 1
        }
        // Room for the widest number on screen, or for the last line's once the scan has reached
        // it (a fold can bring far-off line numbers on screen).
        let last = scanned >= len ? (String(starts.count) as NSString).size(withAttributes: attrs).width : 0
        let needed = ceil(max(widest, last, ("00000" as NSString).size(withAttributes: attrs).width) + 22)
        if needed > ruleThickness + 0.5 {
            DispatchQueue.main.async { self.setThickness(needed) }
        }
    }
}

extension TextRuler {
    /// The line at a point in the ruler (zero-based), skipping folded lines.
    func line(at point: NSPoint) -> Int? {
        guard let tv = textView, let lm = tv.layoutManager, let tc = tv.textContainer else { return nil }
        let p = tv.convert(point, from: self)
        var frac: CGFloat = 0
        let g = lm.glyphIndex(for: NSPoint(x: 1, y: p.y - tv.textContainerOrigin.y), in: tc, fractionOfDistanceThroughGlyph: &frac)
        guard lm.numberOfGlyphs > 0 else { return 0 }
        let lf = lm.lineFragmentRect(forGlyphAt: g, effectiveRange: nil)
        guard p.y - tv.textContainerOrigin.y <= lf.maxY else { return nil }
        return visibleLine(of: lm.characterIndexForGlyph(at: g))
    }

    /// The line shown for character `c`: a folded block's hidden text and its closing line share
    /// the header's row (and the row's glyph lookup can land on either), so they map to the header.
    func visibleLine(of c: Int) -> Int {
        guard let f = folding, !f.hidden.isEmpty else { return lineIndex(of: c) }
        var c = c
        for _ in 0..<64 {
            let st = lineStart(lineIndex(of: c))
            guard let k = f.hiddenIndex(at: c) ?? (st > 0 ? f.hiddenIndex(at: st - 1) : nil), f.hidden[k].location > 0 else { break }
            c = f.hidden[k].location - 1   // the opener, on the header line
        }
        return lineIndex(of: c)
    }

    override func mouseDown(with e: NSEvent) {
        let local = convert(e.locationInWindow, from: nil)
        guard let tv = textView, let li = line(at: local) else { return }
        let len = (tv.string as NSString).length
        let st = lineStart(li)
        let end = lineIndex(of: st) + 1 < (lineCount ?? 0) ? lineStart(li + 1) - 1 : len
        if local.x >= ruleThickness - 20, let f = folding, let k = f.region(onLine: st, end) {
            let r = f.range(ofRegion: k)
            if e.modifierFlags.contains(.option) {   // ⌥-click: this and everything inside it
                let fold = !f.isFolded(r)
                var inner: [NSRange] = []
                for j in k..<f.regions.count where f.regions.start[j] < NSMaxRange(r) { inner.append(f.range(ofRegion: j)) }
                for x in inner.reversed() { fold ? f.fold(x) : f.unfold(x) }
            } else {
                f.toggle(r)
            }
            needsDisplay = true
            return
        }
        tv.window?.makeFirstResponder(tv)
        tv.setSelectedRange(NSRange(location: st, length: 0))
    }
}

extension NSRulerView {
    /// Changes the width and keeps content that was scrolled fully left fully visible (the
    /// scroll view expresses the ruler as a content inset, which a plain width change leaves stale).
    func setThickness(_ t: CGFloat) {
        guard abs(t - ruleThickness) > 0.5 else { return }
        guard let sv = scrollView else { ruleThickness = t; return }
        ruleThickness = t
        sv.pinLeftEdge()
    }
}
