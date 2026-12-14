import Foundation

// Node kinds. Containers sort first so `kind <= K_ARR` means "object or array".
let K_OBJ: UInt8 = 0
let K_ARR: UInt8 = 1
let K_STR: UInt8 = 2
let K_NUM: UInt8 = 3
let K_TRUE: UInt8 = 4
let K_FALSE: UInt8 = 5
let K_NULL: UInt8 = 6
let NOKEY = UInt32.max
let F_FOLDED: UInt8 = 1

extension Array {
    @inline(__always) subscript(_ i: Int32) -> Element {
        get { self[Int(i)] }
        set { self[Int(i)] = newValue }
    }
}

struct JSONParseError: Error, CustomStringConvertible {
    var offset: Int
    var message: String
    var description: String { message }
}

/// How a document is written back out. Detected from the file so saving an edit keeps its look.
struct Style: Equatable {
    var indent = 2              // spaces; 0 = minified; -1 = tabs
    var trailingNewline = true
    var crlf = false

    var label: String { indent == 0 ? "minified" : indent < 0 ? "tabs" : "\(indent) spaces" }

    static func detect(_ p: UnsafePointer<UInt8>, from start: Int, to end: Int) -> Style {
        var s = Style()
        s.trailingNewline = end > start && p[end - 1] == 10
        let limit = min(end, start + (1 << 16))
        var i = start
        while i < limit && p[i] != 10 { i += 1 }
        if i >= limit { s.indent = 0; return s }
        s.crlf = i > start && p[i - 1] == 13
        var j = i + 1
        while j < limit {
            var k = j
            while k < limit && (p[k] == 32 || p[k] == 9) { k += 1 }
            if k > j && k < limit && p[k] != 10 && p[k] != 13 {
                s.indent = p[j] == 9 ? -1 : min(k - j, 8)
                return s
            }
            while k < limit && p[k] != 10 { k += 1 }
            j = k + 1
        }
        s.indent = 2
        return s
    }
}

/// Append-only bytes: the file as read, then the text of any edits. Nodes point into it with
/// (offset, length) pairs, so strings and numbers keep their exact original spelling.
final class ByteStore {
    private(set) var ptr: UnsafeMutablePointer<UInt8>
    private(set) var count = 0
    private var capacity: Int

    init(capacity: Int) {
        self.capacity = Swift.max(capacity, 256)
        ptr = .allocate(capacity: self.capacity)
    }

    convenience init(_ bytes: [UInt8]) {
        self.init(capacity: bytes.count + 4096)
        append(bytes)
    }

    deinit { ptr.deallocate() }

    @discardableResult
    func append(_ bytes: UnsafeRawBufferPointer) -> Int {
        let offset = count
        reserve(count + bytes.count)
        if let base = bytes.baseAddress, bytes.count > 0 {
            (ptr + count).update(from: base.assumingMemoryBound(to: UInt8.self), count: bytes.count)
        }
        count += bytes.count
        return offset
    }

    @discardableResult
    func append(_ bytes: [UInt8]) -> Int { bytes.withUnsafeBytes { append($0) } }

    private func reserve(_ needed: Int) {
        guard needed > capacity else { return }
        var c = capacity
        while c < needed { c *= 2 }
        let np = UnsafeMutablePointer<UInt8>.allocate(capacity: c)
        np.update(from: ptr, count: count)
        ptr.deallocate()
        ptr = np
        capacity = c
    }

    func copy() -> ByteStore {
        let s = ByteStore(capacity: count + 4096)
        s.append(UnsafeRawBufferPointer(start: ptr, count: count))
        return s
    }

    static func read(_ url: URL) throws -> ByteStore {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: url.path]) }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        let size = Int(st.st_size)
        guard size < Int(UInt32.max) - (256 << 20) else {
            throw NSError(domain: "BraceBox", code: 1, userInfo: [NSLocalizedDescriptionKey: "Files over 4 GB aren’t supported."])
        }
        let s = ByteStore(capacity: size + 65536)
        var got = 0
        while got < size {
            let r = Darwin.read(fd, s.ptr + got, min(size - got, 1 << 30))
            if r < 0 {
                if errno == EINTR { continue }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: url.path])
            }
            if r == 0 { break }
            got += r
        }
        s.count = got
        return s
    }
}

