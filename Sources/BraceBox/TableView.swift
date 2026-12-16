import AppKit

/// A view shown in place of a document's text: the checklist for todo lists, the table for CSV.
/// The text stays the document; these only show it, and edit it.
protocol RenderedText: AnyObject {
    /// For the status bar.
    var summary: String { get }
    /// The text changed.
    func reload()
    /// Selects and scrolls to a place in the text.
    func reveal(_ r: NSRange)
    func focus()
    func setFindMatches(_ all: [NSRange], current: NSRange?)
    func applyTheme()
}

/// A CSV or TSV file as a table: column names that stay at the top, line numbers at the left, cells
/// to select, copy and edit. It shows the document's text view and keeps no copy of the values.
/// Each edit goes into that text (hidden behind this view) as one undo step, and changes only the
/// cells edited, so undo, the unsaved-changes marks, search and Save work on the CSV itself.
final class TableView: NSView, RenderedText, NSTextViewDelegate, NSMenuItemValidation {
    /// The document's text, and its undo.
    weak var source: NSTextView?
    weak var undo: UndoManager?
    /// The selection or the counts changed (for the status bar).
    var onStatus: (() -> Void)?
    /// A cell's edit differs from the text (true), or was entered or dropped (false).
    var onPending: ((Bool) -> Void)?

    private(set) var data = DelimitedText("", delimiter: 0x2C)
    /// The first row names the columns. Guessed until picked in the context menu.
    private(set) var headed = false
    private var headedChoice: Bool?
    /// The first row in the scrolling part.
    var first: Int { headed ? 1 : 0 }

