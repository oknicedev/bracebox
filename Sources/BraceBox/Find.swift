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
    static var wholeWord: Bool {
        get { UserDefaults.standard.bool(forKey: "SearchWholeWord") }
        set { UserDefaults.standard.set(newValue, forKey: "SearchWholeWord") }
    }
    /// Replacements take the case of what they replace (foo → bar, Foo → Bar, FOO → BAR).
    static var preserveCase: Bool {
        get { UserDefaults.standard.bool(forKey: "ReplacePreserveCase") }
        set { UserDefaults.standard.set(newValue, forKey: "ReplacePreserveCase") }
    }

    let text: String
    let regex: Bool
    let matchCase: Bool
    let wholeWord: Bool
    let preserveCase: Bool
    /// The compiled pattern (plain text is escaped), or nil when the text is empty or invalid.
    let re: NSRegularExpression?
    let error: String?

    init(_ text: String, regex: Bool = Finder.useRegex, matchCase: Bool = Finder.matchCase,
         wholeWord: Bool = Finder.wholeWord, preserveCase: Bool = Finder.preserveCase) {
        self.text = text
        self.regex = regex
        self.matchCase = matchCase
        self.wholeWord = wholeWord
        self.preserveCase = preserveCase
        var re: NSRegularExpression?, problem: String?
        if !text.isEmpty {
            var pattern = regex ? text : NSRegularExpression.escapedPattern(for: text)
            // A word edge is anything that isn't a letter, digit or underscore (so `user_id` is one word).
            if wholeWord { pattern = "(?<![\\p{L}\\p{N}_])(?:" + pattern + ")(?![\\p{L}\\p{N}_])" }
            do {
                re = try NSRegularExpression(pattern: pattern, options: matchCase ? [] : [.caseInsensitive])
            } catch {
                problem = regex ? "Invalid pattern" : "Invalid search"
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

    /// What one match is replaced with: `$1` etc. expand in regex mode, and with Preserve Case the
    /// result follows the case of the matched text.
    func replacement(for m: NSTextCheckingResult, in s: String, with replacement: String) -> String {
        guard let re else { return replacement }
        var out = regex ? re.replacementString(for: m, in: s, offset: 0, template: replacement) : replacement
        if preserveCase { out = Finder.matchingCase(of: (s as NSString).substring(with: m.range), out) }
        return out
    }

    /// `r` in the case pattern of `matched`: all caps, all lower, or capitalized.
    static func matchingCase(of matched: String, _ r: String) -> String {
        let letters = matched.filter(\.isLetter)
        guard !letters.isEmpty else { return r }
        if letters.count > 1 && letters.allSatisfy(\.isUppercase) { return r.uppercased() }
        if letters.allSatisfy(\.isLowercase) { return r.lowercased() }
        if let f = letters.first, f.isUppercase, letters.dropFirst().allSatisfy(\.isLowercase) || letters.count == 1 {
            return r.prefix(1).uppercased() + r.dropFirst()
        }
        return r
    }

    /// `s` with every match replaced, and how many there were; nil if nothing matched.
    func replacingAll(in s: String, with replacement: String) -> (text: String, count: Int)? {
        guard let re else { return nil }
        let ns = s as NSString
        let range = NSRange(location: 0, length: ns.length)
        if !preserveCase {
            let count = re.numberOfMatches(in: s, range: range)
            guard count > 0 else { return nil }
            let template = regex ? replacement : NSRegularExpression.escapedTemplate(for: replacement)
            return (re.stringByReplacingMatches(in: s, range: range, withTemplate: template), count)
        }
        let out = NSMutableString()
        var at = 0, count = 0
        re.enumerateMatches(in: s, range: range) { m, _, _ in
            guard let m else { return }
            out.append(ns.substring(with: NSRange(location: at, length: m.range.location - at)))
            out.append(self.replacement(for: m, in: s, with: replacement))
            at = NSMaxRange(m.range)
            count += 1
        }
        guard count > 0 else { return nil }
        out.append(ns.substring(from: at))
        return (out as String, count)
    }

    /// `s` with every match replaced (`$1` etc. work in regex mode), or nil if nothing matched.
    func replacing(in s: String, with replacement: String) -> String? {
        replacingAll(in: s, with: replacement)?.text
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
        if !f.regex && !f.wholeWord { return search(f.text, matchCase: f.matchCase) }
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
