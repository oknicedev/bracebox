import AppKit

/// Loads both sides off the main thread, diffs them, and opens a diff window.
enum Comparison {
    enum Source {
        case model(JSONModel, String)
        case file(URL)
    }

    static func start(left: Source, right: Source, from window: NSWindow?) {
        let thread = Thread {
            do {
                let (l, ln) = try load(left)
                let (r, rn) = try load(right)
                let result = DiffResult(left: l, right: r, leftName: ln, rightName: rn)
                DispatchQueue.main.async { DiffWindowController.show(result) }
            } catch {
                DispatchQueue.main.async {
                    let a = NSAlert(error: error)
                    if let window { a.beginSheetModal(for: window) } else { a.runModal() }
                }
            }
        }
        thread.stackSize = 1 << 26   // the diff recurses once per nesting level
        thread.start()
    }

    private static func load(_ s: Source) throws -> (JSONModel, String) {
        switch s {
        case .model(let m, let name):
            return (m, name)
        case .file(let url):
            let store = try ByteStore.read(url)
            let m = JSONModel(store: store)
            let start = store.count >= 3 && store.ptr[0] == 0xEF && store.ptr[1] == 0xBB && store.ptr[2] == 0xBF ? 3 : 0
            do {
                m.root = try m.parse(start: start, end: store.count)
            } catch let e as JSONParseError {
                let lc = m.lineColumn(e.offset, from: start)
                throw NSError(domain: "BraceBox", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: "“\(url.lastPathComponent)” isn’t valid JSON, so it can’t be compared.",
                    NSLocalizedRecoverySuggestionErrorKey: "Line \(lc.line), column \(lc.column): \(e.message)",
                ])
            }
            return (m, url.lastPathComponent)
        }
    }
}

extension NSToolbarItem.Identifier {
    static let onlyChanges = Self("onlyChanges")
    static let navigate = Self("navigate")
}

final class DiffWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate, NSMenuItemValidation {
    private static var open: [DiffWindowController] = []
    static let context = 3

    static func show(_ result: DiffResult) {
        let wc = DiffWindowController(result: result)
        open.append(wc)
        wc.showWindow(nil)
        wc.reload()
        DispatchQueue.main.async { wc.go(to: 0) }
    }

    let result: DiffResult
    private(set) var onlyChanges = true
    private var expanded = Set<Int32>()
    private(set) var vis: [Int32] = []
    private(set) var gaps: [(Int32, Int32)] = []
    private var visOfRow: [Int32] = []
    private(set) var current = -1
    private var sides: [DiffSideView] = []
    private var scrolls: [NSScrollView] = []
    private var syncing = false
    private var onlyButton: NSButton?
    private var navControl: NSSegmentedControl?

