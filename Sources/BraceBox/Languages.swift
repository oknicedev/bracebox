import AppKit

/// What a highlighted piece of code is; each maps to one of the theme's colours.
enum CodeKind { case comment, string, number, keyword, tag, attribute, punctuation, entity }

/// Colors JavaScript/TypeScript, HTML, CSS, XML (SVG, DASH manifests, TTML), YAML, HLS playlists
/// and subtitles (WebVTT, SRT, SBV, ASS/SSA) with temporary attributes: display only, like the
/// shell highlighter. The whole document is colored (it re-runs shortly after typing stops), up to
/// `maxLength` characters (about 0.3 s of work at that size, so edits stay smooth).
enum CodeHighlighter {
    static let maxLength = 1_000_000

    static func color(_ kind: CodeKind, _ t: Theme) -> NSColor {
        switch kind {
        case .comment: return t.dim == .tertiaryLabelColor ? .secondaryLabelColor : t.dim
        case .string: return t.string
        case .number, .entity: return t.number
        case .keyword, .attribute: return t.literal
        case .tag: return t.key
        case .punctuation: return t.punctuation
        }
    }

    static func apply(to tv: NSTextView, theme t: Theme, syntax: Syntax) {
        guard let lm = tv.layoutManager else { return }
        let ns = tv.string as NSString
        lm.removeTemporaryAttribute(.foregroundColor, forCharacterRange: NSRange(location: 0, length: ns.length))
        guard ns.length <= maxLength else { return }
        for (range, kind) in tokens(ns, syntax: syntax) {
            lm.addTemporaryAttribute(.foregroundColor, value: color(kind, t), forCharacterRange: range)
        }
    }

    /// The pieces of a markdown code block in a language named as on its fence.
    static func fenced(_ ns: NSString, language: String) -> [(NSRange, CodeKind)] {
        guard let lexer = Lex.fenceLexer(language) else { return [] }
        let s = CodeText(ns)
        var out = Tokens()
        lexer(s, 0..<s.n, &out)
        return out.items
    }

    static func tokens(_ ns: NSString, syntax: Syntax) -> [(NSRange, CodeKind)] {
        let s = CodeText(ns)
        var out = Tokens()
        let all = 0..<s.n
        switch syntax {
        case .javascript: Lex.js(s, all, &out, ts: false)
        case .typescript: Lex.js(s, all, &out, ts: true)
        case .html: Lex.markup(s, all, &out, html: true)
        case .xml, .svg, .dash, .ttml, .vast, .vmap: Lex.markup(s, all, &out, html: false)
        case .css: Lex.css(s, all, &out)
        case .yaml: Lex.yaml(s, all, &out)
        case .m3u8: Lex.m3u8(s, all, &out)
        case .webvtt: Lex.webvtt(s, all, &out)
        case .srt, .sbv: Lex.srt(s, all, &out)
        case .ass: Lex.ass(s, all, &out)
        case .python: Lex.python(s, all, &out)
        case .markdown: Lex.markdown(s, all, &out)
        case .todo:
            Lex.markdown(s, all, &out)
            for l in TodoList(ns).lines where l.isItem {   // boxes however they're spaced; finished items dimmed
                out.add(l.range.location, l.box.location - 1, .punctuation)
                out.add(l.box.location - 1, NSMaxRange(l.box) + 1, .keyword)
                if l.isChecked { out.add(l.content.location, NSMaxRange(l.content), .comment) }
            }
        case .csv, .tsv:   // each column in a colour of its own, so they can be told apart
            let t = DelimitedText(ns), kinds: [CodeKind?] = [nil, .tag, .string, .number, .keyword]
            for r in 0..<t.rows {
                for (c, f) in t.fields(r).enumerated() {
                    if let k = kinds[c % kinds.count] { out.add(f.range.location, NSMaxRange(f.range), k) }
                    if c > 0 { out.add(f.range.location - 1, f.range.location, .punctuation) }
                }
            }
        case .shell, .diff: break
        }
        switch syntax {
        case .vast, .vmap, .m3u8, .dash, .xml: Lex.macros(s, all, &out)
        default: break
        }
        return out.items
    }
}

/// The text as UTF-16 units, with out-of-range reads giving 0 (so look-ahead needs no bounds checks).
struct CodeText {
    let buf: [unichar]
    let n: Int
    init(_ ns: NSString) {
        n = ns.length
        var b = [unichar](repeating: 0, count: n)
        ns.getCharacters(&b, range: NSRange(location: 0, length: n))
        buf = b
    }
    @inline(__always) subscript(i: Int) -> unichar { i >= 0 && i < n ? buf[i] : 0 }
    func string(_ a: Int, _ b: Int) -> String { a < b ? String(utf16CodeUnits: Array(buf[a..<b]), count: b - a) : "" }
    /// Whether the text at `i` starts with `s` (ASCII; `fold` ignores case).
    func has(_ s: String, at i: Int, fold: Bool = false) -> Bool {
        var k = i
        for u in s.utf16 {
            var c = self[k]
            if fold, c >= 0x41, c <= 0x5A { c += 0x20 }
            if c != u { return false }
            k += 1
        }
        return true
    }
    /// The end of the line holding `i` (the index of its line break, or `limit`).
    func lineEnd(_ i: Int, _ limit: Int) -> Int {
        var j = i
        while j < limit && buf[j] != 0x0A && buf[j] != 0x0D { j += 1 }
        return j
    }
    /// The index after the first occurrence of `s` at or after `i` (or `limit`).
    func after(_ s: String, from i: Int, _ limit: Int) -> Int {
        let first = s.utf16.first!
        var j = i
        while j < limit {
            if buf[j] == first && has(s, at: j) { return min(j + s.utf16.count, limit) }
            j += 1
        }
        return limit
    }
}

struct Tokens {
    var items: [(NSRange, CodeKind)] = []
    mutating func add(_ a: Int, _ b: Int, _ k: CodeKind) {
        if b > a { items.append((NSRange(location: a, length: b - a), k)) }
    }
}

@inline(__always) private func isDigit(_ c: unichar) -> Bool { c >= 0x30 && c <= 0x39 }
@inline(__always) private func isAlpha(_ c: unichar) -> Bool { (c >= 0x61 && c <= 0x7A) || (c >= 0x41 && c <= 0x5A) }
@inline(__always) private func isSpace(_ c: unichar) -> Bool { c == 0x20 || c == 0x09 }
@inline(__always) private func isBreak(_ c: unichar) -> Bool { c == 0x0A || c == 0x0D }
@inline(__always) private func isHex(_ c: unichar) -> Bool { isDigit(c) || (c >= 0x61 && c <= 0x66) || (c >= 0x41 && c <= 0x46) }
/// Identifier characters: letters, digits, _ and $ (and anything beyond ASCII).
@inline(__always) private func isIdent(_ c: unichar) -> Bool { isAlpha(c) || isDigit(c) || c == 0x5F || c == 0x24 || c > 0x7F }

private enum Lex {
    // MARK: JavaScript / TypeScript

    static let jsKeywords: Set<String> = [
        "break", "case", "catch", "class", "const", "continue", "debugger", "default", "delete", "do", "else",
        "export", "extends", "finally", "for", "function", "if", "import", "in", "instanceof", "let", "new",
        "return", "super", "switch", "this", "throw", "try", "typeof", "var", "void", "while", "with", "yield",
        "async", "await", "of", "static", "get", "set", "from", "as", "true", "false", "null", "undefined",
        "NaN", "Infinity",
    ]
    static let tsKeywords: Set<String> = jsKeywords.union([
        "interface", "type", "enum", "implements", "declare", "namespace", "module", "readonly", "private",
        "public", "protected", "abstract", "keyof", "infer", "is", "satisfies", "override", "unique", "never",
        "unknown", "any", "string", "number", "boolean", "symbol", "bigint", "object",
    ])
    /// After these a `/` starts a regular expression, not a division.
    static let beforeRegex: Set<String> = [
        "return", "typeof", "case", "in", "of", "new", "delete", "void", "throw", "else", "do", "yield", "await", "instanceof",
    ]

