import AppKit

/// Markdown as HTML for the preview. The system's parser reads it (GitHub's flavour: tables,
/// strikethrough, bare links), with footnotes and math added by MarkdownExtras; this writes the tags, with each block's line in the source in
/// `data-l` so the preview can scroll along with the editor. Raw HTML passes through, without the
/// tags that load or run things (the page allows neither, whatever is in it).
struct MarkdownHTML {
    /// The longest text previewed, in characters.
    static let maxLength = 1_000_000

    private(set) var html = ""
    /// Images on the web, which load only when asked to.
    private(set) var remoteImages = 0

    private let base: URL?
    private let loadRemote: Bool
    private var open: [(id: Int, kind: PresentationIntent.Kind, close: String)] = []
    private var cell = -1                       // the last column written in the table row
    private var item = false                    // a list item just opened: "[ ]" here is a checkbox
    private var quote = false                   // a quote just opened: "[!NOTE]" here makes it a callout
    private var slugs: [String: Int] = [:]
    private var headingStart: (at: String.Index, level: Int, text: String)?
    private var extras = MarkdownExtras()

    /// `base` is where the document is, for its relative images.
    init(_ text: String, base: URL?, loadRemote: Bool = false) {
        self.base = base
        self.loadRemote = loadRemote
        var body = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n"), skipped = 0
        if let (front, rest, lines) = Self.frontMatter(body) {
            html += "<pre class=\"front\" data-l=\"1\">" + Self.code(front, language: "yaml") + "</pre>\n"
            body = rest
            skipped = lines
        }
        let main = extras.takeDefinitions(body, first: skipped + 1)
        parse(extras.prepare(main))
        // Footnotes go last, in the order they're referred to. One can refer to another.
        let document = html
        var notes: [String] = []
        while let note = extras.note(notes.count) {
            html = ""
            parse(extras.prepare(note))
            notes.append(html)
        }
        html = document
        if !notes.isEmpty {
            html += "<section class=\"footnotes\"><ol>\n"
            for (i, note) in notes.enumerated() { html += footnote(note, number: i + 1) }
            html += "</ol></section>\n"
        }
        html = extras.finish(html)
    }

    /// A footnote, ending with the way back to each place it's referred to.
    private func footnote(_ body: String, number: Int) -> String {
        let back = (1...max(1, extras.notes[number - 1].uses)).map { u in
            " <a class=\"back\" href=\"#fnref-\(number)\(u > 1 ? "-\(u)" : "")\" title=\"Back to the text\">↩\(u > 1 ? "<sup>\(u)</sup>" : "")</a>"
        }.joined()
        let end = "</p>\n"   // on the last line of its last paragraph
        return "<li id=\"fn-\(number)\">" + (body.hasSuffix(end) ? body.dropLast(end.count) + back + end : body + back) + "</li>\n"
    }

    private mutating func parse(_ p: MarkdownExtras.Prepared) {
        let options = AttributedString.MarkdownParsingOptions(allowsExtendedAttributes: false, interpretedSyntax: .full,
                                                              failurePolicy: .returnPartiallyParsedIfPossible, appliesSourcePositionAttributes: true)
        guard let parsed = try? AttributedString(markdown: p.text, options: options) else {
            html += "<pre>" + Self.escape(p.text) + "</pre>"
            return
        }
        for run in parsed.runs {
            write(String(parsed[run.range].characters), run, line: run.markdownSourcePosition.map { p.lines.indices.contains($0.startLine - 1) ? p.lines[$0.startLine - 1] : p.lines.last ?? 1 })
        }
        close(to: 0)
    }

    /// YAML between `---` lines at the very top.
    private static func frontMatter(_ s: String) -> (front: String, rest: String, lines: Int)? {
        guard s.hasPrefix("---\n") else { return nil }
        let lines = s.split(separator: "\n", omittingEmptySubsequences: false)
        guard let end = lines.dropFirst().prefix(400).firstIndex(where: { $0 == "---" || $0 == "..." }), end > 1, lines[1].contains(":") else { return nil }
        return (lines[1..<end].joined(separator: "\n"), lines[(end + 1)...].joined(separator: "\n"), end + 1)
    }