/// A parsed JSON document as a flat node table (struct of arrays, linked by index).
/// Children are a singly linked list (`first` / `next`), which keeps inserts and removals
/// cheap. `lines` holds how many pretty-printed lines each subtree takes when fully expanded,
/// which gives line numbers without materializing any text.
final class JSONModel {
    let store: ByteStore
    var sourceCount: Int

    var kind = [UInt8](), flags = [UInt8]()
    var parent = [Int32](), first = [Int32](), next = [Int32]()
    var count = [Int32](), lines = [Int32]()
    var keyOff = [UInt32](), keyLen = [UInt32]()
    var valOff = [UInt32](), valLen = [UInt32]()
    var root: Int32 = -1
    var maxWidth = 0

    /// Visible rows: a node (opening line or primitive) or `~node` (closing bracket line).
    var rowItem = [Int32](), rowLine = [Int32]()

    init(store: ByteStore) {
        self.store = store
        sourceCount = store.count
    }

    var isValid: Bool { root >= 0 }
    var nodeCount: Int { kind.count }
    var totalLines: Int { root >= 0 ? Int(lines[root]) : 0 }

    /// An independent copy (own bytes, no folds) that's safe to read on another thread.
    func snapshot() -> JSONModel {
        let m = JSONModel(store: store.copy())
        m.sourceCount = sourceCount
        m.kind = kind; m.flags = [UInt8](repeating: 0, count: flags.count)
        m.parent = parent; m.first = first; m.next = next
        m.count = count; m.lines = lines
        m.keyOff = keyOff; m.keyLen = keyLen; m.valOff = valOff; m.valLen = valLen
        m.root = root; m.maxWidth = maxWidth
        return m
    }
}

// MARK: - Parsing

