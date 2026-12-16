import Foundation

/// CSV and TSV text: where its records start, what's in their fields, and the edits that change them.
/// Only the starts are kept, and fields are read when asked for, so files with millions of rows
/// open fast. Edits touch only the fields they change; the rest of the file stays as written.
struct DelimitedText {
    /// The longest text shown as a table (in UTF-16 units). It's read again after every edit.
    static let maxLength = 60_000_000

    struct Field {
        /// The field as written, quotes included.
        var range: NSRange
        var quoted: Bool
        var value: String
    }

    struct Edit: Equatable {
        var range: NSRange
        var text: String
    }

    private let text: NSString
    let delimiter: unichar
    /// Where each record starts.
    private(set) var starts: [Int] = []
    /// The line each record starts on, from 1 (a quoted field can hold line breaks).
    private(set) var lines: [Int32] = []
    /// Fields in the longest record.
    private(set) var columns = 0
    /// The row with a quote that's never closed. From there on quotes are read as plain characters.
    private(set) var unclosed: Int?
    private var literalFrom = Int.max

    var rows: Int { starts.count }

    private static let quote: unichar = 0x22, cr: unichar = 0x0D, lf: unichar = 0x0A, tab: unichar = 0x09, space: unichar = 0x20

    /// `delimiter` nil finds out which one the text uses. An Excel `sep=;` line says so itself.
    init(_ text: NSString, delimiter: unichar? = nil) {
        self.text = text
        var from = 0, line: Int32 = 1, d = delimiter
        if text.length >= 5, text.substring(to: 4).lowercased() == "sep=" {
            let c = text.character(at: 4), end = text.length > 5 ? text.character(at: 5) : Self.lf
            if end == Self.lf || end == Self.cr {
                d = d ?? c
                from = min(text.length, 6)
                if end == Self.cr, text.length > 6, text.character(at: 6) == Self.lf { from = 7 }
                line = 2
            }
        }
        self.delimiter = d ?? Self.detect(text, from: from)
        scan(from: from, line: line, limit: .max)
    }

    private init(sample: NSString, delimiter: unichar, limit: Int) {
        text = sample
        self.delimiter = delimiter
        scan(from: 0, line: 1, limit: limit)
    }

    /// The separator that splits the first records most evenly: comma, semicolon, tab or bar.
    private static func detect(_ text: NSString, from: Int) -> unichar {
        let n = min(text.length - from, 64_000)
        guard n > 0 else { return 0x2C }
        let head = text.substring(with: NSRange(location: from, length: n)) as NSString
        var best: (d: unichar, score: Double) = (0x2C, 0)
        for d in [0x2C, 0x3B, 0x09, 0x7C] as [unichar] {
            let t = DelimitedText(sample: head, delimiter: d, limit: 60)
            var rows = Array(0..<t.rows)
            if t.rows > 1, from + n < text.length || t.rows > 60 { rows.removeLast() }   // it may be cut short
            let counts = rows.map { t.fields($0).count }
            var seen: [Int: Int] = [:]
            for c in counts where c > 1 { seen[c, default: 0] += 1 }
            guard let most = seen.max(by: { ($0.value, $0.key) < ($1.value, $1.key) }) else { continue }
            let score = Double(most.value) / Double(counts.count) + Double(min(most.key, 100)) / 10_000
            if score > best.score { best = (d, score) }
        }
        return best.d
    }

    // MARK: Reading

    private mutating func scan(from: Int, line firstLine: Int32, limit: Int) {
        let n = text.length
        guard from < n else { return }
        let d = delimiter, size = 1 << 16
        var buf = [unichar](repeating: 0, count: size)
        // 0: at the start of a field, 1: in it, 2: inside quotes, 3: after a quote inside quotes.
        var state = 0, line = firstLine, fields = 1, most = 0, afterCR = false
        var open = (at: 0, line: Int32(0), fields: 0)
        var at = from
        starts.append(from)
        lines.append(line)
        reading: while true {
            while at < n {
                let count = min(size, n - at)
                text.getCharacters(&buf, range: NSRange(location: at, length: count))
                var stop = false
                buf.withUnsafeBufferPointer { b in
                    for k in 0..<count {
                        let c = b[k]
                        if state == 2 {
                            if c == Self.quote { state = 3 }
                            else if c == Self.lf { if !afterCR { line += 1 } }
                            else if c == Self.cr { line += 1 }
                            afterCR = c == Self.cr
                            continue
                        }
                        if state == 3 {
                            if c == Self.quote { state = 2; continue }
                            state = 1
                        }
                        if c == Self.lf || c == Self.cr {
                            if c == Self.lf, afterCR {   // the second half of \r\n
                                starts[starts.count - 1] = at + k + 1
                                afterCR = false
                                continue
                            }
                            afterCR = c == Self.cr
                            most = max(most, fields)
                            fields = 1
                            state = 0
                            line += 1
                            if starts.count > limit { stop = true; return }
                            starts.append(at + k + 1)
                            lines.append(line)
                            continue
                        }
                        afterCR = false
                        if c == d { fields += 1; state = 0 }
                        else if state == 0 {
                            if c == Self.quote, at + k < literalFrom {
                                state = 2
                                open = (at + k, line, fields)
                            } else if c != Self.space { state = 1 }
                        }
                    }
                }
                if stop { break reading }
                at += count
            }
            // A quote that's never closed would swallow the rest of the file: take it as it is.
            guard state == 2, literalFrom == .max else { break }
            literalFrom = open.at
            unclosed = starts.count - 1
            (line, fields, state, afterCR, at) = (open.line, open.fields, 1, false, open.at + 1)
        }
        if starts.last == n { starts.removeLast(); lines.removeLast() } else { most = max(most, fields) }
        columns = most
    }

