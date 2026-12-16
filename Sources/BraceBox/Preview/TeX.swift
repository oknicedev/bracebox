import Foundation

/// LaTeX math as MathML, which WebKit typesets with the system's math font: no scripts, nothing
/// to download. It knows the notation that's usual in markdown. A command it doesn't know shows in
/// red where it is, and an equation that can't be read shows as it was written, saying why.
struct TeX {
    static func html(_ source: String, display: Bool) -> String {
        var p = TeX(source, display: display)
        let body = p.row()
        if p.problem == nil, p.i < p.s.count { p.problem = p.leftover() }
        if let why = p.problem {
            let code = "<code class=\"matherror\" title=\"\(MarkdownHTML.escape(why))\">\(MarkdownHTML.escape(source.trimmingCharacters(in: .whitespacesAndNewlines)))</code>"
            return display ? "<span class=\"math\">\(code)</span>" : code
        }
        guard display else { return "<math>\(body)</math>" }
        return "<span class=\"math\"><math display=\"block\">\(body)</math>\(p.tag.map { "<span class=\"tag\">(\(MarkdownHTML.escape($0)))</span>" } ?? "")</span>"
    }

    /// What's wrong with an equation, if anything.
    static func problem(_ source: String) -> String? {
        var p = TeX(source, display: true)
        _ = p.row()
        return p.problem ?? (p.i < p.s.count ? p.leftover() : nil)
    }

    private let s: [Character]
    private var i = 0
    private var display: Bool
    private var font = Font.normal
    private var depth = 0
    /// In small text above or below, where signs stand close.
    private var script = false
    private var problem: String?
    private var tag: String?

    private init(_ source: String, display: Bool) {
        s = Array(source)
        self.display = display
    }

    /// What a piece of math is, for the space around it.
    fileprivate enum Kind { case ordinary, function, big, open, other, space }
    fileprivate struct Atom {
        var ml: String, kind = Kind.ordinary, limits = false
        /// Limits go above and below in running text too.
        var always = false
        /// What it is to the thing after it, if that differs.
        var ending: Kind?
    }
    private enum Font { case normal, roman, bold, boldItalic, italic, blackboard, script, fraktur, sans, mono }

    // MARK: Reading

    private mutating func fail(_ why: String) { if problem == nil { problem = why } }

    private func leftover() -> String {
        if s[i] == "}" { return "There's a } without its {" }
        if s[i] == "&" { return "An & only works in a matrix, cases or align" }
        if peek("\\right") { return "There's a \\right without its \\left" }
        if peek("\\end") { return "There's an \\end without its \\begin" }
        return "Can't read this from “\(String(s[i...].prefix(12)))” on"
    }

    private mutating func skipSpace() {
        while i < s.count {
            if s[i].isWhitespace { i += 1 } else if s[i] == "%" { while i < s.count, s[i] != "\n" { i += 1 } } else { break }
        }
    }

    /// Whether `command` is next, as a whole.
    private func peek(_ command: String) -> Bool {
        let c = Array(command)
        guard i + c.count <= s.count, s[i..<(i + c.count)].elementsEqual(c) else { return false }
        return !c.last!.isASCIILetter || i + c.count == s.count || !s[i + c.count].isASCIILetter
    }

    private mutating func take(_ c: String) -> Bool {
        guard peek(c) else { return false }
        i += c.count
        return true
    }

    /// The name after a backslash: letters, or one other character.
    private mutating func name() -> String {
        i += 1
        guard i < s.count else { return "" }
        let a = i
        while i < s.count, s[i].isASCIILetter { i += 1 }
        if i == a { i += 1 }
        return String(s[a..<i])
    }

    /// The text in the next braces, as written.
    private mutating func raw() -> String {
        skipSpace()
        guard i < s.count, s[i] == "{" else { fail("A { is missing"); return "" }
        var level = 0, a = i + 1
        while i < s.count {
            if s[i] == "\\" { i += 2; continue }
            if s[i] == "{" { level += 1 } else if s[i] == "}" { level -= 1; if level == 0 { break } }
            i += 1
        }
        guard i < s.count else { i = s.count; fail("A { is never closed"); return "" }
        defer { i += 1 }
        a = min(a, i)
        return String(s[a..<i])
    }

    /// Text in square brackets, if that's next.
    private mutating func option() -> String? {
        skipSpace()
        guard i < s.count, s[i] == "[", let e = s[i...].firstIndex(of: "]") else { return nil }
        defer { i = e + 1 }
        return String(s[(i + 1)..<e])
    }

    private mutating func nested(_ f: (inout TeX) -> String) -> String {
        depth += 1
        defer { depth -= 1 }
        guard depth < 40 else { fail("It's nested too deeply"); i = s.count; return "" }
        return f(&self)
    }

    /// What a command applies to: the next braces, or the next single thing.
    private mutating func argument() -> String {
        skipSpace()
        guard i < s.count, s[i] != "}", s[i] != "&" else { fail("Something is missing at the end"); return "" }
        if s[i] == "{" { return group() }
        return nested { $0.atom(single: true)?.ml ?? "" }
    }

    private mutating func group() -> String {
        i += 1
        let body = nested { $0.row() }
        guard i < s.count, s[i] == "}" else { fail(i < s.count ? leftover() : "A { is never closed"); return "" }
        i += 1
        return "<mrow>\(body)</mrow>"
    }

    private mutating func argument(inline: Bool) -> String {
        let was = display
        if inline { display = false }
        defer { display = was }
        return argument()
    }

    private mutating func small() -> String {
        let was = script
        script = true
        defer { script = was }
        return argument(inline: true)
    }

    private mutating func argument(_ f: Font) -> String {
        let was = font
        font = f
        defer { font = was }
        return argument()
    }

    /// A row of math, up to whatever ends it (which is left to be read).
    private mutating func row(until bracket: Bool = false) -> String {
        var out = "", last: Kind?
        let wasDisplay = display, wasFont = font
        var closing = ""
        defer { display = wasDisplay; font = wasFont }
        while true {
            skipSpace()
            guard i < s.count, problem == nil else { break }
            let c = s[i]
            if c == "}" || c == "&" || bracket && c == "]" || peek("\\\\") || peek("\\cr") || peek("\\end") || peek("\\right") || peek("\\middle") { break }
            if c == "\\" {
                // Things that apply to all that's left of the row.
                if take("\\displaystyle") || take("\\textstyle") || take("\\scriptstyle") || take("\\scriptscriptstyle") {
                    let word = String(s[..<i].suffix(18)), big = word.hasSuffix("\\displaystyle"), small = word.hasSuffix("scriptstyle") ? (word.hasSuffix("scriptscriptstyle") ? 2 : 1) : 0
                    display = big
                    out += "<mstyle displaystyle=\"\(big)\" scriptlevel=\"\(small)\">"; closing = "</mstyle>" + closing
                    continue
                }
                if take("\\color") { out += "<mrow style=\"color:\(color(raw()))\">"; closing = "</mrow>" + closing; continue }
                if take("\\over") || take("\\atop") {
                    let line = s[i - 1] == "r" ? "" : " linethickness=\"0\""
                    return "<mfrac\(line)><mrow>\(out)\(closing)</mrow><mrow>\(nested { $0.row(until: bracket) })</mrow></mfrac>"
                }
                if take("\\choose") {
                    return Self.binomial("<mrow>\(out)\(closing)</mrow>", "<mrow>\(nested { $0.row(until: bracket) })</mrow>")
                }
            }
            guard var a = atom(single: false, after: last) else { continue }
            a = scripts(a)
            // A thin space sets a function's name off: 2 sin x, but sin(x).
            if last == .function && (a.kind == .ordinary || a.kind == .function || a.kind == .big) || a.kind == .function && (last == .ordinary || last == .big) {
                out += "<mspace width=\"0.1667em\"></mspace>"
            }
            out += a.ml
            last = a.ending ?? a.kind
        }
        return out + closing
    }

    /// Adds what's above and below, or after, an atom: x^2, \sum_{i=0}^n, f''.
    private mutating func scripts(_ a: Atom) -> Atom {
        var sub: String?, sup: String?, primes = "", limits = a.limits && (display || a.always)
        while true {
            skipSpace()
            guard i < s.count, problem == nil else { break }
            if take("\\limits") { limits = true; continue }
            if take("\\nolimits") { limits = false; continue }
            if s[i] == "'" || s[i] == "’" { primes += "′"; i += 1; continue }
            if s[i] == "_" {
                if sub != nil { fail("There are two subscripts in a row: put braces around one") }
                i += 1; sub = small(); continue
            }
            if s[i] == "^" {
                if sup != nil { fail("There are two superscripts in a row: put braces around one") }
                i += 1; sup = small(); continue
            }
            break
        }
        // The font's primes are raised already.
        let prime = primes.isEmpty ? "" : "<mo lspace=\"0\" rspace=\"0\">\(primes)</mo>"
        let base = a.ml.isEmpty && prime.isEmpty ? "<mrow></mrow>" : prime.isEmpty || sup == nil ? a.ml : "<mrow>\(a.ml)\(prime)</mrow>"
        var r = a
        switch (sub, sup) {
        case let (b?, p?): r.ml = limits ? "<munderover>\(base)\(b)\(p)</munderover>" : "<msubsup>\(base)\(b)\(p)</msubsup>"
        case let (b?, nil): r.ml = limits ? "<munder>\(base)\(b)</munder>" : "<msub>\(base)\(b)</msub>"
        case let (nil, p?): r.ml = limits ? "<mover>\(base)\(p)</mover>" : "<msup>\(base)\(p)</msup>"
        default: break
        }
        if sup == nil, !prime.isEmpty { r.ml = "<mrow>\(r.ml)\(prime)</mrow>" }
        return r
    }

    // MARK: Atoms

    /// The next thing in a row. A `single` one is a command's argument: one digit of a number.
    private mutating func atom(single: Bool, after last: Kind? = nil) -> Atom? {
        let c = s[i]
        if c == "{" { return Atom(ml: group()) }
        if c == "\\" { return command(after: last) }
        if c == "^" || c == "_" || c == "'" { return single ? { fail("There's nothing for a \(c) to belong to"); return nil }() : Atom(ml: "") }
        i += 1
        if c.isASCIIDigit || c == "." && i < s.count && s[i].isASCIIDigit && !single {
            var n = String(c)
            if !single { while i < s.count, s[i].isASCIIDigit || s[i] == "." && i + 1 < s.count && s[i + 1].isASCIIDigit { n.append(s[i]); i += 1 } }
            return Atom(ml: "<mn>\(n.map { styled($0) }.joined())</mn>")
        }
        if c.isLetter { return Atom(ml: letter(c)) }
        switch c {
        case "~": return Atom(ml: "<mspace width=\"0.333em\"></mspace>", kind: .space)
        case "(", "[": return Atom(ml: "<mo stretchy=\"false\">\(c)</mo>", kind: .open)
        case ")", "]": return Atom(ml: "<mo stretchy=\"false\">\(c)</mo>")
        case "|": return Atom(ml: "<mo stretchy=\"false\" lspace=\"0\" rspace=\"0\">|</mo>", kind: .ordinary)
        case "/": return Atom(ml: "<mo lspace=\"0\" rspace=\"0\">/</mo>", kind: .other)
        case "!": return Atom(ml: "<mo lspace=\"0\" rspace=\"0\">!</mo>")
        case "+", "-": return sign(c == "-" ? "−" : "+", after: last)
        case "*": return Atom(ml: "<mo>∗</mo>", kind: .other)
        default: return Atom(ml: "<mo\(script ? Self.tight : "")>\(MarkdownHTML.escape(String(c)))</mo>", kind: .other)
        }
    }

    /// A plus or minus: between two things, or in front of one.
    private func sign(_ c: String, after last: Kind?) -> Atom {
        let prefix = last == nil || last == .open || last == .other
        return Atom(ml: "<mo\(prefix ? " form=\"prefix\"" + Self.tight : script ? Self.tight : "")>\(c)</mo>", kind: .other)
    }

    private static let tight = " lspace=\"0\" rspace=\"0\""

    private func letter(_ c: Character, upright: Bool = false) -> String {
        let t = styled(c)
        // One letter in an <mi> is italic by itself, unless it's a styled one already.
        return font == .roman || upright && font == .normal ? "<mi mathvariant=\"normal\">\(t)</mi>" : "<mi>\(t)</mi>"
    }

    /// A letter or digit in the current font, as Unicode has them.
    private func styled(_ c: Character) -> String {
        guard let u = c.unicodeScalars.first, c.unicodeScalars.count == 1 else { return MarkdownHTML.escape(String(c)) }
        // Where capitals, small letters, digits, Greek capitals and small Greek letters start.
        let at: (UInt32, UInt32, UInt32, UInt32, UInt32)
        switch font {
        case .normal, .roman, .italic: return MarkdownHTML.escape(String(c))
        case .bold: at = (0x1D400, 0x1D41A, 0x1D7CE, 0x1D6A8, 0x1D6C2)
        case .boldItalic: at = (0x1D468, 0x1D482, 0x1D7CE, 0x1D6A8, 0x1D736)
        case .blackboard: at = (0x1D538, 0x1D552, 0x1D7D8, 0, 0)
        case .script: at = (0x1D49C, 0x1D4B6, 0, 0, 0)
        case .fraktur: at = (0x1D504, 0x1D51E, 0, 0, 0)
        case .sans: at = (0x1D5A0, 0x1D5BA, 0x1D7E2, 0, 0)
        case .mono: at = (0x1D670, 0x1D68A, 0x1D7F6, 0, 0)
        }
        if let e = Self.early[font]?[c] { return e }
        let start: UInt32, offset: UInt32
        switch u.value {
        case 0x41...0x5A: (start, offset) = (at.0, u.value - 0x41)
        case 0x61...0x7A: (start, offset) = (at.1, u.value - 0x61)
        case 0x30...0x39: (start, offset) = (at.2, u.value - 0x30)
        case 0x391...0x3A9: (start, offset) = (at.3, u.value - 0x391)
        case 0x3B1...0x3C9: (start, offset) = (at.4, u.value - 0x3B1)
        default: return MarkdownHTML.escape(String(c))
        }
        guard start > 0, let r = Unicode.Scalar(start + offset) else { return MarkdownHTML.escape(String(c)) }
        return String(Character(r))
    }

    /// Some letters that were in Unicode before the rest, elsewhere.
    private static let early: [Font: [Character: String]] = [
        .blackboard: ["C": "ℂ", "H": "ℍ", "N": "ℕ", "P": "ℙ", "Q": "ℚ", "R": "ℝ", "Z": "ℤ"],
        .script: ["B": "ℬ", "E": "ℰ", "F": "ℱ", "H": "ℋ", "I": "ℐ", "L": "ℒ", "M": "ℳ", "R": "ℛ", "e": "ℯ", "g": "ℊ", "o": "ℴ"],
        .fraktur: ["C": "ℭ", "H": "ℌ", "I": "ℑ", "R": "ℜ", "Z": "ℨ"],
    ]

    private static func binomial(_ a: String, _ b: String) -> String {
        "<mrow><mo stretchy=\"true\">(</mo><mfrac linethickness=\"0\">\(a)\(b)</mfrac><mo stretchy=\"true\">)</mo></mrow>"
    }

    private func color(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespaces)
        return t.wholeMatch(of: #/#[0-9a-fA-F]{3,8}|[a-zA-Z]{1,30}/#) != nil ? t : "inherit"
    }

    private static func space(_ em: Double) -> Atom { Atom(ml: "<mspace width=\"\(em)em\"></mspace>", kind: .space) }

    private mutating func command(after last: Kind?) -> Atom? {
        let n = name()
        if let k = Self.symbols[n] {
            switch k {
            case .letter(let c): return Atom(ml: letter(c))
            case .upright(let c): return Atom(ml: letter(c, upright: true))
            case .sign(let c): return sign(c, after: last)
            case .op(let c): return Atom(ml: "<mo\(script ? Self.tight : "")>\(MarkdownHTML.escape(c))</mo>", kind: .other)
            case .big(let c, let limits): return Atom(ml: "<mo\(limits ? " movablelimits=\"false\"" : "")>\(c)</mo>", kind: .big, limits: limits)
            case .fn(let c, let limits): return Atom(ml: "<mi mathvariant=\"normal\">\(c)</mi>", kind: .function, limits: limits)
            case .fence(let c, let opens): return Atom(ml: "<mo stretchy=\"false\" lspace=\"0\" rspace=\"0\">\(c)</mo>", kind: opens ? .open : .ordinary)
            case .accent(let c, let wide): return Atom(ml: "<mover accent=\"true\">\(argument())<mo stretchy=\"\(wide)\">\(c)</mo></mover>")
            case .space(let em): return Self.space(em)
            case .font(let f): return Atom(ml: argument(f))
            case .ignore: return nil
            }
        }
        switch n {
        case "frac", "dfrac", "tfrac", "cfrac":
            let was = display
            display = n == "cfrac"
            let a = argument(), b = argument()
            display = was
            let f = "<mfrac>\(a)\(b)</mfrac>"
            return Atom(ml: n == "frac" ? f : "<mstyle displaystyle=\"\(n != "tfrac")\"\(n == "tfrac" ? "" : " scriptlevel=\"0\"")>\(n == "cfrac" ? "<mfrac><mstyle displaystyle=\"true\" scriptlevel=\"0\">\(a)</mstyle><mstyle displaystyle=\"true\" scriptlevel=\"0\">\(b)</mstyle></mfrac>" : f)</mstyle>")
        case "binom", "dbinom", "tbinom":
            let b = Self.binomial(argument(inline: true), argument(inline: true))
            return Atom(ml: n == "binom" ? b : "<mstyle displaystyle=\"\(n == "dbinom")\">\(b)</mstyle>")
        case "sqrt":
            skipSpace()
            var index: String?
            if i < s.count, s[i] == "[" {
                i += 1
                index = nested { $0.row(until: true) }
                if i < s.count, s[i] == "]" { i += 1 } else { fail("A [ is never closed") }
            }
            let a = argument()
            return Atom(ml: index.map { "<mroot>\(a)<mrow>\($0)</mrow></mroot>" } ?? "<msqrt>\(a)</msqrt>")
        case "overline", "underline":
            return Atom(ml: "<mrow style=\"border-\(n == "overline" ? "top" : "bottom"):0.06em solid;padding-\(n == "overline" ? "top" : "bottom"):0.12em\">\(argument())</mrow>")
        case "overrightarrow", "overleftarrow", "overleftrightarrow":
            return Atom(ml: "<mover>\(argument())<mo stretchy=\"true\">\(n == "overrightarrow" ? "→" : n == "overleftarrow" ? "←" : "↔")</mo></mover>")
        case "overbrace": return Atom(ml: "<mover>\(argument())<mo stretchy=\"true\">⏞</mo></mover>", limits: true, always: true)
        case "underbrace": return Atom(ml: "<munder>\(argument())<mo stretchy=\"true\">⏟</mo></munder>", limits: true, always: true)
        case "overset", "stackrel":
            let a = argument(inline: true)
            return Atom(ml: "<mover>\(argument())\(a)</mover>", kind: .other)
        case "underset":
            let a = argument(inline: true)
            return Atom(ml: "<munder>\(argument())\(a)</munder>", kind: .other)
        case "xrightarrow", "xleftarrow", "xleftrightarrow", "xRightarrow", "xLeftarrow":
            let arrow = ["xrightarrow": "→", "xleftarrow": "←", "xleftrightarrow": "↔", "xRightarrow": "⇒", "xLeftarrow": "⇐"][n]!
            func pad(_ a: String) -> String { "<mrow style=\"padding:0 0.5em\">\(a)</mrow>" }
            let below = option().map { var p = TeX($0, display: false); return p.row() }
            let above = argument(inline: true), mo = "<mo stretchy=\"true\" minsize=\"1.6em\">\(arrow)</mo>"
            return Atom(ml: below.map { "<munderover>\(mo)\(pad($0))\(pad(above))</munderover>" } ?? "<mover>\(mo)\(pad(above))</mover>", kind: .other)
        case "left":
            let a = delimiter()
            var body = nested { $0.row() }
            while take("\\middle") { body += "<mo stretchy=\"true\">\(delimiter())</mo>" + nested { $0.row() } }
            guard take("\\right") else { fail(i < s.count ? leftover() : "A \\left has no \\right"); return nil }
            let b = delimiter()
            func fence(_ d: String) -> String { d.isEmpty ? "" : "<mo stretchy=\"true\" symmetric=\"true\" lspace=\"0\" rspace=\"0\">\(d)</mo>" }
            return Atom(ml: "<mrow>\(fence(a))\(body)\(fence(b))</mrow>", kind: .open, ending: .ordinary)
        case "big", "bigl", "bigr", "bigm", "Big", "Bigl", "Bigr", "Bigm", "bigg", "biggl", "biggr", "biggm", "Bigg", "Biggl", "Biggr", "Biggm":
            let size = n.hasPrefix("Bigg") ? "3em" : n.hasPrefix("bigg") ? "2.4em" : n.hasPrefix("Big") ? "1.8em" : "1.2em"
            return Atom(ml: "<mo stretchy=\"true\" symmetric=\"true\" minsize=\"\(size)\" maxsize=\"\(size)\" lspace=\"0\" rspace=\"0\">\(delimiter())</mo>", kind: n.hasSuffix("l") ? .open : .ordinary)
        case "text", "textrm", "mbox", "hbox", "textnormal": return Atom(ml: words(raw(), ""))
        case "textbf": return Atom(ml: words(raw(), "font-weight:bold"))
        case "textit", "emph": return Atom(ml: words(raw(), "font-style:italic"))
        case "texttt": return Atom(ml: words(raw(), "font-family:var(--mono)"))
        case "operatorname":
            let star = i < s.count && s[i] == "*"
            if star { i += 1 }
            let t = raw().replacing(#/\\[,;:! ]/#, with: " ").replacing("\\", with: "")
            return Atom(ml: "<mi mathvariant=\"normal\">\(MarkdownHTML.escape(t))</mi>", kind: .function, limits: star)
        case "mathop": return Atom(ml: argument(), kind: .big, limits: true)
        case "mathrel", "mathbin", "mathpunct": return Atom(ml: argument(), kind: .other)
        case "mathord", "mathinner", "mathopen", "mathclose", "smash", "mathstrut": return n == "mathstrut" ? nil : Atom(ml: argument())
        case "textcolor":
            let c = color(raw())
            return Atom(ml: "<mrow style=\"color:\(c)\">\(argument())</mrow>")
        case "boxed", "fbox": return Atom(ml: "<mrow style=\"border:1px solid;padding:0.3em 0.4em\">\(argument())</mrow>")
        case "cancel", "bcancel", "xcancel":
            let line = { (to: String) in "linear-gradient(to \(to),transparent calc(50% - 0.04em),currentColor calc(50% - 0.03em),currentColor calc(50% + 0.03em),transparent calc(50% + 0.04em))" }
            let lines = n == "cancel" ? line("bottom right") : n == "bcancel" ? line("top right") : line("bottom right") + "," + line("top right")
            return Atom(ml: "<mrow style=\"background:\(lines)\">\(argument())</mrow>")
        case "phantom", "hphantom", "vphantom":
            let a = argument()
            return Atom(ml: n == "vphantom" ? "<mpadded width=\"0\"><mphantom>\(a)</mphantom></mpadded>" : "<mphantom>\(a)</mphantom>")
        case "not":
            skipSpace()
            guard i < s.count else { return nil }
            let c: String
            if s[i] == "\\" {
                let m = name()
                if case .op(let o)? = Self.symbols[m] { c = o } else { return Atom(ml: unknown("\\not\\" + m)) }
            } else { c = String(s[i]); i += 1 }
            return Atom(ml: "<mo>\(MarkdownHTML.escape((c + "\u{338}").precomposedStringWithCanonicalMapping))</mo>", kind: .other)
        case "pmod": return Atom(ml: "<mspace width=\"1em\"></mspace><mo stretchy=\"false\">(</mo><mi mathvariant=\"normal\">mod</mi><mspace width=\"0.333em\"></mspace>\(argument())<mo stretchy=\"false\">)</mo>").grouped()
        case "bmod", "mod": return Atom(ml: "<mspace width=\"0.2222em\"></mspace><mi mathvariant=\"normal\">mod</mi><mspace width=\"0.2222em\"></mspace>", kind: .other).grouped()
        case "hspace", "hskip", "mspace":
            if i < s.count, s[i] == "*" { i += 1 }
            let t = raw()
            guard let m = t.firstMatch(of: #/^\s*(-?[0-9.]+)\s*(em|ex|mu|pt|px|cm|mm|in)\s*$/#), let v = Double(m.output.1) else { return nil }
            let unit = ["em": 1, "ex": 0.45, "mu": 1.0 / 18, "pt": 0.1, "px": 0.075, "cm": 2.8, "mm": 0.28, "in": 7.2][String(m.output.2)]!
            return Self.space(min(20, max(-5, v * unit)))
        case "tag":
            if i < s.count, s[i] == "*" { i += 1 }
            tag = raw().replacing("$", with: "")
            return nil
        case "label": _ = raw(); return nil
        case "substack":
            skipSpace()
            guard i < s.count, s[i] == "{" else { fail("A { is missing"); return nil }
            i += 1
            let r = rows()
            guard i < s.count, s[i] == "}" else { fail("A { is never closed"); return nil }
            i += 1
            return Atom(ml: Self.table(r.cells, r.lines) { _ in "padding:0" })
        case "begin": return environment()
        case "": fail("There's a \\ with nothing after it"); return nil
        default: return Atom(ml: unknown("\\" + n))
        }
    }

    private func unknown(_ n: String) -> String { "<mtext class=\"unknown\" title=\"BraceBox doesn't know \(MarkdownHTML.escape(n))\">\(MarkdownHTML.escape(n))</mtext>" }

    /// Words among the math, which can have math of their own: \text{if $x$ is even}.
    private func words(_ t: String, _ style: String) -> String {
        var out = ""
        for (k, part) in t.replacing("\\$", with: "\u{10FFF2}").components(separatedBy: "$").enumerated() where !part.isEmpty {
            if k % 2 == 1, depth < 30 {
                var p = TeX(part.replacing("\u{10FFF2}", with: "\\$"), display: false)
                p.depth = depth + 1
                out += "<mrow>\(p.row())</mrow>"
                continue
            }
            let plain = part.replacing("\u{10FFF2}", with: "$").replacing(#/\\([%_&#{} ])/#) { String($0.output.1) }.replacing(#/\s+/#, with: "\u{A0}")
            out += "<mtext\(style.isEmpty ? "" : " style=\"\(style)\"")>\(MarkdownHTML.escape(plain))</mtext>"
        }
        return "<mrow>\(out)</mrow>"
    }

    /// The delimiter after \left, \right, \middle or \big. "." is none.
    private mutating func delimiter() -> String {
        skipSpace()
        guard i < s.count else { fail("A bracket is missing"); return "" }
        if s[i] == "\\" {
            let n = name()
            switch Self.symbols[n] {
            case .fence(let c, _)?: return c
            case .op(let c)? where "↑↓↕⇑⇓⇕∣∥\\".contains(c): return c
            default: if n == "backslash" { return "\\" }; fail("\\\(n) isn't a bracket"); return ""
            }
        }
        defer { i += 1 }
        switch s[i] {
        case ".": return ""
        case "<": return "⟨"
        case ">": return "⟩"
        case "(", ")", "[", "]", "|", "/": return String(s[i])
        default: fail("“\(s[i])” isn't a bracket"); return ""
        }
    }

    // MARK: Rows and columns

    /// Cells by row, and which rows have a line above them (one more than the rows: the last is below).
    private mutating func rows() -> (cells: [[String]], lines: Set<Int>, tags: [Int: String]) {
        var cells: [[String]] = [[]], lines: Set<Int> = [], tags: [Int: String] = [:]
        let outer = tag
        defer { tag = outer }
        tag = nil
        while problem == nil {
            skipSpace()
            while take("\\hline") || take("\\hdashline") { lines.insert(cells.count - 1); skipSpace() }
            cells[cells.count - 1].append(nested { $0.row() })
            if let t = tag { tags[cells.count - 1] = t; tag = nil }
            guard i < s.count else { break }
            if s[i] == "&" { i += 1; continue }
            if take("\\\\") || take("\\cr") {
                if i < s.count, s[i] == "*" { i += 1 }
                if i < s.count, s[i] == "[", let o = option(), o.firstMatch(of: #/^\s*-?[0-9.]+\s*[a-z]{2}\s*$/#) == nil { fail("“[\(o)]” isn't a distance"); break }
                cells.append([])
                continue
            }
            break
        }
        if cells.count > 1, cells.last! == [""] { cells.removeLast() }
        return (cells, lines, tags)
    }

    private static func table(_ cells: [[String]], _ lines: Set<Int>, _ attributes: String = "", tags: [Int: String] = [:], style: (Int) -> String) -> String {
        var out = "<mtable\(attributes)>"
        let width = cells.map(\.count).max() ?? 0
        for (r, row) in cells.enumerated() {
            out += "<mtr>"
            let rule = (lines.contains(r) ? ";border-top:1px solid" : "") + (r == cells.count - 1 && lines.contains(r + 1) ? ";border-bottom:1px solid" : "")
            for c in 0..<width { out += "<mtd style=\"\(style(c))\(rule)\">\(c < row.count ? row[c] : "")</mtd>" }
            if !tags.isEmpty { out += "<mtd style=\"padding-left:2.5em;text-align:right\">\(tags[r].map { "<mtext>(\(MarkdownHTML.escape($0)))</mtext>" } ?? "")</mtd>" }
            out += "</mtr>"
        }
        return out + "</mtable>"
    }

    private mutating func environment() -> Atom? {
        let full = raw().trimmingCharacters(in: .whitespaces), name = full.hasSuffix("*") ? String(full.dropLast()) : full
        let was = display
        defer { display = was }
        var make: ((cells: [[String]], lines: Set<Int>, tags: [Int: String])) -> String
        func fenced(_ a: String, _ body: String, _ b: String) -> String {
            "<mrow>" + (a.isEmpty ? "" : "<mo stretchy=\"true\" symmetric=\"true\">\(a)</mo>") + body + (b.isEmpty ? "" : "<mo stretchy=\"true\" symmetric=\"true\">\(b)</mo>") + "</mrow>"
        }
        let brackets = ["matrix": ("", ""), "pmatrix": ("(", ")"), "bmatrix": ("[", "]"), "Bmatrix": ("{", "}"), "vmatrix": ("|", "|"), "Vmatrix": ("‖", "‖"), "smallmatrix": ("", "")]
        switch name {
        case "matrix", "pmatrix", "bmatrix", "Bmatrix", "vmatrix", "Vmatrix", "smallmatrix":
            display = false
            if full.hasSuffix("*") { _ = option() }
            let (a, b) = brackets[name]!, small = name == "smallmatrix"
            make = { fenced(a, Self.table($0.cells, $0.lines) { _ in small ? "padding:0.05em 0.25em" : "padding:0.22em 0.45em" }, b) }
            if small { let m = make; make = { "<mstyle scriptlevel=\"1\">\(m($0))</mstyle>" } }
        case "cases", "rcases", "dcases":
            display = name == "dcases"
            make = {
                let t = Self.table($0.cells, $0.lines, name == "dcases" ? " displaystyle=\"true\"" : "") { "text-align:left;padding:0.2em 0\($0 > 0 ? ";padding-left:1em" : "")" }
                return name == "rcases" ? fenced("", t, "}") : fenced("{", t, "")
            }
        case "align", "aligned", "alignat", "alignedat", "split", "eqnarray", "flalign":
            display = true
            if name.hasSuffix("at") { _ = raw() }
            if name == "aligned" { _ = option() }
            let three = name == "eqnarray"
            make = { r in
                Self.table(r.cells, r.lines, " displaystyle=\"true\"", tags: r.tags) { c in
                    three ? "padding:0.25em 0.15em;text-align:\(["right", "center", "left"][c % 3])"
                        : "padding:0.25em 0\(c % 2 == 0 && c > 0 ? ";padding-left:2em" : "");text-align:\(c % 2 == 0 ? "right" : "left")"
                }
            }
        case "gather", "gathered", "multline":
            display = true
            make = { r in Self.table(r.cells, r.lines, " displaystyle=\"true\"", tags: r.tags) { _ in "padding:0.25em 0;text-align:center" } }
        case "equation", "displaymath", "math":
            display = true
            let body = nested { $0.row() }
            guard ends(full) else { return nil }
            return Atom(ml: "<mrow>\(body)</mrow>")
        case "array", "subarray":
            display = false
            _ = option()
            // Columns: l, c, r, and | for a line between them.
            var columns: [(align: String, before: Bool)] = [], bar = false
            for c in raw() {
                switch c {
                case "|": bar = true
                case "l", "c", "r": columns.append((c == "l" ? "left" : c == "r" ? "right" : "center", bar)); bar = false
                default: break
                }
            }
            let last = bar, count = columns.count
            make = { r in
                Self.table(r.cells, r.lines) { c in
                    guard c < count else { return "padding:0.22em 0.45em" }
                    return "padding:0.22em 0.5em;text-align:\(columns[c].align)\(columns[c].before ? ";border-left:1px solid" : "")\(last && c == count - 1 ? ";border-right:1px solid" : "")"
                }
            }
        default:
            fail("BraceBox doesn't know \\begin{\(full)}")
            return nil
        }
        let r = rows()
        guard ends(full) else { return nil }
        return Atom(ml: make(r))
    }

    /// Reads the \end of an environment.
    private mutating func ends(_ name: String) -> Bool {
        guard problem == nil else { return false }
        guard i < s.count, take("\\end") else { fail(i < s.count ? leftover() : "\\begin{\(name)} has no \\end"); return false }
        let e = raw().trimmingCharacters(in: .whitespaces)
        if e != name { fail("\\begin{\(name)} ends with \\end{\(e)}") }
        return problem == nil
    }

    // MARK: Names

    private enum Symbol {
        case letter(Character), upright(Character), sign(String), op(String), big(String, Bool), fn(String, Bool)
        case fence(String, Bool), accent(String, Bool), space(Double), font(Font), ignore
    }

    private static let symbols: [String: Symbol] = {
        var d: [String: Symbol] = [:]
        func add(_ list: String, _ make: (String) -> Symbol) {
            let w = list.split(whereSeparator: \.isWhitespace)
            for k in stride(from: 0, to: w.count - 1, by: 2) { d[String(w[k])] = make(String(w[k + 1])) }
        }
        add("""
        alpha α beta β gamma γ delta δ epsilon ϵ varepsilon ε zeta ζ eta η theta θ vartheta ϑ iota ι kappa κ varkappa ϰ lambda λ mu μ nu ν
        xi ξ omicron ο pi π varpi ϖ rho ρ varrho ϱ sigma σ varsigma ς tau τ upsilon υ phi ϕ varphi φ chi χ psi ψ omega ω digamma ϝ
        partial ∂ imath ı jmath ȷ ell ℓ wp ℘
        """) { .letter(Character($0)) }
        add("""
        Gamma Γ Delta Δ Theta Θ Lambda Λ Xi Ξ Pi Π Sigma Σ Upsilon Υ Phi Φ Psi Ψ Omega Ω hbar ℏ hslash ℏ Re ℜ Im ℑ nabla ∇ infty ∞
        emptyset ∅ varnothing ∅ forall ∀ exists ∃ nexists ∄ top ⊤ bot ⊥ angle ∠ measuredangle ∡ triangle △ square □ Box □ blacksquare ■ qed ∎
        aleph ℵ beth ℶ prime ′ degree ° dots … ldots … dotsc … dotso … cdots ⋯ dotsb ⋯ dotsm ⋯ dotsi ⋯ vdots ⋮ ddots ⋱ checkmark ✓ S § P ¶
        pounds £ euro € yen ¥ copyright © clubsuit ♣ diamondsuit ♢ heartsuit ♡ spadesuit ♠ flat ♭ natural ♮ sharp ♯ bigstar ★ mho ℧ eth ð
        % % # # & & _ _ $ $ R ℝ N ℕ Z ℤ Q ℚ C ℂ
        """) { .upright(Character($0)) }
        add("pm ± mp ∓") { .sign($0) }
        add("""
        times × div ÷ cdot ⋅ ast ∗ star ⋆ circ ∘ bullet ∙ oplus ⊕ ominus ⊖ otimes ⊗ oslash ⊘ odot ⊙ dagger † ddagger ‡ cap ∩ cup ∪ uplus ⊎ sqcap ⊓ sqcup ⊔
        vee ∨ lor ∨ wedge ∧ land ∧ setminus ∖ smallsetminus ∖ wr ≀ amalg ⨿ lnot ¬ neg ¬ rtimes ⋊ ltimes ⋉ bowtie ⋈ boxplus ⊞ boxtimes ⊠ diamond ⋄ triangleleft ◃ triangleright ▹
        leq ≤ le ≤ geq ≥ ge ≥ leqslant ⩽ geqslant ⩾ neq ≠ ne ≠ equiv ≡ sim ∼ simeq ≃ approx ≈ cong ≅ propto ∝ varpropto ∝ ll ≪ gg ≫ lll ⋘ ggg ⋙ prec ≺ succ ≻ preceq ⪯ succeq ⪰
        in ∈ notin ∉ ni ∋ owns ∋ subset ⊂ supset ⊃ subseteq ⊆ supseteq ⊇ subsetneq ⊊ supsetneq ⊋ sqsubseteq ⊑ sqsupseteq ⊒ mid ∣ nmid ∤ parallel ∥ nparallel ∦ perp ⟂
        vdash ⊢ dashv ⊣ models ⊨ vDash ⊨ Vdash ⊩ asymp ≍ doteq ≐ coloneqq ≔ eqqcolon ≕ triangleq ≜ lesssim ≲ gtrsim ≳ approxeq ≊ lessgtr ≶ nleq ≰ ngeq ≱ nless ≮ ngtr ≯ ncong ≇ nsim ≁
        smile ⌣ frown ⌢ therefore ∴ because ∵ colon : lt < gt > backslash \\
        to → rightarrow → gets ← leftarrow ← leftrightarrow ↔ Rightarrow ⇒ Leftarrow ⇐ Leftrightarrow ⇔ implies ⟹ impliedby ⟸ iff ⟺ mapsto ↦ longmapsto ⟼
        longrightarrow ⟶ longleftarrow ⟵ longleftrightarrow ⟷ Longrightarrow ⟹ Longleftarrow ⟸ Longleftrightarrow ⟺ uparrow ↑ downarrow ↓ updownarrow ↕ Uparrow ⇑ Downarrow ⇓ Updownarrow ⇕
        nearrow ↗ searrow ↘ swarrow ↙ nwarrow ↖ hookrightarrow ↪ hookleftarrow ↩ rightharpoonup ⇀ rightharpoondown ⇁ leftharpoonup ↼ leftharpoondown ↽ rightleftharpoons ⇌ leftrightharpoons ⇋
        leadsto ⇝ rightsquigarrow ⇝ twoheadrightarrow ↠ rightarrowtail ↣ circlearrowleft ↺ circlearrowright ↻ nrightarrow ↛ nleftarrow ↚ nRightarrow ⇏ nLeftarrow ⇍ rightrightarrows ⇉ multimap ⊸
        """) { .op($0) }
        add("sum ∑ prod ∏ coprod ∐ bigcap ⋂ bigcup ⋃ bigvee ⋁ bigwedge ⋀ bigoplus ⨁ bigotimes ⨂ bigodot ⨀ biguplus ⨄ bigsqcup ⨆") { .big($0, true) }
        add("int ∫ iint ∬ iiint ∭ iiiint ⨌ oint ∮ oiint ∯ oiiint ∰ smallint ∫") { .big($0, false) }
        for f in "sin cos tan cot sec csc arcsin arccos arctan arccot sinh cosh tanh coth log ln lg exp dim ker hom arg deg sgn tr rank".split(separator: " ") { d[String(f)] = .fn(String(f), false) }
        for f in "lim max min sup inf det gcd lcm Pr argmax argmin".split(separator: " ") { d[String(f)] = .fn(String(f), true) }
        d["limsup"] = .fn("lim\u{2009}sup", true); d["liminf"] = .fn("lim\u{2009}inf", true)
        add("{ { lbrace { langle ⟨ lfloor ⌊ lceil ⌈ lvert | lVert ‖ lbrack [ lgroup ⟮ ulcorner ⌜ llbracket ⟦") { .fence($0, true) }
        add("} } rbrace } rangle ⟩ rfloor ⌋ rceil ⌉ rvert | rVert ‖ rbrack ] rgroup ⟯ urcorner ⌝ rrbracket ⟧ vert | Vert ‖ | ‖") { .fence($0, false) }
        add("hat ˆ check ˇ tilde ˜ acute ´ grave ` dot ˙ ddot ¨ breve ˘ bar ¯ vec → mathring ˚") { .accent($0, false) }
        add("widehat ˆ widetilde ˜ widecheck ˇ") { .accent($0, true) }
        d[","] = .space(0.1667); d["thinspace"] = .space(0.1667); d[":"] = .space(0.2222); d[">"] = .space(0.2222); d["medspace"] = .space(0.2222)
        d[";"] = .space(0.2778); d["thickspace"] = .space(0.2778); d["!"] = .space(-0.1667); d["negthinspace"] = .space(-0.1667)
        d[" "] = .space(0.333); d["\n"] = .space(0.333); d["quad"] = .space(1); d["qquad"] = .space(2); d["enspace"] = .space(0.5); d["space"] = .space(0.333)
        for (n, f) in [("mathrm", Font.roman), ("mathup", .roman), ("rm", .roman), ("mathbf", .bold), ("bf", .bold), ("boldsymbol", .boldItalic), ("bm", .boldItalic), ("pmb", .boldItalic), ("mathit", .italic), ("mathnormal", .normal),
                       ("mathbb", .blackboard), ("Bbb", .blackboard), ("mathcal", .script), ("mathscr", .script), ("cal", .script), ("mathfrak", .fraktur), ("frak", .fraktur), ("mathsf", .sans), ("mathtt", .mono)] { d[n] = .font(f) }
        for n in ["nonumber", "notag", "noindent", "allowbreak", "nobreak", "strut", "centering", "relax"] { d[n] = .ignore }
        return d
    }()
}

fileprivate extension TeX.Atom {
    /// Several things as one, for what's written above or after them.
    func grouped() -> Self { var a = self; a.ml = "<mrow>\(ml)</mrow>"; return a }
}

private extension Character {
    var isASCIILetter: Bool { isASCII && isLetter }
    var isASCIIDigit: Bool { isASCII && isNumber }
}