extension JSONModel {
    /// Parses bytes [start, end) of the store (strict RFC 8259) into new nodes and returns
    /// the new subtree's root. On error nothing is added.
    func parse(start: Int, end: Int) throws -> Int32 {
        let base = kind.count
        var K = [UInt8](), FL = [UInt8](), PA = [Int32](), FI = [Int32](), NX = [Int32]()
        var CN = [Int32](), LN = [Int32](), KO = [UInt32](), KL = [UInt32](), VO = [UInt32](), VL = [UInt32]()
        swap(&K, &kind); swap(&FL, &flags); swap(&PA, &parent); swap(&FI, &first); swap(&NX, &next)
        swap(&CN, &count); swap(&LN, &lines); swap(&KO, &keyOff); swap(&KL, &keyLen); swap(&VO, &valOff); swap(&VL, &valLen)
        var ok = false
        defer {
            if !ok {
                K.removeSubrange(base...); FL.removeSubrange(base...); PA.removeSubrange(base...)
                FI.removeSubrange(base...); NX.removeSubrange(base...); CN.removeSubrange(base...)
                LN.removeSubrange(base...); KO.removeSubrange(base...); KL.removeSubrange(base...)
                VO.removeSubrange(base...); VL.removeSubrange(base...)
            }
            swap(&K, &kind); swap(&FL, &flags); swap(&PA, &parent); swap(&FI, &first); swap(&NX, &next)
            swap(&CN, &count); swap(&LN, &lines); swap(&KO, &keyOff); swap(&KL, &keyLen); swap(&VO, &valOff); swap(&VL, &valLen)
        }
        if base == 0 {
            let est = (end - start) / 24 + 16
            K.reserveCapacity(est); FL.reserveCapacity(est); PA.reserveCapacity(est); FI.reserveCapacity(est)
            NX.reserveCapacity(est); CN.reserveCapacity(est); LN.reserveCapacity(est); KO.reserveCapacity(est)
            KL.reserveCapacity(est); VO.reserveCapacity(est); VL.reserveCapacity(est)
        }

        let b = UnsafePointer(store.ptr)
        var p = start
        var sNode = [Int32](), sLast = [Int32](), sLines = [Int32]()
        var keyO: UInt32 = 0, keyL: UInt32 = NOKEY
        var maxW = maxWidth
        var result: Int32 = -1

        func fail(_ m: String) -> JSONParseError { JSONParseError(offset: p, message: m) }
        func describe(_ c: UInt8) -> String {
            if c >= 0x21 && c < 0x7F { return "character ‘\(Character(UnicodeScalar(c)))’" }
            return c >= 0x80 ? "non-ASCII byte" : "control character (code \(c))"
        }
        func isHex(_ c: UInt8) -> Bool { c &- 0x30 < 10 || (c | 0x20) &- 0x61 < 6 }
        func ws() {
            while p < end {
                let c = b[p]
                if c == 0x20 || c == 0x0A || c == 0x0D || c == 0x09 { p += 1 } else { return }
            }
        }
        func scanString() throws -> (UInt32, UInt32) {
            p += 1
            let s = p
            while true {
                guard p < end else { throw fail("Unterminated string") }
                let c = b[p]
                if c == 0x22 { break }
                if c == 0x5C {
                    p += 1
                    guard p < end else { throw fail("Unterminated string") }
                    switch b[p] {
                    case 0x22, 0x5C, 0x2F, 0x62, 0x66, 0x6E, 0x72, 0x74: p += 1
                    case 0x75:
                        for i in 1...4 {
                            guard p + i < end, isHex(b[p + i]) else { p += i; throw fail("Invalid \\u escape in string") }
                        }
                        p += 5
                    default: throw fail("Invalid escape sequence in string")
                    }
                    continue
                }
                if c < 0x20 {
                    throw fail(c == 0x0A ? "Line break inside a string (missing closing quote?)" : "Control character inside a string")
                }
                p += 1
            }
            let r = (UInt32(s), UInt32(p - s))
            p += 1
            return r
        }
        func keyColon() throws {
            ws()
            guard p < end, b[p] == 0x22 else { throw fail("Expected a property name in double quotes") }
            let (o, l) = try scanString()
            keyO = o; keyL = l
            ws()
            guard p < end, b[p] == 0x3A else { throw fail("Expected ‘:’ after the property name") }
            p += 1
        }
        func literal(_ w: StaticString) throws {
            let n = w.utf8CodeUnitCount, wp = w.utf8Start
            for i in 0..<n where p + i >= end || b[p + i] != wp[i] { throw fail("Invalid value (expected ‘\(w)’)") }
            p += n
        }

        ws()
        guard p < end else { throw fail("No JSON value (the file is empty)") }

        value: while true {
            ws()
            guard p < end else { throw fail("Unexpected end of input") }
            let c = b[p]
            let n = Int32(K.count)
            let par: Int32 = sNode.isEmpty ? -1 : sNode[sNode.count - 1]
            K.append(K_NULL); FL.append(0); PA.append(par); FI.append(-1); NX.append(-1)
            CN.append(0); LN.append(1); KO.append(keyO); KL.append(keyL); VO.append(0); VL.append(0)
            if par >= 0 {
                let top = sLast.count - 1
                let last = sLast[top]
                if last < 0 { FI[par] = n } else { NX[last] = n }
                sLast[top] = n
                CN[par] += 1
            } else {
                result = n
            }
            var w = sNode.count * 2 + (keyL == NOKEY ? 0 : Int(keyL) + 4)
            keyL = NOKEY
            var opened = false
            switch c {
            case 0x7B, 0x5B:
                let obj = c == 0x7B
                K[n] = obj ? K_OBJ : K_ARR
                p += 1
                ws()
                guard p < end else { throw fail("Unexpected end of input") }
                if b[p] == (obj ? 0x7D : 0x5D) {
                    p += 1
                    w += 3
                } else {
                    sNode.append(n); sLast.append(-1); sLines.append(0)
                    if obj { try keyColon() }
                    opened = true
                    w += 1
                }
            case 0x22:
                K[n] = K_STR
                let (o, l) = try scanString()
                VO[n] = o; VL[n] = l
                w += Int(l) + 3
            case 0x2D, 0x30...0x39:
                K[n] = K_NUM
                let s = p
                if b[p] == 0x2D { p += 1 }
                guard p < end, b[p] &- 0x30 < 10 else { throw fail("Invalid number") }
                if b[p] == 0x30 { p += 1 } else { while p < end && b[p] &- 0x30 < 10 { p += 1 } }
                if p < end && b[p] == 0x2E {
                    p += 1
                    guard p < end, b[p] &- 0x30 < 10 else { throw fail("Expected a digit after the decimal point") }
                    while p < end && b[p] &- 0x30 < 10 { p += 1 }
                }
                if p < end && (b[p] | 0x20) == 0x65 {
                    p += 1
                    if p < end && (b[p] == 0x2B || b[p] == 0x2D) { p += 1 }
                    guard p < end, b[p] &- 0x30 < 10 else { throw fail("Expected a digit in the exponent") }
                    while p < end && b[p] &- 0x30 < 10 { p += 1 }
                }
                VO[n] = UInt32(s); VL[n] = UInt32(p - s)
                w += p - s + 1
            case 0x74: try literal("true"); K[n] = K_TRUE; w += 5
            case 0x66: try literal("false"); K[n] = K_FALSE; w += 6
            case 0x6E: try literal("null"); K[n] = K_NULL; w += 5
            default: throw fail("Unexpected \(describe(c))")
            }
            if w > maxW { maxW = w }
            if opened { continue value }

            var done: Int32 = 1
            while true {
                if sNode.isEmpty {
                    ws()
                    guard p >= end else { throw fail("Unexpected \(describe(b[p])) after the end of the JSON value") }
                    ok = true
                    maxWidth = maxW
                    return result
                }
                let top = sNode.count - 1
                sLines[top] += done
                ws()
                guard p < end else { throw fail("Unexpected end of input") }
                let d = b[p]
                let tn = sNode[top]
                let obj = K[tn] == K_OBJ
                if d == 0x2C {
                    let comma = p
                    p += 1
                    ws()
                    if p < end && (b[p] == 0x7D || b[p] == 0x5D) {
                        p = comma
                        throw fail(obj ? "Trailing comma (JSON doesn’t allow one before ‘}’)" : "Trailing comma (JSON doesn’t allow one before ‘]’)")
                    }
                    if obj { try keyColon() }
                    continue value
                }
                if d == (obj ? 0x7D : 0x5D) {
                    p += 1
                    let total = sLines[top] + 2
                    LN[tn] = total
                    sNode.removeLast(); sLast.removeLast(); sLines.removeLast()
                    done = total
                    continue
                }
                throw fail(obj ? "Expected ‘,’ or ‘}’ after a property value" : "Expected ‘,’ or ‘]’ after an array element")
            }
        }
    }