    init(result: DiffResult) {
        self.result = result
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1240, height: 780),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: true)
        w.minSize = NSSize(width: 600, height: 300)
        w.center()
        super.init(window: w)
        shouldCascadeWindows = true
        windowFrameAutosaveName = "BraceBoxDiff"
        w.delegate = self
        w.title = "\(result.leftName) ↔ \(result.rightName)"
        w.subtitle = summary
        w.tabbingMode = .disallowed
        build()
    }
    required init?(coder: NSCoder) { fatalError() }

    private var summary: String {
        if result.isIdentical { return "No differences" }
        let n = result.blocks.count
        var parts: [String] = []
        if result.changed > 0 { parts.append("\(result.changed.formatted()) changed") }
        if result.added > 0 { parts.append("\(result.added.formatted()) added") }
        if result.removed > 0 { parts.append("\(result.removed.formatted()) removed") }
        let pos = current >= 0 ? "\(current + 1) of \(n.formatted()) differences" : "\(n.formatted()) \(n == 1 ? "difference" : "differences")"
        return pos + "  ·  " + parts.joined(separator: ", ") + " lines"
    }

    private func build() {
        guard let w = window else { return }
        let header = NSStackView()
        header.orientation = .horizontal
        header.distribution = .fillEqually
        header.spacing = 0
        for (i, name) in [result.leftName, result.rightName].enumerated() {
            let label = NSTextField(labelWithString: name)
            label.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
            label.textColor = .secondaryLabelColor
            label.lineBreakMode = .byTruncatingMiddle
            let tag = NSTextField(labelWithString: i == 0 ? "−" : "+")
            tag.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .bold)
            tag.textColor = i == 0 ? .systemRed : .systemGreen
            let row = NSStackView(views: [tag, label, NSView()])
            row.edgeInsets = NSEdgeInsets(top: 5, left: 12, bottom: 5, right: 12)
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            header.addArrangedSubview(row)
        }
        let body = NSView()
        for side in 0..<2 {
            let view = DiffSideView(side: side)
            view.ctl = self
            let scroll = NSScrollView()
            scroll.documentView = view
            scroll.hasVerticalScroller = side == 1
            scroll.hasHorizontalScroller = true
            scroll.autohidesScrollers = true
            scroll.borderType = .noBorder
            scroll.backgroundColor = RowRenderer.shared.theme.background
            let ruler = DiffRuler(scrollView: scroll, side: view)
            scroll.verticalRulerView = ruler
            scroll.hasVerticalRuler = true
            scroll.rulersVisible = true
            scroll.contentView.postsBoundsChangedNotifications = true
            scroll.contentView.postsFrameChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(clipScrolled(_:)), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
            NotificationCenter.default.addObserver(self, selector: #selector(clipResized(_:)), name: NSView.frameDidChangeNotification, object: scroll.contentView)
            scroll.translatesAutoresizingMaskIntoConstraints = false
            body.addSubview(scroll)
            sides.append(view)
            scrolls.append(scroll)
        }
        let divider = TintView(color: .separatorColor)
        divider.translatesAutoresizingMaskIntoConstraints = false
        body.addSubview(divider)
        let (l, r) = (scrolls[0], scrolls[1])
        NSLayoutConstraint.activate([
            l.leadingAnchor.constraint(equalTo: body.leadingAnchor), l.topAnchor.constraint(equalTo: body.topAnchor), l.bottomAnchor.constraint(equalTo: body.bottomAnchor),
            divider.leadingAnchor.constraint(equalTo: l.trailingAnchor), divider.topAnchor.constraint(equalTo: body.topAnchor), divider.bottomAnchor.constraint(equalTo: body.bottomAnchor),
            divider.widthAnchor.constraint(equalToConstant: 1),
            r.leadingAnchor.constraint(equalTo: divider.trailingAnchor), r.trailingAnchor.constraint(equalTo: body.trailingAnchor),
            r.topAnchor.constraint(equalTo: body.topAnchor), r.bottomAnchor.constraint(equalTo: body.bottomAnchor),
            l.widthAnchor.constraint(equalTo: r.widthAnchor),
        ])
        let sep = NSBox()
        sep.boxType = .separator
        let root = NSView(frame: w.contentLayoutRect)
        root.autoresizingMask = [.width, .height]
        for v in [header, sep, body] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(v)
            NSLayoutConstraint.activate([
                v.leadingAnchor.constraint(equalTo: root.leadingAnchor),
                v.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            ])
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor),
            header.heightAnchor.constraint(equalToConstant: 26),
            sep.topAnchor.constraint(equalTo: header.bottomAnchor),
            sep.heightAnchor.constraint(equalToConstant: 1),
            body.topAnchor.constraint(equalTo: sep.bottomAnchor),
            body.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        w.contentView = root

        let toolbar = NSToolbar(identifier: "BraceBoxDiff")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        w.toolbar = toolbar
        w.toolbarStyle = .unified
        NotificationCenter.default.addObserver(self, selector: #selector(fontChanged(_:)), name: .appearanceSettingsChanged, object: nil)
        applyTheme()
    }

    // MARK: Rows

    private func rebuildVis() {
        let st = result.status
        let N = st.count
        var v = [Int32]()
        v.reserveCapacity(N)
        gaps = []
        visOfRow = [Int32](repeating: -1, count: N)
        if !onlyChanges || result.isIdentical {
            for i in 0..<N { visOfRow[i] = Int32(i); v.append(Int32(i)) }
        } else {
            var keep = [Bool](repeating: false, count: N)
            var i = 0
            while i < N {
                if st[i] != 0 {
                    var j = i
                    while j < N && st[j] != 0 { j += 1 }
                    for k in max(0, i - Self.context)..<min(N, j + Self.context) { keep[k] = true }
                    i = j
                } else {
                    i += 1
                }
            }
            i = 0
            while i < N {
                if keep[i] { visOfRow[i] = Int32(v.count); v.append(Int32(i)); i += 1; continue }
                var j = i
                while j < N && !keep[j] { j += 1 }
                if j - i <= 2 || expanded.contains(Int32(i)) {
                    for k in i..<j { visOfRow[k] = Int32(v.count); v.append(Int32(k)) }
                } else {
                    v.append(-Int32(gaps.count) - 1)
                    gaps.append((Int32(i), Int32(j)))
                }
                i = j
            }
        }
        vis = v
    }

    func reload() {
        rebuildVis()
        resizeSides()
        for s in scrolls { s.pinLeftEdge() }
        for s in sides { s.needsDisplay = true }
        for s in scrolls { s.verticalRulerView?.needsDisplay = true }
    }

    private func resizeSides() {
        let R = RowRenderer.shared
        let width = CGFloat(min(max(result.left.maxWidth, result.right.maxWidth), RowRenderer.maxValueBytes + 400) + 8) * R.charWidth + 16
        for (i, s) in sides.enumerated() {
            let clip = scrolls[i].contentView.bounds.size
            s.setFrameSize(NSSize(width: max(clip.width, width), height: max(clip.height, CGFloat(vis.count) * R.lineHeight + 8)))
        }
    }

    func isCurrent(_ row: Int32) -> Bool {
        guard current >= 0 && current < result.blocks.count else { return false }
        return row >= result.blocks[current] && row < result.blockEnds[current]
    }

    func expandGap(_ index: Int) {
        guard index < gaps.count else { return }
        expanded.insert(gaps[index].0)
        reload()
    }

    func go(to block: Int) {
        guard !result.blocks.isEmpty else { window?.subtitle = summary; return }
        current = (block + result.blocks.count) % result.blocks.count
        let row = Int(visOfRow[Int(result.blocks[current])])
        if row >= 0, let s = sides.first {
            let lh = RowRenderer.shared.lineHeight
            let vr = s.visibleRect
            let y = CGFloat(row) * lh
            if y < vr.minY + lh || y > vr.maxY - 3 * lh {
                s.scrollVertically(to: y - vr.height / 3)
            }
        }
        for s in sides { s.needsDisplay = true }
        window?.subtitle = summary
    }

    // MARK: Actions

    @objc func nextDifference(_ sender: Any?) { go(to: current + 1) }
    @objc func previousDifference(_ sender: Any?) { go(to: current - 1) }

    @objc func toggleOnlyChanges(_ sender: Any?) {
        onlyChanges.toggle()
        onlyButton?.state = onlyChanges ? .on : .off
        expanded.removeAll()
        reload()
        go(to: max(current, 0))
    }

    @objc private func navSegment(_ sender: NSSegmentedControl) {
        sender.selectedSegment == 0 ? previousDifference(nil) : nextDifference(nil)
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(toggleOnlyChanges(_:)):
            item.state = onlyChanges ? .on : .off
            return !result.isIdentical
        case #selector(nextDifference(_:)), #selector(previousDifference(_:)):
            return !result.isIdentical
        default:
            return true
        }
    }

    // MARK: Toolbar

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [.flexibleSpace, .onlyChanges, .navigate] }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { toolbarDefaultItemIdentifiers(toolbar) }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: id)
        switch id {
        case .onlyChanges:
            let b = NSButton(checkboxWithTitle: "Only Changes", target: self, action: #selector(toggleOnlyChanges(_:)))
            b.state = onlyChanges ? .on : .off
            b.isEnabled = !result.isIdentical
            onlyButton = b
            item.view = b
            item.label = "Only Changes"
        case .navigate:
            let c = NSSegmentedControl(images: [symbol("chevron.up", "Previous Difference"), symbol("chevron.down", "Next Difference")],
                                       trackingMode: .momentary, target: self, action: #selector(navSegment(_:)))
            c.setToolTip("Previous Difference (⌥⌘↑)", forSegment: 0)
            c.setToolTip("Next Difference (⌥⌘↓)", forSegment: 1)
            c.isEnabled = !result.isIdentical
            navControl = c
            item.view = c
            item.label = "Navigate"
        default:
            return nil
        }
        return item
    }

    // MARK: Sync and lifecycle

    @objc private func clipScrolled(_ note: Notification) {
        guard !syncing, let clip = note.object as? NSClipView else { return }
        syncing = true
        for s in scrolls where s.contentView !== clip {
            s.contentView.scroll(to: clip.bounds.origin)
            s.reflectScrolledClipView(s.contentView)
        }
        syncing = false
    }

    @objc private func clipResized(_ note: Notification) { resizeSides() }
    @objc private func fontChanged(_ note: Notification) {
        applyTheme()
        reload()
    }

    private func applyTheme() {
        let t = RowRenderer.shared.theme
        window?.applyTheme(t)
        for s in scrolls {
            s.backgroundColor = t.background
            if let r = s.verticalRulerView as? DiffRuler { r.setThickness(DiffRuler.thickness(for: result)) }
        }
    }

    func windowWillClose(_ notification: Notification) {
        NotificationCenter.default.removeObserver(self)
        DiffWindowController.open.removeAll { $0 === self }
    }
}

