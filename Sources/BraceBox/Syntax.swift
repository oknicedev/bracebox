import AppKit

/// Languages the plain-text editor highlights.
enum Syntax {
    case shell
    case diff
    case javascript, typescript
    case html, css
    case xml, svg, dash, ttml
    case vast, vmap
    case yaml
    case m3u8
    case webvtt, srt, sbv, ass
    case python
    case markdown
    case todo
    case csv, tsv

    var label: String {
        switch self {
        case .shell: return "Shell Script"
        case .diff: return "Diff"
        case .javascript: return "JavaScript"
        case .typescript: return "TypeScript"
        case .html: return "HTML"
        case .css: return "CSS"
        case .xml: return "XML"
        case .svg: return "SVG"
        case .dash: return "DASH Manifest"
        case .ttml: return "TTML Subtitles"
        case .vast: return "VAST Ad Response"
        case .vmap: return "VMAP Ad Schedule"
        case .yaml: return "YAML"
        case .m3u8: return "HLS Playlist"
        case .webvtt: return "WebVTT Subtitles"
        case .srt: return "SRT Subtitles"
        case .sbv: return "SBV Subtitles"
        case .ass: return "ASS Subtitles"
        case .python: return "Python"
        case .markdown: return "Markdown"
        case .todo: return "Todo List"
        case .csv: return "CSV"
        case .tsv: return "TSV"
        }
    }

    static let diffExtensions: Set<String> = ["diff", "patch"]

    static let shellExtensions: Set<String> = ["sh", "bash", "zsh", "ksh", "dash", "command", "tool"]
    static let shellNames: Set<String> = ["sh", "bash", "zsh", "ksh", "dash", "ash"]

    /// The other languages, by extension.
    static let byExtension: [String: Syntax] = [
        "js": .javascript, "mjs": .javascript, "cjs": .javascript, "jsx": .javascript,
        "ts": .typescript, "mts": .typescript, "cts": .typescript, "tsx": .typescript,
        "html": .html, "htm": .html, "xhtml": .html,
        "css": .css, "scss": .css, "less": .css,
        "xml": .xml, "xsd": .xml, "xsl": .xml, "xslt": .xml, "rss": .xml, "atom": .xml, "smil": .xml, "ism": .xml, "ismc": .xml,
        "svg": .svg, "mpd": .dash, "ttml": .ttml, "dfxp": .ttml, "vast": .vast, "vmap": .vmap,
        "yaml": .yaml, "yml": .yaml,
        "m3u8": .m3u8, "m3u": .m3u8,
        "vtt": .webvtt, "webvtt": .webvtt, "srt": .srt, "sbv": .sbv, "ass": .ass, "ssa": .ass,
        "py": .python, "pyw": .python, "pyi": .python,
        "md": .markdown, "markdown": .markdown, "mdown": .markdown, "mkd": .markdown, "mdx": .markdown,
        "todo": .todo,
        "csv": .csv, "tsv": .tsv, "tab": .tsv,
    ]

    /// Every extension that has a highlighter (all open as plain text).
    static var allExtensions: Set<String> { shellExtensions.union(diffExtensions).union(byExtension.keys) }

