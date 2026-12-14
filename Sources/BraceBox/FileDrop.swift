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

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if let f = folding, let r = f.placeholder(at: p) {   // click a ⋯ to unfold it
            f.unfold(r)
            setSelectedRange(NSRange(location: r.location, length: 0))
            return
        }
        super.mouseDown(with: event)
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
        defer { folding?.drawPlaceholders(in: rect) }
        guard let r = currentLineRect else { shownLineRect = nil; return }
        shownLineRect = r
        guard r.intersects(rect) else { return }
        let focused = window?.isKeyWindow == true && window?.firstResponder === self
        RowRenderer.shared.theme.currentLineColor(focused: focused).setFill()
        r.intersection(rect).fill(using: .sourceOver)
    }
}
