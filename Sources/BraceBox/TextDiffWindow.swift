import AppKit

/// A line diff of two texts, aligned into side-by-side rows.
final class TextDiff {
    let left: NSString, right: NSString
    private(set) var startsL: [Int] = [], startsR: [Int] = []
    /// Per row: the line on each side (-1 = blank) and 0 same, 1 changed, 2 removed, 3 added.
    private(set) var rowL: [Int32] = [], rowR: [Int32] = [], status: [UInt8] = []
    private(set) var added = 0, removed = 0
    /// First row of each run of differing rows.
    private(set) var blocks: [Int] = []

    init(saved: NSString, current: NSString) {
        left = saved; right = current
        startsL = Self.starts(saved); startsR = Self.starts(current)
        let a = ChangeTracker.realLines(ChangeTracker.hashes(saved, 0, saved.length), endsWithNewline: ChangeTracker.endsWithNewline(saved))
        let b = ChangeTracker.realLines(ChangeTracker.hashes(current, 0, current.length), endsWithNewline: ChangeTracker.endsWithNewline(current))
        if startsL.count > a.count { startsL.removeLast(startsL.count - a.count) }
        if startsR.count > b.count { startsR.removeLast(startsR.count - b.count) }
        var p = 0
        while p < a.count && p < b.count && a[p] == b[p] { p += 1 }
        var e = 0
        while e < a.count - p && e < b.count - p && a[a.count - 1 - e] == b[b.count - 1 - e] { e += 1 }
        for i in 0..<p { push(i, i, 0) }
        let ops = DiffResult.myers(a, p, a.count - e, b, p, b.count - e, maxD: 20_000)
            ?? ((p..<(a.count - e)).map { ($0, -1) } + (p..<(b.count - e)).map { (-1, $0) })
        var dels: [Int] = [], ins: [Int] = []
        func flush() {
            for k in 0..<max(dels.count, ins.count) {
                let l = k < dels.count ? dels[k] : -1, r = k < ins.count ? ins[k] : -1
                push(l, r, l >= 0 && r >= 0 ? 1 : l >= 0 ? 2 : 3)
            }
            removed += dels.count; added += ins.count
            dels = []; ins = []
        }
        for (i, j) in ops {
            if i >= 0 && j >= 0 { flush(); push(i, j, 0) } else if i >= 0 { dels.append(i) } else { ins.append(j) }
        }
        flush()
        for k in 0..<e { push(a.count - e + k, b.count - e + k, 0) }
        var prev: UInt8 = 0
        for (i, s) in status.enumerated() {
            if s != 0 && prev == 0 { blocks.append(i) }
            prev = s
        }
    }

    private func push(_ l: Int, _ r: Int, _ s: UInt8) { rowL.append(Int32(l)); rowR.append(Int32(r)); status.append(s) }

    private static func starts(_ s: NSString) -> [Int] {
        var out = [0]
        let n = s.length, chunk = 1 << 16
        var buf = [unichar](repeating: 0, count: chunk)
        var pos = 0
        while pos < n {
            let k = min(chunk, n - pos)
            buf.withUnsafeMutableBufferPointer { b in
                s.getCharacters(b.baseAddress!, range: NSRange(location: pos, length: k))
                for i in 0..<k where b[i] == 10 { out.append(pos + i + 1) }
            }
            pos += k
        }
        return out
    }

    /// Line `i` of a side, without its line break, at most `limit` characters.
    func text(side: Int, _ i: Int32, limit: Int = 2000) -> String {
        let s = side == 0 ? left : right, st = side == 0 ? startsL : startsR
        guard i >= 0, Int(i) < st.count else { return "" }
        let a = st[Int(i)]
        var b = Int(i) + 1 < st.count ? st[Int(i) + 1] - 1 : s.length
        if b > a && s.character(at: b - 1) == 13 { b -= 1 }   // CRLF
        return s.substring(with: NSRange(location: a, length: max(0, min(b - a, limit))))
    }

    var lineCount: Int { max(startsL.count, startsR.count) }
}