    /// By extension, by a `#!` line that runs a shell (`#!/bin/bash`, `#!/usr/bin/env zsh`, …), or
    /// by how the file starts (`#EXTM3U`, `WEBVTT`, `<svg`, `<MPD`, `<!DOCTYPE html>`, …).
    static func detect(url: URL?, _ store: ByteStore) -> Syntax? {
        if let ext = url?.pathExtension.lowercased() {
            if shellExtensions.contains(ext) { return .shell }
            if diffExtensions.contains(ext) { return .diff }
            if let s = byExtension[ext] {
                // Ad responses and manifests are often served as plain .xml: look inside.
                if s == .xml, let sniffed = sniff(store), [.vast, .vmap, .dash, .ttml].contains(sniffed) { return sniffed }
                return s
            }
        }
        if looksLikeDiff(store) { return .diff }
        if let s = sniff(store) { return s }
        let n = min(store.count, 128)
        guard n > 2, store.ptr[0] == UInt8(ascii: "#"), store.ptr[1] == UInt8(ascii: "!") else { return nil }
        var end = 2
        while end < n, store.ptr[end] != 0x0A { end += 1 }
        let line = String(decoding: UnsafeBufferPointer(start: store.ptr + 2, count: end - 2), as: UTF8.self)
        let words = line.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "/" }).map(String.init)
        // "#!/bin/bash" → […, "bash"]; "#!/usr/bin/env bash -e" → […, "env", "bash", "-e"]
        if let i = words.firstIndex(of: "env"), i + 1 < words.count {
            if ["node", "deno", "bun"].contains(words[i + 1]) { return .javascript }
            if words[i + 1].hasPrefix("python") { return .python }
            return shellNames.contains(words[i + 1]) ? .shell : nil
        }
        if words.contains(where: { $0.hasPrefix("python") }) { return .python }
        return words.contains(where: shellNames.contains) ? .shell : nil
    }

    /// The usual extension for a new file in this language.
    var fileExtension: String {
        switch self {
        case .shell: "sh"
        case .diff: "diff"
        case .javascript: "js"
        case .typescript: "ts"
        case .html: "html"
        case .css: "css"
        case .xml: "xml"
        case .svg: "svg"
        case .dash: "mpd"
        case .ttml: "ttml"
        case .vast: "xml"
        case .vmap: "xml"
        case .yaml: "yaml"
        case .m3u8: "m3u8"
        case .webvtt: "vtt"
        case .srt: "srt"
        case .sbv: "sbv"
        case .ass: "ass"
        case .python: "py"
        case .markdown: "md"
        case .todo: "todo"
        case .csv: "csv"
        case .tsv: "tsv"
        }
    }

    /// Formats recognisable from their first bytes.
    static func sniff(_ store: ByteStore) -> Syntax? {
        var i = store.count >= 3 && store.ptr[0] == 0xEF && store.ptr[1] == 0xBB && store.ptr[2] == 0xBF ? 3 : 0
        while i < store.count, [0x20, 0x09, 0x0A, 0x0D].contains(store.ptr[i]) { i += 1 }
        let n = min(store.count - i, 2048)
        guard n > 3 else { return nil }
        let head = String(decoding: UnsafeBufferPointer(start: store.ptr + i, count: n), as: UTF8.self)
        if head.hasPrefix("#EXTM3U") { return .m3u8 }
        if head.hasPrefix("WEBVTT") { return .webvtt }
        if head.hasPrefix("[Script Info]") { return .ass }
        if TodoList.starts(head) { return .todo }
        if head.hasPrefix("<") {
            let low = head.lowercased()
            if low.contains("<vmap") || low.contains(":vmap ") { return .vmap }
            if low.contains("<vast") { return .vast }
            if low.contains("<svg") { return .svg }
            if low.contains("<mpd") { return .dash }
            if low.contains("<tt ") || low.contains("<tt>") || low.contains("<tt:tt") { return .ttml }
            if low.hasPrefix("<!doctype html") || low.contains("<html") { return .html }
            if low.hasPrefix("<?xml") { return .xml }
            return nil
        }
        // SRT: a cue number, then a timing line.
        let lines = head.split(separator: "\n", maxSplits: 2, omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        if lines.count >= 2, !lines[0].isEmpty, lines[0].allSatisfy(\.isNumber), lines[1].contains("-->") { return .srt }
        return nil
    }
}

extension Syntax {
    /// Unified diffs without a .diff/.patch name: `diff --git`, or a `--- ` line directly followed by `+++ `.
    static func looksLikeDiff(_ store: ByteStore) -> Bool {
        let n = min(store.count, 4096)
        guard n > 8 else { return false }
        let head = String(decoding: UnsafeBufferPointer(start: store.ptr, count: n), as: UTF8.self)
        let lines = head.split(separator: "\n", omittingEmptySubsequences: false).prefix(40).map { $0.hasSuffix("\r") ? $0.dropLast() : $0 }
        for (i, l) in lines.enumerated() {
            if l.hasPrefix("diff --git ") { return true }
            if l.hasPrefix("--- "), i + 1 < lines.count, lines[i + 1].hasPrefix("+++ ") { return true }
            if l.hasPrefix("@@ -"), l.dropFirst(3).contains("@@") { return true }
        }
        return false
    }
}

/// Colors unified diffs (git, svn, `diff -u`): file headers dimmed, hunk headers in the key color,
/// added and removed lines tinted like the file comparison window. Display only, like the shell
/// highlighter. Hunk line counts decide whether a `--- ` line is a header or a removed line.
enum DiffFileHighlighter {
    enum Kind { case meta, file, hunk, added, removed }