    /// Where a record's text ends, before its line break.
    private func end(_ row: Int) -> Int {
        var e = row + 1 < starts.count ? starts[row + 1] : text.length
        if e > starts[row], text.character(at: e - 1) == Self.lf { e -= 1 }
        if e > starts[row], text.character(at: e - 1) == Self.cr { e -= 1 }
        return e
    }

    func fields(_ row: Int) -> [Field] {
        guard row >= 0, row < starts.count, starts[row] <= text.length else { return [] }
        let a = starts[row], n = end(row) - a
        guard n > 0 else { return [Field(range: NSRange(location: a, length: 0), quoted: false, value: "")] }
        var b = [unichar](repeating: 0, count: n)
        text.getCharacters(&b, range: NSRange(location: a, length: n))
        var out: [Field] = []
        var i = 0
        while true {
            let from = i
            var q = i
            while q < n, b[q] == Self.space, delimiter != Self.space { q += 1 }
            var quoted = false
            var units: [unichar] = []
            if q < n, b[q] == Self.quote, a + q < literalFrom {
                quoted = true
                i = q + 1
                while i < n {
                    if b[i] == Self.quote {
                        if i + 1 < n, b[i + 1] == Self.quote { i += 1 } else { i += 1; break }
                    }
                    units.append(b[i])
                    i += 1
                }
            }
            let rest = i
            while i < n, b[i] != delimiter { i += 1 }
            if !quoted || b[rest..<i].contains(where: { $0 != Self.space }) { units.append(contentsOf: b[rest..<i]) }
            out.append(Field(range: NSRange(location: a + from, length: i - from), quoted: quoted, value: String(decoding: units, as: UTF16.self)))
            guard i < n else { return out }
            i += 1   // the separator; one at the very end has an empty field after it
            if i == n { out.append(Field(range: NSRange(location: a + n, length: 0), quoted: false, value: "")); return out }
        }
    }

    /// The row holding a place in the text.
    func row(at location: Int) -> Int? {
        guard !starts.isEmpty else { return nil }
        var lo = 0, hi = starts.count
        while lo < hi { let m = (lo + hi) >> 1; if starts[m] <= location { lo = m + 1 } else { hi = m } }
        return max(0, lo - 1)
    }

    /// Whether the first row names the columns: text in it, and no numbers but years.
    var looksHeaded: Bool {
        guard rows > 1 else { return false }
        let f = fields(0).map { $0.value.trimmingCharacters(in: .whitespaces) }
        guard f.contains(where: { !$0.isEmpty }) else { return false }
        let numbers = f.filter(Self.isNumber)
        return numbers.isEmpty || (numbers.count < f.count && numbers.allSatisfy { $0.count == 4 && ($0.hasPrefix("19") || $0.hasPrefix("20")) })
    }

    // MARK: Writing

    var lineBreak: String {
        guard rows > 0 else { return "\n" }
        let e = end(0), next = rows > 1 ? starts[1] : text.length
        return e < next ? text.substring(with: NSRange(location: e, length: next - e)) : "\n"
    }

    private var endsWithBreak: Bool {
        guard text.length > 0 else { return true }
        let c = text.character(at: text.length - 1)
        return c == Self.lf || c == Self.cr
    }

    private var separator: String { String(utf16CodeUnits: [delimiter], count: 1) }

    /// A value as written in the file: quoted if it has to be, or if it was.
    func encode(_ value: String, quoted: Bool = false) -> String { Self.encode(value, delimiter: delimiter, quoted: quoted) }