    let scroll = EdgeRevealScrollView()
    private lazy var body = TableBody(owner: self)
    private lazy var header = TableHeader(owner: self)
    private lazy var gutter = TableGutter(owner: self)
    /// Where the table starts: below the toolbar and the bars.
    var topInset: CGFloat = 0 { didSet { if topInset != oldValue { needsLayout = true } } }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.automaticallyAdjustsContentInsets = false
        scroll.documentView = body
        for v in [scroll, gutter, header] as [NSView] { v.clipsToBounds = true; addSubview(v) }
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Table")
    }
    required init?(coder: NSCoder) { fatalError() }

    var summary: String {
        if let r = data.unclosed, selection == nil { return "The quote opened on line \(data.lines[r].formatted()) is never closed" }
        guard let s = selection else {
            let n = data.rows - first
            return "\(n.formatted()) row\(n == 1 ? "" : "s"), \(data.columns.formatted()) column\(data.columns == 1 ? "" : "s")"
        }
        let rows = s.rows, cols = s.columns
        if rows.count == 1, cols.count == 1 { return "Line \(data.lines[s.head.row].formatted())   ·   \(name(s.head.column))" }
        var out = "\(rows.count.formatted()) × \(cols.count.formatted()) cells selected"
        if rows.count * cols.count <= 50_000, let sum = selectionSum { out += "   ·   Sum \(sum.formatted())" }
        return out
    }

    private var sumCache: (Selection, Decimal?)?
    private var selectionSum: Decimal? {
        guard let s = selection else { return nil }
        if let c = sumCache, c.0 == s { return c.1 }
        let v = DelimitedText.sum(values(s).flatMap { $0 }, decimalComma: data.delimiter != 0x2C)
        sumCache = (s, v)
        return v
    }

    /// A column's name: from the first row, or its letters as in a spreadsheet.
    func name(_ c: Int) -> String {
        if headed, case let f = fields(0), c < f.count, case let v = f[c].value.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty { return v }
        return "Column " + Self.letters(c)
    }

    static func letters(_ c: Int) -> String {
        var n = c, s = ""
        repeat { s = String(UnicodeScalar(UInt8(65 + n % 26))) + s; n = n / 26 - 1 } while n >= 0
        return s
    }

    // MARK: Text in, text out

    private var cache: [Int: [DelimitedText.Field]] = [:]

    func fields(_ r: Int) -> [DelimitedText.Field] {
        if let f = cache[r] { return f }
        let f = data.fields(r)
        if cache.count > 3000 { cache = [:] }
        cache[r] = f
        return f
    }

    private func value(_ c: Cell) -> String { let f = fields(c.row); return c.column < f.count ? f[c.column].value : "" }

    private func values(_ s: Selection) -> [[String]] {
        s.rows.map { r in let f = data.fields(r); return s.columns.map { $0 < f.count ? f[$0].value : "" } }
    }

    /// The document's text changed (edited here, undone, replaced, loaded): show it.
    func reload() {
        dropEditor()
        // The storage's own string, which isn't copied as `string` is.
        data = DelimitedText(source?.textStorage?.mutableString ?? "")
        cache = [:]
        sumCache = nil
        headed = data.rows > 0 && (headedChoice ?? data.looksHeaded)
        measure()
        if let s = selection {
            if data.rows == 0 { selection = nil } else {
                func clamp(_ c: Cell) -> Cell { Cell(row: min(c.row, data.rows - 1), column: min(c.column, data.columns - 1)) }
                selection = Selection(anchor: clamp(s.anchor), head: clamp(s.head))
            }
        }
        relayout()
    }

    /// Another document's text is coming: forget the widths, the selection and the scroll position.
    func reset() {
        dropEditor()
        selection = nil
        headedChoice = nil
        widths = []
        fresh = true
    }
    private var fresh = true

    /// Makes one edit, as one undo step.
    @discardableResult
    private func apply(_ e: DelimitedText.Edit?, _ name: String) -> Bool {
        guard let e, let tv = source else { NSSound.beep(); return false }
        guard e.range.length > 0 || !e.text.isEmpty else { return true }
        tv.breakUndoCoalescing()
        guard tv.shouldChangeText(in: e.range, replacementString: e.text) else { return false }
        tv.replaceCharacters(in: e.range, with: e.text)
        tv.didChangeText()
        undo?.setActionName(name)
        tv.breakUndoCoalescing()
        return true
    }

    @objc func undo(_ sender: Any?) { travel { $0.undo() } }
    @objc func redo(_ sender: Any?) { travel { $0.redo() } }

    /// Undo or redo, with the selection going to the cell that changed.
    private func travel(_ go: (UndoManager) -> Void) {
        guard let undo, let tv = source else { return }
        dropEditor()
        go(undo)
        guard !isHidden else { return }
        if let c = cell(at: tv.selectedRange().location) { select(c, mirror: false) }
        focus()
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(undo(_:)):
            item.title = undo?.undoMenuItemTitle ?? "Undo"
            return undo?.canUndo == true
        case #selector(redo(_:)):
            item.title = undo?.redoMenuItemTitle ?? "Redo"
            return undo?.canRedo == true
        case #selector(toggleHeader(_:)):
            item.state = headed ? .on : .off
            return data.rows > 0
        case #selector(copy(_:)): return selection != nil
        case #selector(cut(_:)), #selector(delete(_:)), #selector(paste(_:)):
            return selection.map { data.canEdit($0.rows.upperBound) } ?? false
        case #selector(insertRowAbove(_:)):
            return selection.map { $0.rows.lowerBound >= first && data.canEdit($0.rows.lowerBound) } ?? false
        case #selector(insertRowBelow(_:)): return selection.map { data.canEdit($0.rows.upperBound) } ?? (data.unclosed == nil)
        case #selector(deleteRows(_:)):
            let n = selection?.rows.count ?? 1
            item.title = n == 1 ? "Delete Row" : "Delete \(n.formatted()) Rows"
            return selection != nil
        default: return true
        }
    }

    // MARK: Selection

    struct Cell: Equatable { var row: Int, column: Int }

    struct Selection: Equatable {
        var anchor: Cell, head: Cell
        var rows: ClosedRange<Int> { min(anchor.row, head.row)...max(anchor.row, head.row) }
        var columns: ClosedRange<Int> { min(anchor.column, head.column)...max(anchor.column, head.column) }
    }

    private(set) var selection: Selection? { didSet { if selection != oldValue { redraw(); onStatus?() } } }

    func select(_ c: Cell, extend: Bool = false, mirror: Bool = true, scroll: Bool = true) {
        guard data.rows > 0, data.columns > 0 else { return }
        let c = Cell(row: min(max(0, c.row), data.rows - 1), column: min(max(0, c.column), data.columns - 1))
        commit()
        selection = Selection(anchor: extend ? selection?.anchor ?? c : c, head: c)
        if mirror { mirrorSelection() }
        if scroll { show(c) }
    }

    /// The document's cursor goes to the selected cell: the plain view, search and Next Change start there.
    private func mirrorSelection() {
        guard let s = selection, let tv = source else { return }
        let f = fields(s.head.row)
        guard let last = f.last else { return }
        let r = s.head.column < f.count ? f[s.head.column].range : NSRange(location: NSMaxRange(last.range), length: 0)
        if NSMaxRange(r) <= (tv.textStorage?.length ?? 0), tv.selectedRange() != r { tv.setSelectedRange(r) }
    }

    private func cell(at location: Int) -> Cell? {
        guard let r = data.row(at: location) else { return nil }
        let f = fields(r)
        return Cell(row: r, column: f.firstIndex { location <= NSMaxRange($0.range) } ?? max(0, f.count - 1))
    }

    func reveal(_ r: NSRange) { if let c = cell(at: r.location) { select(c, mirror: false) } }

    /// Scrolls a cell into view.
    private func show(_ c: Cell) {
        layoutSubtreeIfNeeded()
        let x = NSRect(x: edges[c.column], y: 0, width: min(widths[c.column], scroll.contentView.bounds.width), height: 1)
        let clip = scroll.contentView.bounds
        let y = c.row < first ? clip.minY : CGFloat(c.row - first) * rowHeight
        body.scrollToVisible(NSRect(x: x.minX, y: y, width: x.width, height: c.row < first ? 1 : rowHeight))
    }

    func focus() { window?.makeFirstResponder(editing != nil ? editor : self) }

    override func becomeFirstResponder() -> Bool { redraw(); return true }
    override func resignFirstResponder() -> Bool { redraw(); return true }
    var isActive: Bool { window?.firstResponder === self }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let shift = flags.contains(.shift), command = flags.contains(.command)
        guard flags.isDisjoint(with: [.option, .control]) || !command else { super.keyDown(with: event); return }
        guard data.rows > 0, data.columns > 0 else { super.keyDown(with: event); return }
        let at = selection?.head
        func move(_ dr: Int, _ dc: Int) {
            guard let at else { select(Cell(row: first < data.rows ? first : 0, column: 0)); return }
            if command {
                let top = at.row > first ? first : 0
                select(Cell(row: dr < 0 ? top : dr > 0 ? data.rows - 1 : at.row, column: dc < 0 ? 0 : dc > 0 ? data.columns - 1 : at.column), extend: shift)
            } else {
                select(Cell(row: at.row + dr, column: at.column + dc), extend: shift)
            }
        }
        let page = max(1, Int(scroll.contentView.bounds.height / rowHeight) - 1)
        switch event.keyCode {
        case 126: move(-1, 0)
        case 125: move(1, 0)
        case 123: move(0, -1)
        case 124: move(0, 1)
        case 116: move(-page, 0)
        case 121: move(page, 0)
        case 115: select(Cell(row: first, column: at?.column ?? 0), extend: shift)
        case 119: select(Cell(row: data.rows - 1, column: at?.column ?? 0), extend: shift)
        case 48: step(shift ? -1 : 1)
        case 36, 76, 120: if let at, !command { edit(at) } else { super.keyDown(with: event) }
        case 51, 117: if command { super.keyDown(with: event) } else { delete(nil) }
        case 53: if selection != nil { selection = nil } else { super.keyDown(with: event) }
        default:
            // Typing on a cell replaces what's in it.
            guard !command, !flags.contains(.control), let at, let c = event.characters?.unicodeScalars.first ?? event.charactersIgnoringModifiers?.unicodeScalars.first,
                  c.value >= 0x20, c.value != 0x7F, !(0xF700...0xF8FF).contains(c.value) else { super.keyDown(with: event); return }
            if edit(at, with: "") { editor.interpretKeyEvents([event]) }
        }
    }

    /// Tab: the next cell, going on to the next row after the last column.
    private func step(_ d: Int) {
        guard let s = selection else { select(Cell(row: first, column: 0)); return }
        var c = s.head
        c.column += d
        if c.column >= data.columns { if c.row + 1 < data.rows { c = Cell(row: c.row + 1, column: 0) } else { c.column -= 1 } }
        if c.column < 0 { if c.row > 0 { c = Cell(row: c.row - 1, column: data.columns - 1) } else { c.column = 0 } }
        select(c)
    }

    override func selectAll(_ sender: Any?) {
        guard data.rows > 0, data.columns > 0 else { return }
        commit()
        selection = Selection(anchor: Cell(row: min(first, data.rows - 1), column: 0), head: Cell(row: data.rows - 1, column: data.columns - 1))
    }

    // MARK: Clipboard and rows

    /// Copies tab-separated text, which spreadsheets paste as cells. One cell is copied as it is.
    @objc func copy(_ sender: Any?) {
        guard let s = selection else { NSSound.beep(); return }
        let v = values(s)
        let text = v.count == 1 && v[0].count == 1 ? v[0][0]
            : v.map { $0.map { DelimitedText.encode($0, delimiter: 0x09) }.joined(separator: "\t") }.joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc func cut(_ sender: Any?) { copy(sender); clear("Cut") }
    @objc func delete(_ sender: Any?) { clear("Clear") }

    private func clear(_ name: String) {
        guard let s = selection else { NSSound.beep(); return }
        var new: [Int: [Int: String]] = [:]
        for r in s.rows {
            let f = data.fields(r)
            for c in s.columns where c < f.count && !f[c].value.isEmpty { new[r, default: [:]][c] = "" }
        }
        if !new.isEmpty { apply(data.set(new), s.rows.count * s.columns.count == 1 ? "\(name) Cell" : "\(name) Cells") }
    }

    @objc func paste(_ sender: Any?) {
        guard let s = selection, let text = NSPasteboard.general.string(forType: .string) else { NSSound.beep(); return }
        let at = Cell(row: s.rows.lowerBound, column: s.columns.lowerBound)
        let grid: [[String]]
        if text.contains(where: { $0 == "\t" || $0.isNewline }) {
            let t = DelimitedText(text as NSString, delimiter: 0x09)
            grid = (0..<t.rows).map { t.fields($0).map(\.value) }
        } else { grid = [[text]] }
        guard let wide = grid.map(\.count).max() else { return }
        var new: [Int: [Int: String]] = [:]
        if grid.count == 1, wide == 1 {   // one value fills the selection
            for r in s.rows { for c in s.columns { new[r, default: [:]][c] = grid[0][0] } }
            apply(data.set(new), "Paste")
            return
        }
        for (i, row) in grid.enumerated() { for (j, v) in row.enumerated() { new[at.row + i, default: [:]][at.column + j] = v } }
        guard apply(data.set(new), "Paste") else { return }
        selection = Selection(anchor: at, head: Cell(row: min(at.row + grid.count, data.rows) - 1, column: min(at.column + wide, data.columns) - 1))
    }

    @objc func insertRowAbove(_ sender: Any?) { insert(at: selection?.rows.lowerBound ?? data.rows) }
    @objc func insertRowBelow(_ sender: Any?) { insert(at: selection.map { $0.rows.upperBound + 1 } ?? data.rows) }

    private func insert(at r: Int) {
        commit()
        let column = selection?.columns.lowerBound ?? 0
        if apply(data.insertRow(r), "Insert Row") { select(Cell(row: r, column: column)) }
    }

    @objc func deleteRows(_ sender: Any?) {
        guard let s = selection else { NSSound.beep(); return }
        commit()
        if apply(data.deleteRows(s.rows), s.rows.count == 1 ? "Delete Row" : "Delete Rows"), data.rows > 0 {
            select(Cell(row: s.rows.lowerBound, column: s.head.column))
        }
    }

    @objc func toggleHeader(_ sender: Any?) {
        commit()
        headedChoice = !headed
        reload()
    }

    fileprivate func contextMenu() -> NSMenu {
        let m = NSMenu()
        func add(_ title: String, _ sel: Selector) { m.addItem(withTitle: title, action: sel, keyEquivalent: "").target = self }
        add("Cut", #selector(cut(_:))); add("Copy", #selector(copy(_:))); add("Paste", #selector(paste(_:)))
        m.addItem(.separator())
        add("Insert Row Above", #selector(insertRowAbove(_:))); add("Insert Row Below", #selector(insertRowBelow(_:))); add("Delete Row", #selector(deleteRows(_:)))
        m.addItem(.separator())
        add("First Row Is a Header", #selector(toggleHeader(_:)))
        return m
    }

    // MARK: Editing a cell

    private lazy var editor = CellEditor.make(owner: self)
    private(set) var editing: Cell?
    private var original = ""
    private(set) var pending = false { didSet { if pending != oldValue { onPending?(pending) } } }
    var editorView: NSTextView { editor }

    @discardableResult
    func edit(_ c: Cell, with text: String? = nil) -> Bool {
        commit()
        guard c.row < data.rows, data.canEdit(c.row) else { NSSound.beep(); return false }
        select(c)
        original = value(c)
        editing = c
        let t = RowRenderer.shared.theme
        editor.font = font(c.row)
        editor.textColor = t.foreground
        editor.insertionPointColor = t.string
        editor.selectedTextAttributes = [.backgroundColor: t.string.withAlphaComponent(0.3)]
        editor.string = text ?? original
        editor.typingAttributes = [.font: font(c.row), .foregroundColor: t.foreground]
        (c.row < first ? header : body).addSubview(editor)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            editor.layer?.borderColor = t.string.cgColor
            editor.backgroundColor = t.background
        }
        placeEditor()
        window?.makeFirstResponder(editor)
        editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
        pending = text.map { $0 != original } ?? false
        redraw()
        return true
    }

    /// The editor covers its cell, and grows with its text.
    private func placeEditor() {
        guard let c = editing, let lm = editor.layoutManager, let tc = editor.textContainer else { return }
        let inHeader = c.row < first, clip = scroll.contentView.bounds
        let x = edges[c.column] - (inHeader ? clip.minX : 0), y = inHeader ? 0 : CGFloat(c.row - first) * rowHeight
        let h = inHeader ? headerHeight : rowHeight, pad = Self.pad * scale
        // It can be wider than its column, up to the window's edge; past that the text wraps.
        let room = max(widths[c.column], min(460 * scale, clip.maxX - edges[c.column] - 8))
        tc.size = NSSize(width: room - pad * 2, height: .greatestFiniteMagnitude)
        lm.ensureLayout(for: tc)
        let used = lm.usedRect(for: tc)
        let w = min(room, max(widths[c.column], used.width + pad * 2 + 4)) + 1
        let line = lm.defaultLineHeight(for: font(c.row))
        let top = ((h - line) / 2).rounded(.down)
        editor.textContainerInset = NSSize(width: pad, height: max(0, top))
        editor.frame = NSRect(x: x - 1, y: y, width: w + 1, height: inHeader ? h : max(h, used.height + top * 2) + 1)
        tc.size = NSSize(width: w + 1 - pad * 2, height: .greatestFiniteMagnitude)
    }

    /// Puts what was typed into the CSV.
    func commit() {
        guard let c = editing else { return }
        let new = editor.string
        dropEditor()
        if new != original { apply(data.set([c.row: [c.column: new]]), "Edit Cell") }
    }

    private func dropEditor() {
        guard editing != nil else { return }
        editing = nil
        pending = false
        let had = window?.firstResponder === editor
        if had { window?.makeFirstResponder(self) }
        editor.removeFromSuperview()
        redraw()
    }

    /// The keyboard went elsewhere (the search field, another view).
    fileprivate func editorResigned() {
        guard editing != nil else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.editing != nil, self.window?.firstResponder !== self.editor else { return }
            self.commit()
        }
    }

    func textDidChange(_ note: Notification) {
        guard editing != nil else { return }
        pending = editor.string != original
        placeEditor()
    }

    func textView(_ view: NSTextView, doCommandBy sel: Selector) -> Bool {
        guard let c = editing else { return false }
        func go(_ row: Int) {
            commit()
            focus()
            if row >= 0, row < data.rows { select(Cell(row: row, column: c.column)) }
        }
        switch sel {
        case #selector(insertNewline(_:)): go(NSApp.currentEvent?.modifierFlags.contains(.shift) == true && NSApp.currentEvent?.type == .keyDown ? c.row - 1 : c.row + 1)
        case #selector(insertTab(_:)): commit(); focus(); step(1)
        case #selector(insertBacktab(_:)): commit(); focus(); step(-1)
        case #selector(cancelOperation(_:)): dropEditor(); focus()
        default: return false   // ⌥Return puts a line break in the cell
        }
        return true
    }

    // MARK: Layout

    static let pad: CGFloat = 10
    /// Sizes follow the editor's font size (⌘+ and ⌘−): 1 at the default 12 points.
    var scale: CGFloat { RowRenderer.shared.fontSize / 12 }
    var rowHeight: CGFloat { (25 * scale).rounded() }
    var headerHeight: CGFloat { (30 * scale).rounded() }
    private(set) var widths: [CGFloat] = []
    /// Where each column starts, and where the last one ends.
    private(set) var edges: [CGFloat] = [0]
    /// Columns that hold numbers, lined up at the right.
    private(set) var numeric: [Bool] = []
    private var gutterWidth: CGFloat = 40
    private var measured: CGFloat = 0

    func font(_ row: Int) -> NSFont {
        row < first ? .systemFont(ofSize: 12.5 * scale, weight: .semibold) : .monospacedDigitSystemFont(ofSize: 13 * scale, weight: .regular)
    }

    private func textWidth(_ s: String, _ f: NSFont) -> CGFloat { ceil((s as NSString).size(withAttributes: [.font: f]).width) }

    private static func shown(_ s: String) -> String {
        let short = s.utf8.count > 600 ? String(s.prefix(500)) : s
        guard short.utf8.contains(where: { $0 <= 0x20 }) else { return short }
        return short.replacingOccurrences(of: "\r\n", with: " ⏎ ").replacingOccurrences(of: "\n", with: " ⏎ ").replacingOccurrences(of: "\r", with: " ⏎ ")
            .replacingOccurrences(of: "\t", with: " ").trimmingCharacters(in: .whitespaces)
    }

    /// Sizes the columns by a sample of rows. Columns that have a width keep it.
    private func measure() {
        let n = data.rows, cols = data.columns
        var long = [[String]](repeating: [], count: cols), filled = [Int](repeating: 0, count: cols), numbers = filled
        let body = first..<max(first, n)
        var sample = Array(body.prefix(300))
        if body.count > 300 { let by = max(1, (body.count - 300) / 300); sample += stride(from: first + 300, to: n, by: by) }
        for r in sample {
            for (c, f) in data.fields(r).enumerated() where !f.value.isEmpty {
                filled[c] += 1
                if DelimitedText.isNumber(f.value) { numbers[c] += 1 }
                // Only the longest few are measured.
                if long[c].count < 3 { long[c].append(f.value) }
                else if let i = long[c].indices.min(by: { long[c][$0].utf8.count < long[c][$1].utf8.count }), long[c][i].utf8.count < f.value.utf8.count { long[c][i] = f.value }
            }
        }
        numeric = (0..<cols).map { filled[$0] > 0 && Double(numbers[$0]) >= Double(filled[$0]) * 0.9 }
        if measured != scale {   // text size changed: the widths go with it
            widths = measured > 0 ? widths.map { ($0 * scale / measured).rounded() } : []
            measured = scale
        }
        if widths.count > cols { widths.removeLast(widths.count - cols) }
        guard widths.count < cols else { return }
        let s = scale, pad = Self.pad * 2 * s + 2, new = widths.count..<cols, f = font(first), hf = NSFont.systemFont(ofSize: 12.5 * s, weight: .semibold)
        let names = headed ? data.fields(0) : []
        let natural = new.map { c -> CGFloat in
            let head = c < names.count ? textWidth(Self.shown(names[c].value), hf) : 0
            return max(54 * s, long[c].map { textWidth(Self.shown($0), f) }.max() ?? 0, min(head, 240 * s)) + pad
        }
        let cap = 320 * s
        var fit = natural.map { min($0, cap) }
        // Room to spare goes to the columns that were cut short.
        let room = (scroll.contentView.bounds.width > 50 ? scroll.contentView.bounds.width : bounds.width - gutterWidth) - widths.reduce(0, +) - fit.reduce(0, +)
        let cut = fit.indices.filter { natural[$0] > fit[$0] }
        if room > 0, !cut.isEmpty { for i in cut { fit[i] = min(natural[i], fit[i] + (room / CGFloat(cut.count)).rounded(.down)) } }
        widths += fit
    }

    fileprivate func setWidth(_ c: Int, _ w: CGFloat) {
        widths[c] = min(max(36 * scale, w), 2000)
        relayout()
    }

    /// Double-click on a divider: as wide as what's in the column.
    fileprivate func fitColumn(_ c: Int) {
        var w: CGFloat = 40 * scale
        let seen = Int(scroll.contentView.bounds.minY / rowHeight) + first
        for r in Array(0..<min(data.rows, 400)) + Array(max(400, seen - 400)..<max(400, min(data.rows, seen + 400))) {
            let f = data.fields(r)
            if c < f.count { w = max(w, textWidth(Self.shown(f[c].value), font(r))) }
        }
        setWidth(c, min(w + Self.pad * 2 * scale + 2, 1200 * scale))
    }

    private func relayout() {
        edges = [0]
        for w in widths { edges.append(edges.last! + w) }
        drawn = [:]
        let digits = String(repeating: "8", count: max(2, String(data.lines.last ?? 1).count))
        gutterWidth = textWidth(digits, gutterFont) + 22 * scale
        needsLayout = true
        redraw()
        onStatus?()
    }

    var gutterFont: NSFont { .monospacedDigitSystemFont(ofSize: 11 * scale, weight: .regular) }

    override func layout() {
        super.layout()
        let top = topInset, h = data.rows == 0 ? 0 : headerHeight, g = data.rows == 0 ? 0 : gutterWidth
        header.frame = NSRect(x: g, y: top, width: max(0, bounds.width - g), height: h)
        gutter.frame = NSRect(x: 0, y: top + h, width: g, height: max(0, bounds.height - top - h))
        scroll.frame = NSRect(x: g, y: top + h, width: max(0, bounds.width - g), height: max(0, bounds.height - top - h))
        let clip = scroll.contentView.bounds.size
        let size = NSSize(width: max(edges.last! + 40, clip.width), height: max(CGFloat(data.rows - first) * rowHeight + 30, clip.height))
        if body.frame.size != size { body.setFrameSize(size) }
        if fresh, data.rows > 0, bounds.width > 0 {
            fresh = false
            scroll.contentView.scroll(to: .zero)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        placeEditor()
    }

    @objc private func scrolled() {
        header.needsDisplay = true
        gutter.needsDisplay = true
        if let c = editing, c.row < first { placeEditor() }
    }

    fileprivate func redraw() {
        for v in [self, body, header, gutter] as [NSView] { v.needsDisplay = true }
    }

    func applyTheme() {
        let t = RowRenderer.shared.theme
        scroll.drawsBackground = !t.isTranslucent
        scroll.backgroundColor = t.canvas
        commit()
        if measured != scale { measure() }
        relayout()
    }

    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); redraw() }

    // MARK: Search

    private var found: [NSRange] = []
    private var current: NSRange?

    func setFindMatches(_ all: [NSRange], current c: NSRange?) {
        guard all != found || c != current else { return }
        found = all
        current = c
        redraw()
    }

    /// 0: no match in the field, 1: a match, 2: the current one.
    private func match(_ r: NSRange) -> Int {
        guard !found.isEmpty else { return 0 }
        if let c = current, NSIntersectionRange(c, r).length > 0 { return 2 }
        var lo = 0, hi = found.count
        while lo < hi { let m = (lo + hi) >> 1; if NSMaxRange(found[m]) <= r.location { lo = m + 1 } else { hi = m } }
        return lo < found.count && found[lo].location < NSMaxRange(r) ? 1 : 0
    }

    // MARK: Drawing

    override func draw(_ dirty: NSRect) {
        let t = RowRenderer.shared.theme
        t.canvas.setFill()
        dirty.fill()
        guard data.rows > 0 else {
            let s = NSAttributedString(string: "No rows", attributes: [.font: NSFont.systemFont(ofSize: 14 * scale), .foregroundColor: t.foreground.withAlphaComponent(0.5)])
            s.draw(at: NSPoint(x: bounds.midX - s.size().width / 2, y: topInset + 60))
            return
        }
        // The corner, where the header meets the line numbers.
        let corner = NSRect(x: 0, y: topInset, width: gutterWidth, height: headerHeight)
        t.gutter.setFill()
        corner.fill()
        rule(NSRect(x: 0, y: corner.maxY - 1, width: corner.width, height: 1), 0.16, t)
        if headed { number(0, in: corner, t) }
    }

    fileprivate func rule(_ r: NSRect, _ alpha: CGFloat, _ t: Theme) {
        t.foreground.withAlphaComponent(alpha).setFill()
        r.fill(using: .sourceOver)
    }

    private func number(_ row: Int, in r: NSRect, _ t: Theme) {
        let on = selection?.rows.contains(row) == true
        let s = NSAttributedString(string: String(data.lines[row]), attributes: [
            .font: gutterFont, .foregroundColor: on ? t.foreground : t.dim == .tertiaryLabelColor ? NSColor.secondaryLabelColor : t.dim])
        let z = s.size()
        s.draw(at: NSPoint(x: r.maxX - z.width - 10 * scale, y: (r.midY - z.height / 2).rounded()))
    }

    fileprivate func drawGutter(_ v: NSView) {
        let t = RowRenderer.shared.theme, h = rowHeight, dy = scroll.contentView.bounds.minY
        t.gutter.setFill()
        v.bounds.fill()
        let a = max(0, Int(dy / h)), b = min(data.rows - first, Int((dy + v.bounds.height) / h) + 1)
        guard a < b else { return }
        for i in a..<b {
            let r = NSRect(x: 0, y: CGFloat(i) * h - dy, width: v.bounds.width, height: h)
            if selection?.rows.contains(i + first) == true { t.string.withAlphaComponent(0.16).setFill(); r.fill(using: .sourceOver) }
            number(i + first, in: r, t)
        }
    }

    fileprivate func drawHeader(_ v: NSView) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let t = RowRenderer.shared.theme, dx = scroll.contentView.bounds.minX, h = v.bounds.height
        t.gutter.setFill()
        v.bounds.fill()
        let names = headed ? fields(0) : []
        for c in columns(dx, dx + v.bounds.width) {
            let r = NSRect(x: edges[c] - dx, y: 0, width: widths[c], height: h)
            if selection?.columns.contains(c) == true { t.string.withAlphaComponent(0.16).setFill(); r.fill(using: .sourceOver) }
            if c < names.count, case let m = match(names[c].range), m > 0 { highlight(r, m, t) }
            if headed, c < names.count, !names[c].value.isEmpty {
                if editing != Cell(row: 0, column: c) { text(0, c, names[c].value, r, t.foreground, ctx) }
            } else {
                text(-1, c, Self.letters(c), r, t.foreground.withAlphaComponent(0.5), ctx)
            }
            rule(NSRect(x: r.maxX - 1, y: 7 * scale, width: 1, height: h - 14 * scale), 0.14, t)
        }
        rule(NSRect(x: 0, y: h - 1, width: v.bounds.width, height: 1), 0.16, t)
        if headed, let s = selection, s.rows.lowerBound == 0 {
            let box = NSRect(x: edges[s.columns.lowerBound] - dx, y: 0, width: edges[s.columns.upperBound + 1] - edges[s.columns.lowerBound], height: h)
            outline(box, t)
        }
    }

    /// The columns between two places across.
    private func columns(_ a: CGFloat, _ b: CGFloat) -> Range<Int> {
        guard !widths.isEmpty, b > 0 else { return 0..<0 }
        let lo = column(at: a) ?? (a < 0 ? 0 : widths.count)
        let hi = column(at: b) ?? widths.count - 1
        return lo <= hi ? lo..<(hi + 1) : 0..<0
    }

    func column(at x: CGFloat) -> Int? {
        guard x >= 0, x < edges.last! else { return nil }
        var lo = 0, hi = edges.count
        while lo < hi { let m = (lo + hi) >> 1; if edges[m] <= x { lo = m + 1 } else { hi = m } }
        return lo - 1
    }

    private func outline(_ r: NSRect, _ t: Theme) {
        let p = NSBezierPath(roundedRect: r.insetBy(dx: 1, dy: 1).offsetBy(dx: -0.5, dy: -0.5), xRadius: 3 * scale, yRadius: 3 * scale)
        p.lineWidth = 2
        t.string.withAlphaComponent(isActive ? 1 : 0.45).setStroke()
        p.stroke()
    }

    private func highlight(_ r: NSRect, _ m: Int, _ t: Theme) {
        let p = NSBezierPath(roundedRect: r.insetBy(dx: 2, dy: 2).offsetBy(dx: -0.5, dy: -0.5), xRadius: 4, yRadius: 4)
        t.number.withAlphaComponent(m == 2 ? 0.45 : 0.22).setFill()
        p.fill()
        if m == 2 { t.number.setStroke(); p.lineWidth = 1.5; p.stroke() }
    }

    fileprivate func drawBody(_ dirty: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let t = RowRenderer.shared.theme, h = rowHeight
        t.canvas.setFill()
        dirty.fill()
        let a = max(0, Int(dirty.minY / h)), b = min(data.rows - first, Int(dirty.maxY / h) + 1)
        guard a < b else { return }
        let right = edges.last!, cols = columns(dirty.minX, dirty.maxX)
        let bottom = CGFloat(data.rows - first) * h
        for c in cols { rule(NSRect(x: edges[c + 1] - 1, y: dirty.minY, width: 1, height: min(dirty.maxY, bottom) - dirty.minY), 0.06, t) }
        for i in a..<b {
            let row = i + first, y = CGFloat(i) * h, f = fields(row)
            if hover == row { rule(NSRect(x: 0, y: y, width: right, height: h), 0.035, t) }
            rule(NSRect(x: 0, y: y + h - 1, width: right, height: 1), 0.07, t)
            for c in cols {
                let r = NSRect(x: edges[c], y: y, width: widths[c], height: h)
                guard c < f.count else {   // the line has fewer fields than the others
                    rule(NSRect(x: r.minX, y: y, width: r.width - 1, height: h - 1), 0.05, t)
                    continue
                }
                let m = match(f[c].range)
                if m > 0 { highlight(r, m, t) }
                guard !f[c].value.isEmpty, editing != Cell(row: row, column: c) else { continue }
                let v = f[c].value
                let color = DelimitedText.isNumber(v) ? t.number : ["true", "false", "null"].contains(v.lowercased()) ? t.literal : t.foreground
                text(row, c, v, r, color, ctx)
            }
        }
        guard let s = selection, s.rows.upperBound >= first, !(editing != nil && s.anchor == s.head) else { return }
        let top = max(s.rows.lowerBound, first) - first
        let box = NSRect(x: edges[s.columns.lowerBound], y: CGFloat(top) * h, width: edges[s.columns.upperBound + 1] - edges[s.columns.lowerBound],
                         height: CGFloat(s.rows.upperBound - first - top + 1) * h)
        if s.anchor != s.head {
            t.string.withAlphaComponent(0.12).setFill()
            box.intersection(dirty).fill(using: .sourceOver)
        }
        if box.intersects(dirty) { outline(box, t) }
    }

    // Lines of text ready to draw. They have no colour, so a theme change doesn't outdate them.
    private struct Key: Hashable { let row: Int, column: Int }
    private var drawn: [Key: (line: CTLine, width: CGFloat)] = [:]

    private func line(_ row: Int, _ c: Int, _ value: String) -> (line: CTLine, width: CGFloat) {
        let k = Key(row: row, column: c)
        if let l = drawn[k] { return l }
        let room = widths[c] - Self.pad * 2 * scale + 1
        let attrs: [NSAttributedString.Key: Any] = [.font: font(max(0, row)), NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true]
        var l = CTLineCreateWithAttributedString(NSAttributedString(string: Self.shown(value), attributes: attrs))
        var w = CGFloat(CTLineGetTypographicBounds(l, nil, nil, nil))
        if w > room {
            let dots = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: attrs))
            if let cut = CTLineCreateTruncatedLine(l, Double(room), .end, dots) { l = cut; w = CGFloat(CTLineGetTypographicBounds(l, nil, nil, nil)) }
        }
        if drawn.count > 12_000 { drawn = [:] }
        drawn[k] = (l, w)
        return (l, w)
    }

    private func text(_ row: Int, _ c: Int, _ value: String, _ r: NSRect, _ color: NSColor, _ ctx: CGContext) {
        let l = line(row, c, value), f = font(max(0, row)), pad = Self.pad * scale
        let x = numeric[c] ? r.maxX - pad - l.width : r.minX + pad
        let base = (r.midY + (f.ascender + f.descender) / 2).rounded()
        ctx.saveGState()
        ctx.clip(to: r)
        ctx.setFillColor(color.cgColor)
        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        ctx.textPosition = CGPoint(x: x, y: base)
        CTLineDraw(l.line, ctx)
        ctx.restoreGState()
    }

    // MARK: Mouse

    private(set) var hover: Int?

    fileprivate func setHover(_ c: Cell?) {
        if c?.row != hover { hover = c?.row; body.needsDisplay = true }
        // The whole value, when the cell is too narrow for it.
        var tip: String?
        if let c, case let v = value(c), !v.isEmpty, v.contains(where: \.isNewline) || textWidth(Self.shown(v), font(c.row)) > widths[c.column] - Self.pad * 2 * scale + 1 {
            tip = v.count > 2000 ? String(v.prefix(2000)) + "…" : v
        }
        if body.toolTip != tip { body.toolTip = tip }
    }

    fileprivate func cell(_ p: NSPoint, clamped: Bool = false) -> Cell? {
        guard data.rows > first, data.columns > 0 else { return nil }
        let r = Int((p.y / rowHeight).rounded(.down)) + first
        if clamped { return Cell(row: min(max(first, r), data.rows - 1), column: p.x < 0 ? 0 : column(at: p.x) ?? data.columns - 1) }
        guard p.y >= 0, r < data.rows, let c = column(at: p.x) else { return nil }
        return Cell(row: r, column: c)
    }

    fileprivate func clickedOutside() {
        commit()
        focus()
        selection = nil
    }

    /// Whole rows or columns, from the line numbers or the header.
    fileprivate func selectRows(_ r: Int, extend: Bool) {
        commit()
        focus()
        let from = extend ? selection?.anchor.row ?? r : r
        selection = Selection(anchor: Cell(row: from, column: 0), head: Cell(row: r, column: data.columns - 1))
    }

    fileprivate func selectColumns(_ c: Int, extend: Bool) {
        commit()
        focus()
        let from = extend ? selection?.anchor.column ?? c : c, top = min(first, data.rows - 1)
        selection = Selection(anchor: Cell(row: top, column: from), head: Cell(row: data.rows - 1, column: c))
    }

    /// The column whose right edge is near a place across.
    fileprivate func divider(at x: CGFloat) -> Int? {
        guard let i = edges.indices.dropFirst().min(by: { abs(edges[$0] - x) < abs(edges[$1] - x) }), abs(edges[i] - x) <= 4 else { return nil }
        return i - 1
    }

    // MARK: Accessibility

    override func accessibilityChildren() -> [Any]? {
        var out: [Any] = []
        let clip = scroll.contentView.bounds, h = rowHeight
        func add(_ row: Int, _ c: Int, _ value: String, _ frame: NSRect) {
            let e = NSAccessibilityElement()
            e.setAccessibilityRole(.staticText)
            e.setAccessibilityLabel(row < first ? "Column \(name(c))" : "\(name(c)), line \(data.lines[row])")
            e.setAccessibilityValue(value)
            e.setAccessibilityParent(self)
            e.setAccessibilityFrameInParentSpace(frame)
            out.append(e)
        }
        guard data.rows > 0 else { return out }
        let cols = columns(clip.minX, clip.maxX)
        if headed { for c in cols { add(0, c, name(c), NSRect(x: header.frame.minX + edges[c] - clip.minX, y: header.frame.minY, width: widths[c], height: headerHeight)) } }
        let a = max(0, Int(clip.minY / h)), b = min(data.rows - first, Int(clip.maxY / h) + 1)
        for i in a..<max(a, b) {
            let f = fields(i + first)
            for c in cols where c < f.count {
                add(i + first, c, f[c].value, NSRect(x: scroll.frame.minX + edges[c] - clip.minX, y: scroll.frame.minY + CGFloat(i) * h - clip.minY, width: widths[c], height: h))
            }
        }
        if editing != nil { out.append(editor) }
        return out
    }

    // MARK: For tests

    func center(_ row: Int, _ column: Int) -> NSPoint {
        let x = edges[column] + widths[column] / 2
        return row < first ? header.convert(NSPoint(x: x - scroll.contentView.bounds.minX, y: headerHeight / 2), to: nil)
            : body.convert(NSPoint(x: x, y: (CGFloat(row - first) + 0.5) * rowHeight), to: nil)
    }
    func part(_ row: Int) -> NSView { row < first ? header : body }
}

