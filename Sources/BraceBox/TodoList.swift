import Foundation

/// A markdown todo list, line by line, and the edits the checklist makes to it. The text is the
/// document: everything here is ranges into it, and every edit replaces as little of it as it can,
/// so lines nobody touched keep their exact spelling (`-[]`, `- [ ]`, `* [X]`…).
struct TodoList {
    enum Kind: Equatable { case item(checked: Bool), heading(Int), rule, note, blank }

    struct Line {
        var kind: Kind
        /// The line without its line break.
        var range: NSRange
        /// What the checklist shows and edits: the text after the box, the `#`s or the indentation.
        var content: NSRange
        /// What's between the brackets (items only).
        var box = NSRange(location: 0, length: 0)
        /// Leading white space, in columns (a tab goes to the next multiple of 4).
        var indent = 0
        /// Nesting among the items above it.
        var depth = 0
        /// A note indented under an item: part of that item.
        var attached = false

        var isItem: Bool { if case .item = kind { return true }; return false }
        var isChecked: Bool { kind == .item(checked: true) }
        var isEditable: Bool { kind != .blank && kind != .rule }
    }

    /// A replacement in the text, and where the cursor goes after it.
    struct Edit: Equatable {
        var range: NSRange
        var text: String
        var caret: Int
    }

    let text: NSString
    let lines: [Line]
    let total: Int
    let done: Int

    init(_ source: NSString) {
        text = source
        let n = source.length
        var buf = [unichar](repeating: 0, count: n)
        source.getCharacters(&buf, range: NSRange(location: 0, length: n))
        var out: [Line] = []
        var items = 0, checked = 0
        var parents: [Int] = []   // indents of the items the next one could be nested in
        var start = 0
        while start < n {
            var end = start
            while end < n, buf[end] != 0x0A, buf[end] != 0x0D { end += 1 }
            var line = Self.scan(buf, start, end)
            switch line.kind {
            case .item(let on):
                while let p = parents.last, p >= line.indent { parents.removeLast() }
                line.depth = parents.count
                parents.append(line.indent)
                items += 1
                if on { checked += 1 }
            case .note:
                if let p = parents.first, line.indent > p, let last = out.last, last.isItem || last.attached {
                    line.attached = true
                    line.depth = max(0, parents.filter { $0 < line.indent }.count - 1)
                } else {
                    parents = []
                }
            case .heading, .rule: parents = []
            case .blank: break
            }
            out.append(line)
            start = end + 1
            if end + 1 < n, buf[end] == 0x0D, buf[end + 1] == 0x0A { start += 1 }
        }
        lines = out
        total = items
        done = checked
    }

    // MARK: Reading a line

    private static func isSpace(_ c: unichar) -> Bool { c == 0x20 || c == 0x09 }

    /// Lenient about spaces and case: `-[]Item`, `- [ ] Item`, `-[X] Item`, `* [ x ]  Item`,
    /// `1. [ ] Item` and a bare `[ ] Item` are all items.
    private static func scan(_ b: [unichar], _ start: Int, _ end: Int) -> Line {
        func at(_ i: Int) -> unichar { i < end ? b[i] : 0 }
        func skip(_ i: Int) -> Int { var j = i; while j < end, isSpace(b[j]) { j += 1 }; return j }
        let range = NSRange(location: start, length: end - start)
        func rest(_ i: Int) -> NSRange { NSRange(location: i, length: end - i) }

        var p = start, indent = 0
        while p < end, isSpace(b[p]) { indent += b[p] == 0x09 ? 4 - indent % 4 : 1; p += 1 }
        if p == end { return Line(kind: .blank, range: range, content: rest(end), indent: indent) }

        // An optional bullet or number, then a box.
        let afterBullet = bulletEnd(b, p, end)
        let open = skip(afterBullet ?? p)
        if at(open) == 0x5B {
            var q = skip(open + 1)
            let checked = at(q) == 0x78 || at(q) == 0x58
            if checked { q = skip(q + 1) }
            let next = at(q + 1)
            // `[x](url)` is a link, and `[x]: url` defines one.
            let link = (checked && next == 0x28) || (afterBullet == nil && next == 0x3A)
            if at(q) == 0x5D, !link {
                return Line(kind: .item(checked: checked), range: range, content: rest(skip(q + 1)),
                            box: NSRange(location: open + 1, length: q - open - 1), indent: indent)
            }
        }
        if b[p] == 0x23 {   // # … ######
            var h = p
            while at(h) == 0x23 { h += 1 }
            if h - p <= 6, h == end || isSpace(b[h]) {
                return Line(kind: .heading(h - p), range: range, content: rest(skip(h)), indent: indent)
            }
        }
        if [0x2D, 0x2A, 0x5F].contains(b[p]) {   // --- *** ___
            let marks = b[p..<end].filter { !isSpace($0) }
            if marks.count >= 3, marks.allSatisfy({ $0 == b[p] }) {
                return Line(kind: .rule, range: range, content: rest(end), indent: indent)
            }
        }
        return Line(kind: .note, range: range, content: rest(p), indent: indent)
    }