    static let maxLength = 4_000_000

    static func apply(to tv: NSTextView, theme t: Theme) {
        guard let lm = tv.layoutManager else { return }
        let ns = tv.string as NSString
        let full = NSRange(location: 0, length: ns.length)
        lm.removeTemporaryAttribute(.foregroundColor, forCharacterRange: full)
        lm.removeTemporaryAttribute(.backgroundColor, forCharacterRange: full)
        guard ns.length <= maxLength else { return }
        let dim = t.dim == .tertiaryLabelColor ? NSColor.secondaryLabelColor : t.dim
        for (range, kind) in lines(ns) {
            switch kind {
            case .meta: lm.addTemporaryAttribute(.foregroundColor, value: dim, forCharacterRange: range)
            case .file:
                lm.addTemporaryAttribute(.foregroundColor, value: t.foreground, forCharacterRange: range)
                lm.addTemporaryAttribute(.backgroundColor, value: t.wash(0.07), forCharacterRange: range)
            case .hunk: lm.addTemporaryAttribute(.foregroundColor, value: t.key, forCharacterRange: range)
            case .added: lm.addTemporaryAttribute(.backgroundColor, value: DiffSideView.added, forCharacterRange: range)
            case .removed: lm.addTemporaryAttribute(.backgroundColor, value: DiffSideView.removed, forCharacterRange: range)
            }
        }
    }

    /// The colored lines (context lines are left out), each range excluding its line break.
    static func lines(_ ns: NSString) -> [(NSRange, Kind)] {
        var out: [(NSRange, Kind)] = []
        var oldLeft = 0, newLeft = 0
        var pos = 0
        let n = ns.length
        while pos < n {
            let lr = ns.lineRange(for: NSRange(location: pos, length: 0))
            var end = NSMaxRange(lr)
            while end > lr.location, [0x0A, 0x0D].contains(ns.character(at: end - 1)) { end -= 1 }
            let r = NSRange(location: lr.location, length: end - lr.location)
            pos = NSMaxRange(lr)
            let first: unichar = r.length > 0 ? ns.character(at: r.location) : 0x20
            if oldLeft > 0 || newLeft > 0 {
                switch first {
                case 0x2B: newLeft -= 1; out.append((r, .added)); continue
                case 0x2D: oldLeft -= 1; out.append((r, .removed)); continue
                case 0x5C: continue   // \ No newline at end of file
                default: oldLeft -= 1; newLeft -= 1; continue   // context (a blank one may have lost its space)
                }
            }
            let text = ns.substring(with: r)
            if text.hasPrefix("@@") {
                (oldLeft, newLeft) = hunkCounts(text)
                out.append((r, .hunk))
            } else if text.hasPrefix("--- ") || text.hasPrefix("+++ ") {
                out.append((r, .file))
            } else if text.hasPrefix("diff ") || text.hasPrefix("index ") || text.hasPrefix("new file") || text.hasPrefix("deleted file")
                        || text.hasPrefix("old mode") || text.hasPrefix("new mode") || text.hasPrefix("similarity ") || text.hasPrefix("rename ")
                        || text.hasPrefix("copy ") || text.hasPrefix("Binary files") || text.hasPrefix("Index: ") || text.hasPrefix("=====") {
                out.append((r, .meta))
            }
        }
        return out
    }

    /// `@@ -12,5 +14,7 @@` → (5, 7). A missing count means 1.
    static func hunkCounts(_ header: String) -> (Int, Int) {
        var old = 1, new = 1
        for part in header.split(separator: " ").prefix(4) {
            guard let sign = part.first, sign == "-" || sign == "+" else { continue }
            let nums = part.dropFirst().split(separator: ",", omittingEmptySubsequences: false)
            let count = nums.count > 1 ? Int(nums[1]) ?? 1 : 1
            if sign == "-" { old = count } else { new = count }
        }
        return (old, new)
    }
}

/// Colors shell scripts in a text view with temporary attributes (display only: the text, its
/// undo and what's saved are untouched).
enum ShellHighlighter {
    static let keywords: Set<String> = [
        "if", "then", "else", "elif", "fi", "for", "while", "until", "do", "done", "case", "esac", "in",
        "function", "select", "time", "return", "exit", "local", "export", "readonly", "declare", "typeset",
        "unset", "source", "alias", "break", "continue", "shift", "set", "trap", "eval", "exec", "true", "false",
    ]

