import AppKit

/// Files dropped on a document window open (in tabs, as File › Open would); folders show in the
/// sidebar; with ⌥ held, a dropped file is compared with the current one instead.
enum FileDrop {
    static func urls(_ pb: NSPasteboard) -> [URL] {
        (pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }

    static func hasFiles(_ pb: NSPasteboard) -> Bool {
        pb.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
    }

    /// For tests: the last files handed to File › Open by a drop.
    static var lastOpened: [URL] = []

    static func handle(_ urls: [URL], in window: NSWindow?, compare: Bool) -> Bool {
        guard !urls.isEmpty else { return false }
        let wc = window?.windowController as? DocWindowController
        if compare, let wc, let u = urls.first, !isFolder(u) {
            wc.compare(with: u)
            return true
        }
        var files: [URL] = []
        for u in urls {
            if isFolder(u) {
                wc?.showFolderInSidebar(u)
            } else {
                files.append(u)
            }
        }
        lastOpened = files
        files.forEach(open)
        return true
    }

    /// The self-test sets this: it runs the bare executable, which has no document types, so a
    /// real open would only put up a "cannot open files in the JSON format" alert. Also keeps
    /// expected errors (like a refused rename) from showing alerts during the test.
    static var dryRun = false

    /// File › Open for one file, with any error shown.
    static func open(_ u: URL) {
        guard !dryRun else { return }
        NSDocumentController.shared.openDocument(withContentsOf: u, display: true) { _, _, error in
            if let error, (error as NSError).code != NSUserCancelledError { NSApp.presentError(error) }
        }
    }

    static func isFolder(_ u: URL) -> Bool {
        let v = try? u.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
        return v?.isDirectory == true && v?.isPackage != true
    }
}

/// The window's content: catches file drops anywhere not handled by a subview.
final class DropView: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
    }
    required init?(coder: NSCoder) { fatalError() }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        FileDrop.hasFiles(sender.draggingPasteboard) ? .copy : []
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        FileDrop.handle(FileDrop.urls(sender.draggingPasteboard), in: window, compare: NSEvent.modifierFlags.contains(.option))
    }
}

/// The Text mode editor: dropped files open rather than having their paths typed in. Dropped
/// text still inserts as usual.
final class DropTextView: NSTextView {
    /// AppKit draws text well beyond what's in view, to scroll into. Half a screen each way is
    /// plenty; the rest is memory every open tab would hold on to (some 30 MB in a large window).
    override func prepareContent(in rect: NSRect) {
        let v = visibleRect
        super.prepareContent(in: v.isEmpty ? rect : rect.intersection(v.insetBy(dx: 0, dy: -v.height / 2)))
    }

    private func isFileDrag(_ s: NSDraggingInfo) -> Bool { FileDrop.hasFiles(s.draggingPasteboard) }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        isFileDrag(sender) ? .copy : super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        isFileDrag(sender) ? .copy : super.draggingUpdated(sender)
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        isFileDrag(sender) ? true : super.prepareForDragOperation(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard isFileDrag(sender) else { return super.performDragOperation(sender) }
        return FileDrop.handle(FileDrop.urls(sender.draggingPasteboard), in: window, compare: NSEvent.modifierFlags.contains(.option))
    }

    override func concludeDragOperation(_ sender: NSDraggingInfo?) {
        if let s = sender, isFileDrag(s) { return }
        super.concludeDragOperation(sender)
    }

    // MARK: Current line

    /// The line holding the cursor gets the same band as the selected row in Tree mode (all of its
    /// rows when it wraps). Worked out when drawn and cached until the cursor, text or width changes.
    private var lineCache: (location: Int, rect: NSRect)?
    private var shownLineRect: NSRect?

    /// The band for the current line, in view coordinates (nil without a layout manager).
    var currentLineRect: NSRect? {
        guard let lm = layoutManager, textContainer != nil else { return nil }
        let loc = selectedRange().location
        if let c = lineCache, c.location == loc { return c.rect }
        let s = string as NSString
        var r: NSRect
        if s.length == 0 || (loc >= s.length && s.character(at: s.length - 1) == 0x0A) {
            r = lm.extraLineFragmentRect   // the empty last line
            if r.height == 0 { r = NSRect(x: 0, y: 0, width: 1, height: (font.map { lm.defaultLineHeight(for: $0) } ?? 16)) }
        } else {
            let para = s.lineRange(for: NSRange(location: min(loc, s.length - 1), length: 0))
            let glyphs = lm.glyphRange(forCharacterRange: para, actualCharacterRange: nil)
            guard glyphs.length > 0 else { return nil }
            r = lm.lineFragmentRect(forGlyphAt: glyphs.location, effectiveRange: nil)
                .union(lm.lineFragmentRect(forGlyphAt: NSMaxRange(glyphs) - 1, effectiveRange: nil))
        }
        r.origin.y += textContainerOrigin.y
        r.origin.x = 0
        r.size.width = max(bounds.width, r.maxX)
        lineCache = (loc, r)
        return r
    }