    /// Where a bullet (`-`, `*`, `+`, `•`, `–`) or number (`1.`, `1)`) at `p` ends, if there is one.
    private static func bulletEnd(_ b: [unichar], _ p: Int, _ end: Int) -> Int? {
        guard p < end else { return nil }
        if [0x2D, 0x2A, 0x2B, 0x2022, 0x2013].contains(b[p]) { return p + 1 }
        var d = p
        while d < end, b[d] >= 0x30, b[d] <= 0x39, d - p < 9 { d += 1 }
        return d > p && d < end && (b[d] == 0x2E || b[d] == 0x29) ? d + 1 : nil
    }

    /// Whether text starts with a todo item (`-[] `, `- [ ] `…). It takes a bullet, so JSON's `[]`
    /// isn't one, and something after the box, so nothing happens until the box is finished.
    static func starts(_ head: String) -> Bool {
        let first = head.prefix { !$0.isNewline }
        let u = Array(first.utf16)
        let line = scan(u, 0, u.count)
        let p = u.firstIndex { !isSpace($0) } ?? 0
        guard line.isItem, bulletEnd(u, p, u.count) != nil else { return false }
        return NSMaxRange(line.box) + 1 < u.count || first.endIndex < head.endIndex
    }

    // MARK: Looking things up

    func string(_ r: NSRange) -> String { text.substring(with: r) }
    func content(_ i: Int) -> String { text.substring(with: lines[i].content) }

    /// The line holding a character (the last one when it's past the end).
    func line(at location: Int) -> Int? {
        guard !lines.isEmpty else { return nil }
        var lo = 0, hi = lines.count
        while lo < hi { let mid = (lo + hi) >> 1; if lines[mid].range.location <= location { lo = mid + 1 } else { hi = mid } }
        return max(0, lo - 1)
    }

    /// Items done and in all under a heading, up to the next one.
    func section(_ heading: Int) -> (done: Int, total: Int) {
        var d = 0, n = 0
        for l in lines[(heading + 1)...] {
            if case .heading = l.kind { break }
            if l.isItem { n += 1; if l.isChecked { d += 1 } }
        }
        return (d, n)
    }

    /// The line break the document uses.
    private var newline: String {
        let r = text.rangeOfCharacter(from: CharacterSet(charactersIn: "\r\n"))
        guard r.location != NSNotFound else { return "\n" }
        if text.character(at: r.location) == 0x0A { return "\n" }
        return r.location + 1 < text.length && text.character(at: r.location + 1) == 0x0A ? "\r\n" : "\r"
    }

