import AppKit

/// Where text can fold: `{…}`/`[…]` in JSON and code, indented blocks in YAML and Python, elements
/// in XML and HTML. A region is the hidden part, `start..<end`: for `{` it starts just after the
/// brace and ends at the matching `}` (shown as `{⋯}`), for an indented block it runs from the end
/// of the header line to the end of the block's last line (`key:⋯`). Only regions that span lines
/// count.
enum FoldScanner {
    enum Kind: Equatable { case brackets(comments: Bool, singleQuotes: Bool, lineComments: Bool), indent(yaml: Bool), tags(html: Bool) }

    static func kind(syntax: Syntax?, json: Bool) -> Kind? {
        switch syntax {
        case nil: return json ? .brackets(comments: false, singleQuotes: false, lineComments: false) : nil
        case .javascript, .typescript: return .brackets(comments: true, singleQuotes: true, lineComments: true)
        case .css: return .brackets(comments: true, singleQuotes: true, lineComments: false)
        case .yaml: return .indent(yaml: true)
        case .python: return .indent(yaml: false)
        case .xml, .svg, .dash, .ttml, .vast, .vmap: return .tags(html: false)
        case .html: return .tags(html: true)
        default: return nil
        }
    }

    struct Regions {
        var start: [Int] = []
        var end: [Int] = []
        var count: Int { start.count }
    }

    static func regions(_ ns: NSString, kind: Kind) -> Regions {
        let n = ns.length
        var buf = [unichar](repeating: 0, count: n)
        ns.getCharacters(&buf, range: NSRange(location: 0, length: n))
        var newlines: [Int] = []
        newlines.reserveCapacity(n / 24)
        for i in 0..<n where buf[i] == 10 { newlines.append(i) }
        var pairs: [(Int, Int)] = []
        buf.withUnsafeBufferPointer { b in
            switch kind {
            case .brackets(let comments, let single, let line): brackets(b, &pairs, comments: comments, singleQuotes: single, lineComments: line)
            case .indent(let yaml): indent(b, &pairs, yaml: yaml)
            case .tags(let html): tags(b, &pairs, html: html)
            }
        }
        // Keep regions that cross a line break (binary search in the line breaks).
        func spansLines(_ s: Int, _ e: Int) -> Bool {
            var lo = 0, hi = newlines.count
            while lo < hi { let m = (lo + hi) >> 1; if newlines[m] < s { lo = m + 1 } else { hi = m } }
            return lo < newlines.count && newlines[lo] < e
        }
        pairs = pairs.filter { $0.1 > $0.0 && spansLines($0.0, $0.1) }
        pairs.sort { $0.0 != $1.0 ? $0.0 < $1.0 : $0.1 > $1.1 }
        var r = Regions()
        r.start.reserveCapacity(pairs.count); r.end.reserveCapacity(pairs.count)
        for p in pairs { r.start.append(p.0); r.end.append(p.1) }
        return r
    }

    private static func brackets(_ b: UnsafeBufferPointer<unichar>, _ out: inout [(Int, Int)], comments: Bool, singleQuotes: Bool, lineComments: Bool) {
        let n = b.count
        var stack: [(pos: Int, ch: unichar)] = []
        var i = 0
        while i < n {
            let c = b[i]
            switch c {
            case 0x22, 0x27, 0x60:   // strings
                if c == 0x27 && !singleQuotes || c == 0x60 && !comments { i += 1; continue }
                i += 1
                while i < n && b[i] != c {
                    if b[i] == 0x5C { i += 2; continue }
                    if b[i] == 10 && c != 0x60 { break }
                    i += 1
                }
                i += 1
            case 0x2F where comments && i + 1 < n && b[i + 1] == 0x2A:
                i += 2
                while i + 1 < n && !(b[i] == 0x2A && b[i + 1] == 0x2F) { i += 1 }
                i += 2
            case 0x2F where lineComments && i + 1 < n && b[i + 1] == 0x2F:
                while i < n && b[i] != 10 { i += 1 }
            case 0x7B, 0x5B, 0x28:
                stack.append((i, c)); i += 1
            case 0x7D, 0x5D, 0x29:
                let want: unichar = c == 0x7D ? 0x7B : c == 0x5D ? 0x5B : 0x28
                if let k = stack.lastIndex(where: { $0.ch == want }) {
                    if c != 0x29 { out.append((stack[k].pos + 1, i)) }
                    stack.removeSubrange(k...)
                }
                i += 1
            default:
                i += 1
            }
        }
    }

    /// Indentation blocks: a line followed by more-indented lines folds them. In YAML a `- ` item
    /// counts as one level deeper than its dash, so lists under a key at the same indent fold too.
    private static func indent(_ b: UnsafeBufferPointer<unichar>, _ out: inout [(Int, Int)], yaml: Bool) {
        let n = b.count
        var stack: [(indent: Int, contentEnd: Int)] = []
        var lastEnd = -1   // content end (its line break) of the previous content line
        var i = 0
        while i < n {
            var e = i
            while e < n && b[e] != 10 { e += 1 }
            var k = i, ind = 0
            while k < e && (b[k] == 0x20 || b[k] == 0x09) { ind += b[k] == 0x09 ? 4 : 1; k += 1 }
            var end = e
            if end > i && b[end - 1] == 13 { end -= 1 }
            let blank = k >= end || b[k] == 0x23
            if !blank {
                if yaml && b[k] == 0x2D && (k + 1 >= end || b[k + 1] == 0x20) { ind += 1 }
                while let top = stack.last, top.indent >= ind {
                    stack.removeLast()
                    if lastEnd > top.contentEnd { out.append((top.contentEnd, lastEnd)) }
                }
                stack.append((ind, end))
                lastEnd = end
            }
            i = e + 1
        }
        while let top = stack.popLast() { if lastEnd > top.contentEnd { out.append((top.contentEnd, lastEnd)) } }
    }

