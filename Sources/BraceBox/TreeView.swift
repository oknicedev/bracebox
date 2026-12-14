import AppKit

/// The pretty-printed, foldable view. Draws only the visible rows straight from the node
/// table, so a 6-million-line document scrolls as lightly as a short one.
extension NSView {
    /// Scrolls the enclosing clip view to put `y` at the top, keeping the horizontal position
    /// (which includes the ruler's content inset).
    func scrollVertically(to y: CGFloat) {
        guard let clip = enclosingScrollView?.contentView, let sv = enclosingScrollView else { return }
        sv.tile()
        let target = convert(NSPoint(x: 0, y: max(0, y)), to: clip)
        var x = clip.bounds.origin.x
        if x <= 0 { x = -clip.contentInsets.left }   // at (or near) the left edge: stay clear of the ruler
        clip.scroll(to: NSPoint(x: x, y: target.y - clip.contentInsets.top))
        sv.reflectScrolledClipView(clip)
    }
}

final class TreeView: NSView, NSTextFieldDelegate, NSMenuItemValidation {
    var model: JSONModel! {
        didSet { selected = model?.root ?? 0; selRow = 0 }
    }
    weak var doc: JSONDocument?
    weak var gutter: Gutter?
    var onSelectionChange: (() -> Void)?
    var onTypeToSearch: ((String) -> Void)?
    /// Matches to tint in visible rows (the search's pattern).
    var highlight: NSRegularExpression? { didSet { if highlight != oldValue { needsDisplay = true } } }
    var currentMatch: Int32 = -1 { didSet { if currentMatch != oldValue { needsDisplay = true } } }
    private(set) var selected: Int32 = 0
    private(set) var selRow = 0

    private let R = RowRenderer.shared
    let pad: CGFloat = 8