    static func encode(_ value: String, delimiter: unichar, quoted: Bool = false) -> String {
        guard quoted || value.utf16.contains(where: { $0 == delimiter || $0 == quote || $0 == lf || $0 == cr }) else { return value }
        return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    /// Whether a row can be changed. After a quote that's never closed, a new one would pair up with it.
    func canEdit(_ row: Int) -> Bool { unclosed.map { row < $0 } ?? true }

    /// Sets fields, by row and column. Rows past the end are added, and so are missing fields.
    func set(_ cells: [Int: [Int: String]]) -> Edit? {
        guard let lo = cells.keys.min(), let hi = cells.keys.max(), lo >= 0, canEdit(hi) else { return nil }
        var out = ""
        let from = lo < rows ? starts[lo] : text.length
        func join(_ parts: [String]) -> String { parts.count == 1 && parts[0].isEmpty ? "\"\"" : parts.joined(separator: separator) }   // an empty line wouldn't be a row
        var to = from
        if lo < rows {
            for r in lo...min(hi, rows - 1) {
                let e = end(r), next = r + 1 < rows ? starts[r + 1] : text.length
                if let new = cells[r], let last = new.keys.max() {
                    let old = fields(r)
                    out += join((0..<max(old.count, last + 1)).map { c in
                        if let v = new[c] { return encode(v, quoted: c < old.count && old[c].quoted) }
                        return c < old.count ? text.substring(with: old[c].range) : ""
                    })
                } else {
                    out += text.substring(with: NSRange(location: starts[r], length: e - starts[r]))
                }
                out += text.substring(with: NSRange(location: e, length: next - e))
                to = next
            }
        }
        if hi >= rows {
            let nl = lineBreak, closed = endsWithBreak
            for r in max(lo, rows)...hi {
                let new = cells[r] ?? [:]
                let line = join((0..<max(columns, (new.keys.max() ?? 0) + 1)).map { encode(new[$0] ?? "") })
                out += closed ? line + nl : nl + line
            }
            to = text.length
        }
        return trimmed(Edit(range: NSRange(location: from, length: to - from), text: out))
    }

    /// An edit without the parts that stay the same.
    private func trimmed(_ e: Edit) -> Edit {
        let new = e.text as NSString, a = e.range.location, n = e.range.length
        func surrogate(_ c: unichar) -> Bool { c & 0xF800 == 0xD800 }
        var head = 0
        while head < min(n, new.length), text.character(at: a + head) == new.character(at: head) { head += 1 }
        if head > 0, surrogate(new.character(at: head - 1)) { head -= 1 }
        var tail = 0
        while tail < min(n, new.length) - head, text.character(at: a + n - 1 - tail) == new.character(at: new.length - 1 - tail) { tail += 1 }
        if tail > 0, surrogate(new.character(at: new.length - tail)) { tail -= 1 }
        return Edit(range: NSRange(location: a + head, length: n - head - tail),
                    text: new.substring(with: NSRange(location: head, length: new.length - head - tail)))
    }

    /// Adds an empty row before `row` (or at the end).
    func insertRow(_ row: Int) -> Edit? {
        guard row < rows else { return set([rows: [:]]) }
        guard canEdit(row) else { return nil }
        let line = columns > 1 ? String(repeating: separator, count: columns - 1) : "\"\""
        return Edit(range: NSRange(location: starts[row], length: 0), text: line + lineBreak)
    }

    func deleteRows(_ r: ClosedRange<Int>) -> Edit {
        var a = starts[r.lowerBound]
        let b = r.upperBound + 1 < rows ? starts[r.upperBound + 1] : text.length
        if b == text.length, r.lowerBound > 0, !endsWithBreak { a = end(r.lowerBound - 1) }
        return Edit(range: NSRange(location: a, length: b - a), text: "")
    }

    // MARK: Numbers

    /// Whether a value reads as a number: 12, -3.5, 1,234.50, 1 234,5, $9.99, 12 %, 1e-5.
    /// Dates, versions, phone numbers and codes with leading zeros don't.
    static func isNumber(_ s: String) -> Bool {
        guard s.utf8.count <= 40 else { return false }
        var u = Array(s.unicodeScalars)
        func trim() {
            while let f = u.first, f.properties.isWhitespace { u.removeFirst() }
            while let l = u.last, l.properties.isWhitespace { u.removeLast() }
        }
        let signs: Set<Unicode.Scalar> = ["-", "+", "\u{2212}"]
        trim()
        if u.count > 2, u.first == "(", u.last == ")" { u.removeFirst(); u.removeLast() }
        if let f = u.first, signs.contains(f) { u.removeFirst() }
        if let f = u.first, f.properties.generalCategory == .currencySymbol { u.removeFirst(); trim() }
        else if let l = u.last, l == "%" || l.properties.generalCategory == .currencySymbol { u.removeLast(); trim() }
        if let f = u.first, signs.contains(f) { u.removeFirst() }
        if let e = u.firstIndex(where: { $0 == "e" || $0 == "E" }) {
            var x = u[(e + 1)...]
            if let f = x.first, signs.contains(f) { x.removeFirst() }
            guard !x.isEmpty, x.allSatisfy({ ("0"..."9").contains($0) }) else { return false }
            u = Array(u[..<e])
        }
        // Runs of digits, and what's between them.
        var groups = [0], marks: [Unicode.Scalar] = []
        for c in u {
            if ("0"..."9").contains(c) { groups[groups.count - 1] += 1 }
            else if [".", ",", " ", "\u{A0}", "\u{202F}", "'", "\u{2019}"].contains(c) { marks.append(c); groups.append(0) }
            else { return false }
        }
        guard groups.last! > 0, u.count > 0 else { return false }
        if u[0] == "0", groups[0] > 1 { return false }
        guard let last = marks.last else { return true }
        let decimal = (last == "." || last == ",") && marks.filter { $0 == last }.count == 1
        let thousands = decimal ? Array(marks.dropLast()) : marks
        if groups[0] == 0 { return decimal && marks.count == 1 }
        guard Set(thousands).count <= 1 else { return false }
        return (thousands.isEmpty || groups[0] <= 3) && groups.dropFirst().prefix(thousands.count).allSatisfy { $0 == 3 }
    }

    /// The values' sum, if each one is empty or a plain number that can be read only one way.
    static func sum(_ values: [String], decimalComma: Bool) -> Decimal? {
        var total = Decimal(0), count = 0, dot = false, comma = false
        for v in values {
            let s = v.trimmingCharacters(in: .whitespaces)
            if s.isEmpty { continue }
            let body = s.hasPrefix("-") ? s.dropFirst() : s[...]
            let parts = body.split(omittingEmptySubsequences: false) { $0 == "." || $0 == "," }
            guard parts.count <= 2, parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { $0 >= 0x30 && $0 <= 0x39 } }) else { return nil }
            if body.contains(",") { comma = true } else if parts.count == 2 { dot = true }
            guard !comma || (decimalComma && !dot), let d = Decimal(string: s.replacingOccurrences(of: ",", with: "."), locale: Locale(identifier: "en_US_POSIX")) else { return nil }
            total += d
            count += 1
        }
        return count > 1 ? total : nil
    }
}

