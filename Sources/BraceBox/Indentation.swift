import Foundation

/// How a document indents, so that Tab can do the same: a tab, or some number of spaces.
enum Indentation: Equatable {
    case tab
    case spaces(Int)

    /// One level, as text.
    var text: String {
        switch self {
        case .tab: return "\t"
        case .spaces(let n): return String(repeating: " ", count: n)
        }
    }

    /// Columns a tab or a level takes when working out where the next stop is.
    var width: Int {
        switch self {
        case .tab: return 4
        case .spaces(let n): return n
        }
    }

    /// Reads the indentation from the text: tabs if more lines start with a tab than with spaces,
    /// otherwise the step most often taken from one line to a more indented one. Nil when nothing
    /// is indented yet. Only the first `maxLines` lines are read, which is plenty and keeps Tab quick.
    static func detect(_ s: NSString, maxLines: Int = 20_000) -> Indentation? {
        let n = s.length
        var steps = [Int](repeating: 0, count: 9)
        var tabLines = 0, spaceLines = 0, previous = 0
        var i = 0, lines = 0
        while i < n && lines < maxLines {
            lines += 1
            var k = i, spaces = 0
            let first = s.character(at: i)
            while k < n, s.character(at: k) == 0x20 { k += 1; spaces += 1 }
            let after: unichar = k < n ? s.character(at: k) : 0x0A
            // The rest of the line, to skip blank lines and find the next.
            var end = k
            while end < n, s.character(at: end) != 0x0A { end += 1 }
            let blank = after == 0x0A || after == 0x0D || (after == 0x09 || after == 0x20) && (k..<end).allSatisfy {
                let c = s.character(at: $0); return c == 0x20 || c == 0x09 || c == 0x0D
            }
            if !blank {
                if first == 0x09 {
                    tabLines += 1
                } else if after != 0x09 {   // spaces then a tab: neither, really
                    if spaces > 0 { spaceLines += 1 }
                    let d = spaces - previous
                    if d > 0 && d <= 8 { steps[d] += 1 }
                    previous = spaces
                }
            }
            i = end + 1
        }
        if tabLines == 0 && spaceLines == 0 { return nil }
        if tabLines > spaceLines { return .tab }
        // One-space steps are mostly the " * " of block comments: count them only if nothing else.
        if let best = (2...8).max(by: { steps[$0] < steps[$1] || steps[$0] == steps[$1] && $0 > $1 }), steps[best] > 0 {
            return .spaces(best)
        }
        return steps[1] > 0 ? .spaces(1) : .spaces(4)
    }

    /// A text edit: replace `range` with `text`, then select `selection`.
    struct Edit: Equatable {
        var range: NSRange
        var text: String
        var selection: NSRange
    }

    /// Tab: in a selection within one line, what to type in its place (a tab, or spaces to the
    /// next stop). Across lines, each line touched gets one level more (empty lines are left alone).
    func tab(in s: NSString, selection r: NSRange) -> Edit {
        let lines = Self.lines(in: s, selection: r)
        if lines.count == 1 && !Self.wholeLines(s, r) {
            let start = s.lineRange(for: NSRange(location: r.location, length: 0)).location
            var col = 0
            for k in start..<r.location { col = s.character(at: k) == 0x09 ? (col / width + 1) * width : col + 1 }
            let add = self == .tab ? "\t" : String(repeating: " ", count: width - col % width)
            return Edit(range: r, text: add, selection: NSRange(location: r.location + (add as NSString).length, length: 0))
        }
        return change(s, lines) { body in
            body.length == 0 || body.isEqual(to: "\r") ? body as String : text + (body as String)
        }
    }

    /// ⇧Tab: each line touched by the selection loses one level (a tab, or up to a level of spaces).
    func untab(in s: NSString, selection r: NSRange) -> Edit? {
        let lines = Self.lines(in: s, selection: r)
        let edit = change(s, lines) { body in
            if body.hasPrefix("\t") { return body.substring(from: 1) }
            var k = 0
            while k < width, k < body.length, body.character(at: k) == 0x20 { k += 1 }
            return body.substring(from: k)
        }
        guard edit.text != s.substring(with: edit.range) else { return nil }
        // A caret stays where it was in its text, as far as it can.
        if r.length == 0 {
            let line = lines[0], before = r.location - line.location
            let removed = line.length - (edit.text as NSString).length
            let caret = max(line.location, r.location - min(removed, before))
            return Edit(range: edit.range, text: edit.text, selection: NSRange(location: caret, length: 0))
        }
        return edit
    }

    /// Applies `body` to each line (without its line ending), as one edit that selects them all.
    private func change(_ s: NSString, _ lines: [NSRange], _ body: (NSString) -> String) -> Edit {
        var out = ""
        for l in lines {
            var content = l
            while content.length > 0, [0x0A, 0x0D].contains(s.character(at: NSMaxRange(content) - 1)) { content.length -= 1 }
            out += body(s.substring(with: content) as NSString) + s.substring(with: NSRange(location: NSMaxRange(content), length: NSMaxRange(l) - NSMaxRange(content)))
        }
        let all = NSRange(location: lines[0].location, length: NSMaxRange(lines[lines.count - 1]) - lines[0].location)
        var select = NSRange(location: all.location, length: (out as NSString).length)
        // Leave the last line's ending out of the selection, as it was.
        let o = out as NSString
        while select.length > 0, [0x0A, 0x0D].contains(o.character(at: select.length - 1)) { select.length -= 1 }
        return Edit(range: all, text: out, selection: select)
    }

    /// The lines a selection touches; one ending exactly at a line's start doesn't take that line.
    static func lines(in s: NSString, selection r: NSRange) -> [NSRange] {
        var end = NSMaxRange(r)
        if r.length > 0, end > 0, s.character(at: end - 1) == 0x0A { end -= 1 }
        var out: [NSRange] = []
        var at = s.lineRange(for: NSRange(location: r.location, length: 0)).location
        repeat {
            let l = s.lineRange(for: NSRange(location: min(at, s.length), length: 0))
            out.append(l)
            at = NSMaxRange(l)
        } while at < end && at < s.length
        return out
    }

    /// Whether the selection spans a line break: Tab then indents the lines instead of replacing them.
    private static func wholeLines(_ s: NSString, _ r: NSRange) -> Bool {
        r.length > 0 && s.rangeOfCharacter(from: .newlines, options: [], range: r).location != NSNotFound
    }
}