/// Saved ↔ unsaved, side by side, from the status bar's "+N −M". Follows the document while open.
final class TextDiffWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate, NSMenuItemValidation {
    static let context = 3
    weak var source: DocWindowController?
    private(set) var diff: TextDiff
    private let savedText: NSString
    private(set) var onlyChanges = true
    private var expanded = Set<Int>()
    /// Rows shown: a row index, or -(gap + 1) for a folded run of unchanged rows.
    private(set) var vis: [Int] = []
    private(set) var gaps: [(Int, Int)] = []
    private(set) var current = -1
    let view = TextDiffView()
    private let scroll = NSScrollView()
    private let summaryLabel = NSTextField(labelWithString: "")
    private var navControl: NSSegmentedControl?
    private var onlyButton: NSButton?
    private let name: String

    init(source: DocWindowController, saved: NSString) {
        self.source = source
        savedText = saved
        name = source.document?.displayName ?? "Untitled"
        diff = TextDiff(saved: saved, current: source.textView.string as NSString)
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 760),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: true)
        w.minSize = NSSize(width: 600, height: 300)
        w.center()
        super.init(window: w)
        shouldCascadeWindows = true
        windowFrameAutosaveName = "BraceBoxSavedDiff"
        w.delegate = self
        w.title = "\(name): Unsaved Changes"
        w.tabbingMode = .disallowed
        build()
        rebuild()
        // Closes with its document's window.
        NotificationCenter.default.addObserver(self, selector: #selector(sourceClosing(_:)), name: NSWindow.willCloseNotification, object: source.window)
    }
    required init?(coder: NSCoder) { fatalError() }

    @objc private func sourceClosing(_ n: Notification) { close() }

    private func build() {
        guard let w = window else { return }
        let header = NSStackView()
        header.distribution = .fillEqually
        header.spacing = 0
        for (i, title) in ["Saved", "Now (unsaved)"].enumerated() {
            let tag = NSTextField(labelWithString: i == 0 ? "−" : "+")
            tag.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .bold)
            tag.textColor = i == 0 ? .systemRed : .systemGreen
            let label = NSTextField(labelWithString: title)
            label.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
            label.textColor = .secondaryLabelColor
            let row = NSStackView(views: [tag, label, NSView()])
            row.edgeInsets = NSEdgeInsets(top: 5, left: 12, bottom: 5, right: 12)
            header.addArrangedSubview(row)
        }
        view.ctl = self
        scroll.documentView = view
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(resized(_:)), name: NSView.frameDidChangeNotification, object: scroll.contentView)
        let sep = NSBox()
        sep.boxType = .separator
        let root = NSView(frame: w.contentLayoutRect)
        for v in [header, sep, scroll] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(v)
            NSLayoutConstraint.activate([v.leadingAnchor.constraint(equalTo: root.leadingAnchor), v.trailingAnchor.constraint(equalTo: root.trailingAnchor)])
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor),
            header.heightAnchor.constraint(equalToConstant: 26),
            sep.topAnchor.constraint(equalTo: header.bottomAnchor),
            scroll.topAnchor.constraint(equalTo: sep.bottomAnchor),
            scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        w.contentView = root
        let toolbar = NSToolbar(identifier: "BraceBoxSavedDiff")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        w.toolbar = toolbar
        w.toolbarStyle = .unified
        NotificationCenter.default.addObserver(self, selector: #selector(appearanceChanged(_:)), name: .appearanceSettingsChanged, object: nil)
        applyTheme()
    }

    /// The document changed: diff again (the saved side stays as read when the window opened, or
    /// at the last save).
    func refresh(saved: NSString? = nil) {
        guard let src = source, src.document != nil else { close(); return }
        let keep = scroll.contentView.bounds.origin
        diff = TextDiff(saved: saved ?? diff.left, current: src.textView.string as NSString)
        rebuild()
        scroll.contentView.scroll(to: NSPoint(x: 0, y: min(keep.y, max(0, view.frame.height - scroll.contentView.bounds.height))))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    private func rebuild() {
        let st = diff.status, n = st.count, c = Self.context
        var v: [Int] = []
        gaps = []
        if !onlyChanges || diff.blocks.isEmpty {
            v = Array(0..<n)
        } else {
            // Unchanged rows further than `context` from a change fold into one gap row.
            var near = [Bool](repeating: false, count: n)
            for i in 0..<n where st[i] != 0 {
                for k in max(0, i - c)...min(n - 1, i + c) { near[k] = true }
            }
            var i = 0
            while i < n {
                if near[i] { v.append(i); i += 1; continue }
                var j = i
                while j < n && !near[j] { j += 1 }
                if expanded.contains(i) { v.append(contentsOf: i..<j) } else { gaps.append((i, j)); v.append(-gaps.count) }
                i = j
            }
        }
        vis = v
        current = min(current, diff.blocks.count - 1)
        resize()
        updateSummary()
    }

    private func resize() {
        let h = max(CGFloat(vis.count) * RowRenderer.shared.lineHeight + 8, scroll.contentView.bounds.height)
        view.frame = NSRect(x: 0, y: 0, width: scroll.contentView.bounds.width, height: h)
        view.needsDisplay = true
    }
    @objc private func resized(_ n: Notification) { resize() }

    func expandGap(_ g: Int) {
        guard g < gaps.count else { return }
        expanded.insert(gaps[g].0)
        rebuild()
    }

    private func updateSummary() {
        let d = diff
        let text: String
        if d.blocks.isEmpty { text = "No unsaved changes" }
        else {
            let n = d.blocks.count
            let pos = current >= 0 ? "\(current + 1) of \(n.formatted())" : "\(n.formatted()) \(n == 1 ? "change" : "changes")"
            text = "\(pos)  ·  +\(d.added.formatted()) −\(d.removed.formatted()) lines"
        }
        window?.subtitle = text
        navControl?.isEnabled = !d.blocks.isEmpty
    }

    func go(to block: Int) {
        guard !diff.blocks.isEmpty else { NSSound.beep(); return }
        current = (block + diff.blocks.count) % diff.blocks.count
        let row = diff.blocks[current]
        if vis.firstIndex(of: row) == nil, let g = gaps.firstIndex(where: { $0.0 <= row && row < $0.1 }) { expandGap(g) }
        guard let r = vis.firstIndex(of: row) else { return }
        let lh = RowRenderer.shared.lineHeight
        let y = max(0, CGFloat(r) * lh - scroll.contentView.bounds.height / 3)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: min(y, max(0, view.frame.height - scroll.contentView.bounds.height))))
        scroll.reflectScrolledClipView(scroll.contentView)
        view.needsDisplay = true
        updateSummary()
    }

    func isCurrent(_ row: Int) -> Bool {
        guard current >= 0, current < diff.blocks.count else { return false }
        let s = diff.blocks[current]
        var e = s
        while e < diff.status.count && diff.status[e] != 0 { e += 1 }
        return row >= s && row < e
    }

    @objc func nextDifference(_ sender: Any?) { go(to: current + 1) }
    @objc func previousDifference(_ sender: Any?) { go(to: current < 0 ? -1 : current - 1) }
    @objc func toggleOnlyChanges(_ sender: Any?) {
        onlyChanges.toggle()
        onlyButton?.state = onlyChanges ? .on : .off
        expanded = []
        rebuild()
    }
    @objc private func navSegment(_ c: NSSegmentedControl) { c.selectedSegment == 0 ? previousDifference(nil) : nextDifference(nil) }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(toggleOnlyChanges(_:)): item.state = onlyChanges ? .on : .off; return true
        case #selector(nextDifference(_:)), #selector(previousDifference(_:)): return !diff.blocks.isEmpty
        default: return true
        }
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [.flexibleSpace, .onlyChanges, .navigate] }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { toolbarDefaultItemIdentifiers(toolbar) }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: id)
        if id == .onlyChanges {
            let b = NSButton(checkboxWithTitle: "Only Changes", target: self, action: #selector(toggleOnlyChanges(_:)))
            b.state = onlyChanges ? .on : .off
            onlyButton = b
            item.view = b
            item.label = "Only Changes"
        } else {
            let c = NSSegmentedControl(images: [symbol("chevron.up", "Previous Change"), symbol("chevron.down", "Next Change")],
                                       trackingMode: .momentary, target: self, action: #selector(navSegment(_:)))
            c.setToolTip("Previous Change (⌥⌘↑)", forSegment: 0)
            c.setToolTip("Next Change (⌥⌘↓)", forSegment: 1)
            navControl = c
            item.view = c
            item.label = "Navigate"
        }
        return item
    }

    @objc private func appearanceChanged(_ n: Notification) { applyTheme(); resize() }
    private func applyTheme() {
        let t = RowRenderer.shared.theme
        window?.applyTheme(t)
        scroll.backgroundColor = t.background
        view.needsDisplay = true
    }

    func windowWillClose(_ notification: Notification) {
        NotificationCenter.default.removeObserver(self)
        source?.savedDiffClosed(self)
    }
}

