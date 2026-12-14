import AppKit

struct RowText {
    let string: NSAttributedString
    let keyRange: NSRange
    let valueRange: NSRange
}


/// Turns one row (a node, or `~node` for a closing bracket) into colored text.
/// Shared by the tree view and both sides of the diff view.
final class RowRenderer {
    static let shared = RowRenderer()
    static let maxValueBytes = 2000

    private(set) var font: NSFont = .monospacedSystemFont(ofSize: 12, weight: .regular)
    private(set) var lineHeight: CGFloat = 17
    private(set) var baseline: CGFloat = 13
    private(set) var charWidth: CGFloat = 7.2

    private var punct: [NSAttributedString.Key: Any] = [:]
    private var key: [NSAttributedString.Key: Any] = [:]
    private var str: [NSAttributedString.Key: Any] = [:]
    private var num: [NSAttributedString.Key: Any] = [:]
    private var lit: [NSAttributedString.Key: Any] = [:]
    private var dim: [NSAttributedString.Key: Any] = [:]
    private var indents: [NSAttributedString] = []

    static func dynamic(_ light: UInt32, _ dark: UInt32) -> NSColor {
        NSColor(name: nil) { appearance in
            let h = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat((h >> 16) & 0xFF) / 255, green: CGFloat((h >> 8) & 0xFF) / 255,
                           blue: CGFloat(h & 0xFF) / 255, alpha: 1)
        }
    }

    private(set) var theme = Theme.system
    private(set) var family = ""

    init() {
        let d = UserDefaults.standard
        let size = d.double(forKey: "FontSize")
        configure(family: d.string(forKey: "FontFamily") ?? "", size: size >= 8 ? size : 12,
                  theme: Theme.named(d.string(forKey: "Theme")))
    }

    var fontSize: CGFloat { font.pointSize }

    /// A monospaced font of the family ("" = system monospaced), falling back to SF Mono.
    static func font(family: String, size: CGFloat) -> NSFont {
        if !family.isEmpty, let f = NSFontManager.shared.font(withFamily: family, traits: [], weight: 5, size: size) { return f }
        return .monospacedSystemFont(ofSize: size, weight: .regular)
    }

    func configure(family: String, size: CGFloat, theme: Theme) {
        self.family = family
        self.theme = theme
        font = Self.font(family: family, size: min(max(size, 8), 32))
        let asc = font.ascender, desc = -font.descender
        lineHeight = ceil((asc + desc) * 1.38)
        baseline = round((lineHeight - (asc + desc)) / 2 + asc)
        charWidth = ("0" as NSString).size(withAttributes: [.font: font]).width
        punct = [.font: font, .foregroundColor: theme.punctuation]
        key = [.font: font, .foregroundColor: theme.key]
        str = [.font: font, .foregroundColor: theme.string]
        num = [.font: font, .foregroundColor: theme.number]
        lit = [.font: font, .foregroundColor: theme.literal]
        dim = [.font: font, .foregroundColor: theme.dim]
        indents.removeAll()
    }

    private func indent(_ depth: Int) -> NSAttributedString {
        let d = min(depth, 400)
        while indents.count <= d {
            indents.append(NSAttributedString(string: String(repeating: " ", count: indents.count * 2), attributes: punct))
        }
        return indents[d]
    }

    func row(_ m: JSONModel, _ item: Int32, folds: Bool = true) -> RowText {
        let n = m.node(item)
        let s = NSMutableAttributedString(attributedString: indent(m.depth(n)))
        var kr = NSRange(location: NSNotFound, length: 0), vr = kr
        let comma = m.next[n] >= 0
        func add(_ t: String, _ a: [NSAttributedString.Key: Any]) { s.append(NSAttributedString(string: t, attributes: a)) }
        let k = m.kind[n]
        if item < 0 {
            add(k == K_OBJ ? (comma ? "}," : "}") : (comma ? "]," : "]"), punct)
            return RowText(string: s, keyRange: kr, valueRange: vr)
        }
        if m.hasKey(n) {
            kr.location = s.length
            add("\"" + m.raw(m.keyOff[n], m.keyLen[n], limit: 1000) + "\"", key)
            kr.length = s.length - kr.location
            add(": ", punct)
        }
        vr.location = s.length
        var tail: String?
        var showComma = comma
        switch k {
        case K_OBJ, K_ARR:
            let o = k == K_OBJ ? "{" : "[", c = k == K_OBJ ? "}" : "]"
            let cnt = Int(m.count[n])
            if cnt == 0 {
                add(o + c, punct)
            } else if folds && m.isFolded(n) {
                add(o, punct); add("…", dim); add(c, punct)
                tail = "  " + cnt.formatted() + (k == K_OBJ ? (cnt == 1 ? " key" : " keys") : (cnt == 1 ? " item" : " items"))
            } else {
                add(o, punct)
                showComma = false
            }
        case K_STR:
            let len = Int(m.valLen[n])
            if len > Self.maxValueBytes {
                add("\"" + m.raw(m.valOff[n], m.valLen[n], limit: Self.maxValueBytes) + "…\"", str)
                tail = "  +" + (len - Self.maxValueBytes).formatted() + " bytes"
            } else {
                add("\"" + m.raw(m.valOff[n], m.valLen[n]) + "\"", str)
            }
        case K_NUM: add(m.raw(m.valOff[n], m.valLen[n], limit: Self.maxValueBytes), num)
        case K_TRUE: add("true", lit)
        case K_FALSE: add("false", lit)
        default: add("null", lit)
        }
        vr.length = s.length - vr.location
        if showComma { add(",", punct) }
        if let tail { add(tail, dim) }
        return RowText(string: s, keyRange: kr, valueRange: vr)
    }
}