    static func js(_ t: CodeText, _ r: Range<Int>, _ out: inout Tokens, ts: Bool) {
        let keywords = ts ? tsKeywords : jsKeywords
        let end = r.upperBound
        var i = r.lowerBound
        var regexOK = true          // a `/` here would start a regex
        var lastWord = ""
        while i < end {
            let c = t[i]
            if isSpace(c) || isBreak(c) { i += 1; continue }
            if c == 0x2F, t[i + 1] == 0x2F {   // // comment
                let j = t.lineEnd(i, end)
                out.add(i, j, .comment); i = j; continue
            }
            if c == 0x2F, t[i + 1] == 0x2A {   // /* comment */
                let j = t.after("*/", from: i + 2, end)
                out.add(i, j, .comment); i = j; continue
            }
            if c == 0x22 || c == 0x27 {   // "…" '…'
                var j = i + 1
                while j < end && t[j] != c && !isBreak(t[j]) { j += t[j] == 0x5C ? 2 : 1 }
                j = min(j + 1, end)
                out.add(i, j, .string); i = j; regexOK = false; continue
            }
            if c == 0x60 { i = template(t, i, end, &out, ts: ts); regexOK = false; continue }
            if c == 0x2F, regexOK {   // /regex/flags
                var j = i + 1, inClass = false
                while j < end && !isBreak(t[j]) {
                    let d = t[j]
                    if d == 0x5C { j += 2; continue }
                    if d == 0x5B { inClass = true } else if d == 0x5D { inClass = false } else if d == 0x2F && !inClass { break }
                    j += 1
                }
                if t[j] == 0x2F, j < end {
                    j += 1
                    while j < end && isAlpha(t[j]) { j += 1 }
                    out.add(i, j, .string); i = j; regexOK = false; continue
                }
                i += 1; continue
            }
            if isDigit(c) || (c == 0x2E && isDigit(t[i + 1])) {
                var j = i + 1
                let hex = c == 0x30 && (t[j] == 0x78 || t[j] == 0x58)
                while j < end {
                    let d = t[j]
                    if isIdent(d) || d == 0x2E { j += 1 } else if (d == 0x2B || d == 0x2D) && !hex && (t[j - 1] == 0x65 || t[j - 1] == 0x45) { j += 1 } else { break }
                }
                out.add(i, j, .number); i = j; regexOK = false; continue
            }
            if isIdent(c) {
                var j = i + 1
                while j < end && isIdent(t[j]) { j += 1 }
                let w = t.string(i, j)
                var p = i - 1
                while p >= r.lowerBound && (isSpace(t[p]) || isBreak(t[p])) { p -= 1 }
                let afterDot = p >= r.lowerBound && t[p] == 0x2E && t[p - 1] != 0x2E
                var q = j
                while q < end && isSpace(t[q]) { q += 1 }
                if !afterDot && keywords.contains(w) {
                    out.add(i, j, .keyword)
                    regexOK = beforeRegex.contains(w)
                } else {
                    if t[q] == 0x28 || lastWord == "function" || lastWord == "class" || lastWord == "interface" || lastWord == "type" {
                        out.add(i, j, .tag)   // a function (or class/type) name
                    }
                    regexOK = false
                }
                lastWord = w
                i = j; continue
            }
            switch c {
            case 0x7B, 0x7D, 0x28, 0x29, 0x5B, 0x5D, 0x3B, 0x2C:
                out.add(i, i + 1, .punctuation)
                regexOK = !(c == 0x29 || c == 0x5D)
            default:
                regexOK = true
            }
            lastWord = ""
            i += 1
        }
    }

    /// A `template ${expression}` string starting at `i`: the text parts as strings, the expressions as code.
    static func template(_ t: CodeText, _ i: Int, _ end: Int, _ out: inout Tokens, ts: Bool) -> Int {
        var j = i + 1, seg = i
        while j < end && t[j] != 0x60 {
            if t[j] == 0x5C { j += 2; continue }
            if t[j] == 0x24, t[j + 1] == 0x7B {
                out.add(seg, j + 2, .string)
                var k = j + 2, depth = 1
                while k < end {
                    let d = t[k]
                    if d == 0x7B { depth += 1 } else if d == 0x7D { depth -= 1; if depth == 0 { break } }
                    else if d == 0x22 || d == 0x27 || d == 0x60 {   // skip nested strings
                        var m = k + 1
                        while m < end && t[m] != d { m += t[m] == 0x5C ? 2 : 1 }
                        k = m
                    }
                    k += 1
                }
                js(t, (j + 2)..<min(k, end), &out, ts: ts)
                seg = min(k, end)
                j = min(k + 1, end)
                continue
            }
            j += 1
        }
        j = min(j + 1, end)
        out.add(seg, j, .string)
        return j
    }

    // MARK: CSS

    static func css(_ t: CodeText, _ r: Range<Int>, _ out: inout Tokens) {
        enum Mode { case selector, property, value, atRule }
        let end = r.upperBound
        var i = r.lowerBound
        var depth = 0
        var mode = Mode.selector
        var statementStart = true
        func identEnd(_ a: Int) -> Int {
            var j = a
            while j < end, case let d = t[j], isAlpha(d) || isDigit(d) || d == 0x2D || d == 0x5F || d > 0x7F { j += 1 }
            return j
        }
        while i < end {
            let c = t[i]
            if isSpace(c) || isBreak(c) { i += 1; continue }
            if c == 0x2F, t[i + 1] == 0x2A { let j = t.after("*/", from: i + 2, end); out.add(i, j, .comment); i = j; continue }
            if c == 0x2F, t[i + 1] == 0x2F, depth > 0 || mode != .value {   // // comment (SCSS, Less)
                let j = t.lineEnd(i, end); out.add(i, j, .comment); i = j; continue
            }
            if statementStart {
                statementStart = false
                if c == 0x40 { mode = .atRule } else if depth == 0 { mode = .selector } else {
                    // Inside a block: a nested rule if a `{` comes before the next `;` or `}`.
                    var j = i
                    while j < end && t[j] != 0x7B && t[j] != 0x3B && t[j] != 0x7D { j += 1 }
                    mode = t[j] == 0x7B && j < end ? .selector : .property
                }
            }
            if c == 0x22 || c == 0x27 {
                var j = i + 1
                while j < end && t[j] != c && !isBreak(t[j]) { j += t[j] == 0x5C ? 2 : 1 }
                j = min(j + 1, end)
                out.add(i, j, .string); i = j; continue
            }
            switch c {
            case 0x7B:
                out.add(i, i + 1, .punctuation); depth += 1; statementStart = true; i += 1; continue
            case 0x7D:
                out.add(i, i + 1, .punctuation); depth = max(0, depth - 1); statementStart = true; i += 1; continue
            case 0x3B:
                out.add(i, i + 1, .punctuation); statementStart = true; i += 1; continue
            case 0x40:   // @media, @import, @keyframes…
                let j = identEnd(i + 1); out.add(i, j, .keyword); i = j; continue
            default: break
            }
            switch mode {
            case .selector:
                if c == 0x2E || c == 0x23 || c == 0x26 {   // .class #id &
                    let j = identEnd(i + 1); out.add(i, j, .tag); i = j; continue
                }
                if c == 0x3A {   // :hover ::before
                    var j = i + 1
                    if t[j] == 0x3A { j += 1 }
                    j = identEnd(j); out.add(i, j, .attribute); i = j; continue
                }
                if c == 0x5B {   // [attr=value]
                    var j = i + 1
                    while j < end && t[j] != 0x5D && !isBreak(t[j]) { j += 1 }
                    j = min(j + 1, end); out.add(i, j, .attribute); i = j; continue
                }
                if isAlpha(c) || c == 0x2A || c == 0x2D || c == 0x5F {
                    let j = c == 0x2A ? i + 1 : identEnd(i); out.add(i, j, .tag); i = j; continue
                }
                if c == 0x2C || c == 0x3E || c == 0x2B || c == 0x7E { out.add(i, i + 1, .punctuation) }
                i += 1
            case .property:
                if c == 0x3A { out.add(i, i + 1, .punctuation); mode = .value; i += 1; continue }
                if isAlpha(c) || c == 0x2D || c == 0x5F || c == 0x24 {
                    let j = identEnd(i + 1); out.add(i, j, .attribute); i = j; continue
                }
                i += 1
            case .value, .atRule:
                if isDigit(c) || ((c == 0x2D || c == 0x2B || c == 0x2E) && (isDigit(t[i + 1]) || (t[i + 1] == 0x2E && isDigit(t[i + 2])))) {
                    var j = i + 1
                    while j < end, case let d = t[j], isDigit(d) || d == 0x2E || isAlpha(d) || d == 0x25 { j += 1 }
                    out.add(i, j, .number); i = j; continue
                }
                if c == 0x23, mode == .value {   // #fff
                    var j = i + 1
                    while j < end && isHex(t[j]) { j += 1 }
                    out.add(i, j, .number); i = j; continue
                }
                if c == 0x21 {   // !important
                    let j = identEnd(i + 1); out.add(i, j, .keyword); i = j; continue
                }
                if isAlpha(c) || c == 0x2D || c == 0x5F || c == 0x24 {
                    let j = identEnd(i + 1)
                    let w = t.string(i, j).lowercased()
                    if t[j] == 0x28 {
                        if w == "url" {   // url(…) as one string
                            var k = j + 1
                            while k < end && t[k] != 0x29 && !isBreak(t[k]) { k += 1 }
                            k = min(k + 1, end); out.add(i, k, .string); i = k; continue
                        }
                        out.add(i, j, .tag)   // rgb( var( calc(
                    } else if mode == .atRule {
                        var q = j
                        while isSpace(t[q]) { q += 1 }
                        if t[q] == 0x3A { out.add(i, j, .attribute) }   // (max-width: 600px)
                    } else if c == 0x24 {
                        out.add(i, j, .attribute)   // $scss-variable
                    }
                    i = j; continue
                }
                if c == 0x28 || c == 0x29 || c == 0x2C || c == 0x3A { out.add(i, i + 1, .punctuation) }
                i += 1
            }
        }
    }