/// Both sides in one view (so they scroll together): line numbers, the text, and the change's
/// colours, with the changed part of a changed line picked out.
final class TextDiffView: NSView {
    weak var ctl: TextDiffWindowController?
    private let R = RowRenderer.shared

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }

    private var numberWidth: CGFloat {
        let digits = max(3, String(ctl?.diff.lineCount ?? 0).count)
        return ceil(CGFloat(digits) * R.charWidth + 18)
    }

    override func draw(_ dirty: NSRect) {
        let t = R.theme
        t.background.setFill()
        dirty.fill()
        guard let ctl else { return }
        let d = ctl.diff, lh = R.lineHeight
        let half = floor(bounds.width / 2), nw = numberWidth
        let a = max(0, Int(floor(dirty.minY / lh))), b = min(ctl.vis.count, Int(ceil(dirty.maxY / lh)))
        let textAttrs: [NSAttributedString.Key: Any] = [.font: R.font, .foregroundColor: t.foreground]
        let numAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: max(8, R.font.pointSize - 1), weight: .regular),
                                                       .foregroundColor: t.dim]
        // Gutters.
        for side in 0..<2 {
            t.gutter.setFill()
            NSRect(x: CGFloat(side) * half, y: dirty.minY, width: nw, height: dirty.height).fill()
        }
        if a < b {
            for r in a..<b {
                let y = CGFloat(r) * lh
                let e = ctl.vis[r]
                if e < 0 {
                    DiffSideView.gap.setFill()
                    NSRect(x: 0, y: y, width: bounds.width, height: lh).fill()
                    let (s, en) = ctl.gaps[-e - 1]
                    let label = "⋯   \((en - s).formatted()) unchanged \(en - s == 1 ? "line" : "lines") (click to show)" as NSString
                    let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: max(9, R.font.pointSize - 1)), .foregroundColor: t.punctuation]
                    let sz = label.size(withAttributes: attrs)
                    label.draw(at: NSPoint(x: 14, y: y + (lh - sz.height) / 2), withAttributes: attrs)
                    continue
                }
                let st = d.status[e]
                let lines = [d.rowL[e], d.rowR[e]]
                let texts = lines.enumerated().map { d.text(side: $0.offset, $0.element) }
                for side in 0..<2 {
                    let x0 = CGFloat(side) * half
                    let item = lines[side]
                    let rowRect = NSRect(x: x0, y: y, width: half, height: lh)
                    if st != 0 {
                        (item < 0 ? DiffSideView.blank : side == 0 ? DiffSideView.removed : DiffSideView.added).setFill()
                        rowRect.fill()
                    }
                    if ctl.isCurrent(e) {
                        NSColor.controlAccentColor.setFill()
                        NSRect(x: x0, y: y, width: 3, height: lh).fill()
                    }
                    guard item >= 0 else { continue }
                    NSGraphicsContext.saveGraphicsState()
                    NSRect(x: x0, y: y, width: half - 1, height: lh).clip()
                    let num = String(item + 1) as NSString
                    let ns = num.size(withAttributes: numAttrs)
                    num.draw(at: NSPoint(x: x0 + nw - 8 - ns.width, y: y + (lh - ns.height) / 2), withAttributes: numAttrs)
                    let tx = x0 + nw + 8
                    let text = texts[side].replacingOccurrences(of: "\t", with: "    ")
                    if st == 1 {   // the part that differs, picked out
                        let other = texts[1 - side].replacingOccurrences(of: "\t", with: "    ")
                        let (p, q) = Self.changedSpan(text, other)
                        if q > p {
                            (side == 0 ? DiffSideView.removedStrong : DiffSideView.addedStrong).setFill()
                            NSBezierPath(roundedRect: NSRect(x: tx + CGFloat(p) * R.charWidth - 1, y: y + 1,
                                                             width: CGFloat(q - p) * R.charWidth + 2, height: lh - 2), xRadius: 3, yRadius: 3).fill()
                        }
                    }
                    let tsz = (text as NSString).size(withAttributes: textAttrs)
                    (text as NSString).draw(at: NSPoint(x: tx, y: y + (lh - tsz.height) / 2), withAttributes: textAttrs)
                    NSGraphicsContext.restoreGraphicsState()
                }
            }
        }
        NSColor.separatorColor.setFill()
        NSRect(x: half - 0.5, y: dirty.minY, width: 1, height: dirty.height).fill()
    }

    /// The characters of `s` (by UTF-16 offset) outside the prefix and suffix it shares with `o`.
    static func changedSpan(_ s: String, _ o: String) -> (Int, Int) {
        let a = Array(s.utf16), b = Array(o.utf16)
        var p = 0
        while p < a.count && p < b.count && a[p] == b[p] { p += 1 }
        var e = 0
        while e < a.count - p && e < b.count - p && a[a.count - 1 - e] == b[b.count - 1 - e] { e += 1 }
        return (p, a.count - e)
    }

    override func mouseDown(with e: NSEvent) {
        guard let ctl else { return }
        let r = Int(convert(e.locationInWindow, from: nil).y / R.lineHeight)
        if r >= 0, r < ctl.vis.count, ctl.vis[r] < 0 { ctl.expandGap(-ctl.vis[r] - 1) }
    }

    override func resetCursorRects() {
        guard let ctl else { return }
        let lh = R.lineHeight, vr = visibleRect
        let a = max(0, Int(vr.minY / lh)), b = min(ctl.vis.count, Int(vr.maxY / lh) + 1)
        guard a < b else { return }
        for r in a..<b where ctl.vis[r] < 0 {
            addCursorRect(NSRect(x: vr.minX, y: CGFloat(r) * lh, width: vr.width, height: lh), cursor: .pointingHand)
        }
    }
}