    /// How a new item like line `i` starts: the same indentation, bullet and box style, unchecked.
    private func marker(like i: Int?, indented: Bool = true) -> String {
        guard let k = i.flatMap({ lines[$0].isItem ? $0 : nil }) ?? lines.firstIndex(where: \.isItem) else { return "- [ ] " }
        let l = lines[k]
        let before = string(NSRange(location: l.range.location, length: l.box.location - l.range.location))
        let lead = before.prefix { $0 == " " || $0 == "\t" }
        var bullet = String(before.dropFirst(lead.count))
        let digits = bullet.prefix { $0.isNumber }
        if k == i, let n = Int(digits) { bullet = "\(n + 1)" + bullet.dropFirst(digits.count) }
        return (indented && k == i ? String(lead) : "") + bullet + (l.box.length == 0 ? "" : " ") + "] "
    }

    // MARK: Edits

    func toggle(_ i: Int) -> Edit? {
        let l = lines[i]
        guard l.isItem else { return nil }
        if l.isChecked { return Edit(range: l.box, text: " ", caret: l.content.location) }
        // `X` in a list that writes it that way, else `x`.
        let x = lines.first(where: \.isChecked).map { string($0.box).contains("X") } == true ? "X" : "x"
        // `-[](note)` would become a link once checked: give it its space.
        let close = NSMaxRange(l.box)
        if close + 1 < NSMaxRange(l.range), text.character(at: close + 1) == 0x28 {
            return Edit(range: NSRange(location: l.box.location, length: l.box.length + 1), text: x + "] ", caret: l.content.location)
        }
        return Edit(range: l.box, text: x, caret: l.content.location)
    }

    /// Return: splits line `i` at `selection` (in its content) into a new item below it.
    func split(_ i: Int, at selection: NSRange) -> Edit {
        let l = lines[i]
        if selection.location == 0, selection.length == 0, l.content.length > 0, l.isItem {   // push it down
            let new = marker(like: i) + newline
            return Edit(range: NSRange(location: l.range.location, length: 0), text: new,
                        caret: l.content.location + (new as NSString).length)
        }
        // At the end of an item with sub-items, the new one is the first of those.
        let atEnd = NSMaxRange(selection) == l.content.length
        let child = atEnd && i + 1 < lines.count && lines[i + 1].isItem && lines[i + 1].depth > l.depth
        let new = newline + marker(like: child ? i + 1 : i)
        let r = NSRange(location: l.content.location + selection.location, length: selection.length)
        return Edit(range: r, text: new, caret: r.location + (new as NSString).length)
    }

    /// Add Item: a new top-level item after the last line with anything on it (or, when that's an
    /// empty item already, just the cursor in it).
    func append() -> Edit {
        guard let last = lines.lastIndex(where: { $0.kind != .blank }) else {
            let new = marker(like: nil)
            return Edit(range: NSRange(location: 0, length: 0), text: new, caret: (new as NSString).length)
        }
        let l = lines[last], end = NSMaxRange(l.range)
        if l.isItem, l.content.length == 0 { return Edit(range: NSRange(location: end, length: 0), text: "", caret: end) }
        let like = lines.indices.last { lines[$0].isItem && lines[$0].depth == 0 }
        let new = newline + marker(like: like, indented: false)
        return Edit(range: NSRange(location: end, length: 0), text: new, caret: end + (new as NSString).length)
    }

    /// Takes line `i` out, with its line break. The cursor goes to the end of the line before.
    func delete(_ i: Int) -> Edit {
        let l = lines[i]
        var a = l.range.location, b = i + 1 < lines.count ? lines[i + 1].range.location : text.length
        if i + 1 == lines.count, b == NSMaxRange(l.range), i > 0 { a = NSMaxRange(lines[i - 1].range) }   // no break after it: take the one before
        let caret = i > 0 ? NSMaxRange(lines[i - 1].range) : 0
        b = max(a, b)
        return Edit(range: NSRange(location: a, length: b - a), text: "", caret: min(caret, a))
    }

    /// ⌫ at the start of line `i`: joins it to the line before (an empty one just goes).
    func joinUp(_ i: Int) -> Edit? {
        let l = lines[i]
        if l.content.length == 0 { return delete(i) }
        guard i > 0 else { return nil }
        let p = lines[i - 1]
        if !p.isEditable {   // a blank line or rule above goes instead
            var e = delete(i - 1)
            e.caret = l.content.location - e.range.length
            return e
        }
        let a = NSMaxRange(p.content)
        return Edit(range: NSRange(location: a, length: l.content.location - a), text: "", caret: a)
    }