    // MARK: HTML / XML (SVG, DASH, TTML)

    static func markup(_ t: CodeText, _ r: Range<Int>, _ out: inout Tokens, html: Bool) {
        let end = r.upperBound
        var i = r.lowerBound
        func isNameChar(_ d: unichar) -> Bool { isAlpha(d) || isDigit(d) || d == 0x2D || d == 0x5F || d == 0x3A || d == 0x2E || d > 0x7F }
        /// Attributes from `j` to the tag's end; returns the index after it and whether it was `/>`.
        func attributes(_ start: Int, closer: unichar = 0x3E) -> (Int, Bool) {
            var j = start
            while j < end {
                let d = t[j]
                if d == closer || (closer == 0x3E && d == 0x3E) {
                    out.add(j, j + 1, .punctuation); return (j + 1, false)
                }
                if (d == 0x2F || d == 0x3F) && t[j + 1] == 0x3E { out.add(j, j + 2, .punctuation); return (j + 2, d == 0x2F) }
                if d == 0x3C { return (j, false) }   // broken tag: let the next one start here
                if isNameChar(d) {
                    var k = j + 1
                    while k < end && isNameChar(t[k]) { k += 1 }
                    out.add(j, k, .attribute); j = k; continue
                }
                if d == 0x3D { out.add(j, j + 1, .punctuation); j += 1; continue }
                if d == 0x22 || d == 0x27 {
                    var k = j + 1
                    while k < end && t[k] != d { k += 1 }
                    k = min(k + 1, end); out.add(j, k, .string); j = k; continue
                }
                j += 1
            }
            return (end, false)
        }
        while i < end {
            let c = t[i]
            if c == 0x3C {
                if t.has("<!--", at: i) { let j = t.after("-->", from: i + 4, end); out.add(i, j, .comment); i = j; continue }
                if t.has("<![CDATA[", at: i) {
                    out.add(i, i + 9, .punctuation)
                    let j = t.after("]]>", from: i + 9, end)
                    out.add(i + 9, max(i + 9, j - 3), .string); out.add(max(i + 9, j - 3), j, .punctuation); i = j; continue
                }
                if t[i + 1] == 0x21 || t[i + 1] == 0x3F {   // <!DOCTYPE …> <?xml …?>
                    out.add(i, i + 2, .punctuation)
                    var j = i + 2
                    while j < end && isNameChar(t[j]) { j += 1 }
                    out.add(i + 2, j, .keyword)
                    i = attributes(j).0; continue
                }
                if t[i + 1] == 0x2F, isNameChar(t[i + 2]) {   // </name>
                    out.add(i, i + 2, .punctuation)
                    var j = i + 2
                    while j < end && isNameChar(t[j]) { j += 1 }
                    out.add(i + 2, j, .tag)
                    while j < end && (isSpace(t[j]) || isBreak(t[j])) { j += 1 }
                    if t[j] == 0x3E { out.add(j, j + 1, .punctuation); j += 1 }
                    i = j; continue
                }
                if isAlpha(t[i + 1]) || t[i + 1] == 0x5F || t[i + 1] > 0x7F {   // <name attr="…">
                    out.add(i, i + 1, .punctuation)
                    var j = i + 1
                    while j < end && isNameChar(t[j]) { j += 1 }
                    out.add(i + 1, j, .tag)
                    let name = t.string(i + 1, j).lowercased()
                    let (after, selfClosing) = attributes(j)
                    i = after
                    if html, !selfClosing, name == "script" || name == "style" {
                        // Embedded code, up to the closing tag.
                        var k = i
                        while k < end && !(t[k] == 0x3C && t[k + 1] == 0x2F && t.has(name, at: k + 2, fold: true)) { k += 1 }
                        if name == "script" { js(t, i..<k, &out, ts: false) } else { css(t, i..<k, &out) }
                        i = k
                    }
                    continue
                }
                i += 1; continue
            }
            if c == 0x26 {   // &amp; &#160; &#x2014;
                var j = i + 1
                if t[j] == 0x23 { j += 1 }
                while j < end && j - i < 12 && (isAlpha(t[j]) || isDigit(t[j])) { j += 1 }
                if t[j] == 0x3B, j > i + 1 { out.add(i, j + 1, .entity); i = j + 1; continue }
            }
            i += 1
        }
    }

    // MARK: YAML

    static let yamlLiterals: Set<String> = [
        "true", "false", "yes", "no", "on", "off", "null", "~", "True", "False", "TRUE", "FALSE",
        "Yes", "No", "YES", "NO", "On", "Off", "ON", "OFF", "Null", "NULL",
    ]

    static func isYAMLNumber(_ s: String) -> Bool {
        if [".inf", "-.inf", "+.inf", ".nan", ".Inf", ".NaN", ".INF", ".NAN"].contains(s) { return true }
        if s.hasPrefix("0x") || s.hasPrefix("0o") { return s.count > 2 && s.dropFirst(2).allSatisfy(\.isHexDigit) }
        var digits = 0
        for (k, ch) in s.enumerated() {
            if ch.isASCII, ch.isNumber { digits += 1; continue }
            if ch == "_" || ch == "." { continue }
            if (ch == "-" || ch == "+") && k == 0 { continue }
            if ch == "e" || ch == "E" { continue }
            if (ch == "-" || ch == "+"), k > 0 { continue }
            return false
        }
        return digits > 0 && !s.contains(":")
    }