    static let voidElements: Set<String> = ["area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "param", "source", "track", "wbr"]

    private static func tags(_ b: UnsafeBufferPointer<unichar>, _ out: inout [(Int, Int)], html: Bool) {
        let n = b.count
        var stack: [(name: String, contentStart: Int)] = []
        func has(_ s: String, _ at: Int) -> Bool {
            var k = at
            for u in s.utf16 { guard k < n, b[k] == u else { return false }; k += 1 }
            return true
        }
        func skip(past s: String, from: Int) -> Int {
            var k = from
            let f = s.utf16.first!
            while k < n { if b[k] == f && has(s, k) { return k + s.utf16.count }; k += 1 }
            return n
        }
        func isName(_ c: unichar) -> Bool {
            (c >= 0x61 && c <= 0x7A) || (c >= 0x41 && c <= 0x5A) || (c >= 0x30 && c <= 0x39) || c == 0x2D || c == 0x5F || c == 0x3A || c == 0x2E || c > 0x7F
        }
        var i = 0
        while i < n {
            guard b[i] == 0x3C else { i += 1; continue }
            if has("<!--", i) { i = skip(past: "-->", from: i + 4); continue }
            if has("<![CDATA[", i) { i = skip(past: "]]>", from: i + 9); continue }
            if i + 1 < n && (b[i + 1] == 0x3F || b[i + 1] == 0x21) { i = skip(past: ">", from: i + 2); continue }
            let closing = i + 1 < n && b[i + 1] == 0x2F
            var k = i + (closing ? 2 : 1)
            let ns = k
            while k < n && isName(b[k]) { k += 1 }
            guard k > ns else { i += 1; continue }
            var name = String(utf16CodeUnits: Array(b[ns..<k]), count: k - ns)
            if html { name = name.lowercased() }
            // To the end of the tag, past quoted attribute values.
            var q: unichar = 0
            while k < n {
                let c = b[k]
                if q != 0 { if c == q { q = 0 } } else if c == 0x22 || c == 0x27 { q = c } else if c == 0x3E { break }
                k += 1
            }
            let selfClosing = k > 0 && k < n && b[k - 1] == 0x2F
            let tagEnd = min(k + 1, n)
            if closing {
                if let m = stack.lastIndex(where: { $0.name == name }) {
                    out.append((stack[m].contentStart, i))
                    stack.removeSubrange(m...)
                }
                i = tagEnd
                continue
            }
            if selfClosing || (html && voidElements.contains(name)) { i = tagEnd; continue }
            stack.append((name, tagEnd))
            i = tagEnd
            if html && (name == "script" || name == "style") {   // raw text up to the closing tag
                var c = i
                while c < n && !(b[c] == 0x3C && c + 1 < n && b[c + 1] == 0x2F && String(utf16CodeUnits: Array(b[(c + 2)..<min(c + 2 + name.utf16.count, n)]), count: min(name.utf16.count, n - c - 2)).lowercased() == name) { c += 1 }
                i = c
            }
        }
    }
}

/// Folding for the text editor (TextKit 1). Folded text keeps its place in the text storage, so
/// selecting, copying, cutting and deleting across a fold work on the full text; only its layout
/// changes, at a cost that doesn't grow with the fold's size:
/// - the header line keeps its line break (so it ends as usual); a `⋯` pill is drawn after it;
/// - hidden text after that break gets null glyphs in bulk (`FoldGlyphGenerator`: no font lookups),
///   and one empty line fragment for all of it (`FoldTypesetter`: no typesetting);
/// - the closing line (`},`) is moved up beside the header, after the pill (a delegate call), and
///   `FoldLayoutManager` makes clicks on it land there.
final class TextFolding: NSObject, NSLayoutManagerDelegate {
    weak var textView: NSTextView?
    /// Called after folds or regions change (the ruler redraws its chevrons).
    var onChange: (() -> Void)?

    var kind: FoldScanner.Kind? { didSet { if kind != oldValue { rescan(now: true) } } }
    private(set) var regions = FoldScanner.Regions()
    /// Folded ranges, sorted by location; nested folds stay listed inside their parent.
    private(set) var folded: [NSRange] = []
    /// The outermost folded ranges, sorted and disjoint: what's actually hidden.
    private(set) var hidden: [NSRange] = []
    /// For each hidden range, its first line break (the end of the header line), or -1.
    private(set) var breaks: [Int] = []
    private var scanWork: DispatchWorkItem?
    private var version = 0

    static let placeholderColumns: CGFloat = 3

    var placeholderWidth: CGFloat { RowRenderer.shared.charWidth * Self.placeholderColumns }

    // MARK: Regions

    /// True while a scan for regions is still to come (big text is scanned in the background).
    private(set) var scanPending = false