    func parseBytes(_ bytes: [UInt8]) throws -> Int32 {
        let off = store.append(bytes)
        return try parse(start: off, end: off + bytes.count)
    }

    func parseText(_ text: String) throws -> Int32 { try parseBytes(Array(text.utf8)) }

    func lineColumn(_ offset: Int, from start: Int) -> (line: Int, column: Int) {
        let b = store.ptr, e = min(offset, store.count)
        var line = 1, ls = start, i = start
        while i < e {
            if b[i] == 10 { line += 1; ls = i + 1 }
            i += 1
        }
        var col = 1
        for j in ls..<max(ls, e) where b[j] & 0xC0 != 0x80 { col += 1 }
        return (line, col)
    }
}

// MARK: - Reading nodes

extension JSONModel {
    @inline(__always) func isContainer(_ n: Int32) -> Bool { kind[n] <= K_ARR }
    @inline(__always) func isFolded(_ n: Int32) -> Bool { flags[n] & F_FOLDED != 0 }
    @inline(__always) func node(_ item: Int32) -> Int32 { item >= 0 ? item : ~item }

    func hasKey(_ n: Int32) -> Bool {
        keyLen[n] != NOKEY && parent[n] >= 0 && kind[parent[n]] == K_OBJ
    }

    func depth(_ n: Int32) -> Int {
        var d = 0, p = parent[n]
        while p >= 0 { d += 1; p = parent[p] }
        return d
    }

    func raw(_ off: UInt32, _ len: UInt32, limit: Int = .max) -> String {
        String(decoding: UnsafeBufferPointer(start: store.ptr + Int(off), count: min(Int(len), limit)), as: UTF8.self)
    }

    /// The key as text (escapes decoded).
    func keyText(_ n: Int32) -> String { JSONModel.decode(raw(keyOff[n], keyLen[n])) }

    /// The value exactly as JSON text (strings keep their quotes and escapes).
    func literalText(_ n: Int32) -> String {
        switch kind[n] {
        case K_STR: return "\"" + raw(valOff[n], valLen[n]) + "\""
        case K_NUM: return raw(valOff[n], valLen[n])
        case K_TRUE: return "true"
        case K_FALSE: return "false"
        case K_NULL: return "null"
        default: return String(decoding: serialize(n, style: Style(indent: 2)), as: UTF8.self)
        }
    }