    static func yaml(_ t: CodeText, _ r: Range<Int>, _ out: inout Tokens) {
        let end = r.upperBound
        var i = r.lowerBound
        var blockIndent: Int?   // inside a | or > block scalar started at this indent
        /// A scalar value from `p` to the line end (or a comment).
        func scalar(_ p0: Int, _ lineEnd: Int, flow: Bool) -> Int {
            var p = p0
            while p < lineEnd && isSpace(t[p]) { p += 1 }
            guard p < lineEnd else { return p }
            let c = t[p]
            if c == 0x22 || c == 0x27 {
                var q = p + 1
                while q < lineEnd && t[q] != c { q += (c == 0x22 && t[q] == 0x5C) ? 2 : 1 }
                q = min(q + 1, lineEnd); out.add(p, q, .string); return q
            }
            var q = p
            while q < lineEnd {
                if t[q] == 0x23 && q > p && isSpace(t[q - 1]) { break }
                if flow && (t[q] == 0x2C || t[q] == 0x5D || t[q] == 0x7D) { break }
                if flow && t[q] == 0x3A && (isSpace(t[q + 1]) || t[q + 1] == 0x2C) { break }
                q += 1
            }
            var e = q
            while e > p && isSpace(t[e - 1]) { e -= 1 }
            let w = t.string(p, e)
            out.add(p, e, yamlLiterals.contains(w) ? .keyword : isYAMLNumber(w) ? .number : .string)
            return q
        }
        while i < end {
            let lineEnd = t.lineEnd(i, end)
            defer { i = lineEnd; while i < end && isBreak(t[i]) { i += 1 } }
            var indent = 0
            while i + indent < lineEnd && t[i + indent] == 0x20 { indent += 1 }
            var p = i + indent
            if let bi = blockIndent {
                if p >= lineEnd { continue }
                if indent > bi { out.add(p, lineEnd, .string); continue }
                blockIndent = nil
            }
            guard p < lineEnd else { continue }
            if indent == 0, t.has("---", at: p) || t.has("...", at: p), p + 3 == lineEnd || isSpace(t[p + 3]) {
                out.add(p, p + 3, .punctuation); p += 3
                while p < lineEnd && isSpace(t[p]) { p += 1 }
            }
            if t[p] == 0x23 { out.add(p, lineEnd, .comment); continue }
            if t[p] == 0x25 { out.add(p, lineEnd, .keyword); continue }   // %YAML directive
            while p < lineEnd, t[p] == 0x2D, p + 1 == lineEnd || isSpace(t[p + 1]) {   // "- " list items
                out.add(p, p + 1, .punctuation); p += 1
                while p < lineEnd && isSpace(t[p]) { p += 1 }
            }
            // key:
            var q = p
            var keyEnd = -1
            if t[p] == 0x22 || t[p] == 0x27 {
                let quote = t[p]
                q = p + 1
                while q < lineEnd && t[q] != quote { q += 1 }
                q += 1
                var k = q
                while k < lineEnd && isSpace(t[k]) { k += 1 }
                if t[k] == 0x3A, k + 1 >= lineEnd || isSpace(t[k + 1]) { keyEnd = q; q = k }
            } else if !"[{|>&*!".utf16.contains(t[p]) {
                while q < lineEnd {
                    if t[q] == 0x3A, q + 1 >= lineEnd || isSpace(t[q + 1]) { keyEnd = q; break }
                    if t[q] == 0x23, q > p, isSpace(t[q - 1]) { break }
                    q += 1
                }
                var e = keyEnd
                while e > p, isSpace(t[e - 1]) { e -= 1 }
                if keyEnd >= 0 { keyEnd = e }
            }
            if keyEnd >= 0 {
                out.add(p, keyEnd, .tag)
                while t[q] != 0x3A { q += 1 }
                out.add(q, q + 1, .punctuation)
                p = q + 1
            }
            // value
            while p < lineEnd {
                while p < lineEnd && isSpace(t[p]) { p += 1 }
                guard p < lineEnd else { break }
                let c = t[p]
                if c == 0x23 { out.add(p, lineEnd, .comment); break }
                if c == 0x7C || c == 0x3E {   // | > block scalars
                    var e = p + 1
                    while e < lineEnd, case let d = t[e], d == 0x2B || d == 0x2D || isDigit(d) { e += 1 }
                    out.add(p, e, .punctuation); blockIndent = indent; p = e; continue
                }
                if c == 0x26 || c == 0x2A || c == 0x21 {   // &anchor *alias !tag
                    var e = p + 1
                    while e < lineEnd && !isSpace(t[e]) && t[e] != 0x2C && t[e] != 0x5D && t[e] != 0x7D { e += 1 }
                    out.add(p, e, .keyword); p = e; continue
                }
                if c == 0x5B || c == 0x7B {   // flow collections
                    var e = p
                    while e < lineEnd {
                        let d = t[e]
                        if d == 0x23, isSpace(t[e - 1]) { out.add(e, lineEnd, .comment); e = lineEnd; break }
                        if d == 0x5B || d == 0x5D || d == 0x7B || d == 0x7D || d == 0x2C || d == 0x3A {
                            out.add(e, e + 1, .punctuation); e += 1; continue
                        }
                        if isSpace(d) { e += 1; continue }
                        let s = scalar(e, lineEnd, flow: true)
                        e = max(s, e + 1)
                    }
                    p = e; continue
                }
                p = scalar(p, lineEnd, flow: false)
            }
        }
    }

    // MARK: HLS playlists (M3U8)

    static func m3u8(_ t: CodeText, _ r: Range<Int>, _ out: inout Tokens) {
        let end = r.upperBound
        var i = r.lowerBound
        func isAttrName(_ d: unichar) -> Bool { (d >= 0x41 && d <= 0x5A) || isDigit(d) || d == 0x2D }
        func value(_ a: Int, _ b: Int) {
            let w = t.string(a, b)
            let numeric = !w.isEmpty && w.unicodeScalars.allSatisfy { "0123456789.-x@".unicodeScalars.contains($0) }
            let hex = w.hasPrefix("0x") || w.hasPrefix("0X")
            out.add(a, b, numeric || hex ? .number : .keyword)
        }
        while i < end {
            let lineEnd = t.lineEnd(i, end)
            defer { i = lineEnd; while i < end && isBreak(t[i]) { i += 1 } }
            var p = i
            while p < lineEnd && isSpace(t[p]) { p += 1 }
            guard p < lineEnd else { continue }
            if t[p] != 0x23 { out.add(p, lineEnd, .string); continue }   // a URI
            guard t.has("#EXT", at: p) else { out.add(p, lineEnd, .comment); continue }
            var q = p
            while q < lineEnd && t[q] != 0x3A { q += 1 }
            out.add(p, q, .tag)
            guard q < lineEnd else { continue }
            out.add(q, q + 1, .punctuation)
            let tag = t.string(p, q)
            q += 1
            if tag == "#EXTINF" {   // #EXTINF:10.0,Title
                var c = q
                while c < lineEnd && t[c] != 0x2C { c += 1 }
                out.add(q, c, .number)
                if c < lineEnd { out.add(c, c + 1, .punctuation); out.add(c + 1, lineEnd, .string) }
                continue
            }
            // Attribute list: NAME=value,NAME="value",… or plain values.
            while q < lineEnd {
                let d = t[q]
                if isSpace(d) { q += 1; continue }
                if d == 0x2C { out.add(q, q + 1, .punctuation); q += 1; continue }
                if d == 0x22 {
                    var e = q + 1
                    while e < lineEnd && t[e] != 0x22 { e += 1 }
                    e = min(e + 1, lineEnd); out.add(q, e, .string); q = e; continue
                }
                var e = q
                while e < lineEnd && isAttrName(t[e]) { e += 1 }
                if e > q, t[e] == 0x3D {
                    out.add(q, e, .attribute); out.add(e, e + 1, .punctuation)
                    q = e + 1
                    if t[q] == 0x22 { continue }
                    var v = q
                    while v < lineEnd && t[v] != 0x2C { v += 1 }
                    value(q, v); q = v; continue
                }
                var v = q
                while v < lineEnd && t[v] != 0x2C { v += 1 }
                value(q, v); q = v
            }
        }
    }

    // MARK: Subtitles

    /// Timestamps (`00:01:02.345`, `00:01:02,345`, `0:01:02.34`): digits with `:` `.` `,` between.
    static func timestamps(_ t: CodeText, _ a: Int, _ b: Int, _ out: inout Tokens) {
        var p = a
        while p < b {
            if isDigit(t[p]) {
                var e = p
                var seps = 0
                while e < b, case let d = t[e], isDigit(d) || ((d == 0x3A || d == 0x2E || d == 0x2C) && isDigit(t[e + 1])) {
                    if !isDigit(d) { seps += 1 }
                    e += 1
                }
                if seps > 0 { out.add(p, e, .number) }
                p = e; continue
            }
            p += 1
        }
    }

    /// A WebVTT/SRT timing line: timestamps, the arrow, then `name:value` cue settings.
    static func timing(_ t: CodeText, _ a: Int, _ b: Int, _ out: inout Tokens) {
        let arrow = t.after("-->", from: a, b)
        timestamps(t, a, arrow - 3, &out)
        out.add(arrow - 3, arrow, .punctuation)
        var p = arrow
        while p < b && isSpace(t[p]) { p += 1 }
        var e = p
        while e < b && (isDigit(t[e]) || t[e] == 0x3A || t[e] == 0x2E || t[e] == 0x2C) { e += 1 }
        out.add(p, e, .number)
        settings(t, e, b, &out)
    }