final class DiffSideView: NSView {
    weak var ctl: DiffWindowController?
    let side: Int
    private let R = RowRenderer.shared

    static let removed = RowRenderer.dynamic(0xFDECEC, 0x3A1D20)
    static let added = RowRenderer.dynamic(0xE8F7EC, 0x15301D)
    static let removedStrong = RowRenderer.dynamic(0xF7C3C3, 0x6B2A2F)
    static let addedStrong = RowRenderer.dynamic(0xB9E8C5, 0x1F5A33)
    private static let systemBlank = RowRenderer.dynamic(0xF4F5F7, 0x1C1E22)
    private static let systemGap = RowRenderer.dynamic(0xEEF1F5, 0x22262C)
    static var blank: NSColor { let t = RowRenderer.shared.theme; return t == .system ? systemBlank : t.wash(0.035) }
    static var gap: NSColor { let t = RowRenderer.shared.theme; return t == .system ? systemGap : t.wash(0.07) }

    init(side: Int) {
        self.side = side
        super.init(frame: NSRect(x: 0, y: 0, width: 400, height: 400))
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }

    override func draw(_ dirty: NSRect) {
        RowRenderer.shared.theme.background.setFill()
        bounds.intersection(dirty).fill()
        guard let ctl, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let res = ctl.result, lh = R.lineHeight, pad: CGFloat = 8
        let a = max(0, Int(floor(dirty.minY / lh))), b = min(ctl.vis.count, Int(ceil(dirty.maxY / lh)))
        guard a < b else { return }
        let m = side == 0 ? res.left : res.right
        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        let vr = visibleRect
        for r in a..<b {
            let y = CGFloat(r) * lh
            let rowRect = NSRect(x: dirty.minX, y: y, width: dirty.width, height: lh)
            let e = ctl.vis[r]
            if e < 0 {
                Self.gap.setFill()
                rowRect.fill()
                let (s, t) = ctl.gaps[Int(-e - 1)]
                let label = "⋯   \(Int(t - s).formatted()) unchanged lines" as NSString
                let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: max(9, R.font.pointSize - 1)), .foregroundColor: RowRenderer.shared.theme.punctuation]
                let size = label.size(withAttributes: attrs)
                label.draw(at: NSPoint(x: max(0, vr.minX) + 14, y: y + (lh - size.height) / 2), withAttributes: attrs)
                continue
            }
            let st = res.status[e]
            let item = side == 0 ? res.rowL[e] : res.rowR[e]
            if st != 0 {
                (item == BLANK ? Self.blank : side == 0 ? Self.removed : Self.added).setFill()
                rowRect.fill()
            }
            if ctl.isCurrent(e) {
                NSColor.controlAccentColor.setFill()
                NSRect(x: max(0, vr.minX), y: y, width: 3, height: lh).fill()
            }
            guard item != BLANK else { continue }
            let rt = R.row(m, item, folds: false)
            let line = CTLineCreateWithAttributedString(rt.string)
            let other = side == 0 ? res.rowR[e] : res.rowL[e]
            if st == 1 && item >= 0 && other >= 0 && !m.isContainer(item) && rt.valueRange.location != NSNotFound {
                let x0 = CTLineGetOffsetForStringIndex(line, rt.valueRange.location, nil)
                let x1 = CTLineGetOffsetForStringIndex(line, NSMaxRange(rt.valueRange), nil)
                (side == 0 ? Self.removedStrong : Self.addedStrong).setFill()
                NSBezierPath(roundedRect: NSRect(x: pad + x0 - 2, y: y + 1, width: x1 - x0 + 4, height: lh - 2), xRadius: 3, yRadius: 3).fill()
            }
            ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)   // NSString drawing above resets it
            ctx.textPosition = CGPoint(x: pad, y: y + R.baseline)
            CTLineDraw(line, ctx)
        }
    }

    override func mouseDown(with e: NSEvent) {
        guard let ctl else { return }
        let p = convert(e.locationInWindow, from: nil)
        let r = Int(p.y / R.lineHeight)
        guard r >= 0, r < ctl.vis.count, ctl.vis[r] < 0 else { return }
        ctl.expandGap(Int(-ctl.vis[r] - 1))
    }

    override func resetCursorRects() {
        // Gap rows are clickable.
        guard let ctl else { return }
        let lh = R.lineHeight, vr = visibleRect
        let a = max(0, Int(vr.minY / lh)), b = min(ctl.vis.count, Int(vr.maxY / lh) + 1)
        guard a < b else { return }
        for r in a..<b where ctl.vis[r] < 0 {
            addCursorRect(NSRect(x: vr.minX, y: CGFloat(r) * lh, width: vr.width, height: lh), cursor: .pointingHand)
        }
    }
}