    private func refreshCurrentLine() {
        lineCache = nil
        if let old = shownLineRect { setNeedsDisplay(old) }
        if let new = currentLineRect, new != shownLineRect { setNeedsDisplay(new) }
    }

    weak var folding: TextFolding?

    // MARK: Tab

    /// What Tab inserts here: the document's own indentation. Nil types a tab, as AppKit does.
    var indentation: (() -> Indentation)?

    override func insertTab(_ sender: Any?) {
        guard let unit = indentation?(), isEditable else { return super.insertTab(sender) }
        let e = unit.tab(in: string as NSString, selection: selectedRange())
        if e.range == selectedRange() && !(e.text as NSString).contains("\n") {
            insertText(e.text, replacementRange: e.range)   // typed, so it joins the typing's undo
        } else {
            apply(e, name: "Indent")
        }
    }

    override func insertBacktab(_ sender: Any?) {
        guard let unit = indentation?(), isEditable else { return super.insertBacktab(sender) }
        if let e = unit.untab(in: string as NSString, selection: selectedRange()) { apply(e, name: "Outdent") } else { NSSound.beep() }
    }

    private func apply(_ e: Indentation.Edit, name: String) {
        guard shouldChangeText(in: e.range, replacementString: e.text) else { return }
        replaceCharacters(in: e.range, with: e.text)
        didChangeText()
        undoManager?.setActionName(name)
        setSelectedRange(e.selection)
        scrollRangeToVisible(e.selection)
    }

    /// Can rewrite pasted text (a new document pretty-prints minified JSON); nil pastes as is.
    var pasteFilter: ((String) -> String?)?

    override func paste(_ sender: Any?) {
        if !pasteFiltered() { super.paste(sender) }
    }

    override func pasteAsPlainText(_ sender: Any?) {
        if !pasteFiltered() { super.pasteAsPlainText(sender) }
    }

    /// Pastes the filtered text as one undoable Paste, if the filter changed it.
    private func pasteFiltered() -> Bool {
        guard let text = NSPasteboard.general.string(forType: .string), let new = pasteFilter?(text) else { return false }
        let r = selectedRange()
        guard shouldChangeText(in: r, replacementString: new) else { return true }
        replaceCharacters(in: r, with: new)
        didChangeText()
        undoManager?.setActionName("Paste")
        setSelectedRange(NSRange(location: r.location + (new as NSString).length, length: 0))
        scrollRangeToVisible(selectedRange())
        return true
    }