    static func escape(_ s: String) -> String {
        guard s.utf8.contains(where: { $0 == 0x26 || $0 == 0x3C || $0 == 0x3E || $0 == 0x22 }) else { return s }
        return s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    // MARK: Blocks

    private mutating func write(_ text: String, _ run: AttributedString.Runs.Run, line: Int?) {
        let path = Array((run.presentationIntent?.components ?? []).reversed())
        var same = 0
        while same < min(path.count, open.count), path[same].identity == open[same].id { same += 1 }
        close(to: same)
        for c in path[same...] { begin(c, line: line) }

        let intent = run.inlinePresentationIntent ?? []
        if intent.contains(.blockHTML) || intent.contains(.inlineHTML) { html += raw(text); return }
        switch path.last?.kind {
        case .codeBlock(let language) where Self.isMath(language): html += TeX.html(extras.source(text), display: true); return
        case .codeBlock(let language):
            let text = extras.source(text)
            html += Self.code(text.hasSuffix("\n") ? String(text.dropLast()) : text, language: language); return
        case .thematicBreak: return
        default: break
        }
        var s = text
        if intent.contains(.softBreak) { html += quote ? "" : "\n"; return }
        if intent.contains(.lineBreak) { html += "<br>\n"; return }
        if item {
            item = false
            if let box = ["[ ] ", "[x] ", "[X] "].first(where: s.hasPrefix) {
                s.removeFirst(4)
                html += "<input type=\"checkbox\" disabled\(box == "[ ] " ? "" : " checked")> "
            }
        }
        if quote {
            quote = false
            let kinds = ["NOTE", "TIP", "IMPORTANT", "WARNING", "CAUTION"]
            if let k = kinds.first(where: { s.uppercased().hasPrefix("[!\($0)]") }), let at = html.range(of: "<blockquote", options: .backwards) {
                html.replaceSubrange(at, with: "<blockquote class=\"callout \(k.lowercased())\"")
                html += "<strong class=\"kind\">\(k.capitalized)</strong>"
                s.removeFirst(k.count + 3)
                if s.isEmpty { return }
            }
        }
        headingStart?.text += s
        html += inline(s, run, intent)
    }

    private mutating func begin(_ c: PresentationIntent.IntentType, line: Int?) {
        let l = line.map { " data-l=\"\($0)\"" } ?? ""
        var end = ""
        func tag(_ t: String, _ attributes: String = "") -> String { end = "</\(t)>\n"; return "<\(t)\(attributes)>" }
        switch c.kind {
        case .paragraph:
            // An item's first paragraph is the item itself.
            if case .listItem = open.last?.kind, html.hasSuffix(">"), item { break }
            html += tag("p", l)
        case .header(let level):
            html += "<h\(min(6, level))\(l)>"
            end = "</h\(min(6, level))>\n"
            headingStart = (html.endIndex, min(6, level), "")
        case .orderedList: html += tag("ol") + "\n"
        case .unorderedList: html += tag("ul") + "\n"
        case .listItem(let ordinal):
            if case .orderedList = open.last?.kind { html += tag("li", " value=\"\(ordinal)\"" + l) } else { html += tag("li", l) }
            item = true
        case .codeBlock(let language) where Self.isMath(language):
            html += "<div\(l)>"
            end = "</div>\n"
        case .codeBlock:
            html += "<pre\(l)><code>"
            end = "</code></pre>\n"
        case .blockQuote:
            html += tag("blockquote", l)
            quote = true
        case .thematicBreak: html += "<hr>\n"
        case .table: html += "<div class=\"table\"><table>\n"; end = "</tbody></table></div>\n"
        case .tableHeaderRow: html += "<thead><tr\(l)>"; end = "</tr></thead><tbody>\n"; cell = -1
        case .tableRow: html += tag("tr", l); cell = -1
        case .tableCell(let column):
            let head = { if case .tableHeaderRow = open.last?.kind { return true } else { return false } }()
            fillCells(to: column, head: head)
            let a = columns.indices.contains(column) ? columns[column].alignment : .left
            html += tag(head ? "th" : "td", a == .left ? "" : " class=\"\(a == .right ? "r" : "c")\"")
            cell = column
        @unknown default: break
        }
        open.append((c.identity, c.kind, end))
    }

    private static func isMath(_ language: String?) -> Bool { language?.lowercased() == "math" }

    private var columns: [PresentationIntent.TableColumn] {
        for o in open.reversed() { if case .table(let c) = o.kind { return c } }
        return []
    }

    /// The parser leaves empty cells out.
    private mutating func fillCells(to column: Int, head: Bool) {
        for _ in stride(from: cell + 1, to: column, by: 1) { html += head ? "<th></th>" : "<td></td>" }
    }

    private mutating func close(to depth: Int) {
        while open.count > depth {
            let o = open.removeLast()
            switch o.kind {
            case .tableHeaderRow: fillCells(to: columns.count, head: true)
            case .tableRow: fillCells(to: columns.count, head: false)
            case .header:
                // A name to link to, as on GitHub.
                if let h = headingStart {
                    var slug = extras.source(h.text).lowercased().filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == " " }.replacingOccurrences(of: " ", with: "-")
                    let n = slugs[slug, default: 0]
                    slugs[slug] = n + 1
                    if n > 0 { slug += "-\(n)" }
                    html.insert(contentsOf: "<a class=\"anchor\" id=\"\(slug)\"></a>", at: h.at)
                }
                headingStart = nil
            case .listItem: item = false
            case .blockQuote: quote = false
            default: break
            }
            html += o.close
        }
    }

