import AppKit

/// What the search field is looking for: plain text or a regular expression, with or without
/// matching case. Options persist across launches.
struct Finder {
    static var useRegex: Bool {
        get { UserDefaults.standard.bool(forKey: "SearchRegex") }
        set { UserDefaults.standard.set(newValue, forKey: "SearchRegex") }
    }
    static var matchCase: Bool {
        get { UserDefaults.standard.bool(forKey: "SearchMatchCase") }
        set { UserDefaults.standard.set(newValue, forKey: "SearchMatchCase") }
    }

    let text: String
    let regex: Bool
    let matchCase: Bool
    /// The compiled pattern (plain text is escaped), or nil when the text is empty or invalid.
    let re: NSRegularExpression?
    let error: String?

    init(_ text: String, regex: Bool = Finder.useRegex, matchCase: Bool = Finder.matchCase) {
        self.text = text
        self.regex = regex
        self.matchCase = matchCase
        var re: NSRegularExpression?, problem: String?
        if !text.isEmpty {
            do {
                re = try NSRegularExpression(pattern: regex ? text : NSRegularExpression.escapedPattern(for: text),
                                             options: matchCase ? [] : [.caseInsensitive])
            } catch {
                problem = "Invalid regular expression"
            }
        }
        self.re = re
        self.error = problem
    }

    var isEmpty: Bool { text.isEmpty }

    func matches(_ s: String) -> Bool {
        guard let re else { return false }
        return re.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) != nil
    }

    /// `s` with every match replaced (`$1` etc. work in regex mode), or nil if nothing matched.
    func replacing(in s: String, with replacement: String) -> String? {
        guard let re else { return nil }
        let range = NSRange(location: 0, length: (s as NSString).length)
        guard re.firstMatch(in: s, range: range) != nil else { return nil }
        let template = regex ? replacement : NSRegularExpression.escapedTemplate(for: replacement)
        return re.stringByReplacingMatches(in: s, range: range, withTemplate: template)
    }
}

extension JSONModel {
    /// The text a value is searched and replaced as: decoded for strings, the literal otherwise.
    func searchText(_ n: Int32) -> String? {
        switch kind[n] {
        case K_STR: return decodedString(n)
        case K_NUM: return raw(valOff[n], valLen[n])
        case K_TRUE: return "true"
        case K_FALSE: return "false"
        case K_NULL: return "null"
        default: return nil
        }
    }

    /// Nodes whose key or (primitive) value matches, in document order, with their lines.
    func search(_ f: Finder) -> (nodes: [Int32], lines: [Int32]) {
        guard f.re != nil, root >= 0 else { return ([], []) }
        if !f.regex { return search(f.text, matchCase: f.matchCase) }
        var cand = [Int32](), candLines = [Int32]()
        walk { n, line in
            if hasKey(n) || kind[n] >= K_STR { cand.append(n); candLines.append(line) }
        }
        var hit = [Bool](repeating: false, count: cand.count)
        let chunks = max(1, min(64, cand.count / 2048))
        hit.withUnsafeMutableBufferPointer { out in
            let out = out
            DispatchQueue.concurrentPerform(iterations: chunks) { c in
                // A private copy per worker: a shared NSRegularExpression serializes its matcher.
                guard let shared = f.re,
                      let re = try? NSRegularExpression(pattern: shared.pattern, options: shared.options) else { return }
                let base = store.ptr
                // Tests raw bytes in place (no copy) unless they hold escapes, which need decoding.
                func test(_ off: UInt32, _ len: UInt32) -> Bool {
                    let p = base + Int(off), n = Int(len)
                    if memchr(p, 0x5C, n) == nil,
                       let ns = NSString(bytesNoCopy: UnsafeMutableRawPointer(mutating: p), length: n, encoding: NSUTF8StringEncoding, freeWhenDone: false) {
                        return re.firstMatch(in: ns as String, range: NSRange(location: 0, length: ns.length)) != nil
                    }
                    let s = JSONModel.decode(String(decoding: UnsafeBufferPointer(start: p, count: n), as: UTF8.self))
                    return re.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) != nil
                }
                func word(_ w: String) -> Bool {
                    re.firstMatch(in: w, range: NSRange(location: 0, length: (w as NSString).length)) != nil
                }
                let hitTrue = word("true"), hitFalse = word("false"), hitNull = word("null")
                let a = cand.count * c / chunks, b = cand.count * (c + 1) / chunks
                for i in a..<b {
                    let n = cand[i]
                    if hasKey(n) && test(keyOff[n], keyLen[n]) { out[i] = true; continue }
                    switch kind[n] {
                    case K_STR, K_NUM: if test(valOff[n], valLen[n]) { out[i] = true }
                    case K_TRUE: out[i] = hitTrue
                    case K_FALSE: out[i] = hitFalse
                    case K_NULL: out[i] = hitNull
                    default: break
                    }
                }
            }
        }
        var nodes = [Int32](), lines = [Int32]()
        for i in 0..<cand.count where hit[i] { nodes.append(cand[i]); lines.append(candLines[i]) }
        return (nodes, lines)
    }

    /// What replacing in node `n` would produce: a new key text and/or a new value node.
    func replacement(for n: Int32, _ f: Finder, with r: String) -> (key: String?, value: Int32?) {
        var key: String?, value: Int32?
        if hasKey(n), let k = f.replacing(in: keyText(n), with: r) { key = k }
        if let t = searchText(n), let v = f.replacing(in: t, with: r) {
            // Strings stay strings; other values follow the edit rule (valid JSON as typed, else a string).
            value = kind[n] == K_STR ? makeString(v) : ((try? parseText(v)) ?? makeString(v))
        }
        return (key, value)
    }
}
