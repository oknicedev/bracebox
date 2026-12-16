import AppKit

/// A todo list as a checklist: boxes to click, text to edit in place, progress at the top. It
/// shows the markdown in the document's text view and keeps nothing of its own. Every click and
/// keystroke goes into that text (hidden behind this view), so undo, the unsaved-changes marks,
/// search and Save all work on the markdown as in any other document.
final class ChecklistView: NSView, RenderedText, NSTextViewDelegate, NSMenuItemValidation {
    /// The document's text, and its undo.
    weak var source: NSTextView?
    weak var undo: UndoManager?
    /// The selection or the counts changed (for the status bar).
    var onStatus: (() -> Void)?

    private(set) var list = TodoList("")

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        autoresizingMask = [.width]
        editor.delegate = self
        editor.isHidden = true
        addSubview(editor)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Checklist")
    }
    required init?(coder: NSCoder) { fatalError() }

    /// "3 of 8 done", for the status bar.
    var summary: String { list.total == 0 ? "No items" : "\(list.done.formatted()) of \(list.total.formatted()) done" }

    // MARK: Text in, text out

    /// The document's text changed (typed here, undone, replaced, loaded): show it.
    func reload() {
        let caret = editing.map { _ in contentStart + editor.selectedRange().location }
        list = TodoList((source?.string ?? "") as NSString)
        if let i = editing {
            if i < list.lines.count, list.lines[i].isEditable {
                let now = list.content(i), start = list.lines[i].content.location
                if editor.string != now {
                    quietly {
                        editor.string = now
                        let at = min(max(0, (caret ?? start) - start), (now as NSString).length)
                        editor.setSelectedRange(NSRange(location: at, length: 0))
                    }
                }
                contentStart = start
            } else {
                stopEditing()
            }
        }
        if let s = selected, s >= list.lines.count { selected = nil }
        hover = nil
        relayout()
        animateRing()
    }

    /// Another document's text altogether (opened, reverted): nothing selected, nothing moving.
    func reset() {
        stopEditing()
        selected = nil
        flips = [:]
        sparks = []
        reload()
        ring = fraction
    }

    /// Makes one edit, as one undo step.
    private func apply(_ e: TodoList.Edit, _ name: String) {
        guard let tv = source else { return }
        tv.breakUndoCoalescing()
        if e.range.length > 0 || !e.text.isEmpty {
            guard tv.shouldChangeText(in: e.range, replacementString: e.text) else { return }
            tv.replaceCharacters(in: e.range, with: e.text)
            tv.didChangeText()
            undo?.setActionName(name)
        }
        tv.setSelectedRange(NSRange(location: e.caret, length: 0))
        tv.breakUndoCoalescing()
    }

    /// An edit that adds, removes or moves lines, with the cursor following it.
    private func restructure(_ e: TodoList.Edit?, _ name: String) {
        guard let e else { NSSound.beep(); return }
        stopEditing()
        apply(e, name)
        edit(at: e.caret)
    }

    func toggle(_ i: Int) {
        guard i < list.lines.count, let e = list.toggle(i) else { NSSound.beep(); return }
        let on = !list.lines[i].isChecked, wasAll = list.done == list.total
        let caret = source?.selectedRange()
        apply(e, on ? "Check Item" : "Uncheck Item")
        if editing != nil, let caret { source?.setSelectedRange(caret) }
        guard window?.isVisible == true, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        flips[i] = CACurrentMediaTime()
        if on, let r = rows.first(where: { $0.line == i }) { burst(from: r.box) }
        if on, !wasAll, list.done == list.total { confetti() }
        startAnimating()
    }

    @objc func addItem(_ sender: Any?) { restructure(list.append(), "Add Item") }

    private func remove(_ i: Int) {
        stopEditing()
        apply(list.delete(i), "Delete Item")
        selected = selected.flatMap { s in list.lines[..<min(s + 1, list.lines.count)].lastIndex(where: \.isEditable) }
        focus()
        needsDisplay = true
    }

    @objc func undo(_ sender: Any?) { travel { $0.undo() } }
    @objc func redo(_ sender: Any?) { travel { $0.redo() } }

    /// Undo or redo, with the cursor going where the text changed.
    private func travel(_ go: (UndoManager) -> Void) {
        guard let undo, let tv = source else { return }
        let was = editing != nil
        tv.breakUndoCoalescing()
        stopEditing()
        go(undo)
        // The document can be plain text again now (its first item undone).
        guard enclosingScrollView?.isHidden != true else { return }
        if was { edit(at: NSMaxRange(tv.selectedRange())) } else { focus() }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(undo(_:)):
            item.title = undo?.undoMenuItemTitle ?? "Undo"
            return undo?.canUndo == true
        case #selector(redo(_:)):
            item.title = undo?.redoMenuItemTitle ?? "Redo"
            return undo?.canRedo == true
        case #selector(copy(_:)): return selected != nil
        default: return true
        }
    }

    @objc func copy(_ sender: Any?) {
        guard let i = selected, i < list.lines.count else { NSSound.beep(); return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(list.string(list.lines[i].range), forType: .string)
    }

    // MARK: Editing a line

    private lazy var editor = ChecklistEditor.make(owner: self)
    /// The line being edited, and where its content starts in the text.
    private(set) var editing: Int?
    private var contentStart = 0
    private var quiet = false

    private func quietly(_ body: () -> Void) { let q = quiet; quiet = true; body(); quiet = q }

    /// Puts the cursor at a place in the document's text (in the nearest line that takes one).
    func edit(at location: Int) {
        guard let near = list.line(at: location) else { focus(); return }
        let i = list.lines[near].isEditable ? near
            : list.lines[..<near].lastIndex(where: \.isEditable) ?? list.lines[near...].firstIndex(where: \.isEditable)
        guard let i else { focus(); return }
        edit(line: i, caret: i == near ? location - list.lines[i].content.location : i < near ? .max : 0)
    }

    private func edit(line i: Int, caret: Int) {
        let l = list.lines[i]
        editing = i
        selected = i
        contentStart = l.content.location
        let text = list.content(i)
        quietly {
            editor.string = text
            styleEditor(l)
            editor.isHidden = false
            relayout()
            window?.makeFirstResponder(editor)
            editor.setSelectedRange(NSRange(location: min(max(0, caret), (text as NSString).length), length: 0))
        }
        mirrorSelection()
        show(i)
        needsDisplay = true
    }

    private func styleEditor(_ l: TodoList.Line) {
        let t = RowRenderer.shared.theme
        let attrs = attributes(l)
        editor.typingAttributes = attrs
        editor.textStorage?.setAttributes(attrs, range: NSRange(location: 0, length: editor.textStorage?.length ?? 0))
        editor.insertionPointColor = t.string
        editor.selectedTextAttributes = [.backgroundColor: t.string.withAlphaComponent(0.3)]
    }

    /// Puts the editor away; what was typed is in the text already.
    private func stopEditing() {
        guard editing != nil else { return }
        editing = nil
        editor.isHidden = true
        relayout()
    }

    /// Takes the keyboard: the editor if a line is being edited, else the list.
    func focus() { window?.makeFirstResponder(editing != nil ? editor : self) }

    /// The keyboard went elsewhere (a click on the list, the search field…).
    fileprivate func editorResigned() {
        guard !quiet, editing != nil else { return }
        editing = nil
        source?.breakUndoCoalescing()
        relayout()
        DispatchQueue.main.async { [weak self] in   // hiding it now would have the window pick another first responder
            guard let self, self.editing == nil else { return }
            self.editor.isHidden = true
        }
    }

    /// Typing goes into the document's text as typing (so undo takes back words, not letters).
    func textDidChange(_ note: Notification) {
        guard !quiet, !editor.hasMarkedText(), let i = editing, let tv = source else { return }
        let old = list.lines[i].content
        let a = list.content(i) as NSString, b = editor.string as NSString
        var head = 0
        while head < min(a.length, b.length), a.character(at: head) == b.character(at: head) { head += 1 }
        var tail = 0
        while tail < min(a.length, b.length) - head, a.character(at: a.length - 1 - tail) == b.character(at: b.length - 1 - tail) { tail += 1 }
        let gone = NSRange(location: old.location + head, length: a.length - head - tail)
        let new = b.substring(with: NSRange(location: head, length: b.length - head - tail))
        guard gone.length > 0 || !new.isEmpty else { return }
        if new.isEmpty, gone.length == 1, tv.selectedRange() == NSRange(location: NSMaxRange(gone), length: 0) {
            tv.deleteBackward(nil)
        } else {
            if tv.selectedRange() != gone { tv.setSelectedRange(gone) }
            tv.insertText(new, replacementRange: NSRange(location: NSNotFound, length: 0))
        }
        mirrorSelection()
    }

    func textViewDidChangeSelection(_ note: Notification) {
        guard !quiet, editing != nil, !editor.hasMarkedText() else { return }
        mirrorSelection()
    }

    /// The document's selection follows the editor's: the status bar, ⌘E and the plain view use it.
    private func mirrorSelection() {
        guard let i = editing, let tv = source, editor.string == list.content(i) else { return }
        let s = editor.selectedRange()
        let r = NSRange(location: contentStart + s.location, length: s.length)
        if tv.selectedRange() != r, NSMaxRange(r) <= (tv.string as NSString).length { tv.setSelectedRange(r) }
    }

    func undoManager(for view: NSTextView) -> UndoManager? { undo }

    func textView(_ view: NSTextView, shouldChangeTextIn r: NSRange, replacementString s: String?) -> Bool {
        guard !quiet, let i = editing, let s, !s.isEmpty else { return true }
        if s.contains(where: \.isNewline) {   // several lines pasted or dropped: several items
            let one = s.trimmingCharacters(in: .whitespacesAndNewlines)
            let e = one.contains(where: \.isNewline) || TodoList.starts(one) ? list.paste(s, into: i, at: r) : nil
            DispatchQueue.main.async { [weak self] in
                guard let self, self.editing == i else { return }
                if let e { self.restructure(e, "Paste") } else { self.editor.insertText(one, replacementRange: r) }
            }
            return false
        }
        // Space at the very start would belong to the markdown, not the item.
        return !(r.location == 0 && s.allSatisfy(\.isWhitespace) && list.lines[i].kind != .note)
    }

    func textView(_ view: NSTextView, doCommandBy sel: Selector) -> Bool {
        guard let i = editing else { return false }
        let s = editor.selectedRange(), l = list.lines[i]
        switch sel {
        case #selector(insertNewline(_:)), #selector(insertLineBreak(_:)), #selector(insertNewlineIgnoringFieldEditor(_:)):
            if l.isItem, l.content.length == 0 {   // Return on an empty item: a level out, then done
                if l.depth > 0 { restructure(list.indent(i, out: true, offset: 0), "Outdent") }
                else if i > 0 { remove(i) }
                return true
            }
            restructure(list.split(i, at: s), "New Item")
        case #selector(insertTab(_:)): restructureInPlace(list.indent(i, out: false, offset: s.location), "Indent")
        case #selector(insertBacktab(_:)): restructureInPlace(list.indent(i, out: true, offset: s.location), "Outdent")
        case #selector(deleteBackward(_:)), #selector(deleteWordBackward(_:)), #selector(deleteToBeginningOfLine(_:)):
            guard s.location == 0, s.length == 0 else { return false }
            restructureInPlace(list.joinUp(i), l.content.length == 0 ? "Delete Item" : "Join Items")
        case #selector(moveUp(_:)): return step(from: i, up: true)
        case #selector(moveDown(_:)): return step(from: i, up: false)
        case #selector(cancelOperation(_:)):
            stopEditing()
            focus()
            needsDisplay = true
        default: return false
        }
        return true
    }

    /// As `restructure`, but the line stays as it is when there's nothing to do.
    private func restructureInPlace(_ e: TodoList.Edit?, _ name: String) {
        guard e != nil else { NSSound.beep(); return }
        restructure(e, name)
    }

    /// ↑ on an item's first line and ↓ on its last go to the next item over, in the same column.
    private func step(from i: Int, up: Bool) -> Bool {
        guard let lm = editor.layoutManager, let tc = editor.textContainer else { return false }
        let n = (editor.string as NSString).length, at = editor.selectedRange()
        let caret = editor.caretRect(at: up ? at.location : NSMaxRange(at))
        let lastY = editor.caretRect(at: n).minY
        guard up ? caret.minY < 2 : caret.minY > lastY - 2 else { return false }
        guard let j = up ? list.lines[..<i].lastIndex(where: \.isEditable) : list.lines[(i + 1)...].firstIndex(where: \.isEditable) else { return false }
        let from = editor.frame.minX
        edit(line: j, caret: 0)
        let y = up ? editor.caretRect(at: (editor.string as NSString).length).midY : 2
        lm.ensureLayout(for: tc)
        let x = caret.minX + from - editor.frame.minX
        editor.setSelectedRange(NSRange(location: editor.characterIndexForInsertion(at: NSPoint(x: x, y: y)), length: 0))
        return true
    }

    /// ⌘Return checks the item being edited (or selected).
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let mine = window?.firstResponder === editor || window?.firstResponder === self
        if mine, enclosingScrollView?.isHidden == false, event.keyCode == 36,
           event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command, let i = selected, i < list.lines.count, list.lines[i].isItem {
            toggle(i)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    // MARK: Keyboard, with no line being edited

    /// The line with the keyboard's highlight.
    private(set) var selected: Int?

    /// Highlights a line and scrolls to it (Go to Line, search, next change).
    func select(line i: Int) {
        guard !list.lines.isEmpty else { return }
        stopEditing()
        selected = min(max(0, i), list.lines.count - 1)
        show(selected!)
        needsDisplay = true
    }

    private func show(_ i: Int) {
        guard let r = rows.first(where: { $0.line == i }) else { return }
        scrollToVisible(r.frame.insetBy(dx: 0, dy: -24))
    }

    override func keyDown(with event: NSEvent) {
        let plain = event.modifierFlags.intersection([.command, .option, .control]).isEmpty
        guard plain else { super.keyDown(with: event); return }
        func move(_ up: Bool) {
            let next = up ? list.lines[..<(selected ?? list.lines.count)].lastIndex(where: \.isEditable)
                : list.lines[min((selected ?? -1) + 1, list.lines.count)...].firstIndex(where: \.isEditable)
            guard let next else { return }
            selected = next
            show(next)
            needsDisplay = true
            onStatus?()
        }
        switch event.keyCode {
        case 126: move(true)
        case 125: move(false)
        case 49: if let i = selected { toggle(i) } else { NSSound.beep() }
        case 36, 76:
            if let i = selected, i < list.lines.count, list.lines[i].isEditable { edit(line: i, caret: .max) } else { addItem(nil) }
        case 51, 117: if let i = selected, i < list.lines.count { remove(i) } else { NSSound.beep() }
        case 53:
            if selected != nil { selected = nil; needsDisplay = true } else { super.keyDown(with: event) }
        default: super.keyDown(with: event)
        }
    }

    override func becomeFirstResponder() -> Bool { needsDisplay = true; return true }
    override func resignFirstResponder() -> Bool { needsDisplay = true; return true }

    // MARK: Layout

    private struct Row {
        let line: Int
        var frame: NSRect
        var box: NSRect
        var text: NSRect
        /// A hairline above it (between two items of a card).
        var separated = false
    }

    private var rows: [Row] = []
    private var cards: [NSRect] = []
    private var addRow = NSRect.zero
    private var header = NSRect.zero
    private var laidOut: CGFloat = 0

    /// Sizes follow the editor's font size (⌘+ and ⌘−): 1 at the default 12 points.
    private var scale: CGFloat { RowRenderer.shared.fontSize / 12 }

    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        if abs(size.width - laidOut) > 0.5 { relayout() }
    }

    private func relayout() {
        let s = scale
        laidOut = bounds.width
        let width = min(680 * s, max(160, bounds.width - 56))
        let x = ((bounds.width - width) / 2).rounded()
        header = NSRect(x: x, y: 18, width: width, height: 56 * s)
        var y = header.maxY + 18 * s
        let pad = 10 * s, box = (19 * s).rounded()
        rows = []
        cards = []
        var card: NSRect?
        func close() {
            if let c = card { cards.append(c); y = c.maxY + 14 * s; card = nil }
        }
        for (i, l) in list.lines.enumerated() {
            switch l.kind {
            case .blank: close()
            case .rule:
                close()
                rows.append(Row(line: i, frame: NSRect(x: x, y: y, width: width, height: 14 * s), box: .zero, text: .zero))
                y += 28 * s
            case .heading(let level):
                close()
                if !rows.isEmpty { y += (level < 3 ? 12 : 4) * s }
                let h = height(i, width: width - 64 * s)
                let f = NSRect(x: x, y: y, width: width, height: h + 4 * s)
                rows.append(Row(line: i, frame: f, box: .zero, text: NSRect(x: x + 2, y: y + 2 * s, width: width - 64 * s, height: h)))
                y = f.maxY + 8 * s
            case .note where !l.attached:
                close()
                let h = height(i, width: width - 4)
                rows.append(Row(line: i, frame: NSRect(x: x, y: y, width: width, height: h), box: .zero, text: NSRect(x: x + 2, y: y, width: width - 4, height: h)))
                y += h + 12 * s
            case .item, .note:
                let first = card == nil
                var c = card ?? NSRect(x: x, y: y, width: width, height: 0)
                let left = x + 14 * s + CGFloat(min(l.depth, 8)) * 28 * s
                let tx = left + box + 11 * s
                let tw = max(60, c.maxX - 36 * s - tx)
                let h = height(i, width: tw)
                let item = l.isItem
                // A note sits close under its item.
                let top = item ? pad : -4 * s
                let f = NSRect(x: x, y: c.maxY + min(0, top), width: width, height: h + pad + max(0, top))
                let text = NSRect(x: tx, y: c.maxY + top, width: tw, height: h)
                let line = lineHeight(l)
                let b = item ? NSRect(x: left, y: (text.minY + (line - box) / 2).rounded(), width: box, height: box) : .zero
                rows.append(Row(line: i, frame: f, box: b, text: text, separated: item && !first))
                c.size.height = f.maxY - c.minY
                card = c
            }
        }
        close()
        addRow = NSRect(x: x, y: y - (cards.isEmpty ? 0 : 4 * s), width: width, height: 40 * s)
        let inset = enclosingScrollView?.contentInsets.top ?? 0
        let need = max(addRow.maxY + 40, (enclosingScrollView?.contentView.bounds.height ?? 0) - inset)
        if abs(need - frame.height) > 0.5 { super.setFrameSize(NSSize(width: frame.width, height: need)) }
        if let i = editing, let r = rows.first(where: { $0.line == i }) {
            editor.frame = NSRect(x: r.text.minX, y: r.text.minY, width: r.text.width, height: r.text.height)
        }
        needsDisplay = true
        onStatus?()
    }

    /// The scroll view changed size or insets.
    func fit() { relayout() }

    // MARK: Text

    private static let storage = NSTextStorage(), manager = NSLayoutManager(), container = NSTextContainer()
    private static let wired: Void = {
        storage.addLayoutManager(manager)
        manager.addTextContainer(container)
        container.lineFragmentPadding = 0
    }()

    private var shown: [String: NSAttributedString] = [:]
    private var heights: [String: CGFloat] = [:]

    private func lay(_ s: NSAttributedString, width: CGFloat) -> NSLayoutManager {
        _ = Self.wired
        Self.container.size = NSSize(width: width, height: .greatestFiniteMagnitude)
        Self.storage.setAttributedString(s)
        Self.manager.ensureLayout(for: Self.container)
        return Self.manager
    }

    private func font(_ l: TodoList.Line) -> NSFont {
        let s = scale
        switch l.kind {
        case .heading(1): return .rounded(20 * s, .bold)
        case .heading(2): return .rounded(16 * s, .semibold)
        case .heading: return .rounded(13.5 * s, .semibold)
        case .note: return .systemFont(ofSize: 13 * s)
        default: return .systemFont(ofSize: 14 * s)
        }
    }

    private func lineHeight(_ l: TodoList.Line) -> CGFloat { Self.manager.defaultLineHeight(for: font(l)) }

    private func attributes(_ l: TodoList.Line) -> [NSAttributedString.Key: Any] {
        let t = RowRenderer.shared.theme
        let color = l.kind == .note ? t.foreground.withAlphaComponent(0.62) : t.foreground
        return [.font: font(l), .foregroundColor: color]
    }

    private func key(_ i: Int) -> String { "\(list.lines[i].kind == .item(checked: true) ? .item(checked: false) : list.lines[i].kind)|" + list.content(i) }

    /// What a line looks like: its text with the markdown inside it (bold, code, links…) applied.
    /// While it's edited, or has search matches in it, it shows as written.
    private func display(_ i: Int) -> NSAttributedString {
        let l = list.lines[i], raw = list.content(i), base = attributes(l)
        if editing == i || !matches(in: l.content).isEmpty { return NSAttributedString(string: raw, attributes: base) }
        let k = key(i)
        if let s = shown[k] { return s }
        let s = Self.styled(l.kind == .note ? Self.bulleted(raw) : raw, base, RowRenderer.shared.theme)
        if shown.count > 20_000 { shown = [:] }
        shown[k] = s
        return s
    }

    private static func bulleted(_ s: String) -> String {
        ["- ", "* ", "+ "].contains(where: s.hasPrefix) ? "•  " + s.dropFirst(2) : s
    }

    private static func styled(_ raw: String, _ base: [NSAttributedString.Key: Any], _ t: Theme) -> NSAttributedString {
        let plain = NSAttributedString(string: raw, attributes: base)
        guard raw.contains(where: { "*_`[~<\\&:".contains($0) }), let font = base[.font] as? NSFont,
              let md = try? AttributedString(markdown: raw, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) else { return plain }
        let out = NSMutableAttributedString()
        for run in md.runs {
            var a = base
            let intent = run.inlinePresentationIntent ?? []
            var f = font
            if intent.contains(.code) {
                f = RowRenderer.font(family: RowRenderer.shared.family, size: font.pointSize * 0.92)
                a[.foregroundColor] = t.number
            }
            if intent.contains(.stronglyEmphasized) { f = NSFontManager.shared.convert(f, toHaveTrait: .boldFontMask) }
            if intent.contains(.emphasized) { f = NSFontManager.shared.convert(f, toHaveTrait: .italicFontMask) }
            if intent.contains(.strikethrough) { a[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            a[.font] = f
            if let link = run.link { a[.foregroundColor] = t.key; a[linkKey] = link }
            out.append(NSAttributedString(string: String(md[run.range].characters), attributes: a))
        }
        // Bare web addresses.
        if out.string.contains("://"), let finder = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) {
            for m in finder.matches(in: out.string, range: NSRange(location: 0, length: out.length)) {
                guard let u = m.url, out.attribute(linkKey, at: m.range.location, effectiveRange: nil) == nil else { continue }
                out.addAttributes([.foregroundColor: t.key, linkKey: u], range: m.range)
            }
        }
        return out.length == 0 ? plain : out
    }

    /// Not `.link`, which the layout manager would draw in its own blue.
    private static let linkKey = NSAttributedString.Key("BraceBoxTodoLink")

    private func height(_ i: Int, width: CGFloat) -> CGFloat {
        let raw = editing == i || !matches(in: list.lines[i].content).isEmpty
        let k = "\(raw)\(width)|" + key(i)
        if let h = heights[k] { return h }
        let lm = lay(display(i), width: width)
        let h = max(ceil(lm.usedRect(for: Self.container).height), ceil(lineHeight(list.lines[i])))
        if heights.count > 40_000 { heights = [:] }
        heights[k] = h
        return h
    }

    /// The theme or font changed.
    func applyTheme() {
        shown = [:]
        heights = [:]
        relayout()
        if let i = editing { quietly { styleEditor(list.lines[i]) } }
    }

    // MARK: Search

    private var found: [NSRange] = []
    private var current: NSRange?

    func setFindMatches(_ all: [NSRange], current c: NSRange?) {
        guard all != found || c != current else { return }
        found = all
        current = c
        relayout()
    }

    private func matches(in r: NSRange) -> ArraySlice<NSRange> {
        guard !found.isEmpty else { return [] }
        var lo = 0, hi = found.count
        while lo < hi { let mid = (lo + hi) >> 1; if NSMaxRange(found[mid]) <= r.location { lo = mid + 1 } else { hi = mid } }
        var e = lo
        while e < found.count, found[e].location < NSMaxRange(r) { e += 1 }
        return found[lo..<e]
    }

    /// Scrolls to a search match.
    func reveal(_ r: NSRange) { if let i = list.line(at: r.location) { select(line: i) } }

    // MARK: Drawing

    override func draw(_ dirty: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let t = RowRenderer.shared.theme, s = scale
        t.canvas.setFill()
        dirty.fill()   // past the top edge too, under the toolbar (the scroll view clips it)
        if header.insetBy(dx: -10, dy: -10).intersects(dirty) { drawHeader(t, ctx) }
        for c in cards where c.intersects(dirty) {
            let p = NSBezierPath(roundedRect: c.insetBy(dx: 0.5, dy: 0.5), xRadius: 12 * s, yRadius: 12 * s)
            t.foreground.withAlphaComponent(0.035).setFill()
            p.fill()
            t.foreground.withAlphaComponent(0.09).setStroke()
            p.stroke()
        }
        for r in rows where r.frame.insetBy(dx: -4, dy: -4).intersects(dirty) { draw(r, t, ctx) }
        drawAdd(t)
        drawSparks(t, ctx)
    }

    private func draw(_ r: Row, _ t: Theme, _ ctx: CGContext) {
        let l = list.lines[r.line], s = scale
        if r.separated {
            t.foreground.withAlphaComponent(0.07).setFill()
            NSRect(x: r.text.minX, y: r.frame.minY, width: r.frame.maxX - r.text.minX, height: 1).fill()
        }
        let isEditing = editing == r.line, isHover = hover?.line == r.line
        let isSelected = selected == r.line && !isEditing
        if l.isItem || l.attached, isEditing || isHover || isSelected {
            let area = l.attached ? NSRect(x: r.text.minX - 8 * s, y: r.text.minY - 3 * s, width: r.text.width + 16 * s, height: r.text.height + 6 * s)
                : r.frame.insetBy(dx: 4 * s, dy: 3 * s)
            let p = NSBezierPath(roundedRect: area, xRadius: 8 * s, yRadius: 8 * s)
            (isEditing || isSelected ? t.string.withAlphaComponent(0.11) : t.foreground.withAlphaComponent(0.045)).setFill()
            p.fill()
            if isSelected, window?.firstResponder === self {
                t.string.withAlphaComponent(0.65).setStroke()
                p.lineWidth = 1.5
                p.stroke()
            }
        } else if isSelected, window?.firstResponder === self {
            t.string.withAlphaComponent(0.65).setStroke()
            let p = NSBezierPath(roundedRect: r.frame.insetBy(dx: -4, dy: -2), xRadius: 6, yRadius: 6)
            p.lineWidth = 1.5
            p.stroke()
        }

        switch l.kind {
        case .rule:
            t.foreground.withAlphaComponent(0.14).setFill()
            NSRect(x: r.frame.minX, y: r.frame.midY, width: r.frame.width, height: 1).fill()
            return
        case .heading: drawCount(r, t)
        case .item: drawBox(r, l, t, ctx)
        default: break
        }

        let on = progress(r.line, checked: l.isChecked)
        if !isEditing {
            let lm = lay(display(r.line), width: r.text.width)
            let glyphs = lm.glyphRange(for: Self.container)
            drawMatches(r, l, lm, t)
            ctx.saveGState()
            ctx.setAlpha(1 - 0.55 * on)
            lm.drawGlyphs(forGlyphRange: glyphs, at: r.text.origin)
            ctx.restoreGState()
            if on > 0 { drawStrike(r, lm, glyphs, on, t) }
        }
        if isHover, l.isItem {
            let d = deleteRect(r)
            let hot = hover?.part == .delete
            if hot { t.foreground.withAlphaComponent(0.1).setFill(); NSBezierPath(ovalIn: d).fill() }
            stroke([NSPoint(x: -0.17, y: -0.17), NSPoint(x: 0.17, y: 0.17)], in: d, t.foreground.withAlphaComponent(hot ? 0.85 : 0.4), 1.5 * s)
            stroke([NSPoint(x: 0.17, y: -0.17), NSPoint(x: -0.17, y: 0.17)], in: d, t.foreground.withAlphaComponent(hot ? 0.85 : 0.4), 1.5 * s)
        }
    }

    /// A line through points given as fractions of a rectangle, from its centre.
    private func stroke(_ points: [NSPoint], in r: NSRect, _ color: NSColor, _ width: CGFloat) {
        let p = NSBezierPath()
        for (k, q) in points.enumerated() {
            let z = NSPoint(x: r.midX + q.x * r.width, y: r.midY + q.y * r.height)
            k == 0 ? p.move(to: z) : p.line(to: z)
        }
        p.lineWidth = width
        p.lineCapStyle = .round
        p.lineJoinStyle = .round
        color.setStroke()
        p.stroke()
    }

    private func drawBox(_ r: Row, _ l: TodoList.Line, _ t: Theme, _ ctx: CGContext) {
        let s = scale, on = progress(r.line, checked: l.isChecked)
        let hot = hover?.line == r.line && hover?.part == .box
        var b = r.box
        // A small bounce as it flips, and a press while the button's down.
        var zoom: CGFloat = pressed == r.line && hot ? 0.9 : 1
        if let f = flips[r.line] { let e = CGFloat((CACurrentMediaTime() - f) / Self.flip); if e < 1 { zoom += 0.22 * sin(e * .pi) * (1 - e * 0.4) } }
        b = b.insetBy(dx: b.width * (1 - zoom) / 2, dy: b.height * (1 - zoom) / 2)
        let radius = 6 * s * zoom
        let ringRect = b.insetBy(dx: 0.8, dy: 0.8)
        if on < 1 {
            let p = NSBezierPath(roundedRect: ringRect, xRadius: radius, yRadius: radius)
            if hot { t.string.withAlphaComponent(0.16).setFill(); p.fill() }
            (hot ? t.string : t.foreground.withAlphaComponent(0.38)).setStroke()
            p.lineWidth = 1.6 * s
            p.stroke()
            if hot, on == 0 { drawTick(b, 1, t.string.withAlphaComponent(0.55)) }
        }
        guard on > 0 else { return }
        // The fill grows out of the middle.
        let g = 0.35 + 0.65 * on
        let fill = b.insetBy(dx: b.width * (1 - g) / 2, dy: b.height * (1 - g) / 2)
        let p = NSBezierPath(roundedRect: fill, xRadius: radius * g, yRadius: radius * g)
        ctx.saveGState()
        ctx.setAlpha(min(1, on * 1.6))
        NSGradient(starting: Self.mix(t.string, .white, 0.18), ending: Self.mix(t.string, .black, 0.06))?.draw(in: p, angle: 90)
        ctx.restoreGState()
        drawTick(b, max(0, (on - 0.3) / 0.7), t.isDark ? Self.mix(t.background, .black, 0.25) : .white)
    }

    private static func mix(_ a: NSColor, _ b: NSColor, _ f: CGFloat) -> NSColor { a.resolvedSRGB.blended(withFraction: f, of: b) ?? a }

    /// The check mark, drawn up to a fraction of its length.
    private func drawTick(_ b: NSRect, _ f: CGFloat, _ color: NSColor) {
        guard f > 0 else { return }
        let a = NSPoint(x: -0.22, y: 0.02), m = NSPoint(x: -0.06, y: 0.18), z = NSPoint(x: 0.23, y: -0.17)
        let turn: CGFloat = 0.34
        func on(_ p: NSPoint, _ q: NSPoint, _ k: CGFloat) -> NSPoint { NSPoint(x: p.x + (q.x - p.x) * k, y: p.y + (q.y - p.y) * k) }
        stroke(f <= turn ? [a, on(a, m, f / turn)] : [a, m, on(m, z, (f - turn) / (1 - turn))], in: b, color, 2.1 * scale)
    }

    /// The line through a finished item, running along its text line by line.
    private func drawStrike(_ r: Row, _ lm: NSLayoutManager, _ glyphs: NSRange, _ on: CGFloat, _ t: Theme) {
        var lines: [NSRect] = []
        lm.enumerateLineFragments(forGlyphRange: glyphs) { _, used, _, _, _ in lines.append(used) }
        var left = lines.reduce(0) { $0 + $1.width } * on
        t.foreground.withAlphaComponent(0.5).setFill()
        for u in lines where left > 0 {
            let w = min(left, u.width)
            NSRect(x: r.text.minX + u.minX, y: (r.text.minY + u.midY + 1 * scale).rounded(), width: w, height: max(1, scale.rounded())).fill()
            left -= w
        }
    }

    private func drawMatches(_ r: Row, _ l: TodoList.Line, _ lm: NSLayoutManager, _ t: Theme) {
        for m in matches(in: l.content) {
            let x = NSIntersectionRange(m, l.content)
            guard x.length > 0 else { continue }
            let g = lm.glyphRange(forCharacterRange: NSRange(location: x.location - l.content.location, length: x.length), actualCharacterRange: nil)
            t.number.withAlphaComponent(m == current ? 0.5 : 0.24).setFill()
            lm.enumerateEnclosingRects(forGlyphRange: g, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: Self.container) { q, _ in
                let z = q.offsetBy(dx: r.text.minX, dy: r.text.minY).insetBy(dx: -1.5, dy: 0)
                let p = NSBezierPath(roundedRect: z, xRadius: 3, yRadius: 3)
                p.fill()
                if m == self.current { t.number.setStroke(); p.lineWidth = 1.5; p.stroke() }
            }
        }
    }

    /// "2/5" at the right of a heading.
    private func drawCount(_ r: Row, _ t: Theme) {
        let c = list.section(r.line)
        guard c.total > 0 else { return }
        let all = c.done == c.total, s = scale
        let a = NSAttributedString(string: "\(c.done)/\(c.total)", attributes: [
            .font: NSFont.rounded(11.5 * s, .semibold), .foregroundColor: all ? t.string : t.foreground.withAlphaComponent(0.6)])
        let z = a.size()
        let pill = NSRect(x: r.frame.maxX - z.width - 16 * s, y: r.frame.midY - z.height / 2 - 2.5 * s, width: z.width + 16 * s, height: z.height + 5 * s)
        (all ? t.string.withAlphaComponent(0.16) : t.foreground.withAlphaComponent(0.07)).setFill()
        NSBezierPath(roundedRect: pill, xRadius: pill.height / 2, yRadius: pill.height / 2).fill()
        a.draw(at: NSPoint(x: pill.minX + 8 * s, y: pill.minY + 2.5 * s))
    }

    private var ringRect: NSRect {
        let d = 50 * scale
        return NSRect(x: header.minX + 2, y: header.midY - d / 2, width: d, height: d)
    }

    private func drawHeader(_ t: Theme, _ ctx: CGContext) {
        let s = scale, r = ringRect, w = 5.5 * s
        let all = list.total > 0 && list.done == list.total
        let c = NSPoint(x: r.midX, y: r.midY), radius = r.width / 2 - w / 2
        let track = NSBezierPath(ovalIn: r.insetBy(dx: w / 2, dy: w / 2))
        track.lineWidth = w
        t.foreground.withAlphaComponent(0.1).setStroke()
        track.stroke()
        if ring > 0.001 {
            // From the top, clockwise, in short arcs so the colour can run along it.
            let n = max(2, Int(ring * 72))
            let a = Self.mix(t.string, t.key, 0.45), z = t.string.resolvedSRGB
            for k in 0..<n {
                let p = NSBezierPath()
                let from = -90 + 360 * ring * CGFloat(k) / CGFloat(n), to = -90 + 360 * ring * CGFloat(k + 1) / CGFloat(n)
                p.appendArc(withCenter: c, radius: radius, startAngle: from, endAngle: to + (k < n - 1 ? 0.8 : 0))
                p.lineWidth = w
                p.lineCapStyle = (k == 0 || k == n - 1) && ring < 0.999 ? .round : .butt
                (a.blended(withFraction: CGFloat(k + 1) / CGFloat(n), of: z) ?? z).setStroke()
                p.stroke()
            }
        }
        if all {
            drawTick(r.insetBy(dx: 7 * s, dy: 7 * s), 1, t.string)
        } else {
            let p = NSAttributedString(string: "\(Int((fraction * 100).rounded(.down)))%", attributes: [
                .font: NSFont.rounded(12 * s, .bold), .foregroundColor: t.foreground.withAlphaComponent(list.total == 0 ? 0.35 : 0.85)])
            let z = p.size()
            p.draw(at: NSPoint(x: c.x - z.width / 2, y: c.y - z.height / 2))
        }
        let left = list.total - list.done
        let title = list.total == 0 ? "Nothing to do yet" : all ? "All done" : summary
        let sub = list.total == 0 ? "Add the first item below"
            : all ? "\(list.total.formatted()) of \(list.total.formatted()). OK, nice!" : "\(left.formatted()) to go"
        let a = NSAttributedString(string: title, attributes: [.font: NSFont.rounded(22 * s, .bold), .foregroundColor: t.foreground])
        let b = NSAttributedString(string: sub, attributes: [.font: NSFont.systemFont(ofSize: 12.5 * s), .foregroundColor: t.foreground.withAlphaComponent(0.58)])
        let x = r.maxX + 16 * s, h = a.size().height + b.size().height
        a.draw(at: NSPoint(x: x, y: header.midY - h / 2))
        b.draw(at: NSPoint(x: x, y: header.midY - h / 2 + a.size().height))
    }

    private func drawAdd(_ t: Theme) {
        let s = scale, hot = hover?.part == .add
        if hot {
            t.foreground.withAlphaComponent(0.045).setFill()
            NSBezierPath(roundedRect: addRow, xRadius: 10 * s, yRadius: 10 * s).fill()
        }
        let d = (19 * s).rounded()
        let b = NSRect(x: addRow.minX + 14 * s, y: (addRow.midY - d / 2).rounded(), width: d, height: d)
        let color = hot ? t.string : t.foreground.withAlphaComponent(0.5)
        let p = NSBezierPath(roundedRect: b.insetBy(dx: 0.8, dy: 0.8), xRadius: 6 * s, yRadius: 6 * s)
        p.lineWidth = 1.3 * s
        p.setLineDash([3 * s, 2.6 * s], count: 2, phase: 0)
        color.withAlphaComponent(hot ? 0.9 : 0.35).setStroke()
        p.stroke()
        stroke([NSPoint(x: -0.2, y: 0), NSPoint(x: 0.2, y: 0)], in: b, color, 1.6 * s)
        stroke([NSPoint(x: 0, y: -0.2), NSPoint(x: 0, y: 0.2)], in: b, color, 1.6 * s)
        let a = NSAttributedString(string: "Add item", attributes: [.font: NSFont.systemFont(ofSize: 14 * s), .foregroundColor: color])
        a.draw(at: NSPoint(x: b.maxX + 11 * s, y: addRow.midY - a.size().height / 2))
    }

    // MARK: Motion

    private static let flip: CFTimeInterval = 0.32
    /// When each line's box was last clicked.
    private var flips: [Int: CFTimeInterval] = [:]
    /// The ring as drawn; it runs after the real fraction.
    private var ring: CGFloat = 0
    private var fraction: CGFloat { list.total == 0 ? 0 : CGFloat(list.done) / CGFloat(list.total) }
    private var link: CADisplayLink?

    private struct Spark {
        var born: CFTimeInterval, life: CFTimeInterval
        var from: NSPoint, speed: CGVector
        var gravity: CGFloat, size: CGFloat, color: Int, spin: CGFloat
    }
    private var sparks: [Spark] = []

    /// 0 unchecked … 1 checked, on the way between them just after a click.
    private func progress(_ i: Int, checked: Bool) -> CGFloat {
        guard let f = flips[i] else { return checked ? 1 : 0 }
        let x = CGFloat(min(1, max(0, (CACurrentMediaTime() - f) / Self.flip)))
        let e = 1 - pow(1 - x, 3)
        return checked ? e : 1 - e
    }

    private func animateRing() {
        if window?.isVisible != true || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { ring = fraction; return }
        if abs(ring - fraction) > 0.0005 { startAnimating() }
    }

    private func burst(from b: NSRect) {
        let now = CACurrentMediaTime(), s = scale
        for k in 0..<10 {
            let a = CGFloat(k) / 10 * 2 * .pi + .random(in: -0.2...0.2), v = CGFloat.random(in: 55...95) * s
            sparks.append(Spark(born: now, life: .random(in: 0.35...0.5), from: NSPoint(x: b.midX + cos(a) * 9 * s, y: b.midY + sin(a) * 9 * s),
                                speed: CGVector(dx: cos(a) * v, dy: sin(a) * v), gravity: 0, size: .random(in: 2.2...3.6) * s, color: k, spin: 0))
        }
    }

    /// Everything's done.
    private func confetti() {
        let now = CACurrentMediaTime(), s = scale, r = ringRect
        for k in 0..<90 {
            let a = CGFloat.random(in: -2.7 ... -0.35), v = CGFloat.random(in: 160...520) * s
            sparks.append(Spark(born: now + .random(in: 0...0.12), life: .random(in: 1.1...1.9), from: NSPoint(x: r.midX, y: r.midY),
                                speed: CGVector(dx: cos(a) * v + 60 * s, dy: sin(a) * v), gravity: 620 * s, size: .random(in: 4...7.5) * s, color: k,
                                spin: .random(in: -9...9)))
        }
    }

    private func drawSparks(_ t: Theme, _ ctx: CGContext) {
        guard !sparks.isEmpty else { return }
        let now = CACurrentMediaTime(), colors = [t.string, t.number, t.key, t.literal]
        for p in sparks {
            let age = now - p.born
            guard age > 0, age < p.life else { continue }
            let a = CGFloat(age), f = CGFloat(age / p.life)
            let drag = (1 - exp(-2.2 * a)) / 2.2
            let at = NSPoint(x: p.from.x + p.speed.dx * drag, y: p.from.y + p.speed.dy * drag + p.gravity * a * a / 2)
            colors[p.color % colors.count].withAlphaComponent(1 - f * f).setFill()
            ctx.saveGState()
            ctx.translateBy(x: at.x, y: at.y)
            if p.spin == 0 {
                let d = p.size * (1 - f * 0.6)
                NSBezierPath(ovalIn: NSRect(x: -d / 2, y: -d / 2, width: d, height: d)).fill()
            } else {   // a scrap of paper, turning over as it falls
                ctx.rotate(by: p.spin * a)
                ctx.scaleBy(x: 1, y: cos(p.spin * a * 1.7))
                NSBezierPath(roundedRect: NSRect(x: -p.size / 2, y: -p.size / 3.2, width: p.size, height: p.size / 1.6), xRadius: 1, yRadius: 1).fill()
            }
            ctx.restoreGState()
        }
    }

    private func startAnimating() {
        guard link == nil else { return }
        let l = displayLink(target: self, selector: #selector(tick))
        l.add(to: .main, forMode: .common)
        link = l
    }

    @objc private func tick() {
        let now = CACurrentMediaTime()
        flips = flips.filter { now - $0.value < Self.flip }
        sparks.removeAll { now - $0.born > $0.life }
        ring += (fraction - ring) * 0.16
        if abs(ring - fraction) < 0.002 { ring = fraction }
        needsDisplay = true
        if flips.isEmpty, sparks.isEmpty, ring == fraction { link?.invalidate(); link = nil }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { link?.invalidate(); link = nil }
    }

    // MARK: Mouse

    private enum Part { case box, text, delete, row, add }
    private var hover: (line: Int, part: Part)?
    private var pressed: Int?
    private var area: NSTrackingArea?

    private func deleteRect(_ r: Row) -> NSRect {
        let d = 22 * scale
        return NSRect(x: r.frame.maxX - d - 9 * scale, y: r.box.midY - d / 2, width: d, height: d)
    }

    private func hit(_ p: NSPoint) -> (line: Int, part: Part)? {
        if addRow.contains(p) { return (-1, .add) }
        guard let r = rows.first(where: { $0.frame.contains(p) }) else { return nil }
        let l = list.lines[r.line]
        if l.isItem {
            if p.x < r.text.minX - 3 { return (r.line, p.x > r.box.minX - 9 * scale ? .box : .row) }
            if deleteRect(r).insetBy(dx: -3, dy: -3).contains(p) { return (r.line, .delete) }
        }
        return (r.line, l.isEditable ? .text : .row)
    }

    private func link(at p: NSPoint, line: Int) -> URL? {
        guard editing != line, let r = rows.first(where: { $0.line == line }) else { return nil }
        let s = display(line), lm = lay(s, width: r.text.width)
        let q = NSPoint(x: p.x - r.text.minX, y: p.y - r.text.minY)
        guard s.length > 0 else { return nil }
        let g = lm.glyphIndex(for: q, in: Self.container)
        guard lm.boundingRect(forGlyphRange: NSRange(location: g, length: 1), in: Self.container).contains(q) else { return nil }
        guard let u = s.attribute(Self.linkKey, at: lm.characterIndexForGlyph(at: g), effectiveRange: nil) as? URL,
              ["http", "https", "mailto"].contains(u.scheme?.lowercased() ?? "") else { return nil }
        return u
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let a = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(a)
        area = a
    }

    private func track(_ event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let h = visibleRect.contains(p) ? hit(p) : nil
        if h?.line != hover?.line || h?.part != hover?.part { hover = h; needsDisplay = true }
        switch h?.part {
        case .box, .delete, .add: NSCursor.pointingHand.set()
        case .text: (link(at: p, line: h!.line) != nil ? NSCursor.pointingHand : .iBeam).set()
        default: NSCursor.arrow.set()
        }
    }

    override func mouseMoved(with event: NSEvent) { track(event) }
    override func mouseEntered(with event: NSEvent) { track(event) }
    override func mouseExited(with event: NSEvent) { if hover != nil { hover = nil; needsDisplay = true } }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        hover = hit(p)
        needsDisplay = true
        guard let h = hover else {
            stopEditing()
            selected = nil
            focus()
            return
        }
        switch h.part {
        case .box: pressed = h.line
        case .add, .delete, .row: break   // on the way up
        case .text:
            if let u = link(at: p, line: h.line) { NSWorkspace.shared.open(u); return }
            edit(line: h.line, caret: .max)
            editor.mouseDown(with: event)   // places the cursor, and selects as it's dragged
        }
    }

    override func mouseDragged(with event: NSEvent) { track(event) }

    override func mouseUp(with event: NSEvent) {
        let down = pressed
        pressed = nil
        guard let h = hit(convert(event.locationInWindow, from: nil)), h.part == hover?.part else { needsDisplay = true; return }
        switch h.part {
        case .box: if down == h.line { toggle(h.line) }
        case .delete: remove(h.line)
        case .add: addItem(nil)
        default: break
        }
        needsDisplay = true
    }

    // MARK: Accessibility

    private final class AXItem: NSAccessibilityElement {
        var press: (() -> Void)?
        override func accessibilityPerformPress() -> Bool { press?(); return press != nil }
    }

    override func accessibilityChildren() -> [Any]? {
        var out: [Any] = []
        func add(_ role: NSAccessibility.Role, _ label: String, _ frame: NSRect, _ press: (() -> Void)? = nil) -> AXItem {
            let e = AXItem()
            e.setAccessibilityRole(role)
            e.setAccessibilityLabel(label)
            e.setAccessibilityParent(self)
            e.setAccessibilityFrameInParentSpace(frame)
            e.press = press
            out.append(e)
            return e
        }
        _ = add(.staticText, summary, header)
        for r in rows {
            let l = list.lines[r.line], i = r.line
            switch l.kind {
            case .item: add(.checkBox, display(i).string, r.frame) { [weak self] in self?.toggle(i) }.setAccessibilityValue(l.isChecked ? 1 : 0)
            case .heading, .note: _ = add(.staticText, display(i).string, r.frame)
            default: break
            }
        }
        _ = add(.button, "Add item", addRow) { [weak self] in self?.addItem(nil) }
        if editing != nil { out.append(editor) }
        return out
    }

    // MARK: For tests

    func boxCenter(line i: Int) -> NSPoint? { rows.first { $0.line == i && $0.box.width > 0 }.map { NSPoint(x: $0.box.midX, y: $0.box.midY) } }
    func deleteCenter(line i: Int) -> NSPoint? { rows.first { $0.line == i }.map { let d = deleteRect($0); return NSPoint(x: d.midX, y: d.midY) } }
    var editorView: NSTextView { editor }
}

/// The text of the line being edited, exactly where the checklist draws it.
final class ChecklistEditor: NSTextView {
    private weak var owner: ChecklistView?

    static func make(owner: ChecklistView) -> ChecklistEditor {
        let storage = NSTextStorage(), layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: NSSize(width: 100, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        container.widthTracksTextView = true
        layout.addTextContainer(container)
        let e = ChecklistEditor(frame: NSRect(x: 0, y: 0, width: 100, height: 20), textContainer: container)
        e.owner = owner
        e.textContainerInset = .zero
        e.minSize = .zero
        e.isVerticallyResizable = false
        e.isHorizontallyResizable = false
        e.drawsBackground = false
        e.isRichText = false
        e.importsGraphics = false
        e.allowsUndo = false   // the document's text keeps the undo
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
        e.setAccessibilityLabel("Item text")
        return e
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok { owner?.editorResigned() }
        return ok
    }

    // Files dropped on it go to the window, which opens them.
    override func updateDragTypeRegistration() { unregisterDraggedTypes() }

    @objc func undo(_ sender: Any?) { owner?.undo(sender) }
    @objc func redo(_ sender: Any?) { owner?.redo(sender) }

    override func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(undo(_:)) || item.action == #selector(redo(_:)) { return owner?.validateMenuItem(item) ?? false }
        return super.validateMenuItem(item)
    }

    /// Where the cursor is drawn for a character index.
    func caretRect(at i: Int) -> NSRect {
        guard let lm = layoutManager, let tc = textContainer else { return .zero }
        lm.ensureLayout(for: tc)
        let n = (string as NSString).length
        guard n > 0 else { return NSRect(x: 0, y: 0, width: 1, height: bounds.height) }
        let g = lm.glyphIndexForCharacter(at: min(i, n - 1))
        let line = lm.lineFragmentRect(forGlyphAt: g, effectiveRange: nil)
        let x = i < n ? lm.location(forGlyphAt: g).x : lm.boundingRect(forGlyphRange: NSRange(location: g, length: 1), in: tc).maxX
        return NSRect(x: line.minX + x, y: line.minY, width: 1, height: line.height)
    }
}

private extension NSFont {
    static func rounded(_ size: CGFloat, _ weight: NSFont.Weight) -> NSFont {
        let f = NSFont.systemFont(ofSize: size, weight: weight)
        return f.fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: size) } ?? f
    }
}