/// The scrolling part: the cells.
private final class TableBody: NSView {
    unowned let owner: TableView
    init(owner: TableView) { self.owner = owner; super.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    override func draw(_ dirty: NSRect) { owner.drawBody(dirty) }

    private var area: NSTrackingArea?
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let a = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(a)
        area = a
    }
    override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        owner.setHover(visibleRect.contains(p) ? owner.cell(p) : nil)
        if owner.editing == nil || !owner.editorView.frame.contains(p) { NSCursor.arrow.set() }
    }
    override func mouseExited(with event: NSEvent) { owner.setHover(nil) }

    override func mouseDown(with event: NSEvent) {
        guard let c = owner.cell(convert(event.locationInWindow, from: nil)) else { owner.clickedOutside(); return }
        if event.clickCount == 2 { owner.edit(c); return }
        owner.commit()
        owner.focus()
        owner.select(c, extend: event.modifierFlags.contains(.shift))
    }
    override func mouseDragged(with event: NSEvent) {
        guard owner.editing == nil, owner.selection != nil else { return }
        autoscroll(with: event)
        if let c = owner.cell(convert(event.locationInWindow, from: nil), clamped: true), c != owner.selection?.head { owner.select(c, extend: true, scroll: false) }
    }
    override func menu(for event: NSEvent) -> NSMenu? {
        if let c = owner.cell(convert(event.locationInWindow, from: nil)) {
            let inside = owner.selection.map { $0.rows.contains(c.row) && $0.columns.contains(c.column) } ?? false
            if !inside { owner.select(c, scroll: false) }
        }
        owner.commit()
        owner.focus()
        return owner.contextMenu()
    }
}