final class DiffRuler: NSRulerView {
    weak var sideView: DiffSideView?

    init(scrollView: NSScrollView, side: DiffSideView) {
        sideView = side
        super.init(scrollView: scrollView, orientation: .verticalRuler)
        clipsToBounds = true
        clientView = side
        ruleThickness = 46
        if let res = side.ctl?.result { ruleThickness = Self.thickness(for: res) }
    }
    required init(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    static func thickness(for res: DiffResult) -> CGFloat {
        let digits = max(3, String(max(res.left.totalLines, res.right.totalLines)).count)
        return ceil(CGFloat(digits) * RowRenderer.shared.charWidth * 0.95 + 16)
    }

    override func draw(_ dirtyRect: NSRect) {
        RowRenderer.shared.theme.background.setFill()
        bounds.intersection(dirtyRect).fill()
        RowRenderer.shared.theme.gutter.setFill()
        bounds.intersection(dirtyRect).fill(using: .sourceOver)
        drawHashMarksAndLabels(in: dirtyRect)
    }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        guard let v = sideView, let ctl = v.ctl else { return }
        let R = RowRenderer.shared, lh = R.lineHeight, res = ctl.result
        let need = Self.thickness(for: res)
        if abs(need - ruleThickness) > 0.5 { DispatchQueue.main.async { self.setThickness(need) } }
        let offset = convert(NSPoint.zero, from: v).y
        let a = max(0, Int(floor((rect.minY - offset) / lh))), b = min(ctl.vis.count, Int(ceil((rect.maxY - offset) / lh)) + 1)
        guard a < b else { return }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: max(8, R.font.pointSize - 1), weight: .regular),
            .foregroundColor: RowRenderer.shared.theme.dim,
        ]
        for r in a..<b {
            let e = ctl.vis[r]
            let y = offset + CGFloat(r) * lh
            if e < 0 {
                DiffSideView.gap.setFill()
                NSRect(x: 0, y: y, width: ruleThickness, height: lh).fill()
                continue
            }
            let item = v.side == 0 ? res.rowL[e] : res.rowR[e]
            if res.status[e] != 0 {
                (item == BLANK ? DiffSideView.blank : v.side == 0 ? DiffSideView.removed : DiffSideView.added).setFill()
                NSRect(x: 0, y: y, width: ruleThickness, height: lh).fill()
            }
            guard item != BLANK else { continue }
            let label = String(res.line(side: v.side, item)) as NSString
            let size = label.size(withAttributes: attrs)
            label.draw(at: NSPoint(x: ruleThickness - 8 - size.width, y: y + (lh - size.height) / 2), withAttributes: attrs)
        }
    }
}

extension NSScrollView {
    /// Shows the document's left edge beside the ruler (rulers are content insets, and a document
    /// view laid out before the ruler arrives can end up partly underneath it).
    /// Top-left of the document, inside the rulers. (`documentView.scroll(.zero)` lands at x = 0,
    /// which hides the first columns under a vertical ruler, since rulers are content insets.)
    func scrollToTopLeft() {
        tile()
        let clip = contentView
        clip.scroll(to: NSPoint(x: -clip.contentInsets.left, y: -clip.contentInsets.top))
        reflectScrolledClipView(clip)
    }

    func pinLeftEdge() {
        tile()
        let clip = contentView
        guard clip.bounds.origin.x <= 0, clip.bounds.origin.x != -clip.contentInsets.left else { return }
        clip.scroll(to: NSPoint(x: -clip.contentInsets.left, y: clip.bounds.origin.y))
        reflectScrolledClipView(clip)
    }
}