    static let maxLength = 2_000_000

    static func apply(to tv: NSTextView, theme t: Theme) {
        guard let lm = tv.layoutManager else { return }
        let ns = tv.string as NSString
        let full = NSRange(location: 0, length: ns.length)
        lm.removeTemporaryAttribute(.foregroundColor, forCharacterRange: full)
        guard ns.length <= maxLength else { return }
        for (range, kind) in tokens(ns) {
            let color: NSColor
            switch kind {
            case .comment: color = t.dim == .tertiaryLabelColor ? .secondaryLabelColor : t.dim
            case .string: color = t.string
            case .variable: color = t.key
            case .keyword: color = t.literal
            case .number: color = t.number
            }
            lm.addTemporaryAttribute(.foregroundColor, value: color, forCharacterRange: range)
        }
    }

    enum Kind { case comment, string, variable, keyword, number }

    /// One pass over the text: comments, quoted strings (with `$vars` inside double quotes),
    /// variables, keywords and plain numbers.
    static func tokens(_ ns: NSString) -> [(NSRange, Kind)] {
        let n = ns.length
        var buf = [unichar](repeating: 0, count: n)
        ns.getCharacters(&buf, range: NSRange(location: 0, length: n))
        var out: [(NSRange, Kind)] = []
        func isWord(_ c: unichar) -> Bool {
            (c >= 0x61 && c <= 0x7A) || (c >= 0x41 && c <= 0x5A) || (c >= 0x30 && c <= 0x39) || c == 0x5F
        }
        func isSpace(_ c: unichar) -> Bool { c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D }
        /// `$name`, `${…}`, `$1`, `$@`, `$?`, `$(`… starting at `i` (a `$`); returns its end.
        func variableEnd(_ i: Int) -> Int {
            var j = i + 1
            guard j < n else { return j }
            let c = buf[j]
            if c == 0x7B {   // ${…}
                while j < n && buf[j] != 0x7D && buf[j] != 0x0A { j += 1 }
                return min(j + 1, n)
            }
            if c == 0x28 { return j + 1 }   // $(  — just the opener
            if "@*#?$!-0123456789".utf16.contains(c) { return j + 1 }
            while j < n && isWord(buf[j]) { j += 1 }
            return j
        }
        var i = 0
        while i < n {
            let c = buf[i]
            let wordStart = i == 0 || isSpace(buf[i - 1]) || buf[i - 1] == 0x3B || buf[i - 1] == 0x7C
                || buf[i - 1] == 0x26 || buf[i - 1] == 0x28
            switch c {
            case 0x23 where wordStart:   // # comment (also the #! line)
                var j = i
                while j < n && buf[j] != 0x0A { j += 1 }
                out.append((NSRange(location: i, length: j - i), .comment))
                i = j
            case 0x27:   // '…' — no escapes inside
                var j = i + 1
                while j < n && buf[j] != 0x27 { j += 1 }
                j = min(j + 1, n)
                out.append((NSRange(location: i, length: j - i), .string))
                i = j
            case 0x22:   // "…" — backslash escapes, $vars inside
                var j = i + 1
                var vars: [NSRange] = []
                while j < n && buf[j] != 0x22 {
                    if buf[j] == 0x5C { j += 2; continue }
                    if buf[j] == 0x24 {
                        let e = variableEnd(j)
                        if e > j + 1 { vars.append(NSRange(location: j, length: e - j)) }
                        j = max(e, j + 1)
                        continue
                    }
                    j += 1
                }
                j = min(j + 1, n)
                out.append((NSRange(location: i, length: j - i), .string))
                out += vars.map { ($0, .variable) }
                i = j
            case 0x5C:   // \x — skip the escaped character
                i += 2
            case 0x24:   // $
                let e = variableEnd(i)
                if e > i + 1 { out.append((NSRange(location: i, length: e - i), .variable)) }
                i = max(e, i + 1)
            default:
                if isWord(c) && (i == 0 || !isWord(buf[i - 1])) {
                    var j = i
                    while j < n && isWord(buf[j]) { j += 1 }
                    let r = NSRange(location: i, length: j - i)
                    // A word right after "-" or "=" or "." is an option/value, not a keyword.
                    let prev: unichar = i > 0 ? buf[i - 1] : 0x20
                    let next: unichar = j < n ? buf[j] : 0x20
                    if prev != 0x2D && prev != 0x2E && prev != 0x2F && next != 0x3D && next != 0x2F,
                       keywords.contains(ns.substring(with: r)) {
                        out.append((r, .keyword))
                    } else if buf[i] >= 0x30 && buf[i] <= 0x39 && (i..<j).allSatisfy({ buf[$0] >= 0x30 && buf[$0] <= 0x39 }) {
                        out.append((r, .number))
                    }
                    i = j
                } else {
                    i += 1
                }
            }
        }
        return out
    }
}

