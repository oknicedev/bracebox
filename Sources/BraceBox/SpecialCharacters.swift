import AppKit

/// View › Show Special Characters: marks for what text doesn't show. Ordinary whitespace gets a
/// quiet mark (· space, → tab, ¬ line end, ↵ Windows line end); characters you'd never spot get
/// the theme's accent: non-breaking and unusual spaces, zero-width and direction marks, byte-order
/// marks, soft hyphens and control characters.
enum SpecialCharacters {
    enum Mark: Equatable {
        case quiet(String)     // ordinary whitespace
        case loud(String)      // a special character with a visible stand-in
        case bar               // a zero-width character: a thin bar where it sits
        case none              // drawn as nothing (the CR of a CRLF: the LF shows ↵)
    }

    /// The mark for the character `c` at `i` in `s`, or nil for one that shows by itself.
    static func mark(_ c: unichar, at i: Int, in s: NSString) -> Mark? {
        switch c {
        case 0x20: return .quiet("·")
        case 0x09: return .quiet("→")
        case 0x0A: return .quiet(i > 0 && s.character(at: i - 1) == 0x0D ? "↵" : "¬")
        case 0x0D: return i + 1 < s.length && s.character(at: i + 1) == 0x0A ? Mark.none : .loud("␍")
        case 0x00A0, 0x202F, 0x2007: return .loud("⍽")                  // non-breaking spaces
        case 0x2000...0x200A, 0x205F, 0x3000, 0x1680: return .loud("·")  // unusual widths of space
        case 0x2028: return .loud("⤶")                                    // line separator
        case 0x2029: return .loud("¶")                                    // paragraph separator
        case 0x200B...0x200F, 0x202A...0x202E, 0x2060...0x2064, 0x2066...0x2069, 0xFEFF, 0x00AD, 0x034F, 0x180E:
            return .bar                                                   // zero-width, joiners, direction marks, BOM, soft hyphen
        case 0x00...0x1F: return .loud(String(UnicodeScalar(0x2400 + UInt32(c))!))   // ␀ ␁ … control pictures
        case 0x7F: return .loud("␡")
        case 0x80...0x9F: return .bar
        default: return nil
        }
    }

    /// Whether `c` is one of the characters worth naming in the status bar (not plain whitespace).
    static func isSpecial(_ c: unichar, at i: Int, in s: NSString) -> Bool {
        switch mark(c, at: i, in: s) {
        case .loud, .bar: return true
        default: return false
        }
    }

    /// "U+200B ZERO WIDTH SPACE" for the character at `i`.
    static func describe(at i: Int, in s: NSString) -> String? {
        guard i < s.length else { return nil }
        let r = s.rangeOfComposedCharacterSequence(at: i)
        guard let scalar = (s.substring(with: r) as String).unicodeScalars.first else { return nil }
        let name = scalar.properties.name ?? scalar.properties.nameAlias ?? controlNames[scalar.value] ?? ""
        return String(format: "U+%04X", scalar.value) + (name.isEmpty ? "" : " " + name)
    }

    private static let controlNames: [UInt32: String] = [
        0x00: "NULL", 0x07: "BELL", 0x08: "BACKSPACE", 0x09: "TAB", 0x0B: "LINE TABULATION", 0x0C: "FORM FEED",
        0x0D: "CARRIAGE RETURN", 0x1B: "ESCAPE", 0x7F: "DELETE", 0x85: "NEXT LINE",
    ]
}

extension FoldLayoutManager {
    /// Draws the marks for the special characters in glyph range `r` (already free of fold insides).
    func drawSpecialCharacters(_ r: NSRange, at origin: NSPoint) {
        guard let ts = textStorage, let tc = textContainers.first, r.length > 0 else { return }
        let s = ts.string as NSString
        let chars = characterRange(forGlyphRange: r, actualGlyphRange: nil)
        let R = RowRenderer.shared, t = R.theme
        let quiet: [NSAttributedString.Key: Any] = [.font: R.font, .foregroundColor: t.dim]
        let loud: [NSAttributedString.Key: Any] = [.font: R.font, .foregroundColor: t.number]
        let cw = R.charWidth
        let end = min(NSMaxRange(chars), s.length)
        var buffer = [unichar](repeating: 0, count: max(0, end - chars.location))
        guard !buffer.isEmpty else { return }
        s.getCharacters(&buffer, range: NSRange(location: chars.location, length: buffer.count))
        for (n, c) in buffer.enumerated() {
            // Most characters show themselves: skip them fast.
            if c > 0x20 && c < 0x7F { continue }
            let i = chars.location + n
            guard let m = SpecialCharacters.mark(c, at: i, in: s), m != .none else { continue }
            if let f = folding, f.hiddenRange(at: i) != nil { continue }
            let g = glyphIndexForCharacter(at: i)
            guard g < numberOfGlyphs, textContainer(forGlyphAt: g, effectiveRange: nil, withoutAdditionalLayout: true) === tc else { continue }
            let frag = lineFragmentRect(forGlyphAt: g, effectiveRange: nil, withoutAdditionalLayout: true)
            let loc = location(forGlyphAt: g)
            let x = origin.x + frag.minX + loc.x
            let top = origin.y + frag.minY + loc.y - R.font.ascender
            switch m {
            case .quiet(let str), .loud(let str):
                let attrs = { if case .loud = m { return loud }; return quiet }()
                let a = NSAttributedString(string: str, attributes: attrs)
                let w = a.size().width
                // A space's dot sits in the middle of its cell; the other marks start at the character.
                let centred = c == 0x20 || str == "·" || str == "⍽" || c < 0x20 || c == 0x7F
                let dx = centred ? (cw - w) / 2 : 1
                a.draw(at: NSPoint(x: x + dx, y: top))
            case .bar:
                t.number.setFill()
                NSBezierPath(roundedRect: NSRect(x: x - 1, y: top + 1, width: 2, height: R.font.ascender - R.font.descender - 2),
                             xRadius: 1, yRadius: 1).fill()
            case .none:
                break
            }
        }
    }
}