    /// `name:value` pairs separated by spaces (cue and region settings, SRT coordinates).
    static func settings(_ t: CodeText, _ a: Int, _ b: Int, _ out: inout Tokens) {
        var p = a
        while p < b {
            while p < b && isSpace(t[p]) { p += 1 }
            var e = p
            while e < b && !isSpace(t[e]) { e += 1 }
            var colon = p
            while colon < e && t[colon] != 0x3A && t[colon] != 0x3D { colon += 1 }
            if colon < e {
                out.add(p, colon, .attribute); out.add(colon, colon + 1, .punctuation); out.add(colon + 1, e, .string)
            }
            p = e
        }
    }

    /// Cue text: `<b>`, `<c.yellow>`, `<v Speaker>`, `<00:00:05.000>`, `{\an8}`, `&amp;`.
    static func cueText(_ t: CodeText, _ a: Int, _ b: Int, _ out: inout Tokens) {
        var p = a
        while p < b {
            let c = t[p]
            if c == 0x3C {
                var e = p + 1
                while e < b && t[e] != 0x3E { e += 1 }
                guard e < b else { p += 1; continue }
                out.add(p, p + 1, .punctuation)
                var n = p + 1
                if t[n] == 0x2F { out.add(n, n + 1, .punctuation); n += 1 }
                if isDigit(t[n]) { out.add(n, e, .number) } else {
                    var k = n
                    while k < e && !isSpace(t[k]) && t[k] != 0x3D { k += 1 }
                    out.add(n, k, .tag)
                    if k < e { out.add(k, e, .string) }   // <v Speaker>, <font color="…">
                }
                out.add(e, e + 1, .punctuation)
                p = e + 1; continue
            }
            if c == 0x7B, t[p + 1] == 0x5C {   // {\an8} override
                var e = p + 1
                while e < b && t[e] != 0x7D { e += 1 }
                e = min(e + 1, b); out.add(p, e, .keyword); p = e; continue
            }
            if c == 0x5C, t[p + 1] == 0x4E || t[p + 1] == 0x6E || t[p + 1] == 0x68 {   // ASS \N \n \h
                out.add(p, p + 2, .entity); p += 2; continue
            }
            if c == 0x26 {
                var e = p + 1
                if t[e] == 0x23 { e += 1 }
                while e < b && e - p < 10 && (isAlpha(t[e]) || isDigit(t[e])) { e += 1 }
                if t[e] == 0x3B, e > p + 1 { out.add(p, e + 1, .entity); p = e + 1; continue }
            }
            p += 1
        }
    }

    /// The lines of the text as (start, end) pairs, ends excluding line breaks.
    static func lines(_ t: CodeText, _ r: Range<Int>) -> [(Int, Int)] {
        var out: [(Int, Int)] = []
        var i = r.lowerBound
        while i < r.upperBound {
            let e = t.lineEnd(i, r.upperBound)
            out.append((i, e))
            i = e
            if i < r.upperBound, t[i] == 0x0D { i += 1 }
            if i < r.upperBound, t[i] == 0x0A { i += 1 }
        }
        return out
    }

    static func isBlank(_ t: CodeText, _ l: (Int, Int)) -> Bool { (l.0..<l.1).allSatisfy { isSpace(t[$0]) } }

    static func webvtt(_ t: CodeText, _ r: Range<Int>, _ out: inout Tokens) {
        enum Block { case none, header, note, style, region, cue }
        var block = Block.none
        var lineInBlock = 0
        var first = true
        for l in lines(t, r) {
            if isBlank(t, l) { block = .none; lineInBlock = 0; continue }
            defer { lineInBlock += 1; first = false }
            if block == .none {
                if first, t.has("WEBVTT", at: l.0) {
                    block = .header
                    out.add(l.0, l.0 + 6, .keyword); out.add(l.0 + 6, l.1, .comment); continue
                }
                if t.has("NOTE", at: l.0) { block = .note }
                else if t.has("STYLE", at: l.0) { block = .style; out.add(l.0, l.1, .keyword); continue }
                else if t.has("REGION", at: l.0) { block = .region; out.add(l.0, l.1, .keyword); continue }
                else { block = .cue }
            }
            let hasArrow = t.after("-->", from: l.0, l.1) < l.1 || t.has("-->", at: max(l.0, l.1 - 3))
            switch block {
            case .header:
                var colon = l.0
                while colon < l.1 && t[colon] != 0x3A { colon += 1 }
                if colon < l.1 { out.add(l.0, colon, .attribute); out.add(colon, colon + 1, .punctuation); out.add(colon + 1, l.1, .string) }
            case .note: out.add(l.0, l.1, .comment)
            case .style: css(t, l.0..<l.1, &out)
            case .region: settings(t, l.0, l.1, &out)
            case .cue:
                if hasArrow { timing(t, l.0, l.1, &out) }
                else if lineInBlock == 0 { out.add(l.0, l.1, .tag) }   // cue identifier
                else { cueText(t, l.0, l.1, &out) }
            case .none: break
            }
        }
    }

    /// SRT (numbered cues, `00:00:01,000 --> 00:00:04,000`) and SBV (`0:00:01.000,0:00:04.000`).
    static func srt(_ t: CodeText, _ r: Range<Int>, _ out: inout Tokens) {
        var lineInBlock = 0
        for l in lines(t, r) {
            if isBlank(t, l) { lineInBlock = 0; continue }
            defer { lineInBlock += 1 }
            let hasArrow = t.after("-->", from: l.0, l.1) < l.1 || t.has("-->", at: max(l.0, l.1 - 3))
            if hasArrow { timing(t, l.0, l.1, &out); continue }
            if lineInBlock == 0, (l.0..<l.1).allSatisfy({ isDigit(t[$0]) || isSpace(t[$0]) }) { out.add(l.0, l.1, .tag); continue }
            // SBV timing line: two timestamps joined by a comma.
            if lineInBlock == 0, isDigit(t[l.0]),
               (l.0..<l.1).allSatisfy({ isDigit(t[$0]) || t[$0] == 0x3A || t[$0] == 0x2E || t[$0] == 0x2C }) {
                var mid = l.0, colons = 0
                for k in l.0..<l.1 { if t[k] == 0x3A { colons += 1 }; if t[k] == 0x2C, colons >= 2 { mid = k; break } }
                if mid > l.0 { out.add(l.0, mid, .number); out.add(mid, mid + 1, .punctuation); out.add(mid + 1, l.1, .number); continue }
            }
            cueText(t, l.0, l.1, &out)
        }
    }

    /// ASS/SSA: [Sections], `Key: value` lines, Dialogue fields and `{\override}` tags.
    static func ass(_ t: CodeText, _ r: Range<Int>, _ out: inout Tokens) {
        for l in lines(t, r) {
            var p = l.0
            while p < l.1 && isSpace(t[p]) { p += 1 }
            guard p < l.1 else { continue }
            if t[p] == 0x5B { out.add(p, l.1, .tag); continue }
            if t[p] == 0x3B || t.has("!:", at: p) { out.add(p, l.1, .comment); continue }
            var colon = p
            while colon < l.1 && t[colon] != 0x3A { colon += 1 }
            guard colon < l.1 else { continue }
            let key = t.string(p, colon)
            let event = key == "Dialogue" || key == "Comment"
            out.add(p, colon, event ? .keyword : .attribute)
            out.add(colon, colon + 1, .punctuation)
            var q = colon + 1
            if event || key == "Style" || key == "Format" {
                // Comma-separated fields; for events the 10th (the text) runs to the line end.
                var field = 0
                while q < l.1 {
                    var e = q
                    while e < l.1 && (t[e] != 0x2C || (event && field >= 9)) { e += 1 }
                    var a = q
                    while a < e && isSpace(t[a]) { a += 1 }
                    if event && field >= 9 { cueText(t, a, e, &out) }
                    else if key == "Format" { out.add(a, e, .attribute) }
                    else {
                        let w = t.string(a, e)
                        let numeric = !w.isEmpty && w.unicodeScalars.allSatisfy { "0123456789.:-&H".unicodeScalars.contains($0) || ("A"..."F").contains(Character($0)) }
                        out.add(a, e, numeric ? .number : .string)
                    }
                    if e < l.1 { out.add(e, e + 1, .punctuation) }
                    field += 1
                    q = e + 1
                }
            } else {
                while q < l.1 && isSpace(t[q]) { q += 1 }
                out.add(q, l.1, .string)
            }
        }
    }
}