/// Colors JSON in Text mode, a range of whole lines at a time (JSON strings can't span lines, so
/// any line is a safe place to start). Only the visible lines are colored, so size doesn't matter.
enum JSONHighlighter {
    enum Kind { case key, string, number, literal, punctuation }

    /// For benchmarks.
    static var enabled = true

    /// Colors the tokens that touch `r`. Scanning starts at the line's start (to know whether
    /// `r` begins inside a string) and stops a little past `r`.
    static func apply(to tv: NSTextView, theme t: Theme, range r: NSRange) {
        guard enabled, let lm = tv.layoutManager, let ns = tv.textStorage?.mutableString else { return }
        let len = ns.length
        guard r.location < len else { return }
        let end = min(NSMaxRange(r), len)
        let start = ns.lineRange(for: NSRange(location: r.location, length: 0)).location
        let lineEnd = NSMaxRange(ns.lineRange(for: NSRange(location: max(end - 1, r.location), length: 0)))
        let scan = NSRange(location: start, length: min(lineEnd, end + 4_096) - start)
        lm.removeTemporaryAttribute(.foregroundColor, forCharacterRange: NSRange(location: r.location, length: end - r.location))
        for (range, kind) in tokens(ns, in: scan) where NSMaxRange(range) > r.location && range.location < end {
            let color: NSColor
            switch kind {
            case .key: color = t.key
            case .string: color = t.string
            case .number: color = t.number
            case .literal: color = t.literal
            case .punctuation: color = t.punctuation
            }
            lm.addTemporaryAttribute(.foregroundColor, value: color, forCharacterRange: range)
        }
    }

    static func tokens(_ ns: NSString, in range: NSRange) -> [(NSRange, Kind)] {
        let n = range.length, base = range.location
        var buf = [unichar](repeating: 0, count: n)
        ns.getCharacters(&buf, range: range)
        var out: [(NSRange, Kind)] = []
        out.reserveCapacity(n / 6)
        var i = 0
        while i < n {
            let c = buf[i]
            switch c {
            case 0x22:   // "…" — a key if a ":" follows on the same line
                var j = i + 1
                while j < n && buf[j] != 0x22 && buf[j] != 0x0A {
                    j += buf[j] == 0x5C ? 2 : 1
                }
                j = min(j + 1, n)
                var k = j
                while k < n && (buf[k] == 0x20 || buf[k] == 0x09) { k += 1 }
                out.append((NSRange(location: base + i, length: j - i), k < n && buf[k] == 0x3A ? .key : .string))
                i = j
            case 0x2D, 0x30...0x39:   // number
                var j = i + 1
                while j < n, case let d = buf[j], (d >= 0x30 && d <= 0x39) || d == 0x2E || d == 0x65 || d == 0x45 || d == 0x2B || d == 0x2D { j += 1 }
                out.append((NSRange(location: base + i, length: j - i), .number))
                i = j
            case 0x61...0x7A:   // true / false / null
                var j = i + 1
                while j < n && buf[j] >= 0x61 && buf[j] <= 0x7A { j += 1 }
                let w = String(utf16CodeUnits: Array(buf[i..<j]), count: j - i)
                if w == "true" || w == "false" || w == "null" { out.append((NSRange(location: base + i, length: j - i), .literal)) }
                i = j
            case 0x7B, 0x7D, 0x5B, 0x5D, 0x2C, 0x3A:
                out.append((NSRange(location: base + i, length: 1), .punctuation))
                i += 1
            default:
                i += 1
            }
        }
        return out
    }
}