    /// Finishes a pending scan now (Collapse All, Fold: the user is waiting for the regions).
    func ensureRegions() {
        if scanPending { rescan(now: true) }
    }

    /// Re-finds the fold regions, soon (after typing pauses) or at once.
    func rescan(now: Bool = false) {
        scanPending = false
        scanWork?.cancel()
        version += 1
        guard let kind, let tv = textView else {
            regions = FoldScanner.Regions()
            if !folded.isEmpty { unfoldAll() }
            onChange?()
            return
        }
        let v = version
        let text = tv.string as NSString
        if now {
            regions = FoldScanner.regions(text, kind: kind)
            onChange?()
            return
        }
        let snapshot = text.copy() as! NSString
        scanPending = true
        let work = DispatchWorkItem { [weak self] in
            let r = FoldScanner.regions(snapshot, kind: kind)
            DispatchQueue.main.async {
                guard let self, self.version == v else { return }
                self.scanPending = false
                self.regions = r
                self.onChange?()
            }
        }
        scanWork = work
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    /// The first region whose header (the character before it) is on the line `lineStart..<lineEnd`.
    func region(onLine lineStart: Int, _ lineEnd: Int) -> Int? {
        let s = regions.start
        var lo = 0, hi = s.count
        while lo < hi { let m = (lo + hi) >> 1; if s[m] - 1 < lineStart { lo = m + 1 } else { hi = m } }
        return lo < s.count && s[lo] - 1 <= lineEnd ? lo : nil
    }

    func range(ofRegion k: Int) -> NSRange { NSRange(location: regions.start[k], length: regions.end[k] - regions.start[k]) }

    func isFolded(_ r: NSRange) -> Bool { indexOfFold(r) != nil }

    private func indexOfFold(_ r: NSRange) -> Int? {
        var lo = 0, hi = folded.count
        while lo < hi { let m = (lo + hi) >> 1; if folded[m].location < r.location { lo = m + 1 } else { hi = m } }
        var k = lo
        while k < folded.count && folded[k].location == r.location {
            if folded[k].length == r.length { return k }
            k += 1
        }
        return nil
    }

    /// The innermost region containing `loc` (for folding at the cursor).
    func innermostRegion(containing loc: Int) -> Int? {
        var best: Int?
        for k in 0..<regions.count {
            if regions.start[k] > loc { break }
            if regions.end[k] >= loc { best = k }
        }
        return best
    }

    // MARK: Folding

    func toggle(_ r: NSRange) { isFolded(r) ? unfold(r) : fold(r) }

    func fold(_ r: NSRange) {
        guard r.length > 0, !isFolded(r) else { return }
        var lo = 0, hi = folded.count
        while lo < hi { let m = (lo + hi) >> 1; if folded[m].location < r.location || (folded[m].location == r.location && folded[m].length > r.length) { lo = m + 1 } else { hi = m } }
        folded.insert(r, at: lo)
        changed(r)
        // Keep the cursor out of hidden text.
        if let tv = textView, tv.selectedRange().length == 0 {
            let loc = tv.selectedRange().location
            if loc > r.location && loc <= NSMaxRange(r) { tv.setSelectedRange(NSRange(location: r.location, length: 0)) }
        }
    }

    func unfold(_ r: NSRange) {
        guard let k = indexOfFold(r) else { return }
        folded.remove(at: k)
        changed(r)
    }

    /// Folds every block, except a single one around everything (a JSON root, an XML root
    /// element): its children fold instead, as Collapse All did in the tree.
    func foldAll() {
        ensureRegions()
        guard regions.count > 0 else { return }
        var topLevel = 0, reach = -1
        for k in 0..<regions.count where regions.start[k] >= reach {
            topLevel += 1
            reach = regions.end[k]
            if topLevel > 1 { break }
        }
        folded = ((topLevel == 1 ? 1 : 0)..<regions.count).map { range(ofRegion: $0) }
        changed(nil)
        if let tv = textView, let h = hiddenRange(containing: tv.selectedRange().location) {
            tv.setSelectedRange(NSRange(location: h.location, length: 0))
        }
    }

    func unfoldAll() {
        guard !folded.isEmpty else { return }
        folded = []
        changed(nil)
    }

    /// Unfolds whatever hides any of `r` (a search match, an error, a line gone to).
    func reveal(_ r: NSRange) {
        let before = folded.count
        folded.removeAll { f in
            NSMaxRange(f) > r.location && f.location < NSMaxRange(r) && !(f.location == NSMaxRange(r) && r.length > 0)
                || (r.length == 0 && r.location > f.location && r.location < NSMaxRange(f))
        }
        if folded.count != before { changed(nil) }
    }

    /// Opens the folds shown on the lines that `r` touches (a folded block's header line runs on
    /// through its closing line), so an edit there happens with the text in plain view. Folds
    /// nested inside them stay folded. Returns true if anything opened.
    @discardableResult
    func unfoldLines(touching r: NSRange) -> Bool {
        guard !hidden.isEmpty, let s = textView?.string as NSString? else { return false }
        let len = s.length
        let start = min(max(0, r.location), len), end = min(max(start, NSMaxRange(r)), len)
        var span = s.lineRange(for: NSRange(location: start, length: end - start))
        var opened: [NSRange] = []
        while true {
            // A fold ending exactly where the span starts still shares its closing line with it.
            let probe = NSRange(location: max(0, span.location - 1), length: span.length + (span.location > 0 ? 1 : 0))
            let hit = hidden(in: probe).filter { !opened.contains($0) }
            if hit.isEmpty { break }
            opened += hit
            var u = span
            for h in hit { u = NSUnionRange(u, h) }
            span = s.lineRange(for: NSRange(location: u.location, length: min(NSMaxRange(u), len) - u.location))
        }
        guard !opened.isEmpty else { return false }
        folded.removeAll { opened.contains($0) }
        changed(span)
        return true
    }

    /// Text was replaced at `range` (its new extent) with `delta` more characters: folds after it
    /// move, folds it touches open.
    func textEdited(_ range: NSRange, delta: Int) {
        let oldEnd = NSMaxRange(range) - delta
        var touched = false
        var out: [NSRange] = []
        for f in folded {
            if NSMaxRange(f) < range.location { out.append(f) }
            else if f.location > oldEnd { out.append(NSRange(location: f.location + delta, length: f.length)) }
            else { touched = true }
        }
        let wasHidden = !hidden.isEmpty
        folded = out
        for k in 0..<regions.count where regions.start[k] > oldEnd { regions.start[k] += delta; regions.end[k] += delta }
        rebuildHidden()
        if touched || (wasHidden && delta != 0) { onChange?() }
        rescan()
    }

    private func changed(_ r: NSRange?) {
        let oldHidden = hidden
        rebuildHidden()
        guard let tv = textView, let lm = tv.layoutManager else { return }
        let len = (tv.string as NSString).length
        var span: NSRange
        if let r {
            // Everything that was or is hidden around this fold, plus the header and closing lines.
            span = r
            for h in oldHidden + hidden where NSIntersectionRange(h, r).length > 0 || NSLocationInRange(r.location, h) { span = NSUnionRange(span, h) }
            span = (tv.string as NSString).lineRange(for: NSRange(location: max(0, span.location - 1), length: min(len, NSMaxRange(span) + 1) - max(0, span.location - 1)))
        } else {
            span = NSRange(location: 0, length: len)
        }
        lm.invalidateGlyphs(forCharacterRange: span, changeInLength: 0, actualCharacterRange: nil)
        lm.invalidateLayout(forCharacterRange: span, actualCharacterRange: nil)
        // Lay out the folds on screen in order now, header first (layout left to TextKit can start
        // inside a big fold, from an estimate, before its header line exists).
        if let tc = tv.textContainer, !hidden.isEmpty {
            let o = tv.textContainerOrigin
            let vis = tv.visibleRect.offsetBy(dx: -o.x, dy: -o.y)
            let chars = lm.characterRange(forGlyphRange: lm.glyphRange(forBoundingRectWithoutAdditionalLayout: vis, in: tc), actualGlyphRange: nil)
            var near = hidden(in: NSRange(location: chars.location, length: max(chars.length, 1))).indices
            if let r, let k = hiddenIndex(at: r.location), hidden[k].location == r.location, !near.contains(k) { near = k..<(k + 1) }
            for k in near.prefix(200) { layOutInOrder(k) }
        }
        tv.needsDisplay = true
        onChange?()
    }

    private func rebuildHidden() {
        hidden = []
        breaks = []
        let s = textView?.string as NSString?
        for f in folded {
            if let last = hidden.last, NSMaxRange(last) >= NSMaxRange(f) { continue }   // inside a folded parent
            hidden.append(f)
            var b = -1
            if let s, NSMaxRange(f) <= s.length {
                let r = s.range(of: "\n", options: .literal, range: f)
                if r.location != NSNotFound { b = r.location }
            }
            breaks.append(b)
        }
    }

    // MARK: Queries

    /// The index in `hidden` of the range holding `loc` (`start <= loc < end`).
    func hiddenIndex(at loc: Int) -> Int? {
        var lo = 0, hi = hidden.count
        while lo < hi { let m = (lo + hi) >> 1; if NSMaxRange(hidden[m]) <= loc { lo = m + 1 } else { hi = m } }
        return lo < hidden.count && hidden[lo].location <= loc ? lo : nil
    }

    /// The hidden range holding `loc` (`start <= loc < end`).
    func hiddenRange(at loc: Int) -> NSRange? { hiddenIndex(at: loc).map { hidden[$0] } }

    /// The hidden range strictly around `loc` (where a cursor would be invisible).
    func hiddenRange(containing loc: Int) -> NSRange? {
        guard let h = hiddenRange(at: loc), loc > h.location else { return nil }
        return h
    }

    /// The hidden ranges overlapping `r`.
    func hidden(in r: NSRange) -> ArraySlice<NSRange> {
        var lo = 0, hi = hidden.count
        while lo < hi { let m = (lo + hi) >> 1; if NSMaxRange(hidden[m]) <= r.location { lo = m + 1 } else { hi = m } }
        var e = lo
        while e < hidden.count && hidden[e].location < NSMaxRange(r) { e += 1 }
        return hidden[lo..<e]
    }

    /// The part of hidden range `k` after its header's line break: laid out as nothing at all.
    func deep(_ k: Int) -> NSRange {
        breaks[k] < 0 ? NSRange(location: NSMaxRange(hidden[k]), length: 0)
            : NSRange(location: breaks[k] + 1, length: NSMaxRange(hidden[k]) - breaks[k] - 1)
    }

    /// The deep range holding `c`, or else the next non-empty one after it.
    func deepRange(around c: Int) -> (inside: NSRange?, next: NSRange?) {
        var lo = 0, hi = hidden.count
        while lo < hi { let m = (lo + hi) >> 1; if NSMaxRange(hidden[m]) <= c { lo = m + 1 } else { hi = m } }
        var k = lo
        while k < hidden.count {
            let d = deep(k)
            if d.length > 0 {
                if NSLocationInRange(c, d) { return (d, nil) }
                if d.location > c { return (nil, d) }
            }
            k += 1
        }
        return (nil, nil)
    }

    /// The glyph whose line fragment is a fold's header line: the opener just before the hidden
    /// range (the header's line break can end up in a fragment of its own when layout restarts there).
    func headerGlyph(_ k: Int, in lm: NSLayoutManager) -> Int {
        lm.glyphIndexForCharacter(at: max(0, hidden[k].location - 1))
    }

    /// The header line's fragment and used rectangles, if it's laid out. (Non-contiguous layout can
    /// start inside a fold, from an estimated position, before the lines above it exist.)
    func headerRects(_ k: Int, in lm: NSLayoutManager) -> (rect: NSRect, used: NSRect)? {
        let g = headerGlyph(k, in: lm)
        guard lm.textContainer(forGlyphAt: g, effectiveRange: nil, withoutAdditionalLayout: true) != nil else { return nil }
        let r = lm.lineFragmentRect(forGlyphAt: g, effectiveRange: nil, withoutAdditionalLayout: true)
        // Invalidated lines report a sliver (0.001 wide) at the top instead; real ones span the container.
        guard r.height > 0, r.width >= 1 else { return nil }
        return (r, lm.lineFragmentUsedRect(forGlyphAt: g, effectiveRange: nil, withoutAdditionalLayout: true))
    }

    private var pendingFolds: [Int: Int] = [:]   // fold start → times re-laid out

    /// A fold's closing line was laid out before its header: lay the fold out again, in order.
    func relayoutClosingLine(_ k: Int) {
        let start = hidden[k].location
        let tries = pendingFolds[start] ?? 0
        guard tries < 3 else { return }
        let first = pendingFolds.allSatisfy { $0.value >= 3 }
        pendingFolds[start] = tries + 1
        guard first else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, let tv = self.textView else { return }
            for start in self.pendingFolds.filter({ $0.value < 3 }).keys.sorted() {
                if let k = self.hiddenIndex(at: start), self.hidden[k].location == start { self.layOutInOrder(k) }
            }
            self.pendingFolds = self.pendingFolds.filter { $0.value >= 3 }   // keep the give-ups, so a stuck one can't loop
            tv.needsDisplay = true
        }
    }