    override func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool) {
        var ranges = ranges
        // A cursor can't sit inside folded text: step over the fold in the direction it moved.
        if ranges.count == 1, let f = folding, case let r = ranges[0].rangeValue, r.length == 0, let h = f.hiddenRange(containing: r.location) {
            let from = selectedRange().location
            ranges = [NSValue(range: NSRange(location: r.location >= from && from >= h.location ? NSMaxRange(h) : h.location, length: 0))]
        }
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
        refreshCurrentLine()
    }

    // An edit on a line with a folded block opens the block first, then goes in as usual.
    override func shouldChangeText(in affectedCharRange: NSRange, replacementString: String?) -> Bool {
        if affectedCharRange.location != NSNotFound { folding?.unfoldLines(touching: affectedCharRange) }
        return super.shouldChangeText(in: affectedCharRange, replacementString: replacementString)
    }

    override func shouldChangeText(inRanges affectedRanges: [NSValue], replacementStrings: [String]?) -> Bool {
        for v in affectedRanges where v.rangeValue.location != NSNotFound { folding?.unfoldLines(touching: v.rangeValue) }
        return super.shouldChangeText(inRanges: affectedRanges, replacementStrings: replacementStrings)
    }

    /// ⌘-click: open the link at a character (true if there was one).
    var linkClick: ((Int) -> Bool)?
    /// Whether a character is part of a link (for the pointing-hand cursor while ⌘ is down).
    var isLink: ((Int) -> Bool)?

    private func characterIndex(at p: NSPoint) -> Int? {
        guard let lm = layoutManager, let tc = textContainer, lm.numberOfGlyphs > 0 else { return nil }
        let o = textContainerOrigin
        let q = NSPoint(x: p.x - o.x, y: p.y - o.y)
        var frac: CGFloat = 0
        let g = lm.glyphIndex(for: q, in: tc, fractionOfDistanceThroughGlyph: &frac)
        guard lm.boundingRect(forGlyphRange: NSRange(location: g, length: 1), in: tc).insetBy(dx: -1, dy: 0).contains(q) else { return nil }
        return lm.characterIndexForGlyph(at: g)
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if let f = folding, let r = f.placeholder(at: p) {   // click a ⋯ to unfold it
            f.unfold(r)
            setSelectedRange(NSRange(location: r.location, length: 0))
            return
        }
        if event.modifierFlags.contains(.command), event.clickCount == 1, let c = characterIndex(at: p), linkClick?(c) == true { return }
        super.mouseDown(with: event)
    }

    override func mouseMoved(with event: NSEvent) {
        if event.modifierFlags.contains(.command), let c = characterIndex(at: convert(event.locationInWindow, from: nil)), isLink?(c) == true {
            NSCursor.pointingHand.set()
            return
        }
        super.mouseMoved(with: event)
    }

    override func flagsChanged(with event: NSEvent) {
        super.flagsChanged(with: event)
        guard let w = window, isLink != nil else { return }
        let p = convert(w.mouseLocationOutsideOfEventStream, from: nil)
        guard visibleRect.contains(p) else { return }
        if event.modifierFlags.contains(.command), let c = characterIndex(at: p), isLink?(c) == true { NSCursor.pointingHand.set() } else { NSCursor.iBeam.set() }
    }

    override func didChangeText() {
        super.didChangeText()
        refreshCurrentLine()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        lineCache = nil
    }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if let r = shownLineRect { setNeedsDisplay(r) }
        return ok
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if let r = shownLineRect { setNeedsDisplay(r) }
        return ok
    }

    /// Redraws the band in its focused or unfocused colour (the window became or stopped being key).
    func focusChanged() { if let r = shownLineRect { setNeedsDisplay(r) } }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        defer {
            drawFindMatches(in: rect)
            folding?.drawPlaceholders(in: rect)
        }
        guard let r = currentLineRect else { shownLineRect = nil; return }
        shownLineRect = r
        guard r.intersects(rect) else { return }
        let focused = window?.isKeyWindow == true && window?.firstResponder === self
        RowRenderer.shared.theme.currentLineColor(focused: focused).setFill()
        r.intersection(rect).fill(using: .sourceOver)
    }

    // MARK: Search matches

    /// Every match of the search is tinted (under the text); the current one also gets an outline
    /// over the text, so it shows through the selection.
    private var findMatches: [NSRange] = []
    private var currentFindMatch: NSRange?

    func setFindMatches(_ all: [NSRange], current: NSRange?) {
        if all.isEmpty && findMatches.isEmpty && current == nil && currentFindMatch == nil { return }
        if all == findMatches && current == currentFindMatch { return }
        findMatches = all
        currentFindMatch = current
        needsDisplay = true
    }

    /// The rectangles (view coordinates) that a character range covers on screen.
    private func rects(for range: NSRange) -> [NSRect] {
        guard let lm = layoutManager, let tc = textContainer, NSMaxRange(range) <= (string as NSString).length else { return [] }
        if let f = folding, f.hiddenRange(containing: range.location) != nil { return [] }
        let o = textContainerOrigin
        let glyphs = lm.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        var out: [NSRect] = []
        lm.enumerateEnclosingRects(forGlyphRange: glyphs, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: tc) { r, _ in
            if r.width > 0 { out.append(r.offsetBy(dx: o.x, dy: o.y).insetBy(dx: -1.5, dy: 0)) }
        }
        return out
    }

    private func drawFindMatches(in rect: NSRect) {
        guard !findMatches.isEmpty, let lm = layoutManager, let tc = textContainer else { return }
        let o = textContainerOrigin
        let glyphs = lm.glyphRange(forBoundingRectWithoutAdditionalLayout: rect.offsetBy(dx: -o.x, dy: -o.y), in: tc)
        let chars = lm.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        // First match that could reach into the visible text.
        var lo = 0, hi = findMatches.count
        while lo < hi { let mid = (lo + hi) >> 1; if NSMaxRange(findMatches[mid]) < chars.location { lo = mid + 1 } else { hi = mid } }
        let t = RowRenderer.shared.theme
        let tint = t.number.withAlphaComponent(0.24), strong = t.number.withAlphaComponent(0.5)
        var i = lo, drawn = 0
        while i < findMatches.count && drawn < 4000 {
            let m = findMatches[i]
            if m.location > NSMaxRange(chars) { break }
            (m == currentFindMatch ? strong : tint).setFill()
            for r in rects(for: m) where r.intersects(rect) {
                NSBezierPath(roundedRect: r, xRadius: 3, yRadius: 3).fill()
            }
            i += 1; drawn += 1
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let m = currentFindMatch else { return }
        let t = RowRenderer.shared.theme
        for r in rects(for: m) where r.intersects(dirtyRect.insetBy(dx: -2, dy: -2)) {
            let p = NSBezierPath(roundedRect: r.insetBy(dx: -0.5, dy: 0.5), xRadius: 3.5, yRadius: 3.5)
            p.lineWidth = 1.5
            t.number.setStroke()
            p.stroke()
        }
    }
}
