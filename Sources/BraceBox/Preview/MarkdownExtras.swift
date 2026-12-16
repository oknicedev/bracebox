import Foundation

/// Footnotes and math, which the system's markdown parser doesn't know. They're taken out of the
/// text before it's parsed, each leaving a mark (a number between two private characters) that the
/// finished HTML swaps for the real thing. Code, links, addresses and tags are left as they are.
struct MarkdownExtras {
    static let open: Unicode.Scalar = "\u{10FFF0}", close: Unicode.Scalar = "\u{10FFF1}"

    struct Definition { var lines: [String], numbers: [Int] }

    /// What each mark stands for: its HTML, and its text as written.
    private(set) var pieces: [(html: String, source: String)] = []
    private(set) var definitions: [String: Definition] = [:]
    /// Footnotes in the order they're first referred to, with how many times each is.
    private(set) var notes: [(label: String, uses: Int)] = []

    /// Text ready to parse, and the source line of each of its lines.
    struct Prepared { var text: String, lines: [Int] }

    private mutating func mark(_ html: String, _ source: String) -> String {
        pieces.append((html, source))
        return "\(Self.open)\(pieces.count - 1)\(Self.close)"
    }

    // MARK: Marks

    private static func replace(_ s: String, _ with: (Int) -> String?) -> String {
        guard s.unicodeScalars.contains(open) else { return s }
        // In bytes: strings grow slowly, and a long document has thousands of marks.
        let t = Array(s.utf8), first = Array(String(open).utf8), last = Array(String(close).utf8)
        func at(_ i: Int, _ m: [UInt8]) -> Bool { i + m.count <= t.count && m.indices.allSatisfy { t[i + $0] == m[$0] } }
        var out: [UInt8] = [], i = 0
        out.reserveCapacity(t.count * 2)
        while i < t.count {
            if t[i] == first[0], at(i, first) {
                var k = i + first.count, n = 0
                while k < t.count, k < i + 13, t[k] >= 0x30, t[k] <= 0x39 { n = n * 10 + Int(t[k] - 0x30); k += 1 }
                if k > i + first.count, at(k, last), let w = with(n) {
                    out += w.utf8
                    i = k + last.count
                    continue
                }
            }
            out.append(t[i])
            i += 1
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// The marks in `s` as they were written (for code, names and descriptions).
    func source(_ s: String) -> String { Self.replace(s) { pieces.indices.contains($0) ? pieces[$0].source : nil } }
    /// The marks in finished HTML as what they stand for.
    func finish(_ html: String) -> String { Self.replace(html) { pieces.indices.contains($0) ? pieces[$0].html : nil } }

    // MARK: Lines

    /// Follows fenced code down the lines.
    private struct Fence {
        var char: Character?, count = 0, indent = 0
        /// Whether `line` is part of fenced code, its fences included.
        mutating func covers(_ line: Substring) -> Bool {
            var s = line, ind = 0
            while let c = s.first, c == " " || c == "\t" || c == ">" { s.removeFirst(); ind += 1 }
            if let ch = char {
                let n = s.prefix { $0 == ch }.count
                if n >= count, ind <= indent + 3, s.dropFirst(n).allSatisfy(\.isWhitespace) { char = nil }
                return true
            }
            // A fence can open a list item.
            let digits = s.prefix(10).prefix { $0.isASCII && $0.isNumber }.count
            if let m = s.dropFirst(digits).first, digits == 0 ? "-*+".contains(m) : ".)".contains(m) {
                let after = s.dropFirst(digits + 1), gap = after.prefix { $0 == " " || $0 == "\t" }.count
                if gap > 0 { s = after.dropFirst(gap); ind += digits + 1 + gap }
            }
            guard let c = s.first, c == "`" || c == "~" else { return false }
            let n = s.prefix { $0 == c }.count
            guard n >= 3, c == "~" || !s.dropFirst(n).contains("`") else { return false }
            char = c; count = n; indent = ind
            return true
        }
    }

    static func label(_ s: some StringProtocol) -> String { s.lowercased() }

    /// Takes the footnotes' texts out of the document. `first` is its first line's number.
    mutating func takeDefinitions(_ text: String, first: Int) -> Prepared {
        let all = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard text.contains("[^") else { return Prepared(text: text, lines: Array(first..<(first + all.count))) }
        var out: [Substring] = [], lines: [Int] = [], fence = Fence(), i = 0
        func blank(_ s: Substring) -> Bool { s.allSatisfy(\.isWhitespace) }
        func indented(_ s: Substring) -> Bool { s.hasPrefix("    ") || s.hasPrefix("\t") }
        while i < all.count {
            let l = all[i]
            if !fence.covers(l), let m = l.prefixMatch(of: #/[ ]{0,3}\[\^([^\]\s]+)\]:[ \t]*/#) {
                var d = Definition(lines: [String(l[m.range.upperBound...])], numbers: [first + i])
                i += 1
                var inner = Fence(), gap = false
                while i < all.count {
                    let n = all[i]
                    if blank(n) { gap = true }
                    else if indented(n) { gap = false }
                    // A line right below goes on with the paragraph, unless it starts something itself.
                    else if gap || n.firstMatch(of: #/^[ ]{0,3}(?:\[\^[^\]\s]+\]:|#{1,6}[ \t]|>|```|~~~|[-*+][ \t]|\d{1,9}[.)][ \t]|\$\$|(?:[-*_][ \t]*){3,}$)/#) != nil { break }
                    var s = n
                    if s.first == "\t" { s.removeFirst() } else { for _ in 0..<4 where s.first == " " { s.removeFirst() } }
                    _ = inner.covers(s)
                    d.lines.append(String(s))
                    d.numbers.append(first + i)
                    i += 1
                }
                let key = Self.label(m.output.1)
                if definitions[key] == nil { definitions[key] = d }
                out.append(""); lines.append(first + i - 1)
            } else {
                out.append(l); lines.append(first + i)
                i += 1
            }
        }
        return Prepared(text: out.joined(separator: "\n"), lines: lines)
    }

    /// The next footnote that's referred to, to write after the document. They can refer to others.
    func note(_ i: Int) -> Prepared? {
        guard i < notes.count, let d = definitions[notes[i].label] else { return nil }
        return Prepared(text: d.lines.joined(separator: "\n"), lines: d.numbers)
    }

    // MARK: Math and references

    /// Swaps math and references to footnotes for marks.
    mutating func prepare(_ p: Prepared) -> Prepared {
        guard p.text.utf8.contains(0x24) || !definitions.isEmpty else { return p }
        let t = Array(p.text.utf8), n = t.count
        var out: [UInt8] = [], lines: [Int] = [p.lines.first ?? 1], row = 0, i = 0
        out.reserveCapacity(n)
        var fence = Fence(), paragraph = -1
        func at(_ k: Int) -> UInt8 { k >= 0 && k < n ? t[k] : 0x0A }
        func space(_ c: UInt8) -> Bool { c == 0x20 || c == 0x09 || c == 0x0A }
        func word(_ c: UInt8) -> Bool { c >= 0x30 && c <= 0x39 || c >= 0x41 && c <= 0x5A || c >= 0x61 && c <= 0x7A || c >= 0x80 }
        func text(_ a: Int, _ b: Int) -> String { String(decoding: t[a..<b], as: UTF8.self) }
        func lineEnd(_ k: Int) -> Int { var j = k; while j < n, t[j] != 0x0A { j += 1 }; return j }
        /// Where the paragraph around `k` ends: the next empty line, or fenced code.
        func end(_ k: Int) -> Int {
            if k < paragraph { return paragraph }
            var j = lineEnd(k)
            while j < n {
                var q = j + 1
                while q < n, t[q] == 0x20 || t[q] == 0x09 || t[q] == 0x3E { q += 1 }
                if q >= n || t[q] == 0x0A || (at(q) == 0x60 || at(q) == 0x7E) && at(q + 1) == at(q) && at(q + 2) == at(q) { break }
                j = lineEnd(q)
            }
            paragraph = j
            return j
        }
        func copy(to j: Int) {
            while i < j {
                out.append(t[i])
                if t[i] == 0x0A { row += 1; lines.append(p.lines.indices.contains(row) ? p.lines[row] : (p.lines.last ?? 1)) }
                i += 1
            }
        }
        /// Swaps the text up to `j` for `html`. The lines inside it go.
        func swap(to j: Int, _ html: String) {
            out += Array(mark(html, text(i, j)).utf8)
            row += t[i..<j].count { $0 == 0x0A }
            i = j
        }
        /// Math text, without the quote marks its lines start with.
        func tex(_ a: Int, _ b: Int) -> String {
            let s = text(a, b)
            return s.contains("\n>") || s.contains("\n ") ? s.replacing(#/\n[ \t]*(?:>[ \t]*)*/#, with: "\n") : s
        }
        func find(_ s: [UInt8], from: Int, to e: Int) -> Int? {
            var k = from
            while k + s.count <= e {
                if t[k] == 0x5C, s[0] == 0x24 { k += 2; continue }
                if s.indices.allSatisfy({ t[k + $0] == s[$0] }) { return k }
                k += 1
            }
            return nil
        }
        while i < n {
            if i == 0 || t[i - 1] == 0x0A {
                let e = lineEnd(i)
                if fence.covers(Substring(text(i, e))) { copy(to: min(n, e + 1)); continue }
            }
            switch t[i] {
            case 0x5C: copy(to: min(n, i + 2))
            case 0x60:   // `code`
                var k = i
                while at(k) == 0x60 { k += 1 }
                let run = k - i, e = end(i)
                var q = k, to = k
                while q < e {
                    guard t[q] == 0x60 else { q += 1; continue }
                    var r = q
                    while at(r) == 0x60 { r += 1 }
                    if r - q == run { to = r; break }
                    q = r
                }
                copy(to: to)
            case 0x3C where word(at(i + 1)) || at(i + 1) == 0x2F || at(i + 1) == 0x21:   // <tag>, <https://…>, <!-- -->
                let comment = at(i + 1) == 0x21 && at(i + 2) == 0x2D
                if let k = comment ? find(Array("-->".utf8), from: i, to: n) : find([0x3E], from: i, to: end(i)) { copy(to: k + 1) } else { copy(to: i + 1) }
            case 0x5D where at(i + 1) == 0x28:   // [text](address)
                let e = end(i)
                var k = i + 2, depth = 1
                while k < e, depth > 0 {
                    if t[k] == 0x5C { k += 1 } else if t[k] == 0x28 { depth += 1 } else if t[k] == 0x29 { depth -= 1 }
                    k += 1
                }
                copy(to: depth == 0 ? min(k, n) : i + 2)
            case 0x68 where !word(at(i - 1)) && (find(Array("http://".utf8), from: i, to: min(n, i + 7)) ?? find(Array("https://".utf8), from: i, to: min(n, i + 8))) == i:
                var k = i
                while k < n, !space(t[k]), t[k] != 0x3C, t[k] != 0x29 { k += 1 }
                copy(to: k)
            case 0x5B where at(i + 1) == 0x5E && !definitions.isEmpty:   // [^1]
                var k = i + 2
                while k < n, !space(t[k]), t[k] != 0x5D { k += 1 }
                let key = Self.label(text(i + 2, k))
                guard at(k) == 0x5D, definitions[key] != nil else { copy(to: i + 1); continue }
                var at = notes.firstIndex { $0.label == key } ?? notes.count
                if at == notes.count { notes.append((key, 0)) }
                notes[at].uses += 1
                let use = notes[at].uses
                at += 1
                swap(to: k + 1, "<sup class=\"ref\"><a href=\"#fn-\(at)\" id=\"fnref-\(at)\(use > 1 ? "-\(use)" : "")\">\(at)</a></sup>")
            case 0x24:
                if at(i + 1) == 0x24 {   // $$ on its own lines, or in one $$
                    let s = i + 2
                    if at(s) != 0x24, let e = find([0x24, 0x24], from: s, to: end(i)), !t[s..<e].allSatisfy(space) {
                        swap(to: e + 2, TeX.html(tex(s, e), display: true))
                    } else {
                        var k = i
                        while at(k) == 0x24 { k += 1 }
                        copy(to: k)
                    }
                } else if at(i + 1) == 0x60, let e = find([0x60, 0x24], from: i + 2, to: end(i)), e > i + 2 {   // $`…`$
                    swap(to: e + 2, TeX.html(tex(i + 2, e), display: false))
                } else if !word(at(i - 1)) || i == 0, !space(at(i + 1)), let e = find([0x24], from: i + 1, to: end(i)), !space(t[e - 1]), !word(at(e + 1)), at(e + 1) != 0x24 {
                    swap(to: e + 1, TeX.html(tex(i + 1, e), display: false))   // $x$, but not $5 or $10
                } else { copy(to: i + 1) }
            default: copy(to: i + 1)
            }
        }
        return Prepared(text: String(decoding: out, as: UTF8.self), lines: lines)
    }
}