    /// Lays out fold `k` from its header line through the line after its closing line, in order:
    /// the header first, so the closing line can go beside it. Cheap whatever the fold's size (its
    /// inside is one empty line fragment).
    func layOutInOrder(_ k: Int) {
        guard let tv = textView, let lm = tv.layoutManager else { return }
        let s = tv.string as NSString
        let e = NSMaxRange(hidden[k])
        guard e <= s.length else { return }
        let headerLine = s.lineRange(for: NSRange(location: max(0, hidden[k].location - 1), length: 0))
        var after = s.lineRange(for: NSRange(location: min(e, max(0, s.length - 1)), length: 0))
        if NSMaxRange(after) < s.length { after = NSUnionRange(after, s.lineRange(for: NSRange(location: NSMaxRange(after), length: 0))) }
        let span = NSUnionRange(headerLine, after)
        lm.invalidateLayout(forCharacterRange: span, actualCharacterRange: nil)
        lm.ensureLayout(forCharacterRange: span)
    }

    /// For a paragraph or line fragment starting at `c`: the fold it closes (when `c` is past the
    /// header's line break and at most the fold's end), as an index into `hidden`.
    func closingFold(at c: Int) -> Int? {
        guard c > 0, let k = hiddenIndex(at: c - 1), breaks[k] >= 0, c > breaks[k] else { return nil }
        return k
    }

