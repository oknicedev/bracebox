import Foundation

/// A todo list as a web page, for Quick Look (Space in Finder): the checklist as BraceBox shows it,
/// read-only. Foundation only, so the Quick Look extension can build it too. Nothing in it runs or
/// loads: the page has no scripts, and links show as text.
enum TodoHTML {
    /// The text of a file: UTF-8, UTF-16 with a byte-order mark, or else Windows-1252.
    static func text(_ data: Data) -> String {
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) { return String(data: data, encoding: .utf16) ?? "" }
        let body = data.starts(with: [0xEF, 0xBB, 0xBF]) ? data.dropFirst(3) : data[...]
        return String(data: body, encoding: .utf8) ?? String(data: body, encoding: .windowsCP1252) ?? ""
    }

    /// The page. Long files show their first `maxLines` lines, and say so.
    static func page(_ source: String, title: String, maxLines: Int = 5_000) -> String {
        let list = TodoList(source as NSString)
        var body = header(list)
        var inCard = false
        func close() { if inCard { body += "</div>\n"; inCard = false } }
        for (i, l) in list.lines.prefix(maxLines).enumerated() {
            let content = inline(list.content(i))
            switch l.kind {
            case .blank: close()
            case .rule: close(); body += "<hr>\n"
            case .heading(let level):
                close()
                let c = list.section(i)
                let pill = c.total == 0 ? "" : "<span class=\"pill\(c.done == c.total ? " all" : "")\">\(c.done)/\(c.total)</span>"
                body += "<h\(min(level, 3))><span>\(content)</span>\(pill)</h\(min(level, 3))>\n"
            case .note where !l.attached:
                close()
                body += "<p class=\"note\">\(bulleted(content))</p>\n"
            case .item(let checked):
                if !inCard { body += "<div class=\"card\">\n"; inCard = true }
                body += "<div class=\"item\(checked ? " done" : "")\" style=\"--depth:\(min(l.depth, 8))\"><span class=\"box\"></span><span class=\"t\">\(content)</span></div>\n"
            case .note:
                if !inCard { body += "<div class=\"card\">\n"; inCard = true }
                body += "<div class=\"sub\" style=\"--depth:\(min(l.depth, 8))\">\(bulleted(content))</div>\n"
            }
        }
        close()
        if list.lines.count > maxLines {
            body += "<p class=\"more\">The first \(maxLines.formatted()) of \(list.lines.count.formatted()) lines. Open it in BraceBox to see the rest.</p>\n"
        }
        return """
        <!DOCTYPE html>
        <html><head><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'">
        <meta name="color-scheme" content="light dark">
        <title>\(escape(title))</title>
        <style>\(css)</style></head>
        <body><main>
        \(body)</main></body></html>
        """
    }

    private static func header(_ list: TodoList) -> String {
        let all = list.total > 0 && list.done == list.total
        let f = list.total == 0 ? 0 : Double(list.done) / Double(list.total)
        let r = 22.25, around = 2 * Double.pi * r
        let title = list.total == 0 ? "Nothing to do yet" : all ? "All done" : "\(list.done.formatted()) of \(list.total.formatted()) done"
        let sub = list.total == 0 ? "No items in this list" : all ? "\(list.total.formatted()) of \(list.total.formatted()). OK, nice!" : "\((list.total - list.done).formatted()) to go"
        let middle = all ? "<path class=\"tick\" d=\"M18 25.5l5 5 9.5-11\"/>"
            : "<text x=\"25\" y=\"25\">\(Int((f * 100).rounded(.down)))%</text>"
        let arc = f > 0 ? String(format: "<circle class=\"arc\" cx=\"25\" cy=\"25\" r=\"%.2f\" stroke-dasharray=\"%.2f %.2f\"/>", r, around * f, around) : ""
        return """
        <header><svg viewBox="0 0 50 50" aria-hidden="true"><defs><linearGradient id="g" x1="0" y1="0" x2="1" y2="1"><stop offset="0" class="a"/><stop offset="1" class="b"/></linearGradient></defs>
        <circle class="track" cx="25" cy="25" r="\(r)"/>\(arc)\(middle)</svg>
        <div><b>\(title)</b><small>\(sub)</small></div></header>

        """
    }

    /// `- note` shows a bullet, as in the checklist.
    private static func bulleted(_ s: String) -> String {
        for p in ["- ", "* ", "+ "] where s.hasPrefix(p) { return "•&ensp;" + s.dropFirst(p.count) }
        return s
    }

    static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    /// The markdown inside a line: `code`, **bold**, *italic*, ~~struck~~ and [links](…) (as their text).
    static func inline(_ raw: String) -> String {
        var kept: [String] = []
        func keep(_ h: String) -> String { kept.append(h); return "\u{E000}\(kept.count - 1)\u{E001}" }
        var s = raw.replacingOccurrences(of: "[\u{E000}\u{E001}]", with: "", options: .regularExpression)
        s = replace(s, "`([^`]+)`") { keep("<code>\(escape($0[1]))</code>") }
        s = escape(s)
        s = replace(s, "\\[([^\\]]+)\\]\\(([^)\\s]+)\\)") { "<u>\($0[1])</u>" }
        s = replace(s, "\\*\\*(.+?)\\*\\*") { "<b>\($0[1])</b>" }
        s = replace(s, "~~(.+?)~~") { "<s>\($0[1])</s>" }
        s = replace(s, "(?<![\\w*])\\*(?!\\s)(.+?)(?<!\\s)\\*(?![\\w*])") { "<i>\($0[1])</i>" }
        s = replace(s, "(?<!\\w)_(?!\\s)(.+?)(?<!\\s)_(?!\\w)") { "<i>\($0[1])</i>" }
        return replace(s, "\u{E000}(\\d+)\u{E001}") { kept[Int($0[1])!] }
    }

    private static func replace(_ s: String, _ pattern: String, _ with: ([String]) -> String) -> String {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return s }
        let ns = s as NSString
        var out = "", at = 0
        for m in re.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: at, length: m.range.location - at))
            out += with((0..<m.numberOfRanges).map { m.range(at: $0).location == NSNotFound ? "" : ns.substring(with: m.range(at: $0)) })
            at = NSMaxRange(m.range)
        }
        return out + ns.substring(from: at)
    }

    /// BraceBox's System theme: its green for done, its blue for the ring's start.
    private static let css = """
    :root { --fg: #1d1d1f; --bg: #ffffff; --accent: #1A7F37; --key: #0A58A8; --tick: #fff; color-scheme: light dark; }
    @media (prefers-color-scheme: dark) { :root { --fg: #ececee; --bg: #1e1e1e; --accent: #8FD19E; --key: #7DB8FF; --tick: #1e2a20; } }
    * { box-sizing: border-box; }
    html { background: var(--bg); }
    body { margin: 0; font: 14px/1.45 -apple-system, BlinkMacSystemFont, sans-serif; color: var(--fg); -webkit-font-smoothing: antialiased; }
    main { max-width: 680px; margin: 0 auto; padding: 22px 28px 40px; }
    header { display: flex; align-items: center; gap: 16px; margin-bottom: 18px; }
    header svg { width: 50px; height: 50px; flex: none; }
    header circle { fill: none; stroke-width: 5.5; }
    .track { stroke: color-mix(in srgb, var(--fg) 10%, transparent); }
    .arc { stroke: url(#g); stroke-linecap: round; transform: rotate(-90deg); transform-origin: 25px 25px; }
    .a { stop-color: color-mix(in srgb, var(--accent) 55%, var(--key)); } .b { stop-color: var(--accent); }
    header text { font: 700 12px ui-rounded, -apple-system, sans-serif; fill: var(--fg); text-anchor: middle; dominant-baseline: central; }
    .tick { fill: none; stroke: var(--accent); stroke-width: 3; stroke-linecap: round; stroke-linejoin: round; }
    header b { display: block; font: 700 22px/1.2 ui-rounded, -apple-system, sans-serif; }
    header small { display: block; font-size: 12.5px; opacity: .58; }
    h1, h2, h3 { display: flex; align-items: center; justify-content: space-between; gap: 12px; margin: 22px 0 8px 2px; font-family: ui-rounded, -apple-system, sans-serif; }
    h1 { font-size: 20px; font-weight: 700; } h2 { font-size: 16px; font-weight: 600; } h3 { font-size: 13.5px; font-weight: 600; margin-top: 14px; }
    .pill { flex: none; padding: 1px 8px; border-radius: 99px; font: 600 11.5px/1.6 ui-rounded, -apple-system, sans-serif; background: color-mix(in srgb, var(--fg) 7%, transparent); color: color-mix(in srgb, var(--fg) 60%, transparent); }
    .pill.all { background: color-mix(in srgb, var(--accent) 16%, transparent); color: var(--accent); }
    .card { margin: 0 0 14px; border-radius: 12px; background: color-mix(in srgb, var(--fg) 3.5%, transparent); box-shadow: inset 0 0 0 1px color-mix(in srgb, var(--fg) 9%, transparent); overflow: hidden; }
    .item { display: flex; gap: 11px; align-items: flex-start; padding: 10px 36px 10px calc(14px + var(--depth) * 28px); }
    .item + .item, .sub + .item { box-shadow: inset 0 1px 0 color-mix(in srgb, var(--fg) 7%, transparent); }
    .box { flex: none; width: 19px; height: 19px; margin-top: 0; border-radius: 6px; box-shadow: inset 0 0 0 1.6px color-mix(in srgb, var(--fg) 38%, transparent); position: relative; }
    .done .box { box-shadow: none; background: linear-gradient(color-mix(in srgb, var(--accent) 82%, white), color-mix(in srgb, var(--accent) 94%, black)); }
    .done .box::after { content: ""; position: absolute; left: 6.5px; top: 3px; width: 4.5px; height: 9px; border: solid var(--tick); border-width: 0 2.1px 2.1px 0; border-radius: 1px; transform: rotate(42deg); }
    .done .t { opacity: .45; text-decoration: line-through; text-decoration-color: color-mix(in srgb, var(--fg) 50%, transparent); }
    .t { min-width: 0; overflow-wrap: anywhere; }
    .sub { margin: -6px 0 0; padding: 0 36px 10px calc(44px + var(--depth) * 28px); font-size: 13px; opacity: .62; overflow-wrap: anywhere; }
    .note { margin: 0 2px 12px; font-size: 13px; opacity: .62; overflow-wrap: anywhere; }
    .more { margin-top: 20px; font-size: 12.5px; opacity: .58; }
    hr { border: 0; height: 1px; margin: 14px 0; background: color-mix(in srgb, var(--fg) 14%, transparent); }
    code { font: 12.5px ui-monospace, Menlo, monospace; padding: 1px 4px; border-radius: 4px; background: color-mix(in srgb, var(--fg) 8%, transparent); }
    u { text-decoration-color: color-mix(in srgb, var(--key) 60%, transparent); color: var(--key); }
    """
}