    func decodedString(_ n: Int32) -> String { JSONModel.decode(raw(valOff[n], valLen[n])) }

    static func decode(_ raw: String) -> String {
        guard raw.contains("\\") else { return raw }
        let data = Data(("\"" + raw + "\"").utf8)
        return (try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)) as? String ?? raw
    }

    /// JSON string content (without quotes) for arbitrary text.
    static func escape(_ s: String) -> [UInt8] {
        var out = [UInt8]()
        out.reserveCapacity(s.utf8.count + 2)
        let hex = Array("0123456789abcdef".utf8)
        for b in s.utf8 {
            switch b {
            case 0x22: out += [0x5C, 0x22]
            case 0x5C: out += [0x5C, 0x5C]
            case 0x0A: out += [0x5C, 0x6E]
            case 0x0D: out += [0x5C, 0x72]
            case 0x09: out += [0x5C, 0x74]
            case 0x08: out += [0x5C, 0x62]
            case 0x0C: out += [0x5C, 0x66]
            case 0..<0x20: out += [0x5C, 0x75, 0x30, 0x30, hex[Int(b >> 4)], hex[Int(b & 15)]]
            default: out.append(b)
            }
        }
        return out
    }

    func children(_ n: Int32) -> [Int32] {
        var out = [Int32]()
        out.reserveCapacity(Int(count[n]))
        var c = first[n]
        while c >= 0 { out.append(c); c = next[c] }
        return out
    }

    func sameLiteral(_ a: Int32, _ o: JSONModel, _ b: Int32) -> Bool {
        let k = kind[a]
        guard k == o.kind[b], k > K_ARR else { return false }
        guard k == K_STR || k == K_NUM else { return true }
        let l = valLen[a]
        guard l == o.valLen[b] else { return false }
        return memcmp(store.ptr + Int(valOff[a]), o.store.ptr + Int(o.valOff[b]), Int(l)) == 0
    }

    func keyExists(in p: Int32, _ key: String, except: Int32 = -1) -> Bool {
        var c = first[p]
        while c >= 0 {
            if c != except && keyText(c) == key { return true }
            c = next[c]
        }
        return false
    }

    func uniqueKey(in p: Int32, base: String) -> String {
        if !keyExists(in: p, base) { return base }
        var i = 2
        while keyExists(in: p, "\(base) \(i)") { i += 1 }
        return "\(base) \(i)"
    }

    /// JSONPath-style location, e.g. `$.users[3]["first name"]`.
    func path(_ item: Int32) -> String {
        guard root >= 0 else { return "" }
        var n = node(item)
        var parts: [String] = []
        while parent[n] >= 0 {
            let p = parent[n]
            if kind[p] == K_ARR {
                var i = 0, c = first[p]
                while c >= 0 && c != n { i += 1; c = next[c] }
                parts.append("[\(i)]")
            } else {
                let k = raw(keyOff[n], keyLen[n], limit: 200)
                parts.append(JSONModel.isIdentifier(k) ? "." + k : "[\"" + k + "\"]")
            }
            n = p
        }
        return "$" + parts.reversed().joined()
    }

    static func isIdentifier(_ s: String) -> Bool {
        guard let f = s.utf8.first, f == 0x5F || f == 0x24 || (f | 0x20) &- 0x61 < 26 else { return false }
        return s.utf8.allSatisfy { $0 == 0x5F || $0 == 0x24 || ($0 | 0x20) &- 0x61 < 26 || $0 &- 0x30 < 10 }
    }

    func kindDescription(_ n: Int32) -> String {
        let c = Int(count[n])
        switch kind[n] {
        case K_OBJ: return "object · \(c.formatted()) \(c == 1 ? "key" : "keys")"
        case K_ARR: return "array · \(c.formatted()) \(c == 1 ? "item" : "items")"
        case K_STR: return "string"
        case K_NUM: return "number"
        case K_TRUE, K_FALSE: return "boolean"
        default: return "null"
        }
    }
}

// MARK: - Rows, line numbers, folding