    // MARK: NSLayoutManagerDelegate

    /// Hidden characters before the header's line break, and any deep ones the default generator
    /// made, become null glyphs; the line break itself stays, so the header line ends as usual.
    func layoutManager(_ lm: NSLayoutManager, shouldGenerateGlyphs glyphs: UnsafePointer<CGGlyph>,
                       properties props: UnsafePointer<NSLayoutManager.GlyphProperty>, characterIndexes ci: UnsafePointer<Int>,
                       font: NSFont, forGlyphRange range: NSRange) -> Int {
        guard !hidden.isEmpty, range.length > 0 else { return 0 }
        let first = ci[0], last = ci[range.length - 1]
        var lo = 0, hi = hidden.count
        while lo < hi { let m = (lo + hi) >> 1; if NSMaxRange(hidden[m]) <= first { lo = m + 1 } else { hi = m } }
        guard lo < hidden.count, hidden[lo].location <= last else { return 0 }
        var p = Array(UnsafeBufferPointer(start: props, count: range.length))
        var h = lo, changedAny = false
        for k in 0..<range.length {
            let c = ci[k]
            while h < hidden.count && NSMaxRange(hidden[h]) <= c { h += 1 }
            guard h < hidden.count, hidden[h].location <= c, c != breaks[h] else { continue }
            let want: NSLayoutManager.GlyphProperty = breaks[h] >= 0 && c == breaks[h] + 1 ? .controlCharacter : .null
            if p[k] != want { p[k] = want; changedAny = true }
        }
        guard changedAny else { return 0 }
        lm.setGlyphs(glyphs, properties: p, characterIndexes: ci, font: font, forGlyphRange: range)
        return range.length
    }