// MARK: - Ad macros

extension Lex {
    /// VAST/VMAP and ad-server macros (`[CACHEBUSTING]`, `[ADPLAYHEAD]`, `%%CACHEBUSTER%%`,
    /// `${GDPR}`, `{{TIMESTAMP}}`) and HLS variables (`{$token}`), on top of the language's colours.
    static func macros(_ t: CodeText, _ r: Range<Int>, _ out: inout Tokens) {
        var i = r.lowerBound
        let end = r.upperBound
        @inline(__always) func isUpperWord(_ c: unichar) -> Bool { (c >= 0x41 && c <= 0x5A) || isDigit(c) || c == 0x5F || c == 0x2E || c == 0x2D }
        while i < end {
            let c = t[i]
            if c == 0x5B, t[i + 1] >= 0x41, t[i + 1] <= 0x5A {   // [MACRO]
                var j = i + 1
                while j < end && j - i < 48 && isUpperWord(t[j]) { j += 1 }
                if t[j] == 0x5D, j > i + 2 { out.add(i, j + 1, .entity); i = j + 1; continue }
            } else if c == 0x25, t[i + 1] == 0x25 {   // %%MACRO%%
                var j = i + 2
                while j < end && j - i < 64 && isUpperWord(t[j]) { j += 1 }
                if t[j] == 0x25, t[j + 1] == 0x25, j > i + 2 { out.add(i, j + 2, .entity); i = j + 2; continue }
            } else if c == 0x24, t[i + 1] == 0x7B {   // ${MACRO}
                var j = i + 2
                while j < end && j - i < 64 && t[j] != 0x7D && !isBreak(t[j]) && !isSpace(t[j]) { j += 1 }
                if t[j] == 0x7D { out.add(i, j + 1, .entity); i = j + 1; continue }
            } else if c == 0x7B, t[i + 1] == 0x24 || t[i + 1] == 0x7B {   // {$var} (HLS) or {{MACRO}}
                var j = i + 2
                while j < end && j - i < 64 && t[j] != 0x7D && !isBreak(t[j]) && !isSpace(t[j]) { j += 1 }
                if t[j] == 0x7D {
                    let close = t[i + 1] == 0x7B && t[j + 1] == 0x7D ? j + 2 : j + 1
                    out.add(i, close, .entity); i = close; continue
                }
            }
            i += 1
        }
    }
}

// MARK: - Python and Markdown

extension Lex {
    static let pyKeywords: Set<String> = [
        "False", "None", "True", "and", "as", "assert", "async", "await", "break", "class", "continue",
        "def", "del", "elif", "else", "except", "finally", "for", "from", "global", "if", "import", "in",
        "is", "lambda", "nonlocal", "not", "or", "pass", "raise", "return", "try", "while", "with", "yield",
        "match", "case", "self", "cls",
    ]

    static func python(_ t: CodeText, _ r: Range<Int>, _ out: inout Tokens) {
        let end = r.upperBound
        var i = r.lowerBound
        var lastWord = ""
        var lineStart = true    // only spaces since the line began (for decorators)
        while i < end {
            let c = t[i]
            if isBreak(c) { i += 1; lineStart = true; continue }
            if isSpace(c) { i += 1; continue }
            defer { lineStart = false }
            if c == 0x23 { let j = t.lineEnd(i, end); out.add(i, j, .comment); i = j; continue }
            if c == 0x40, lineStart, isIdent(t[i + 1]) {   // @decorator
                var j = i + 1
                while j < end && (isIdent(t[j]) || t[j] == 0x2E) { j += 1 }
                out.add(i, j, .attribute); i = j; continue
            }
            if c == 0x22 || c == 0x27 { i = pyString(t, i, i, end, &out, f: false); lastWord = ""; continue }
            if isDigit(c) || (c == 0x2E && isDigit(t[i + 1])) {
                var j = i + 1
                while j < end {
                    let d = t[j]
                    if isIdent(d) || d == 0x2E { j += 1 } else if (d == 0x2B || d == 0x2D) && (t[j - 1] == 0x65 || t[j - 1] == 0x45) && !(t[i + 1] == 0x78 || t[i + 1] == 0x58) { j += 1 } else { break }
                }
                out.add(i, j, .number); i = j; lastWord = ""; continue
            }
            if isIdent(c) {
                var j = i + 1
                while j < end && isIdent(t[j]) { j += 1 }
                let w = t.string(i, j)
                // String prefixes: r"…", b'…', f"…", rb"…", fr'…'
                if j - i <= 2, t[j] == 0x22 || t[j] == 0x27, w.allSatisfy({ "rRbBuUfF".contains($0) }) {
                    i = pyString(t, i, j, end, &out, f: w.lowercased().contains("f")); lastWord = ""; continue
                }
                var p = i - 1
                while p >= r.lowerBound && isSpace(t[p]) { p -= 1 }
                let afterDot = p >= r.lowerBound && t[p] == 0x2E
                var q = j
                while q < end && isSpace(t[q]) { q += 1 }
                if !afterDot && pyKeywords.contains(w) {
                    out.add(i, j, .keyword)
                } else if t[q] == 0x28 || lastWord == "def" || lastWord == "class" {
                    out.add(i, j, .tag)
                }
                lastWord = w
                i = j; continue
            }
            switch c {
            case 0x7B, 0x7D, 0x28, 0x29, 0x5B, 0x5D, 0x3A, 0x2C, 0x3B: out.add(i, i + 1, .punctuation)
            default: break
            }
            lastWord = ""
            i += 1
        }
    }

    /// A Python string whose prefix starts at `start` and quote at `q`: single, triple, and f-strings
    /// (whose `{expressions}` are colored as code).
    static func pyString(_ t: CodeText, _ start: Int, _ q: Int, _ end: Int, _ out: inout Tokens, f: Bool) -> Int {
        let quote = t[q]
        let triple = t[q + 1] == quote && t[q + 2] == quote
        var j = q + (triple ? 3 : 1)
        var seg = start
        while j < end {
            let d = t[j]
            if d == 0x5C { j += 2; continue }
            if !triple && isBreak(d) { break }
            if d == quote && (!triple || (t[j + 1] == quote && t[j + 2] == quote)) {
                j += triple ? 3 : 1
                out.add(seg, min(j, end), .string)
                return min(j, end)
            }
            if f, d == 0x7B {
                if t[j + 1] == 0x7B { j += 2; continue }   // {{ is a literal brace
                out.add(seg, j + 1, .string)
                var k = j + 1, depth = 1
                while k < end && !(isBreak(t[k]) && !triple) {
                    if t[k] == 0x7B { depth += 1 } else if t[k] == 0x7D { depth -= 1; if depth == 0 { break } }
                    k += 1
                }
                // The expression, up to a format spec (`:` or `!` at the top level) if any.
                var e = j + 1, nest = 0
                while e < k {
                    let x = t[e]
                    if x == 0x28 || x == 0x5B || x == 0x7B { nest += 1 } else if x == 0x29 || x == 0x5D || x == 0x7D { nest -= 1 }
                    else if nest == 0, x == 0x3A || (x == 0x21 && t[e + 1] != 0x3D) { break }
                    else if x == 0x22 || x == 0x27 { break }
                    e += 1
                }
                python(t, (j + 1)..<e, &out)
                seg = e
                j = k
                continue
            }
            j += 1
        }
        out.add(seg, min(j, end), .string)
        return min(j, end)
    }