/// The column names, at the top.
private final class TableHeader: NSView {
    unowned let owner: TableView
    init(owner: TableView) { self.owner = owner; super.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    override func draw(_ dirty: NSRect) { owner.drawHeader(self) }

    private var sizing: (column: Int, from: CGFloat, width: CGFloat)?
    private var area: NSTrackingArea?
    private func across(_ event: NSEvent) -> CGFloat { convert(event.locationInWindow, from: nil).x + owner.scroll.contentView.bounds.minX }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let a = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(a)
        area = a
    }
    override func mouseMoved(with event: NSEvent) { (owner.divider(at: across(event)) != nil ? NSCursor.resizeLeftRight : .arrow).set() }
    override func mouseExited(with event: NSEvent) { NSCursor.arrow.set() }

    override func mouseDown(with event: NSEvent) {
        let x = across(event)
        if let c = owner.divider(at: x) {
            owner.commit()
            if event.clickCount == 2 { owner.fitColumn(c); return }
            sizing = (c, x, owner.widths[c])
            return
        }
        guard let c = owner.column(at: x) else { owner.clickedOutside(); return }
        if event.clickCount == 2, owner.headed { owner.edit(.init(row: 0, column: c)); return }
        owner.selectColumns(c, extend: event.modifierFlags.contains(.shift))
    }
    override func mouseDragged(with event: NSEvent) {
        if let s = sizing { owner.setWidth(s.column, s.width + across(event) - s.from) }
        else if owner.editing == nil, let c = owner.column(at: across(event)), c != owner.selection?.head.column { owner.selectColumns(c, extend: true) }
    }
    override func mouseUp(with event: NSEvent) { sizing = nil }
    override func menu(for event: NSEvent) -> NSMenu? {
        if let c = owner.column(at: across(event)), owner.selection?.columns.contains(c) != true { owner.select(.init(row: 0, column: c), scroll: false) }
        return owner.contextMenu()
    }
}