    /// The control glyph that starts a fold's deep part takes no space (it's laid out with the rest
    /// of the deep part, as nothing, anyway).
    func layoutManager(_ lm: NSLayoutManager, shouldUse action: NSLayoutManager.ControlCharacterAction,
                       forControlCharacterAt charIndex: Int) -> NSLayoutManager.ControlCharacterAction {
        if let k = hiddenIndex(at: charIndex), breaks[k] >= 0, charIndex == breaks[k] + 1 { return .zeroAdvancement }
        // A stray control character (BEL, ESC, NUL…) gets a one-character gap rather than no width
        // at all, so there's a sign of it, and room for its mark under Show Special Characters.
        if hiddenIndex(at: charIndex) == nil, let s = lm.textStorage?.string as NSString?, charIndex < s.length {
            switch s.character(at: charIndex) {
            case 0x00...0x08, 0x0E...0x1F, 0x7F: return .whitespace
            default: break
            }
        }
        return action
    }

    func layoutManager(_ lm: NSLayoutManager, boundingBoxForControlGlyphAt glyphIndex: Int, for textContainer: NSTextContainer,
                       proposedLineFragment proposedRect: NSRect, glyphPosition: NSPoint, characterIndex charIndex: Int) -> NSRect {
        NSRect(x: glyphPosition.x, y: 0, width: RowRenderer.shared.charWidth, height: proposedRect.height)
    }

    /// The closing line of a fold goes up beside its header, after the pill.
    func layoutManager(_ lm: NSLayoutManager, shouldSetLineFragmentRect rect: UnsafeMutablePointer<NSRect>,
                       lineFragmentUsedRect used: UnsafeMutablePointer<NSRect>, baselineOffset: UnsafeMutablePointer<CGFloat>,
                       in tc: NSTextContainer, forGlyphRange g: NSRange) -> Bool {
        guard !hidden.isEmpty, g.length > 0 else { return false }
        let c = lm.characterIndexForGlyph(at: g.location)
        guard let k = closingFold(at: c), lm.characterIndexForGlyph(at: NSMaxRange(g) - 1) >= NSMaxRange(hidden[k]) else { return false }
        guard let (header, headerUsed) = headerRects(k, in: lm) else { relayoutClosingLine(k); return false }
        let dx = headerUsed.maxX + placeholderWidth - rect.pointee.minX, dy = header.minY - rect.pointee.minY
        rect.pointee = rect.pointee.offsetBy(dx: dx, dy: dy)
        used.pointee = used.pointee.offsetBy(dx: dx, dy: dy)
        return true
    }

    // MARK: Hit testing (for FoldLayoutManager)

    /// A point on a folded line, right of the pill: the glyph of the closing line under it (the
    /// default lookup finds the header, which shares the line).
    func closingLineHit(_ p: NSPoint, near g: Int, in lm: NSLayoutManager) -> (glyph: Int, fraction: CGFloat)? {
        guard !hidden.isEmpty, g < lm.numberOfGlyphs else { return nil }
        let c = lm.characterIndexForGlyph(at: g)
        var lo = 0, hi = hidden.count   // the fold whose header line holds g, or that hides it
        while lo < hi { let m = (lo + hi) >> 1; if NSMaxRange(hidden[m]) < c { lo = m + 1 } else { hi = m } }
        guard lo < hidden.count, breaks[lo] >= 0, c <= NSMaxRange(hidden[lo]) else { return nil }
        let e = NSMaxRange(hidden[lo])
        guard e < (lm.textStorage?.length ?? 0) else { return nil }
        let ge = lm.glyphIndexForCharacter(at: e)
        guard g < ge else { return nil }   // already on the closing line
        var sr = NSRange()
        let frag = lm.lineFragmentRect(forGlyphAt: ge, effectiveRange: &sr, withoutAdditionalLayout: true)
        guard frag.height > 0, p.y >= frag.minY, p.y < frag.maxY, p.x >= frag.minX else { return nil }
        let used = lm.lineFragmentUsedRect(forGlyphAt: ge, effectiveRange: nil, withoutAdditionalLayout: true)
        let endG = min(NSMaxRange(sr), ge + 100_000)
        var x0 = frag.minX + lm.location(forGlyphAt: ge).x
        var gl = ge
        while gl < endG {
            let x1 = gl + 1 < endG ? frag.minX + lm.location(forGlyphAt: gl + 1).x : used.maxX
            if p.x < x1 || gl + 1 == endG { return (gl, x1 > x0 ? max(0, min(1, (p.x - x0) / (x1 - x0))) : 0) }
            x0 = x1
            gl += 1
        }
        return nil
    }

    // MARK: Drawing (called by the text view)