    private var editor: NSTextField?
    private var editNode: Int32 = -1
    private var editingKey = false
    private var editCancelled = false
    private var editThen: ((Int32) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func becomeFirstResponder() -> Bool { needsDisplay = true; return true }
    override func resignFirstResponder() -> Bool { needsDisplay = true; return true }

    var lh: CGFloat { R.lineHeight }
    var rowCount: Int { model?.rowItem.count ?? 0 }
    var isEditingInline: Bool { editor != nil }

    // MARK: Layout

    /// Rebuilds rows (after folding or editing) and keeps the selection on the same node.
    func reload() {
        guard let m = model else { return }
        m.rebuildRows()
        if !m.rowItem.isEmpty {
            selRow = m.rowOf(selected)
            selected = m.rowItem[selRow]
        } else {
            selRow = 0
        }
        resize()
        needsDisplay = true
        gutter?.refresh()
        onSelectionChange?()
    }

    func resize() {
        guard let clip = enclosingScrollView?.contentView, let m = model else { return }
        let h = max(clip.bounds.height, CGFloat(m.rowItem.count) * lh + 8)
        let w = max(clip.bounds.width, pad * 2 + CGFloat(min(m.maxWidth, RowRenderer.maxValueBytes + 400) + 8) * R.charWidth)
        if frame.size != NSSize(width: w, height: h) { setFrameSize(NSSize(width: w, height: h)) }
    }

    // MARK: Drawing

    private static let matchColor = NSColor.systemYellow.withAlphaComponent(0.3)
    private static let currentMatchColor = NSColor.systemOrange.withAlphaComponent(0.55)

    override func draw(_ dirty: NSRect) {
        R.theme.canvas.setFill()
        dirty.fill()
        guard let m = model, m.root >= 0, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let a = max(0, Int(floor(dirty.minY / lh))), b = min(m.rowItem.count, Int(ceil(dirty.maxY / lh)))
        guard a < b else { return }
        let focused = window?.isKeyWindow == true && (window?.firstResponder === self || editor != nil)
        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        for row in a..<b {
            let y = CGFloat(row) * lh
            if row == selRow {
                let t = R.theme
                (focused ? NSColor.selectedContentBackgroundColor.withAlphaComponent(0.22)
                         : t == .system ? NSColor.unemphasizedSelectedContentBackgroundColor : (t.isTranslucent ? t.foreground.withAlphaComponent(0.1) : t.wash(0.09))).setFill()
                NSRect(x: dirty.minX, y: y, width: dirty.width, height: lh).fill()
            }
            let item = m.rowItem[row]
            let rt = R.row(m, item)
            let line = CTLineCreateWithAttributedString(rt.string)
            if let re = highlight, item >= 0 {
                let s = rt.string.string
                let color = item == currentMatch ? Self.currentMatchColor : Self.matchColor
                color.setFill()
                for f in re.matches(in: s, range: NSRange(location: 0, length: (s as NSString).length)) where f.range.length > 0 {
                    let x0 = CTLineGetOffsetForStringIndex(line, f.range.location, nil)
                    let x1 = CTLineGetOffsetForStringIndex(line, NSMaxRange(f.range), nil)
                    NSBezierPath(roundedRect: NSRect(x: pad + x0 - 1, y: y + 1, width: x1 - x0 + 2, height: lh - 2),
                                 xRadius: 3, yRadius: 3).fill()
                }
            }
            ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
            ctx.textPosition = CGPoint(x: pad, y: y + R.baseline)
            CTLineDraw(line, ctx)
        }
    }

    // MARK: Selection

    func selectRow(_ row: Int, center: Bool = false) {
        guard let m = model, !m.rowItem.isEmpty else { return }
        let r = max(0, min(row, m.rowItem.count - 1))
        if r != selRow {
            setNeedsDisplay(rowRect(selRow))
            selRow = r
            selected = m.rowItem[r]
            setNeedsDisplay(rowRect(r))
            gutter?.needsDisplay = true
            onSelectionChange?()
        }
        scrollRowToVisible(r, center: center)
    }

    func select(item: Int32, center: Bool = false) {
        guard let m = model, !m.rowItem.isEmpty else { return }
        let r = m.rowOf(item)
        setNeedsDisplay(rowRect(selRow))
        selRow = r
        selected = m.rowItem[r]
        setNeedsDisplay(rowRect(r))
        gutter?.needsDisplay = true
        onSelectionChange?()
        scrollRowToVisible(r, center: center)
    }

    func selectWithoutScroll(_ item: Int32) {
        guard let m = model, !m.rowItem.isEmpty else { return }
        selRow = m.rowOf(item)
        selected = m.rowItem[selRow]
    }

    func rowRect(_ r: Int) -> NSRect { NSRect(x: 0, y: CGFloat(r) * lh, width: bounds.width, height: lh) }

    func scrollRowToVisible(_ r: Int, center: Bool) {
        let vr = visibleRect
        let rect = NSRect(x: vr.minX, y: CGFloat(r) * lh, width: 1, height: lh)
        if center {
            if rect.minY < vr.minY + lh || rect.maxY > vr.maxY - lh {
                scrollVertically(to: rect.midY - vr.height / 3)
            }
        } else {
            scrollToVisible(rect.insetBy(dx: 0, dy: -lh * 0.5))
        }
    }

    // MARK: Folding

    func toggleFold(_ n: Int32, recursive: Bool = false) {
        guard let m = model, m.isContainer(n), m.count[n] > 0 else { return }
        setFold(n, !m.isFolded(n), recursive: recursive)
    }

    func setFold(_ n: Int32, _ fold: Bool, recursive: Bool = false) {
        guard let m = model else { return }
        if recursive { m.setFoldRecursive(n, fold) } else { m.setFold(n, fold) }
        if fold, m.isAttached(selected >= 0 ? selected : ~selected) { selected = m.visibleItem(selected) }
        reload()
    }

    func foldAll(_ fold: Bool) {
        guard let m = model else { return }
        m.foldAll(fold)
        reload()
        scrollRowToVisible(selRow, center: true)
    }

    /// Unfolds what's needed to show `n`, then selects it.
    func reveal(_ n: Int32, center: Bool = true) {
        guard let m = model else { return }
        if m.reveal(n) { reload() }
        select(item: n, center: center)
    }

    // MARK: Mouse

    override func mouseDown(with e: NSEvent) {
        window?.makeFirstResponder(self)
        guard let m = model, !m.rowItem.isEmpty else { return }
        let p = convert(e.locationInWindow, from: nil)
        let row = Int(p.y / lh)
        guard row < m.rowItem.count else { return }
        selectRow(row)
        guard e.clickCount == 2 else { return }
        let item = m.rowItem[row]
        let n = m.node(item)
        let rt = R.row(m, item)
        let line = CTLineCreateWithAttributedString(rt.string)
        let idx = CTLineGetStringIndexForPosition(line, CGPoint(x: p.x - pad, y: 0))
        if item >= 0 && rt.keyRange.location != NSNotFound && idx < NSMaxRange(rt.keyRange) && idx >= rt.keyRange.location - 1 {
            beginInline(n, key: true)
        } else if m.isContainer(n) && m.count[n] > 0 {
            toggleFold(n)
        } else if item >= 0 {
            editValue(nil)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let m = model, !m.rowItem.isEmpty else { return nil }
        let p = convert(event.locationInWindow, from: nil)
        let row = Int(p.y / lh)
        guard row < m.rowItem.count else { return nil }
        window?.makeFirstResponder(self)
        selectRow(row)
        let n = m.node(m.rowItem[row])
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector, _ key: String = "", _ mods: NSEvent.ModifierFlags = []) {
            let i = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
            i.keyEquivalentModifierMask = mods
            i.target = self
        }
        add(m.isContainer(n) ? "Edit as Text…" : "Edit Value", #selector(editValue(_:)), "\r", [])
        if m.hasKey(n) { add("Rename Key", #selector(renameKey(_:)), "\r", [.shift]) }
        add("Add Item", #selector(addItem(_:)), "\r", [.command])
        add("Duplicate", #selector(duplicateItem(_:)), "d", [.command])
        add("Delete", #selector(delete(_:)), "\u{8}", [])
        menu.addItem(.separator())
        add(m.kind[n] == K_STR ? "Copy String" : "Copy JSON", #selector(copy(_:)), "c", [.command])
        add("Copy Path", #selector(copyPath(_:)), "c", [.command, .option])
        if m.isContainer(n) && m.count[n] > 0 {
            menu.addItem(.separator())
            add("Expand All Inside", #selector(expandChildren(_:)))
            add("Collapse All Inside", #selector(collapseChildren(_:)))
        }
        return menu
    }

    // MARK: Keyboard

    override func keyDown(with e: NSEvent) {
        guard let m = model, !m.rowItem.isEmpty, editor == nil else { super.keyDown(with: e); return }
        let mods = e.modifierFlags.intersection([.command, .option, .shift, .control])
        let page = max(1, Int(visibleRect.height / lh) - 1)
        switch e.keyCode {
        case 126: mods.contains(.command) ? selectRow(0) : selectRow(selRow - 1)
        case 125: mods.contains(.command) ? selectRow(rowCount - 1) : selectRow(selRow + 1)
        case 116: selectRow(selRow - page)
        case 121: selectRow(selRow + page)
        case 115: selectRow(0)
        case 119: selectRow(rowCount - 1)
        case 123: moveLeft(recursive: mods.contains(.option))
        case 124: moveRight(recursive: mods.contains(.option))
        case 49: toggleFold(m.node(selected), recursive: mods.contains(.option))
        case 36, 76:
            if mods.contains(.command) { addItem(nil) }
            else if mods.contains(.shift) { renameKey(nil) }
            else { editValue(nil) }
        case 51, 117: delete(nil)
        default:
            if mods.isDisjoint(with: [.command, .control]), let ch = e.characters, !ch.isEmpty,
               ch.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) && $0.value < 0xF700 }),
               let onTypeToSearch {
                onTypeToSearch(ch)
            } else {
                super.keyDown(with: e)
            }
        }
    }

    private func moveLeft(recursive: Bool) {
        guard let m = model else { return }
        let item = selected
        if item >= 0 && m.isContainer(item) && m.count[item] > 0 && !m.isFolded(item) {
            setFold(item, true, recursive: recursive)
        } else if item < 0 {
            select(item: ~item)
        } else if m.parent[item] >= 0 {
            select(item: m.parent[item])
        }
    }

    private func moveRight(recursive: Bool) {
        guard let m = model else { return }
        let item = selected
        guard item >= 0, m.isContainer(item), m.count[item] > 0 else { return }
        if m.isFolded(item) || recursive { setFold(item, false, recursive: recursive) } else { selectRow(selRow + 1) }
    }

    // MARK: Commands

    private var canEdit: Bool { model?.isValid == true && editor == nil }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard let m = model, m.isValid, !m.rowItem.isEmpty else { return false }
        let n = m.node(selected)
        switch item.action {
        case #selector(renameKey(_:)): return canEdit && m.hasKey(n)
        case #selector(delete(_:)), #selector(duplicateItem(_:)): return canEdit && m.parent[n] >= 0
        case #selector(editValue(_:)), #selector(addItem(_:)): return canEdit
        case #selector(expandChildren(_:)), #selector(collapseChildren(_:)): return m.isContainer(n)
        default: return true
        }
    }

    @objc func editValue(_ sender: Any?) {
        guard canEdit, let m = model else { return }
        let n = m.node(selected)
        if m.isContainer(n) { editAsText(n) } else { beginInline(n, key: false) }
    }

    @objc func renameKey(_ sender: Any?) {
        guard canEdit, let m = model else { return }
        let n = m.node(selected)
        guard m.hasKey(n) else { NSSound.beep(); return }
        beginInline(n, key: true)
    }

    @objc func addItem(_ sender: Any?) {
        guard canEdit, let m = model, let doc else { return }
        let item = selected
        var parent: Int32, prev: Int32
        if item >= 0 && m.isContainer(item) && (m.count[item] == 0 || !m.isFolded(item)) {
            parent = item; prev = -1
        } else {
            let n = m.node(item)
            guard m.parent[n] >= 0 else { NSSound.beep(); return }
            parent = m.parent[n]; prev = n
        }
        let new = m.addNode(kind: K_NULL)
        if m.kind[parent] == K_OBJ {
            let (o, l) = m.encodeKey(m.uniqueKey(in: parent, base: "key"))
            m.keyOff[new] = o; m.keyLen[new] = l
            doc.applyInsert(new, parent: parent, after: prev, name: "Add Item")
            beginInline(new, key: true) { [weak self] n in self?.beginInline(n, key: false) }
        } else {
            doc.applyInsert(new, parent: parent, after: prev, name: "Add Item")
            beginInline(new, key: false)
        }
    }

    @objc func duplicateItem(_ sender: Any?) {
        guard canEdit, let m = model, let doc else { return }
        let n = m.node(selected)
        let p = m.parent[n]
        guard p >= 0, let copy = try? m.parseBytes(m.serialize(n, style: Style(indent: 0))) else { NSSound.beep(); return }
        if m.kind[p] == K_OBJ {
            let (o, l) = m.encodeKey(m.uniqueKey(in: p, base: m.keyText(n) + " copy"))
            m.keyOff[copy] = o; m.keyLen[copy] = l
        }
        if m.isFolded(n) { m.setFold(copy, true) }
        doc.applyInsert(copy, parent: p, after: n, name: "Duplicate")
    }

    @objc func delete(_ sender: Any?) {
        guard canEdit, let m = model, let doc else { return }
        let n = m.node(selected)
        guard m.parent[n] >= 0 else { NSSound.beep(); return }
        doc.applyRemove(n)
    }

    @objc func copy(_ sender: Any?) {
        guard let m = model, m.isValid else { return }
        let n = m.node(selected)
        let text = m.kind[n] == K_STR ? m.decodedString(n)
            : String(decoding: m.serialize(n, style: Style(indent: 2)), as: UTF8.self)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc func copyPath(_ sender: Any?) {
        guard let m = model, m.isValid else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(m.path(selected), forType: .string)
    }

    @objc func expandChildren(_ sender: Any?) {
        guard let m = model else { return }
        setFold(m.node(selected), false, recursive: true)
    }

    @objc func collapseChildren(_ sender: Any?) {
        guard let m = model else { return }
        let n = m.node(selected)
        m.setFoldRecursive(n, true)
        m.setFold(n, false)
        selected = n
        reload()
    }

    // MARK: Inline editing

    func beginInline(_ n: Int32, key: Bool, then: ((Int32) -> Void)? = nil) {
        guard let m = model, editor == nil else { return }
        select(item: n)
        guard selected == n else { return }
        let rt = R.row(m, n)
        let range = key ? rt.keyRange : rt.valueRange
        guard range.location != NSNotFound else { return }
        let line = CTLineCreateWithAttributedString(rt.string)
        let x = pad + CTLineGetOffsetForStringIndex(line, range.location, nil)
        let initial = key ? m.keyText(n) : m.literalText(n)

        let tf = NSTextField(string: initial)
        tf.font = R.font
        tf.isBordered = false
        tf.isBezeled = false
        tf.focusRingType = .none
        tf.drawsBackground = true
        tf.backgroundColor = R.theme.background
        tf.textColor = R.theme.foreground
        tf.usesSingleLineMode = true
        tf.lineBreakMode = .byClipping
        tf.cell?.isScrollable = true
        tf.cell?.wraps = false
        tf.wantsLayer = true
        tf.layer?.borderWidth = 1.5
        tf.layer?.cornerRadius = 3
        tf.layer?.borderColor = NSColor.controlAccentColor.cgColor
        let width = max(280, visibleRect.maxX - x - 16)
        tf.frame = NSRect(x: x - 3, y: CGFloat(selRow) * lh - 1, width: width, height: lh + 2)
        tf.delegate = self
        addSubview(tf)
        editor = tf
        editNode = n
        editingKey = key
        editCancelled = false
        editThen = then
        window?.makeFirstResponder(tf)
        if let fe = tf.currentEditor() {
            let len = (initial as NSString).length
            if !key && m.kind[n] == K_STR && len >= 2 {
                fe.selectedRange = NSRange(location: 1, length: len - 2)
            } else {
                fe.selectAll(nil)
            }
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        guard control === editor else { return false }
        if sel == #selector(NSResponder.cancelOperation(_:)) {
            editCancelled = true
            window?.makeFirstResponder(self)
            return true
        }
        if sel == #selector(NSResponder.insertNewline(_:)) {
            window?.makeFirstResponder(self)
            return true
        }
        return false
    }

    func controlTextDidEndEditing(_ note: Notification) {
        guard let tf = editor, (note.object as? NSTextField) === tf else { return }
        let text = tf.stringValue, cancelled = editCancelled, n = editNode, key = editingKey, then = editThen
        editor = nil
        editThen = nil
        DispatchQueue.main.async { [weak self] in
            tf.removeFromSuperview()
            guard let self else { return }
            if self.window?.firstResponder === self.window || self.window?.firstResponder == nil {
                self.window?.makeFirstResponder(self)
            }
            self.needsDisplay = true
            if !cancelled { self.commitInline(n, key: key, text: text, then: then) }
        }
    }

    private func commitInline(_ n: Int32, key: Bool, text: String, then: ((Int32) -> Void)?) {
        guard let m = model, let doc else { return }
        if key {
            if text == m.keyText(n) { then?(n); return }
            let p = m.parent[n]
            if p >= 0 && m.keyExists(in: p, text, except: n) {
                NSSound.beep()
                beginInline(n, key: true, then: then)
                return
            }
            doc.applyRename(n, to: text)
            then?(n)
        } else {
            // Valid JSON is taken as typed (so `42`, `true`, `{"a":1}` keep their type);
            // anything else becomes a string, so plain words need no quotes.
            let new = (try? m.parseText(text)) ?? m.makeString(text)
            if m.sameLiteral(n, m, new) { then?(n); return }
            doc.applyReplace(n, new, name: "Edit Value")
            then?(new)
        }
    }

    /// Objects and arrays are edited as text in a sheet.
    func editAsText(_ n: Int32) {
        guard let m = model, let doc, let window else { return }
        let bytes = m.serialize(n, style: Style(indent: 2))
        if bytes.count > 30_000_000 {
            let a = NSAlert()
            a.messageText = "Edit \(ByteCountFormatter.string(fromByteCount: Int64(bytes.count), countStyle: .file)) as text?"
            a.informativeText = "Large values can take a while to edit as text. Switching the window to Text (⌘2) is usually faster."
            a.addButton(withTitle: "Edit"); a.addButton(withTitle: "Cancel")
            guard a.runModal() == .alertFirstButtonReturn else { return }
        }
        ValueSheet.present(on: window, title: m.path(n), text: String(decoding: bytes, as: UTF8.self)) { text in
            do {
                let new = try m.parseText(text)
                doc.applyReplace(n, new, name: "Edit Value")
                return nil
            } catch let e as JSONParseError {
                return e.message
            } catch {
                return error.localizedDescription
            }
        }
    }

    // MARK: Drag and drop: open a file (hold ⌥ to compare with it instead)

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        FileDrop.hasFiles(sender.draggingPasteboard) ? .copy : []
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        FileDrop.handle(FileDrop.urls(sender.draggingPasteboard), in: window, compare: NSEvent.modifierFlags.contains(.option))
    }
}

/// Line numbers and fold chevrons for the tree view.
final class Gutter: NSRulerView {
    weak var tree: TreeView?

    init(scrollView: NSScrollView, tree: TreeView) {
        self.tree = tree
        super.init(scrollView: scrollView, orientation: .verticalRuler)
        clipsToBounds = true
        clientView = tree
        ruleThickness = 48
    }
    required init(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var requiredThickness: CGFloat { ruleThickness }

    func refresh() {
        guard let m = tree?.model else { return }
        let digits = max(3, String(max(m.totalLines, 1)).count)
        let w = ceil(CGFloat(digits) * RowRenderer.shared.charWidth * 0.95 + 28)
        setThickness(w)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        RowRenderer.shared.theme.canvas.setFill()
        dirtyRect.fill()
        RowRenderer.shared.theme.gutter.setFill()
        dirtyRect.fill(using: .sourceOver)
        drawHashMarksAndLabels(in: dirtyRect)
    }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        guard let t = tree, let m = t.model, !m.rowItem.isEmpty else { return }
        let R = RowRenderer.shared, lh = R.lineHeight
        let offset = convert(NSPoint.zero, from: t).y
        let a = max(0, Int(floor((rect.minY - offset) / lh)))
        let b = min(m.rowItem.count, Int(ceil((rect.maxY - offset) / lh)) + 1)
        guard a < b else { return }
        let font = NSFont.monospacedDigitSystemFont(ofSize: max(8, R.font.pointSize - 1), weight: .regular)
        let normal: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: R.theme.dim]
        let current: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: R.theme.foreground]
        let chevronX = ruleThickness - 16
        for row in a..<b {
            let y = offset + CGFloat(row) * lh
            let label = String(m.rowLine[row]) as NSString
            let attrs = row == t.selRow ? current : normal
            let size = label.size(withAttributes: attrs)
            label.draw(at: NSPoint(x: chevronX - 3 - size.width, y: y + (lh - size.height) / 2), withAttributes: attrs)
            let item = m.rowItem[row]
            if item >= 0 && m.isContainer(item) && m.count[item] > 0 {
                let folded = m.isFolded(item)
                let cx = chevronX + 7, cy = y + lh / 2, s: CGFloat = 3.6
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
        }
    }

    override func mouseDown(with e: NSEvent) {
        guard let t = tree, let m = t.model, !m.rowItem.isEmpty else { return }
        let p = t.convert(e.locationInWindow, from: nil)
        let row = Int(p.y / RowRenderer.shared.lineHeight)
        guard row >= 0, row < m.rowItem.count else { return }
        let item = m.rowItem[row]
        let n = m.node(item)
        let local = convert(e.locationInWindow, from: nil)
        if local.x >= ruleThickness - 20 && m.isContainer(n) && m.count[n] > 0 {
            t.toggleFold(n, recursive: e.modifierFlags.contains(.option))
        } else {
            t.window?.makeFirstResponder(t)
            t.selectRow(row)
        }
    }
}
