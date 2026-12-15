import Foundation

/// A forgiving XML reader for manifests and ad responses that keeps where everything is in the
/// text (UTF-16 ranges and lines), so the inspector can jump to an element and links can be
/// underlined exactly. It reports mismatched and unclosed tags instead of giving up.
final class XNode {
    struct Attr { var name: String; var value: String; var valueRange: NSRange }

    let name: String          // as written, with any prefix ("vmap:AdBreak")
    var local: String { name.split(separator: ":").last.map(String.init) ?? name }
    var attrs: [Attr] = []
    var children: [XNode] = []
    weak var parent: XNode?
    /// The start tag.
    var tagRange: NSRange
    var line: Int
    /// Text and CDATA directly inside (trimmed), and where it is.
    var text = ""
    var textRange: NSRange?

    init(name: String, tagRange: NSRange, line: Int) {
        self.name = name
        self.tagRange = tagRange
        self.line = line
    }

    subscript(attr: String) -> String? {
        attrs.first { $0.name == attr || $0.name.split(separator: ":").last.map(String.init) == attr }?.value
    }
    func attr(_ name: String) -> Attr? {
        attrs.first { $0.name == name || $0.name.split(separator: ":").last.map(String.init) == name }
    }

    func child(_ local: String) -> XNode? { children.first { $0.local == local } }
    func all(_ local: String) -> [XNode] { children.filter { $0.local == local } }
    /// Every descendant with this local name (depth-first, in document order).
    func descendants(_ local: String) -> [XNode] {
        var out: [XNode] = []
        func walk(_ n: XNode) { for c in n.children { if c.local == local { out.append(c) }; walk(c) } }
        walk(self)
        return out
    }
    /// Nearest ancestor (or self) with this local name.
    func ancestor(_ local: String) -> XNode? {
        var n: XNode? = self
        while let x = n { if x.local == local { return x }; n = x.parent }
        return nil
    }
}

struct XMLDoc {
    var root: XNode?
    var problems: [StreamProblem] = []
}