    /// The placeholder rectangles within `rect` (view coordinates), with their hidden ranges.
    func placeholders(in rect: NSRect) -> [(NSRect, NSRange)] {
        guard !hidden.isEmpty, let tv = textView, let lm = tv.layoutManager, let tc = tv.textContainer else { return [] }
        let o = tv.textContainerOrigin
        let glyphs = lm.glyphRange(forBoundingRectWithoutAdditionalLayout: rect.offsetBy(dx: -o.x, dy: -o.y), in: tc)
        let chars = lm.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        var out: [(NSRect, NSRange)] = []
        var lo = 0, hi = hidden.count
        while lo < hi { let m = (lo + hi) >> 1; if NSMaxRange(hidden[m]) <= chars.location { lo = m + 1 } else { hi = m } }
        var k = lo
        while k < hidden.count && hidden[k].location <= NSMaxRange(chars) {
            if let (frag, used) = headerRects(k, in: lm) {
                out.append((NSRect(x: used.maxX + o.x, y: frag.minY + o.y, width: placeholderWidth, height: frag.height), hidden[k]))
            }
            k += 1
        }
        return out
    }

    func drawPlaceholders(in rect: NSRect) {
        let t = RowRenderer.shared.theme
        for (r, _) in placeholders(in: rect) {
            let pill = r.insetBy(dx: 2, dy: max(2, r.height * 0.18))
            t.foreground.withAlphaComponent(0.12).setFill()
            NSBezierPath(roundedRect: pill, xRadius: pill.height / 2, yRadius: pill.height / 2).fill()
            let dots = "⋯" as NSString
            let attrs: [NSAttributedString.Key: Any] = [.font: RowRenderer.shared.font, .foregroundColor: t.dim]
            let size = dots.size(withAttributes: attrs)
            dots.draw(at: NSPoint(x: pill.midX - size.width / 2, y: r.minY + (r.height - size.height) / 2), withAttributes: attrs)
        }
    }

    /// The fold whose placeholder is at `point` (view coordinates), if any.
    func placeholder(at point: NSPoint) -> NSRange? {
        placeholders(in: NSRect(x: point.x - 1, y: point.y - 1, width: 2, height: 2)).first { $0.0.contains(point) }?.1
    }
}

/// Glyphs for folded text: the deep part of each hidden range (after its header's line break) gets
/// null glyphs in bulk, skipping the font lookups the default generator does for every character.
final class FoldGlyphGenerator: NSGlyphGenerator {
    private static let nulls = [NSGlyph](repeating: 0, count: 1 << 16)   // NSNullGlyph

    override func generateGlyphs(for storage: NSGlyphStorage, desiredNumberOfCharacters n: Int,
                                 glyphIndex gi: UnsafeMutablePointer<Int>?, characterIndex ci: UnsafeMutablePointer<Int>?) {
        // The folds come from the layout manager (TextKit can work with copies of its helpers).
        guard let f = (storage as? FoldLayoutManager)?.folding, !f.hidden.isEmpty, let gi, let ci else {
            NSGlyphGenerator.shared.generateGlyphs(for: storage, desiredNumberOfCharacters: n, glyphIndex: gi, characterIndex: ci)
            return
        }
        var g = gi.pointee, c = ci.pointee
        let end = min(c + n, storage.attributedString().length)
        while c < end {
            let (inside, next) = f.deepRange(around: c)
            if let d = inside {   // just the characters asked for: other parts may have glyphs already
                let stop = min(NSMaxRange(d), end)
                if c == d.location {
                    // A control glyph first, laid out as nothing: without it, the header line would
                    // take all the null glyphs after its line break into its own line fragment.
                    var control = NSGlyph(0x00FFFFFF)   // NSControlGlyph
                    storage.insertGlyphs(&control, length: 1, forStartingGlyphAt: g, characterIndex: c)
                    g += 1; c += 1
                }
                while c < stop {
                    let k = min(stop - c, Self.nulls.count)
                    Self.nulls.withUnsafeBufferPointer { storage.insertGlyphs($0.baseAddress!, length: k, forStartingGlyphAt: g, characterIndex: c) }
                    g += k; c += k
                }
                continue
            }
            let stop = min(next?.location ?? end, end)
            var pg = g, pc = c
            NSGlyphGenerator.shared.generateGlyphs(for: storage, desiredNumberOfCharacters: stop - c, glyphIndex: &pg, characterIndex: &pc)
            if pc <= c { break }
            g = pg; c = pc
        }
        gi.pointee = g
        ci.pointee = c
    }
}

/// Lays out folded text in one step: a paragraph that starts past a fold's header line break gets
/// a single empty line fragment, on the header's line, for everything up to the fold's end; the
/// closing line then starts on that same line (the delegate moves it right, past the pill).
final class FoldTypesetter: NSATSTypesetter {