/// The line numbers, at the left.
private final class TableGutter: NSView {
    unowned let owner: TableView
    init(owner: TableView) { self.owner = owner; super.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    override func draw(_ dirty: NSRect) { owner.drawGutter(self) }

    private func row(_ event: NSEvent) -> Int? {
        let y = convert(event.locationInWindow, from: nil).y + owner.scroll.contentView.bounds.minY
        let r = Int((y / owner.rowHeight).rounded(.down)) + owner.first
        return r >= owner.first && r < owner.data.rows ? r : nil
    }
    override func mouseDown(with event: NSEvent) {
        guard let r = row(event) else { owner.clickedOutside(); return }
        owner.selectRows(r, extend: event.modifierFlags.contains(.shift))
    }
    override func mouseDragged(with event: NSEvent) { if let r = row(event), r != owner.selection?.head.row { owner.selectRows(r, extend: true) } }
    override func menu(for event: NSEvent) -> NSMenu? {
        if let r = row(event), owner.selection?.rows.contains(r) != true { owner.selectRows(r, extend: false) }
        return owner.contextMenu()
    }
}

/// The text of the cell being edited.
final class CellEditor: NSTextView {
    private weak var owner: TableView?

    static func make(owner: TableView) -> CellEditor {
        let storage = NSTextStorage(), layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: NSSize(width: 100, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        let e = CellEditor(frame: NSRect(x: 0, y: 0, width: 100, height: 20), textContainer: container)
        e.owner = owner
        e.delegate = owner
        e.minSize = .zero
        e.isVerticallyResizable = false
        e.isHorizontallyResizable = false
        e.isRichText = false
        e.importsGraphics = false
        e.allowsUndo = true
        e.usesFindBar = false
        e.smartInsertDeleteEnabled = false
        e.isAutomaticQuoteSubstitutionEnabled = false
        e.isAutomaticDashSubstitutionEnabled = false
        e.isAutomaticTextReplacementEnabled = false
        e.isAutomaticSpellingCorrectionEnabled = false
        e.isContinuousSpellCheckingEnabled = false
        e.isGrammarCheckingEnabled = false
        e.isAutomaticLinkDetectionEnabled = false
        e.isAutomaticDataDetectionEnabled = false
        e.wantsLayer = true
        e.layer?.borderWidth = 2
        e.layer?.cornerRadius = 3
        e.setAccessibilityLabel("Cell text")
        return e
    }

    /// Undo while typing in a cell stays in that cell.
    private let typing = UndoManager()
    override var undoManager: UndoManager? { typing }
    override var string: String { didSet { typing.removeAllActions() } }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok { owner?.editorResigned() }
        return ok
    }

    // Files dropped on it go to the window, which opens them.
    override func updateDragTypeRegistration() { unregisterDraggedTypes() }
}