    /// The lexer for a fenced code block's language (```js, ```python…), if one is known.
    static func fenceLexer(_ lang: String) -> ((CodeText, Range<Int>, inout Tokens) -> Void)? {
        switch lang.lowercased() {
        case "js", "javascript", "jsx", "mjs", "json", "jsonc", "json5": return { js($0, $1, &$2, ts: false) }
        case "ts", "typescript", "tsx": return { js($0, $1, &$2, ts: true) }
        case "py", "python", "python3": return { python($0, $1, &$2) }
        case "html", "xhtml", "vue", "svelte": return { markup($0, $1, &$2, html: true) }
        case "xml", "svg", "mpd", "dash", "ttml", "plist": return { markup($0, $1, &$2, html: false) }
        case "css", "scss", "less": return { css($0, $1, &$2) }
        case "yaml", "yml": return { yaml($0, $1, &$2) }
        case "m3u8", "m3u", "hls": return { m3u8($0, $1, &$2) }
        case "vtt", "webvtt": return { webvtt($0, $1, &$2) }
        case "srt": return { srt($0, $1, &$2) }
        case "sh", "bash", "zsh", "shell", "console", "ksh": return { shell($0, $1, &$2) }
        default: return nil
        }
    }

    /// Shell code, through the shell highlighter.
    static func shell(_ t: CodeText, _ r: Range<Int>, _ out: inout Tokens) {
        guard !r.isEmpty else { return }
        let sub = t.string(r.lowerBound, r.upperBound) as NSString
        for (range, kind) in ShellHighlighter.tokens(sub) {
            let k: CodeKind
            switch kind {
            case .comment: k = .comment
            case .string: k = .string
            case .variable: k = .tag
            case .keyword: k = .keyword
            case .number: k = .number
            }
            out.add(r.lowerBound + range.location, r.lowerBound + NSMaxRange(range), k)
        }
    }

    static func markdown(_ t: CodeText, _ r: Range<Int>, _ out: inout Tokens) {
        let ls = lines(t, r)
        var k = 0
        func indentOf(_ l: (Int, Int)) -> Int { var p = l.0; while p < l.1 && t[p] == 0x20 { p += 1 }; return p - l.0 }
        /// Whether a line is made of one repeated character (`-`, `*`, `_`, `=`), with spaces, at least `n` times.
        func rule(_ l: (Int, Int), _ chars: String, min n: Int) -> Bool {
            var count = 0, ch: unichar = 0
            for p in l.0..<l.1 {
                let c = t[p]
                if isSpace(c) { continue }
                if ch == 0 { guard chars.utf16.contains(c) else { return false }; ch = c }
                if c != ch { return false }
                count += 1
            }
            return count >= n
        }
        // Front matter: YAML between --- lines at the very top.
        if let f = ls.first, t.has("---", at: f.0), f.1 - f.0 == 3 {
            if let close = ls.dropFirst().firstIndex(where: { t.has("---", at: $0.0) && $0.1 - $0.0 == 3 }) {
                out.add(f.0, f.1, .punctuation)
                yaml(t, ls[1].0..<ls[close].0, &out)
                out.add(ls[close].0, ls[close].1, .punctuation)
                k = close + 1
            }
        }
        var inComment = false
        while k < ls.count {
            let l = ls[k]
            defer { k += 1 }
            let ind = indentOf(l)
            var p = l.0 + ind
            if inComment {
                let e = t.after("-->", from: l.0, l.1)
                out.add(l.0, e, .comment)
                if t.has("-->", at: e - 3), e - 3 >= l.0 { inComment = false; inline(t, e, l.1, &out) }
                continue
            }
            guard p < l.1 else { continue }
            // Fenced code: ``` or ~~~, with an optional language.
            if ind < 4, t.has("```", at: p) || t.has("~~~", at: p) {
                let fc = t[p]
                var fe = p
                while fe < l.1 && t[fe] == fc { fe += 1 }
                let fenceLen = fe - p
                out.add(p, fe, .punctuation)
                var ls0 = fe
                while ls0 < l.1 && isSpace(t[ls0]) { ls0 += 1 }
                var le = ls0
                while le < l.1 && !isSpace(t[le]) && t[le] != 0x7B { le += 1 }
                out.add(ls0, l.1, .attribute)
                let lexer = fenceLexer(t.string(ls0, le))
                var close = k + 1
                while close < ls.count {
                    let c = ls[close]
                    var q = c.0
                    while q < c.1 && t[q] == 0x20 { q += 1 }
                    var n = 0
                    while q + n < c.1 && t[q + n] == fc { n += 1 }
                    if n >= fenceLen && (q + n..<c.1).allSatisfy({ isSpace(t[$0]) }) { break }
                    close += 1
                }
                if close > k + 1 {
                    let body = ls[k + 1].0..<ls[close - 1].1
                    if t.string(ls0, le).lowercased() == "math" { tex(t, body.lowerBound, body.upperBound, &out) } else if let lexer { lexer(t, body, &out) } else { out.add(body.lowerBound, body.upperBound, .string) }
                }
                if close < ls.count { out.add(ls[close].0, ls[close].1, .punctuation) }
                k = close
                continue
            }
            if t.has("<!--", at: p) {
                let e = t.after("-->", from: p + 4, l.1)
                out.add(p, e, .comment)
                if !(t.has("-->", at: e - 3) && e - 3 >= p + 4) { inComment = true } else { inline(t, e, l.1, &out) }
                continue
            }
            // Math on lines of its own, between $$ and $$ (up to the next empty line).
            if t.has("$$", at: p), t[p + 2] != 0x24, !(p + 2..<l.1).contains(where: { t.has("$$", at: $0) }) {
                var close = k + 1, at = -1
                while close < ls.count, (ls[close].0..<ls[close].1).contains(where: { !isSpace(t[$0]) }) {
                    if let q = (ls[close].0..<ls[close].1).first(where: { t.has("$$", at: $0) && t[$0 - 1] != 0x5C }) { at = q; break }
                    close += 1
                }
                if at >= 0 {
                    out.add(p, p + 2, .punctuation)
                    tex(t, p + 2, at, &out)
                    out.add(at, at + 2, .punctuation)
                    inline(t, at + 2, ls[close].1, &out)
                    k = close
                    continue
                }
            }
            // A footnote's text: [^1]: …
            if t.has("[^", at: p), ind < 4 {
                var e = p + 2
                while e < l.1 && t[e] != 0x5D && !isSpace(t[e]) { e += 1 }
                if t[e] == 0x5D, t[e + 1] == 0x3A, e > p + 2 {
                    out.add(p, e + 2, .keyword)
                    inline(t, e + 2, l.1, &out)
                    continue
                }
            }
            // ATX heading: # … ######
            if t[p] == 0x23 {
                var h = p
                while h < l.1 && t[h] == 0x23 { h += 1 }
                if h - p <= 6, h == l.1 || isSpace(t[h]) {
                    out.add(p, h, .punctuation)
                    out.add(h, l.1, .tag)
                    continue
                }
            }
            // Setext heading: a text line underlined by === or ---.
            if k + 1 < ls.count, ind < 4, rule(ls[k + 1], "=-", min: 2), !(t.has("- ", at: p) || t.has("* ", at: p)),
               !rule(l, "-*_", min: 3), t[p] != 0x7C, t[p] != 0x3E {
                let u = ls[k + 1]
                if (u.0..<u.1).allSatisfy({ t[$0] == 0x3D || t[$0] == 0x2D || isSpace(t[$0]) }) {
                    out.add(p, l.1, .tag)
                    out.add(u.0, u.1, .punctuation)
                    k += 1
                    continue
                }
            }
            // Horizontal rule: --- *** ___
            if rule(l, "-*_", min: 3) { out.add(p, l.1, .punctuation); continue }
            // Reference definition: [id]: url "title"
            if t[p] == 0x5B, ind < 4 {
                var e = p + 1
                while e < l.1 && t[e] != 0x5D { e += 1 }
                if t[e] == 0x5D, t[e + 1] == 0x3A, e < l.1 {
                    out.add(p, e + 2, .tag)
                    var u = e + 2
                    while u < l.1 && isSpace(t[u]) { u += 1 }
                    var ue = u
                    while ue < l.1 && !isSpace(t[ue]) { ue += 1 }
                    out.add(u, ue, .string)
                    out.add(ue, l.1, .comment)
                    continue
                }
            }
            // Blockquote markers.
            while p < l.1, t[p] == 0x3E {
                out.add(p, p + 1, .punctuation); p += 1
                while p < l.1 && isSpace(t[p]) { p += 1 }
            }
            // List markers: - * + or 1. 1), then an optional task box.
            if p < l.1 {
                let c = t[p]
                var m = -1
                if (c == 0x2D || c == 0x2A || c == 0x2B) && (p + 1 == l.1 || isSpace(t[p + 1])) { m = p + 1 }
                else if isDigit(c) {
                    var e = p
                    while e < l.1 && isDigit(t[e]) && e - p < 9 { e += 1 }
                    if t[e] == 0x2E || t[e] == 0x29, e + 1 == l.1 || isSpace(t[e + 1]) { m = e + 1 }
                }
                if m >= 0 {
                    out.add(p, m, .punctuation)
                    p = m
                    while p < l.1 && isSpace(t[p]) { p += 1 }
                    if t[p] == 0x5B, t[p + 2] == 0x5D, t[p + 1] == 0x20 || t[p + 1] == 0x78 || t[p + 1] == 0x58 {
                        out.add(p, p + 3, .keyword); p += 3
                    }
                }
            }
            // Table rows: pipes as punctuation; the |---|:---:| separator entirely.
            if t[l.0 + ind] == 0x7C || (k + 1 < ls.count && isTableSeparator(t, ls[k + 1])) {
                if isTableSeparator(t, l) { out.add(l.0, l.1, .punctuation); continue }
                var seg = p
                for q in p..<l.1 where t[q] == 0x7C && t[q - 1] != 0x5C {
                    inline(t, seg, q, &out)
                    out.add(q, q + 1, .punctuation)
                    seg = q + 1
                }
                inline(t, seg, l.1, &out)
                continue
            }
            inline(t, p, l.1, &out)
        }
    }