/// How a CSV file's bytes were written when it wasn't plain UTF-8, so it's saved the same way:
/// spreadsheets go by the byte-order mark, and older ones write Windows-1252.
struct FileEncoding: Equatable {
    var encoding: String.Encoding
    var mark: [UInt8]

    var label: String {
        switch encoding {
        case .utf16LittleEndian, .utf16BigEndian: return "UTF-16"
        case .windowsCP1252: return "Windows-1252"
        case .isoLatin1: return "ISO Latin 1"
        default: return "UTF-8 with BOM"
        }
    }

    /// The text in UTF-8, and how it was written. Nil for plain UTF-8.
    static func read(_ b: UnsafeBufferPointer<UInt8>) -> (text: [UInt8], as: FileEncoding)? {
        func decode(_ e: String.Encoding, skip: Int) -> ([UInt8], FileEncoding)? {
            guard let s = String(bytes: b.dropFirst(skip), encoding: e) else { return nil }
            return (Array(s.utf8), FileEncoding(encoding: e, mark: Array(b.prefix(skip))))
        }
        if b.starts(with: [0xFF, 0xFE]), let r = decode(.utf16LittleEndian, skip: 2) { return r }
        if b.starts(with: [0xFE, 0xFF]), let r = decode(.utf16BigEndian, skip: 2) { return r }
        if b.starts(with: [0xEF, 0xBB, 0xBF]), let r = decode(.utf8, skip: 3) { return r }
        if String(bytes: b, encoding: .utf8) != nil { return nil }
        return decode(.windowsCP1252, skip: 0) ?? decode(.isoLatin1, skip: 0)
    }

    /// The bytes to save. Characters the encoding doesn't have make it UTF-8, marked as such.
    func write(_ text: String) -> Data {
        if let d = text.data(using: encoding) { return Data(mark) + d }
        return Data([0xEF, 0xBB, 0xBF]) + Data(text.utf8)
    }
}