    // MARK: Inside a block

    private mutating func inline(_ s: String, _ run: AttributedString.Runs.Run, _ intent: InlinePresentationIntent) -> String {
        var out = run.imageURL.map { image($0, alt: extras.source(s)) } ?? Self.escape(intent.contains(.code) ? extras.source(s) : s)
        if intent.contains(.code) { out = "<code>\(out)</code>" }
        if intent.contains(.stronglyEmphasized) { out = "<strong>\(out)</strong>" }
        if intent.contains(.emphasized) { out = "<em>\(out)</em>" }
        if intent.contains(.strikethrough) { out = "<del>\(out)</del>" }
        if let u = run.link, ["", "http", "https", "mailto", "file"].contains(u.scheme?.lowercased() ?? "") {
            out = "<a href=\"\(Self.escape(u.absoluteString))\" title=\"\(Self.escape(u.absoluteString))\">\(out)</a>"
        }
        return out
    }

    private mutating func image(_ u: URL, alt: String) -> String {
        let name = Self.escape(alt)
        let full = u.scheme == nil ? base.flatMap { URL(string: u.relativeString, relativeTo: $0)?.absoluteURL } : u
        switch full?.scheme?.lowercased() {
        case "http", "https":
            remoteImages += 1
            return loadRemote ? "<img src=\"\(Self.escape(full!.absoluteString))\" alt=\"\(name)\">"
                : "<span class=\"remote\" title=\"\(Self.escape(full!.absoluteString))\">\(name.isEmpty ? "image" : name)</span>"
        case "file": return "<img src=\"\(Self.escape(PreviewFiles.address(full!)))\" alt=\"\(name)\">"
        case "data" where full!.absoluteString.hasPrefix("data:image/"): return "<img src=\"\(Self.escape(full!.absoluteString))\" alt=\"\(name)\">"
        default: return "<span class=\"remote\">\(name.isEmpty ? "image" : name)</span>"
        }
    }

    private static let unwanted = try! NSRegularExpression(pattern: "<(/?(?:script|link|meta|base|iframe|frame|object|embed|form|title|textarea|plaintext|noscript|xmp|noembed|noframes)\\b)", options: .caseInsensitive)

    private static let remoteImage = try! NSRegularExpression(pattern: "<img\\b[^>]*?\\bsrc\\s*=\\s*[\"']?\\s*(?:https?:)?//[^>]*>", options: .caseInsensitive)
    private static let altText = try! NSRegularExpression(pattern: "\\balt\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)')", options: .caseInsensitive)

    /// Raw HTML, with a stand-in for each image on the web until they're loaded.
    private mutating func raw(_ s: String) -> String {
        var out = Self.filtered(s)
        let found = Self.remoteImage.matches(in: out, range: NSRange(location: 0, length: (out as NSString).length))
        remoteImages += found.count
        guard !loadRemote else { return out }
        for m in found.reversed() {
            let tag = (out as NSString).substring(with: m.range)
            var name = ""
            if let a = Self.altText.firstMatch(in: tag, range: NSRange(location: 0, length: (tag as NSString).length)) {
                let r = a.range(at: 1).location == NSNotFound ? a.range(at: 2) : a.range(at: 1)
                name = (tag as NSString).substring(with: r).replacingOccurrences(of: "<", with: "&lt;")
            }
            out = (out as NSString).replacingCharacters(in: m.range, with: "<span class=\"remote\">\(name.isEmpty ? "image" : name)</span>")
        }
        return out
    }

    private static func filtered(_ s: String) -> String {
        unwanted.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: "&lt;$1")
    }

    /// Code with the editor's colours, as classes named after what each piece is.
    static func code(_ s: String, language: String?) -> String {
        let ns = s as NSString
        guard let language, ns.length <= 100_000, case let tokens = CodeHighlighter.fenced(ns, language: language), !tokens.isEmpty else { return escape(s) }
        // Later pieces win where they overlap, as they do in the editor.
        var kinds = [CodeKind?](repeating: nil, count: ns.length)
        for (r, k) in tokens { for i in max(0, r.location)..<max(0, min(ns.length, NSMaxRange(r))) { kinds[i] = k } }
        var out = "", i = 0
        while i < ns.length {
            var j = i + 1
            while j < ns.length, kinds[j] == kinds[i] { j += 1 }
            let piece = escape(ns.substring(with: NSRange(location: i, length: j - i)))
            out += kinds[i].map { "<span class=\"\($0)\">\(piece)</span>" } ?? piece
            i = j
        }
        return out
    }
}