extension JSONModel {
    /// Rebuilds the visible row list, honoring folds. O(visible rows).
    func rebuildRows() {
        var items = [Int32](), lns = [Int32]()
        swap(&items, &rowItem); swap(&lns, &rowLine)
        items.removeAll(keepingCapacity: true); lns.removeAll(keepingCapacity: true)
        defer { swap(&items, &rowItem); swap(&lns, &rowLine) }
        guard root >= 0 else { return }
        var stack = [Int32]()
        var n = root, line: Int32 = 1
        outer: while true {
            items.append(n); lns.append(line)
            if kind[n] <= K_ARR && count[n] > 0 && flags[n] & F_FOLDED == 0 {
                stack.append(n); line += 1; n = first[n]
                continue
            }
            line += lines[n]
            while true {
                if stack.isEmpty { break outer }
                let nx = next[n]
                if nx >= 0 { n = nx; continue outer }
                let c = stack.removeLast()
                items.append(~c); lns.append(line); line += 1
                n = c
            }
        }
    }

    /// The row item on pretty-printed line `target` (as if everything were expanded): a node, or
    /// `~node` for a container's closing line. Nil if out of range.
    func item(atLine target: Int32) -> Int32? {
        guard root >= 0, target >= 1, target <= lines[root] else { return nil }
        var n = root, line: Int32 = 1
        while true {
            if target == line { return n }
            if kind[n] <= K_ARR && lines[n] > 1 && target == line + lines[n] - 1 { return ~n }
            var c = first[n], l = line + 1
            while c >= 0 && target >= l + lines[c] { l += lines[c]; c = next[c] }
            guard c >= 0 else { return n }
            n = c; line = l
        }
    }

    /// Pretty-printed line number of a node (as if everything were expanded).
    func lineOf(_ n: Int32) -> Int32 {
        var line: Int32 = 1, cur = n
        while true {
            let p = parent[cur]
            if p < 0 { break }
            var c = first[p]
            while c >= 0 && c != cur { line += lines[c]; c = next[c] }
            line += 1
            cur = p
        }
        return line
    }

    func lineOfItem(_ item: Int32) -> Int32 {
        item >= 0 ? lineOf(item) : lineOf(~item) + lines[~item] - 1
    }

    /// The row that shows `item`: itself, or the outermost folded container hiding it.
    func visibleItem(_ item: Int32) -> Int32 {
        let n = node(item)
        var res = item
        if item < 0 && flags[n] & F_FOLDED != 0 { res = n }
        var p = parent[n]
        while p >= 0 {
            if flags[p] & F_FOLDED != 0 { res = p }
            p = parent[p]
        }
        return res
    }

    func rowOf(_ item: Int32) -> Int {
        guard !rowLine.isEmpty else { return 0 }
        let line = lineOfItem(visibleItem(item))
        var lo = 0, hi = rowLine.count - 1
        while lo <= hi {
            let mid = (lo + hi) >> 1
            let v = rowLine[mid]
            if v == line { return mid }
            if v < line { lo = mid + 1 } else { hi = mid - 1 }
        }
        return max(0, min(lo, rowLine.count - 1))
    }

    func isAttached(_ n: Int32) -> Bool {
        var c = n
        while parent[c] >= 0 { c = parent[c] }
        return c == root
    }

    func setFold(_ n: Int32, _ fold: Bool) {
        if fold { flags[n] |= F_FOLDED } else { flags[n] &= ~F_FOLDED }
    }

    func setFoldRecursive(_ n: Int32, _ fold: Bool) {
        var stack = [n]
        while let c = stack.popLast() {
            guard kind[c] <= K_ARR else { continue }
            setFold(c, fold)
            var k = first[c]
            while k >= 0 {
                if kind[k] <= K_ARR { stack.append(k) }
                k = next[k]
            }
        }
    }

    func foldAll(_ fold: Bool) {
        for i in 0..<kind.count where kind[i] <= K_ARR {
            if fold { flags[i] |= F_FOLDED } else { flags[i] &= ~F_FOLDED }
        }
        if root >= 0 { flags[root] &= ~F_FOLDED }
    }

    /// Unfolds every ancestor of `n`. Returns true if anything changed.
    @discardableResult
    func reveal(_ n: Int32) -> Bool {
        var changed = false
        var p = parent[n]
        while p >= 0 {
            if flags[p] & F_FOLDED != 0 { flags[p] &= ~F_FOLDED; changed = true }
            p = parent[p]
        }
        return changed
    }