    /// Tab and ⇧Tab: moves an item, with everything nested in it, one level in or out.
    /// `offset` is where the cursor is in its content.
    func indent(_ i: Int, out: Bool, offset: Int) -> Edit? {
        let l = lines[i]
        guard l.isItem else { return nil }
        var end = i + 1
        while end < lines.count, lines[end].isItem || lines[end].attached, lines[end].indent > l.indent { end += 1 }
        let above = lines[..<i].lastIndex { $0.isItem && $0.depth <= l.depth }
        var drop = 0, add = ""
        if out {
            guard l.indent > 0 else { return nil }
            drop = l.indent - (l.depth > 0 ? lines[..<i].last { $0.isItem && $0.depth < l.depth }?.indent ?? 0 : 0)
        } else {
            // Only under an item at its own level: nothing can be nested two levels at once.
            guard let above, lines[above].depth == l.depth else { return nil }
            add = indentUnit
        }
        var new = "", caret = l.content.location + offset
        for k in i..<end {
            let r = NSRange(location: lines[k].range.location,
                            length: (k + 1 < lines.count ? lines[k + 1].range.location : text.length) - lines[k].range.location)
            var s = Substring(string(r))
            var left = drop, cut = 0
            while left > 0, let c = s.first, c == " " || c == "\t" { left -= c == "\t" ? 4 : 1; s = s.dropFirst(); cut += 1 }
            if k == i { caret += add.utf16.count - cut }
            new += add + s
        }
        let a = l.range.location, b = end < lines.count ? lines[end].range.location : text.length
        return Edit(range: NSRange(location: a, length: b - a), text: new, caret: caret)
    }

    /// One level of nesting, as this list writes it: its smallest indentation, or two spaces.
    private var indentUnit: String {
        guard let l = lines.filter({ $0.isItem && $0.indent > 0 }).min(by: { $0.indent < $1.indent }) else { return "  " }
        return text.character(at: l.range.location) == 0x09 ? "\t" : String(repeating: " ", count: min(l.indent, 4))
    }

    /// Several lines pasted into line `i`: each becomes an item. Ones that are items already keep
    /// their box and nesting.
    func paste(_ pasted: String, into i: Int, at selection: NSRange) -> Edit {
        let l = lines[i]
        let body = content(i) as NSString
        var parts = pasted.split(omittingEmptySubsequences: true) { $0.isNewline }.map(String.init)
            .filter { !$0.allSatisfy(\.isWhitespace) }
        let head = body.substring(to: selection.location), tail = body.substring(from: NSMaxRange(selection))
        guard !parts.isEmpty else { return Edit(range: NSRange(location: l.content.location + selection.location, length: 0), text: "", caret: l.content.location + selection.location) }
        let lead = string(NSRange(location: l.range.location, length: l.range.length)).prefix { $0 == " " || $0 == "\t" }
        let own = string(NSRange(location: l.range.location, length: l.content.location - l.range.location))
        let fresh = marker(like: i)
        func parsed(_ s: String) -> Line { let u = Array(s.utf16); return Self.scan(u, 0, u.count) }
        for k in parts.indices {
            let p = parsed(parts[k])
            if k == 0 {
                let text = p.isItem ? (parts[0] as NSString).substring(with: p.content)
                    : head.isEmpty ? parts[0].trimmingCharacters(in: .whitespaces) : parts[0]
                // Into an empty item, the first pasted item arrives whole.
                parts[0] = p.isItem && body.length == 0 ? String(lead) + String(parts[0].drop { $0 == " " || $0 == "\t" }) : own + head + text
            } else {
                parts[k] = p.isItem ? String(lead) + parts[k] : fresh + parts[k].trimmingCharacters(in: .whitespaces)
            }
        }
        let new = parts.joined(separator: newline)
        return Edit(range: l.range, text: new + tail, caret: l.range.location + (new as NSString).length)
    }
}