    static func isTableSeparator(_ t: CodeText, _ l: (Int, Int)) -> Bool {
        var dashes = 0, pipes = 0
        for q in l.0..<l.1 {
            switch t[q] {
            case 0x2D: dashes += 1
            case 0x7C: pipes += 1
            case 0x3A, 0x20, 0x09: break
            default: return false
            }
        }
        return dashes >= 3 && pipes >= 1
    }

    /// Markdown inline: `code`, **strong**, *emphasis*, ~~strike~~, [links](url), ![images](src),
    /// <autolinks>, inline tags, \escapes.
    /// LaTeX math: commands, numbers and the signs that structure it.
    static func tex(_ t: CodeText, _ a: Int, _ b: Int, _ out: inout Tokens) {
        var p = a
        while p < b {
            let c = t[p]
            var q = p + 1
            if c == 0x5C {
                while q < b, isAlpha(t[q]) { q += 1 }
                if q == p + 1 { q = min(b, q + 1) }
                out.add(p, q, .keyword)
            } else if isDigit(c) {
                while q < b, isDigit(t[q]) || t[q] == 0x2E && isDigit(t[q + 1]) { q += 1 }
                out.add(p, q, .number)
            } else if c == 0x25 {
                while q < b, t[q] != 0x0A { q += 1 }
                out.add(p, q, .comment)
            } else if c == 0x7B || c == 0x7D || c == 0x5E || c == 0x5F || c == 0x26 {
                out.add(p, q, .punctuation)
            }
            p = q
        }
    }

    static func inline(_ t: CodeText, _ a: Int, _ b: Int, _ out: inout Tokens) {
        var p = a
        /// The index of the closing run of `n` × `ch` after `from`, on this line.
        func closer(_ ch: unichar, _ n: Int, from: Int) -> Int? {
            var q = from
            while q + n <= b {
                if t[q] == 0x5C { q += 2; continue }
                if t[q] == ch, (0..<n).allSatisfy({ t[q + $0] == ch }), !isSpace(t[q - 1]), t[q + n] != ch || ch == 0x60 { return q }
                q += 1
            }
            return nil
        }
        while p < b {
            let c = t[p]
            if c == 0x5C, p + 1 < b, !isAlpha(t[p + 1]) && !isDigit(t[p + 1]) && !isSpace(t[p + 1]) {
                out.add(p, p + 2, .entity); p += 2; continue
            }
            if c == 0x60 {   // `code` (any number of backticks)
                var n = 0
                while t[p + n] == 0x60 { n += 1 }
                var q = p + n
                var found = -1
                while q < b {
                    if t[q] == 0x60 {
                        var m = 0
                        while t[q + m] == 0x60 { m += 1 }
                        if m == n { found = q; break }
                        q += m; continue
                    }
                    q += 1
                }
                if found >= 0 { out.add(p, found + n, .string); p = found + n; continue }
                p += n; continue
            }
            if c == 0x24 {   // $math$ and $$math$$, by the preview's rules: not $5 or $10
                func word(_ u: unichar) -> Bool { isAlpha(u) || isDigit(u) || u >= 0x80 }
                let n = t[p + 1] == 0x24 ? 2 : 1
                var q = p + n
                while q < b, t[q] != 0x24 { q += t[q] == 0x5C ? 2 : 1 }
                let shut = n == 2 ? q + 1 < b && t[q + 1] == 0x24 && q > p + 2
                    : q < b && !isSpace(t[p + 1]) && !isSpace(t[q - 1]) && (p == a || !word(t[p - 1])) && (q + 1 >= b || !word(t[q + 1]) && t[q + 1] != 0x24)
                if shut {
                    out.add(p, p + n, .punctuation)
                    tex(t, p + n, q, &out)
                    out.add(q, q + n, .punctuation)
                    p = q + n; continue
                }
                while p < b, t[p] == 0x24 { p += 1 }
                continue
            }
            if c == 0x5B, t[p + 1] == 0x5E {   // [^1]
                var q = p + 2
                while q < b, t[q] != 0x5D, !isSpace(t[q]) { q += 1 }
                if q < b, t[q] == 0x5D, q > p + 2 { out.add(p, q + 1, .keyword); p = q + 1; continue }
            }
            if c == 0x2A || c == 0x5F || c == 0x7E {   // ** __ * _ ~~
                var n = 0
                while t[p + n] == c && n < 3 { n += 1 }
                let leftOK = !isSpace(t[p + n]) && p + n < b
                let wordInside = c == 0x5F && p > a && (isAlpha(t[p - 1]) || isDigit(t[p - 1]))   // snake_case
                if leftOK, !wordInside, c != 0x7E || n == 2, let q = closer(c, n, from: p + n + 1) ?? (n == 1 ? nil : closer(c, n, from: p + n)) {
                    out.add(p, q + n, c == 0x7E ? .comment : n >= 2 ? .keyword : .attribute)
                    p = q + n; continue
                }
                p += n; continue
            }
            if c == 0x21 && t[p + 1] == 0x5B || c == 0x5B {   // [text](url) ![alt](src) [text][ref]
                let s = c == 0x21 ? p + 1 : p
                var q = s + 1, depth = 1
                while q < b {
                    if t[q] == 0x5C { q += 2; continue }
                    if t[q] == 0x5B { depth += 1 } else if t[q] == 0x5D { depth -= 1; if depth == 0 { break } }
                    q += 1
                }
                if q < b, t[q + 1] == 0x28 || t[q + 1] == 0x5B {
                    let open = t[q + 1], close: unichar = open == 0x28 ? 0x29 : 0x5D
                    var e = q + 2
                    while e < b && t[e] != close { e += 1 }
                    if e < b {
                        out.add(p, s + 1, .punctuation)
                        out.add(s + 1, q, .tag)
                        out.add(q, q + 2, .punctuation)
                        out.add(q + 2, e, .string)
                        out.add(e, e + 1, .punctuation)
                        p = e + 1; continue
                    }
                }
                p += 1; continue
            }
            if c == 0x3C {   // <https://…> autolinks, inline tags
                var e = p + 1
                while e < b && t[e] != 0x3E && t[e] != 0x3C { e += 1 }
                if e < b, t[e] == 0x3E {
                    if t.has("http", at: p + 1) || t.has("mailto:", at: p + 1) {
                        out.add(p, e + 1, .string); p = e + 1; continue
                    }
                    if isAlpha(t[p + 1]) || (t[p + 1] == 0x2F && isAlpha(t[p + 2])) {
                        markup(t, p..<(e + 1), &out, html: true); p = e + 1; continue
                    }
                }
            }
            if c == 0x26 {
                var e = p + 1
                if t[e] == 0x23 { e += 1 }
                while e < b && e - p < 12 && (isAlpha(t[e]) || isDigit(t[e])) { e += 1 }
                if t[e] == 0x3B, e > p + 1 { out.add(p, e + 1, .entity); p = e + 1; continue }
            }
            p += 1
        }
    }
}