    /// Calls `visit(node, line)` for every node in document order.
    func walk(_ visit: (Int32, Int32) -> Void) {
        guard root >= 0 else { return }
        var stack = [Int32]()
        var n = root, line: Int32 = 1
        outer: while true {
            visit(n, line)
            if kind[n] <= K_ARR && count[n] > 0 {
                stack.append(n); line += 1; n = first[n]
                continue
            }
            line += lines[n]
            while true {
                if stack.isEmpty { break outer }
                let nx = next[n]
                if nx >= 0 { n = nx; continue outer }
                n = stack.removeLast()
                line += 1
            }
        }
    }

    /// Line number of every reachable node (others stay 0).
    func nodeLines() -> [Int32] {
        var out = [Int32](repeating: 0, count: kind.count)
        walk { n, line in out[n] = line }
        return out
    }
}

// MARK: - Search

extension JSONModel {
    /// Nodes whose key or value contains `query` (ASCII case-insensitive), in document order.
    func search(_ query: String, matchCase: Bool = false) -> (nodes: [Int32], lines: [Int32]) {
        let fold = !matchCase
        let q = Array((fold ? query.lowercased() : query).utf8)
        guard !q.isEmpty, root >= 0 else { return ([], []) }
        var nodes = [Int32](), lns = [Int32]()
        let b = store.ptr
        let m = q.count, q0 = q[0]
        let ql = fold ? query.lowercased() : query
        let hitTrue = "true".contains(ql), hitFalse = "false".contains(ql), hitNull = "null".contains(ql)
        func contains(_ off: UInt32, _ len: UInt32) -> Bool {
            let n = Int(len)
            guard n >= m else { return false }
            let s = b + Int(off)
            var i = 0
            let last = n - m
            while i <= last {
                var c = s[i]
                if fold && c &- 65 < 26 { c |= 0x20 }
                if c == q0 {
                    var j = 1
                    while j < m {
                        var d = s[i + j]
                        if fold && d &- 65 < 26 { d |= 0x20 }
                        if d != q[j] { break }
                        j += 1
                    }
                    if j == m { return true }
                }
                i += 1
            }
            return false
        }
        walk { n, line in
            var hit = keyLen[n] != NOKEY && hasKey(n) && contains(keyOff[n], keyLen[n])
            if !hit {
                switch kind[n] {
                case K_STR, K_NUM: hit = contains(valOff[n], valLen[n])
                case K_TRUE: hit = hitTrue
                case K_FALSE: hit = hitFalse
                case K_NULL: hit = hitNull
                default: break
                }
            }
            if hit { nodes.append(n); lns.append(line) }
        }
        return (nodes, lns)
    }
}

// MARK: - Writing

extension JSONModel {
    /// Writes the subtree at `node` as JSON bytes. Keys, strings and numbers are copied verbatim.
    func serialize(_ node: Int32, style: Style, includeKey: Bool = false, trailingNewline: Bool = false) -> [UInt8] {
        var out = [UInt8]()
        out.reserveCapacity(node == root ? store.count + store.count / 3 : 1024)
        let b = store.ptr
        let pretty = style.indent != 0
        let unit: [UInt8] = style.indent < 0 ? [9] : [UInt8](repeating: 32, count: max(0, style.indent))
        let nl: [UInt8] = style.crlf ? [13, 10] : [10]

        func head(_ n: Int32, key: Bool) -> Bool {
            if key && hasKey(n) {
                out.append(0x22)
                out.append(contentsOf: UnsafeBufferPointer(start: b + Int(keyOff[n]), count: Int(keyLen[n])))
                out.append(0x22); out.append(0x3A)
                if pretty { out.append(0x20) }
            }
            switch kind[n] {
            case K_OBJ, K_ARR:
                let o: UInt8 = kind[n] == K_OBJ ? 0x7B : 0x5B
                out.append(o)
                if count[n] == 0 { out.append(o + 2); return false }
                return true
            case K_STR:
                out.append(0x22)
                out.append(contentsOf: UnsafeBufferPointer(start: b + Int(valOff[n]), count: Int(valLen[n])))
                out.append(0x22)
            case K_NUM: out.append(contentsOf: UnsafeBufferPointer(start: b + Int(valOff[n]), count: Int(valLen[n])))
            case K_TRUE: out.append(contentsOf: [0x74, 0x72, 0x75, 0x65])
            case K_FALSE: out.append(contentsOf: [0x66, 0x61, 0x6C, 0x73, 0x65])
            default: out.append(contentsOf: [0x6E, 0x75, 0x6C, 0x6C])
            }
            return false
        }

        var stack = [Int32](), cursor = [Int32]()
        if head(node, key: includeKey) { stack.append(node); cursor.append(first[node]) }
        while !stack.isEmpty {
            let top = stack.count - 1
            let t = stack[top], c = cursor[top]
            if c < 0 {
                stack.removeLast(); cursor.removeLast()
                if pretty {
                    out.append(contentsOf: nl)
                    for _ in 0..<top { out.append(contentsOf: unit) }
                }
                out.append(kind[t] == K_OBJ ? 0x7D : 0x5D)
                continue
            }
            cursor[top] = next[c]
            if c != first[t] { out.append(0x2C) }
            if pretty {
                out.append(contentsOf: nl)
                for _ in 0...top { out.append(contentsOf: unit) }
            }
            if head(c, key: true) { stack.append(c); cursor.append(first[c]) }
        }
        if trailingNewline { out.append(contentsOf: nl) }
        return out
    }
}