enum MiniXML {
    static func parse(_ ns: NSString) -> XMLDoc {
        let n = ns.length
        var buf = [unichar](repeating: 0, count: n)
        ns.getCharacters(&buf, range: NSRange(location: 0, length: n))
        var doc = XMLDoc()
        var stack: [XNode] = []
        var line = 0
        var lineAt = 0   // index up to which `line` is counted
        func lineOf(_ i: Int) -> Int {
            while lineAt < i && lineAt < n { if buf[lineAt] == 0x0A { line += 1 }; lineAt += 1 }
            return line
        }
        func at(_ i: Int) -> unichar { i < n ? buf[i] : 0 }
        func has(_ s: String, _ i: Int) -> Bool {
            var k = i
            for u in s.utf16 { if at(k) != u { return false }; k += 1 }
            return true
        }
        func find(_ s: String, from i: Int) -> Int? {
            let f = s.utf16.first!
            var j = i
            while j < n { if buf[j] == f && has(s, j) { return j }; j += 1 }
            return nil
        }
        func isName(_ c: unichar) -> Bool {
            (c >= 0x61 && c <= 0x7A) || (c >= 0x41 && c <= 0x5A) || (c >= 0x30 && c <= 0x39) || c == 0x5F || c == 0x2D || c == 0x3A || c == 0x2E || c > 0x7F
        }
        func isWS(_ c: unichar) -> Bool { c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D }
        func str(_ a: Int, _ b: Int) -> String { a < b ? String(utf16CodeUnits: Array(buf[a..<b]), count: b - a) : "" }
        func appendText(_ a: Int, _ b: Int, cdata: Bool) {
            guard let top = stack.last, a < b else { return }
            var s = a, e = b
            while s < e && isWS(buf[s]) { s += 1 }
            while e > s && isWS(buf[e - 1]) { e -= 1 }
            guard s < e else { return }
            let piece = cdata ? str(s, e) : decode(str(s, e))
            if top.textRange == nil { top.textRange = NSRange(location: s, length: e - s) }
            else if let r = top.textRange { top.textRange = NSRange(location: r.location, length: e - r.location) }
            top.text += top.text.isEmpty ? piece : " " + piece
        }
        var i = 0
        var textStart = 0
        while i < n {
            guard buf[i] == 0x3C else { i += 1; continue }
            appendText(textStart, i, cdata: false)
            if has("<!--", i) {
                i = (find("-->", from: i + 4) ?? n - 3) + 3; textStart = i; continue
            }
            if has("<![CDATA[", i) {
                let end = find("]]>", from: i + 9) ?? n
                appendText(i + 9, end, cdata: true)
                i = min(n, end + 3); textStart = i; continue
            }
            if at(i + 1) == 0x3F || at(i + 1) == 0x21 {   // <?xml … ?> <!DOCTYPE …>
                var j = i + 2
                while j < n && buf[j] != 0x3E { j += 1 }
                i = j + 1; textStart = i; continue
            }
            if at(i + 1) == 0x2F {   // </name>
                var j = i + 2
                while j < n && isName(buf[j]) { j += 1 }
                let name = str(i + 2, j)
                while j < n && buf[j] != 0x3E { j += 1 }
                let ln = lineOf(i)
                if let k = stack.lastIndex(where: { $0.name == name }) {
                    for open in stack[(k + 1)...].reversed() {
                        doc.problems.append(StreamProblem(severity: .error, line: open.line, message: "<\(open.name)> is never closed", range: open.tagRange))
                    }
                    stack.removeSubrange(k...)
                } else {
                    doc.problems.append(StreamProblem(severity: .error, line: ln, message: "</\(name)> closes nothing that's open", range: NSRange(location: i, length: j + 1 - i)))
                }
                i = j + 1; textStart = i; continue
            }
            guard isName(at(i + 1)) else { i += 1; continue }
            var j = i + 1
            while j < n && isName(buf[j]) { j += 1 }
            let name = str(i + 1, j)
            let node = XNode(name: name, tagRange: NSRange(location: i, length: 0), line: lineOf(i))
            var selfClosing = false
            // Attributes.
            while j < n {
                while j < n && isWS(buf[j]) { j += 1 }
                if at(j) == 0x3E { j += 1; break }
                if at(j) == 0x2F && at(j + 1) == 0x3E { selfClosing = true; j += 2; break }
                if at(j) == 0x3C { break }   // broken tag
                var k = j
                while k < n && isName(buf[k]) { k += 1 }
                if k == j { j += 1; continue }
                let an = str(j, k)
                while k < n && isWS(buf[k]) { k += 1 }
                if at(k) == 0x3D {
                    k += 1
                    while k < n && isWS(buf[k]) { k += 1 }
                    let q = at(k)
                    if q == 0x22 || q == 0x27 {
                        var e = k + 1
                        while e < n && buf[e] != q { e += 1 }
                        node.attrs.append(.init(name: an, value: decode(str(k + 1, e)), valueRange: NSRange(location: k + 1, length: e - k - 1)))
                        j = min(n, e + 1)
                    } else {
                        var e = k
                        while e < n && !isWS(buf[e]) && buf[e] != 0x3E { e += 1 }
                        node.attrs.append(.init(name: an, value: decode(str(k, e)), valueRange: NSRange(location: k, length: e - k)))
                        j = e
                    }
                } else {
                    node.attrs.append(.init(name: an, value: "", valueRange: NSRange(location: k, length: 0)))
                    j = k
                }
            }
            node.tagRange.length = j - i
            if let parent = stack.last { node.parent = parent; parent.children.append(node) }
            else if doc.root == nil { doc.root = node }
            else { doc.problems.append(StreamProblem(severity: .error, line: node.line, message: "A second root element <\(name)>", range: node.tagRange)) }
            if !selfClosing { stack.append(node) }
            i = j; textStart = i
        }
        for open in stack.reversed() {
            doc.problems.append(StreamProblem(severity: .error, line: open.line, message: "<\(open.name)> is never closed", range: open.tagRange))
        }
        return doc
    }

    static func decode(_ s: String) -> String {
        guard s.contains("&") else { return s }
        var out = ""
        var i = s.startIndex
        while i < s.endIndex {
            if s[i] == "&", let semi = s[i...].prefix(12).firstIndex(of: ";") {
                let ent = String(s[s.index(after: i)..<semi])
                var rep: String?
                switch ent {
                case "amp": rep = "&"
                case "lt": rep = "<"
                case "gt": rep = ">"
                case "quot": rep = "\""
                case "apos": rep = "'"
                case "nbsp": rep = "\u{00A0}"
                default:
                    if ent.hasPrefix("#x"), let v = UInt32(ent.dropFirst(2), radix: 16), let u = UnicodeScalar(v) { rep = String(u) }
                    else if ent.hasPrefix("#"), let v = UInt32(ent.dropFirst()), let u = UnicodeScalar(v) { rep = String(u) }
                }
                if let rep { out += rep; i = s.index(after: semi); continue }
            }
            out.append(s[i])
            i = s.index(after: i)
        }
        return out
    }
}