/// "+12 −3" in the status bar: green and red, a soft capsule on hover, click for the side-by-side diff.
final class DiffStatButton: NSButton {
    private var added = 0, removed = 0
    private var hovering = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        isBordered = false
        setButtonType(.momentaryChange)
        focusRingType = .none
        toolTip = "Compare with the saved version (⌥⌘U)"
        setAccessibilityLabel("Unsaved changes")
    }
    required init?(coder: NSCoder) { fatalError() }

    func set(added a: Int, removed r: Int) {
        guard a != added || r != removed || attributedTitle.length == 0 else { return }
        added = a; removed = r
        let font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
        let t = NSMutableAttributedString()
        t.append(NSAttributedString(string: "+\(a.formatted())", attributes: [.font: font, .foregroundColor: NSColor.systemGreen]))
        t.append(NSAttributedString(string: "  −\(r.formatted())", attributes: [.font: font, .foregroundColor: NSColor.systemRed]))
        attributedTitle = t
        setAccessibilityValue("\(a) lines added, \(r) removed")
        invalidateIntrinsicContentSize()
    }

    override var intrinsicContentSize: NSSize {
        let s = attributedTitle.size()
        return NSSize(width: ceil(s.width) + 16, height: max(18, ceil(s.height) + 4))
    }

    override func draw(_ dirtyRect: NSRect) {
        let r = bounds.insetBy(dx: 0.5, dy: 0.5)
        guard !r.isNull, r.width >= 4, r.height >= 4 else { return }   // not laid out yet
        let capsule = NSBezierPath(roundedRect: r, xRadius: r.height / 2, yRadius: r.height / 2)
        NSColor.labelColor.withAlphaComponent(hovering ? (isHighlighted ? 0.14 : 0.09) : 0.045).setFill()
        capsule.fill()
        let s = attributedTitle.size()
        attributedTitle.draw(at: NSPoint(x: (bounds.width - s.width) / 2, y: (bounds.height - s.height) / 2))
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect, .cursorUpdate], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovering = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovering = false; needsDisplay = true }
    override func cursorUpdate(with event: NSEvent) { NSCursor.pointingHand.set() }
}