// MARK: - Editing (structural; undo is done by the document)

extension JSONModel {
    func addNode(kind k: UInt8) -> Int32 {
        let n = Int32(kind.count)
        kind.append(k); flags.append(0); parent.append(-1); first.append(-1); next.append(-1)
        count.append(0); lines.append(1); keyOff.append(0); keyLen.append(NOKEY); valOff.append(0); valLen.append(0)
        return n
    }

    func makeString(_ text: String) -> Int32 {
        let bytes = JSONModel.escape(text)
        let off = store.append(bytes)
        let n = addNode(kind: K_STR)
        valOff[n] = UInt32(off); valLen[n] = UInt32(bytes.count)
        return n
    }

    func encodeKey(_ text: String) -> (UInt32, UInt32) {
        let bytes = JSONModel.escape(text)
        return (UInt32(store.append(bytes)), UInt32(bytes.count))
    }

    func prevSibling(_ n: Int32) -> Int32 {
        let p = parent[n]
        guard p >= 0 else { return -1 }
        var prev: Int32 = -1, c = first[p]
        while c >= 0 && c != n { prev = c; c = next[c] }
        return prev
    }

    private func adjustLines(_ from: Int32, _ delta: Int32) {
        var a = from
        while a >= 0 { lines[a] += delta; a = parent[a] }
    }

    /// Detaches `n` from its parent. Returns where it was, for undo.
    @discardableResult
    func unlink(_ n: Int32) -> (parent: Int32, prev: Int32) {
        let p = parent[n], prev = prevSibling(n)
        if prev < 0 { first[p] = next[n] } else { next[prev] = next[n] }
        next[n] = -1
        parent[n] = -1
        count[p] -= 1
        adjustLines(p, count[p] == 0 ? -(lines[n] + 1) : -lines[n])
        return (p, prev)
    }

    /// Inserts `n` into `p` after `prev` (or first when prev < 0).
    func link(_ n: Int32, parent p: Int32, after prev: Int32) {
        parent[n] = p
        if prev < 0 { next[n] = first[p]; first[p] = n } else { next[n] = next[prev]; next[prev] = n }
        count[p] += 1
        adjustLines(p, count[p] == 1 ? lines[n] + 1 : lines[n])
        let w = depth(n) * 2 + (hasKey(n) ? Int(keyLen[n]) + 4 : 0) + (kind[n] <= K_ARR ? 3 : Int(valLen[n]) + 4)
        if w > maxWidth { maxWidth = w }
    }

    /// Puts `new` where `old` is (taking over its key).
    func replace(_ old: Int32, with new: Int32) {
        let p = parent[old]
        if p < 0 {
            root = new
            parent[new] = -1; next[new] = -1; keyLen[new] = NOKEY
            return
        }
        keyOff[new] = keyOff[old]; keyLen[new] = keyLen[old]
        let (_, prev) = unlink(old)
        link(new, parent: p, after: prev)
    }
}