    override func layoutParagraph(at origin: UnsafeMutablePointer<NSPoint>) -> Int {
        // The folds come from the layout manager: TextKit lays out with copies of the typesetter.
        guard let lm = layoutManager, let f = (lm as? FoldLayoutManager)?.folding, !f.hidden.isEmpty, let tc = currentTextContainer,
              let k = f.closingFold(at: paragraphCharacterRange.location) else {
            return super.layoutParagraph(at: origin)
        }
        let header = f.headerRects(k, in: lm)?.rect ?? NSRect(x: 0, y: origin.pointee.y, width: 0, height: 0)
        origin.pointee.y = header.minY
        let e = NSMaxRange(f.hidden[k])
        guard paragraphCharacterRange.location < e else { return super.layoutParagraph(at: origin) }
        let g0 = paragraphGlyphRange.location
        let gEnd = lm.glyphIndexForCharacter(at: e)
        guard gEnd > g0 else { return super.layoutParagraph(at: origin) }
        let r = NSRange(location: g0, length: gEnd - g0)
        let rect = NSRect(x: header.minX, y: origin.pointee.y, width: 0, height: 0)
        lm.setTextContainer(tc, forGlyphRange: r)
        lm.setLineFragmentRect(rect, forGlyphRange: r, usedRect: rect)
        lm.setLocation(.zero, forStartOfGlyphRange: r)
        return gEnd
    }
}

/// Draws around folded text (the text view asks for everything between the first and last glyph
/// on screen, folded glyphs included), and makes clicks and drags on a folded line's closing part
/// (right of the pill) find its characters.
final class FoldLayoutManager: NSLayoutManager {
    weak var folding: TextFolding?
    /// View › Show Special Characters.
    var showsSpecialCharacters = false

    /// `r` without the folds' deep (laid out as nothing) glyphs.
    private func visiblePieces(_ r: NSRange) -> [NSRange] {
        guard let f = folding, !f.hidden.isEmpty, r.length > 0 else { return [r] }
        let chars = characterRange(forGlyphRange: r, actualGlyphRange: nil)
        var out: [NSRange] = []
        var g = r.location
        for k in f.hidden(in: chars).indices {
            let d = f.deep(k)
            guard d.length > 0 else { continue }
            let dg = glyphRange(forCharacterRange: d, actualCharacterRange: nil)
            if dg.location > g { out.append(NSRange(location: g, length: min(dg.location, NSMaxRange(r)) - g)) }
            g = max(g, NSMaxRange(dg))
            if g >= NSMaxRange(r) { break }
        }
        if g < NSMaxRange(r) { out.append(NSRange(location: g, length: NSMaxRange(r) - g)) }
        return out
    }

    /// The default lookup stops at a fold (its inside is one empty fragment, and the closing line
    /// sits beside the header); this carries on through the fragments that still start in `bounds`.
    private var extending = false

    private func extend(_ r: NSRange, through bounds: NSRect, layingOut: Bool) -> NSRange {
        // Laying out the next fragment can ask for a bounding rect's glyphs again: answer that plainly.
        guard !extending, let f = folding, !f.hidden.isEmpty else { return r }
        extending = true
        defer { extending = false }
        var g = NSMaxRange(r)
        var steps = 0
        while g < numberOfGlyphs && steps < 10_000 {
            if !layingOut && textContainer(forGlyphAt: g, effectiveRange: nil, withoutAdditionalLayout: true) == nil { break }
            var fr = NSRange()
            let rect = layingOut ? lineFragmentRect(forGlyphAt: g, effectiveRange: &fr)
                : lineFragmentRect(forGlyphAt: g, effectiveRange: &fr, withoutAdditionalLayout: true)
            if rect.minY > bounds.maxY || fr.length == 0 { break }
            g = NSMaxRange(fr)
            steps += 1
        }
        return NSRange(location: r.location, length: g - r.location)
    }

    override func glyphRange(forBoundingRect bounds: NSRect, in container: NSTextContainer) -> NSRange {
        extend(super.glyphRange(forBoundingRect: bounds, in: container), through: bounds, layingOut: true)
    }

    override func glyphRange(forBoundingRectWithoutAdditionalLayout bounds: NSRect, in container: NSTextContainer) -> NSRange {
        extend(super.glyphRange(forBoundingRectWithoutAdditionalLayout: bounds, in: container), through: bounds, layingOut: false)
    }

    override func drawBackground(forGlyphRange r: NSRange, at origin: NSPoint) {
        for p in visiblePieces(r) { super.drawBackground(forGlyphRange: p, at: origin) }
    }

    override func drawGlyphs(forGlyphRange r: NSRange, at origin: NSPoint) {
        for p in visiblePieces(r) {
            super.drawGlyphs(forGlyphRange: p, at: origin)
            if showsSpecialCharacters { drawSpecialCharacters(p, at: origin) }
        }
    }

    override func glyphIndex(for point: NSPoint, in container: NSTextContainer,
                             fractionOfDistanceThroughGlyph fraction: UnsafeMutablePointer<CGFloat>?) -> Int {
        let g = super.glyphIndex(for: point, in: container, fractionOfDistanceThroughGlyph: fraction)
        guard let hit = folding?.closingLineHit(point, near: g, in: self) else { return g }
        fraction?.pointee = hit.fraction
        return hit.glyph
    }

    override func characterIndex(for point: NSPoint, in container: NSTextContainer,
                                 fractionOfDistanceBetweenInsertionPoints fraction: UnsafeMutablePointer<CGFloat>?) -> Int {
        var gf: CGFloat = 0
        let g = super.glyphIndex(for: point, in: container, fractionOfDistanceThroughGlyph: &gf)
        guard let hit = folding?.closingLineHit(point, near: g, in: self) else {
            return super.characterIndex(for: point, in: container, fractionOfDistanceBetweenInsertionPoints: fraction)
        }
        fraction?.pointee = hit.fraction
        return characterIndexForGlyph(at: hit.glyph)
    }
}
