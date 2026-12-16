import AppKit

/// Editor colors. "System" follows light/dark mode; the others carry their own appearance,
/// which is applied to the whole window so toolbars and bars match the editor.
/// Themes the user makes are stored in UserDefaults ("CustomThemes") and can be edited in Settings.
struct Theme: Equatable {
    var id: String
    var name: String
    var appearance: NSAppearance.Name?
    var background: NSColor
    var foreground: NSColor   // plain text (text mode) and the current line number
    var punctuation: NSColor
    var key: NSColor
    var string: NSColor
    var number: NSColor
    var literal: NSColor
    var dim: NSColor          // line numbers, fold chevrons, "N items"
    /// 1 = solid. Below 1 the window shows what's behind it, through `background` at this opacity.
    var opacity: CGFloat = 1
    /// Blur what's behind a see-through window (frosted glass) rather than showing it sharp.
    var frosted = false
    var builtIn = true

    static func == (a: Theme, b: Theme) -> Bool { a.id == b.id }

    var isTranslucent: Bool { opacity < 0.995 }

    /// What editor views fill themselves with: the background when solid, nothing when see-through
    /// (the window's tint layer then provides the color, once, under everything).
    var canvas: NSColor { isTranslucent ? .clear : background }

    /// The line-number gutter: a shade off the background, so it reads as separate from the text.
    var gutter: NSColor {
        if isTranslucent { return foreground.withAlphaComponent(0.05) }
        let t = self
        return NSColor(name: nil) { ap in
            var c = NSColor.clear
            ap.performAsCurrentDrawingAppearance { c = t.wash(0.045).usingColorSpace(.sRGB) ?? t.background }
            return c
        }
    }

    /// The selected row in Tree mode and the current line in Text mode.
    func currentLineColor(focused: Bool) -> NSColor {
        if focused { return NSColor.selectedContentBackgroundColor.withAlphaComponent(0.22) }
        if self == .system { return NSColor.unemphasizedSelectedContentBackgroundColor }
        return isTranslucent ? foreground.withAlphaComponent(0.1) : wash(0.09)
    }

    /// A faint tint of the foreground over the background, for gutters and gaps.
    func wash(_ fraction: CGFloat) -> NSColor {
        background.blended(withFraction: fraction, of: foreground) ?? background
    }

    static func c(_ hex: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }

    private static func fixed(_ id: String, _ name: String, dark: Bool, bg: UInt32, fg: UInt32, punct: UInt32,
                              key: UInt32, str: UInt32, num: UInt32, lit: UInt32, dim: UInt32,
                              opacity: CGFloat = 1, frosted: Bool = false) -> Theme {
        Theme(id: id, name: name, appearance: dark ? .darkAqua : .aqua, background: c(bg), foreground: c(fg),
              punctuation: c(punct), key: c(key), string: c(str), number: c(num), literal: c(lit), dim: c(dim),
              opacity: opacity, frosted: frosted)
    }

    static let system = Theme(
        id: "system", name: "System", appearance: nil, background: .textBackgroundColor, foreground: .labelColor,
        punctuation: .secondaryLabelColor, key: RowRenderer.dynamic(0x0A58A8, 0x7DB8FF),
        string: RowRenderer.dynamic(0x1A7F37, 0x8FD19E), number: RowRenderer.dynamic(0xB35400, 0xF2A65E),
        literal: RowRenderer.dynamic(0x8250DF, 0xC6A6FF), dim: .tertiaryLabelColor)

    static let builtIns: [Theme] = [
        system,
        fixed("oknice", "OK, nice!", dark: true, bg: 0x03211F, fg: 0xE6FFF8, punct: 0x8FB8B1,
              key: 0xFF6FCB, str: 0x3FE0CD, num: 0xFFB627, lit: 0xC9A6FF, dim: 0x3F6E67),
        fixed("frost", "Frost", dark: true, bg: 0x10161F, fg: 0xE8EEF6, punct: 0x9AA6B8,
              key: 0x8CC4FF, str: 0xA8E6A1, num: 0xFFB86B, lit: 0xD6A8FF, dim: 0x6B7789, opacity: 0.62, frosted: true),
        fixed("paper", "Paper", dark: false, bg: 0xFBF8F1, fg: 0x2E2B26, punct: 0x8A8577,
              key: 0x2B5797, str: 0x4F7A28, num: 0xB0521E, lit: 0x8A3FA0, dim: 0xB9B3A5),
        fixed("midnight", "Midnight", dark: true, bg: 0x161A22, fg: 0xD6DCE8, punct: 0x8B93A5,
              key: 0x82AAFF, str: 0xC3E88D, num: 0xF78C6C, lit: 0xC792EA, dim: 0x4B5263),
        fixed("solarized-light", "Solarized Light", dark: false, bg: 0xFDF6E3, fg: 0x586E75, punct: 0x93A1A1,
              key: 0x268BD2, str: 0x2AA198, num: 0xD33682, lit: 0x6C71C4, dim: 0xB4BCB6),
        fixed("solarized-dark", "Solarized Dark", dark: true, bg: 0x002B36, fg: 0x93A1A1, punct: 0x657B83,
              key: 0x268BD2, str: 0x2AA198, num: 0xD33682, lit: 0x6C71C4, dim: 0x3E5A63),
        fixed("contrast", "High Contrast", dark: false, bg: 0xFFFFFF, fg: 0x000000, punct: 0x000000,
              key: 0x0033B3, str: 0x006B1F, num: 0x9A3A00, lit: 0x6A00B5, dim: 0x6E6E6E),
    ]

    static var all: [Theme] { builtIns + ThemeStore.custom }

    static func named(_ id: String?) -> Theme { all.first { $0.id == id } ?? system }

    // MARK: Editing

    /// The editable colors, in the order Settings shows them.
    static let colorSlots: [(key: WritableKeyPath<Theme, NSColor>, name: String, label: String)] = [
        (\.background, "background", "Background"),
        (\.foreground, "foreground", "Text"),
        (\.punctuation, "punctuation", "Punctuation"),
        (\.dim, "dim", "Line numbers"),
        (\.key, "key", "Keys"),
        (\.string, "string", "Strings"),
        (\.number, "number", "Numbers"),
        (\.literal, "literal", "true · false · null"),
    ]

    var isDark: Bool {
        if let a = appearance { return a == .darkAqua }
        return NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    }

    /// An editable copy with fixed colors (System's dynamic colors are resolved for the current look).
    func copy(named newName: String) -> Theme {
        var t = self
        let look = NSAppearance(named: isDark ? .darkAqua : .aqua) ?? NSApp.effectiveAppearance
        look.performAsCurrentDrawingAppearance {
            for s in Theme.colorSlots { t[keyPath: s.key] = t[keyPath: s.key].resolvedSRGB }
        }
        t.appearance = isDark ? .darkAqua : .aqua
        t.id = "custom-" + UUID().uuidString
        t.name = newName
        t.builtIn = false
        return t
    }
}

extension NSColor {
    /// This color as fixed sRGB, resolved for the current drawing appearance.
    var resolvedSRGB: NSColor {
        if let c = usingColorSpace(.sRGB) { return c }
        return NSColor(cgColor: cgColor)?.usingColorSpace(.sRGB) ?? self
    }

    var hexString: String {
        let c = resolvedSRGB
        func b(_ v: CGFloat) -> Int { Int((min(max(v, 0), 1) * 255).rounded()) }
        return String(format: "#%02X%02X%02X", b(c.redComponent), b(c.greenComponent), b(c.blueComponent))
    }

    convenience init?(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let v = UInt32(s, radix: 16) else { return nil }
        self.init(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255,
                  blue: CGFloat(v & 0xFF) / 255, alpha: 1)
    }
}

/// The user's own themes, kept in UserDefaults as JSON.
enum ThemeStore {
    private struct Stored: Codable {
        var id: String
        var name: String
        var dark: Bool
        var colors: [String: String]
        var opacity: Double
        var frosted: Bool
    }

    private static let key = "CustomThemes"
    private static var cache: [Theme]?

    static var custom: [Theme] {
        if let cache { return cache }
        var out: [Theme] = []
        if let data = UserDefaults.standard.data(forKey: key),
           let list = try? JSONDecoder().decode([Stored].self, from: data) {
            for s in list {
                var t = Theme.builtIns.first { $0.id == "midnight" }!
                t.id = s.id
                t.name = s.name
                t.appearance = s.dark ? .darkAqua : .aqua
                for slot in Theme.colorSlots {
                    if let hex = s.colors[slot.name], let c = NSColor(hex: hex) { t[keyPath: slot.key] = c }
                }
                t.opacity = CGFloat(min(max(s.opacity, 0.3), 1))
                t.frosted = s.frosted
                t.builtIn = false
                out.append(t)
            }
        }
        cache = out
        return out
    }

    private static func save(_ list: [Theme]) {
        cache = list
        let stored = list.map { t in
            Stored(id: t.id, name: t.name, dark: t.appearance == .darkAqua,
                   colors: Dictionary(uniqueKeysWithValues: Theme.colorSlots.map { ($0.name, t[keyPath: $0.key].hexString) }),
                   opacity: Double(t.opacity), frosted: t.frosted)
        }
        if let data = try? JSONEncoder().encode(stored) { UserDefaults.standard.set(data, forKey: key) }
    }

    /// Adds or replaces a custom theme; re-applies it if it's the current one.
    static func put(_ t: Theme) {
        var list = custom
        if let i = list.firstIndex(of: t) { list[i] = t } else { list.append(t) }
        save(list)
        if Settings.themeID == t.id { Settings.apply(relayout: false) }
    }

    static func remove(_ id: String) {
        save(custom.filter { $0.id != id })
        if Settings.themeID == id { Settings.themeID = "system" }
    }

    /// "Midnight Copy", "Midnight Copy 2", …
    static func freshName(from base: String) -> String {
        let names = Set(Theme.all.map(\.name))
        let stem = base.hasSuffix(" Copy") ? base : base + " Copy"
        if !names.contains(stem) { return stem }
        var i = 2
        while names.contains("\(stem) \(i)") { i += 1 }
        return "\(stem) \(i)"
    }
}

extension Notification.Name {
    /// Font or theme changed: views redraw (and re-layout when `userInfo["relayout"]` is true).
    static let appearanceSettingsChanged = Notification.Name("BraceBoxAppearanceSettingsChanged")
    /// The sidebar was shown or hidden in one window: every document window follows.
    static let sidebarVisibilityChanged = Notification.Name("BraceBoxSidebarVisibilityChanged")
    static let wrapLinesChanged = Notification.Name("BraceBoxWrapLinesChanged")
    static let specialCharactersChanged = Notification.Name("BraceBoxSpecialCharactersChanged")
}

/// The user's choices, persisted in UserDefaults.
enum Settings {
    static var themeID: String {
        get { UserDefaults.standard.string(forKey: "Theme") ?? "system" }
        set { UserDefaults.standard.set(newValue, forKey: "Theme"); apply(relayout: false) }
    }
    /// Font family, or "" for the system monospaced font (SF Mono).
    static var fontFamily: String {
        get { UserDefaults.standard.string(forKey: "FontFamily") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "FontFamily"); apply() }
    }
    static var fontSize: CGFloat {
        get { let s = UserDefaults.standard.double(forKey: "FontSize"); return s >= 8 ? s : 12 }
        set { UserDefaults.standard.set(min(max(newValue, 8), 32), forKey: "FontSize"); apply() }
    }
    /// Show the Stream Inspector by itself for playlists, manifests, ad responses and subtitles.
    static var streamInspector: Bool {
        get { UserDefaults.standard.object(forKey: "StreamInspector") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "StreamInspector") }
    }
    /// Show the preview by itself for SVG and markdown. Follows the last time it was shown or hidden.
    static var preview: Bool {
        get { UserDefaults.standard.object(forKey: "Preview") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "Preview") }
    }
    /// Open documents as tabs of the front window (default) rather than as separate windows.
    static var openInTabs: Bool {
        get { UserDefaults.standard.object(forKey: "OpenInTabs") as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: "OpenInTabs")
            for case let wc as DocWindowController in NSDocumentController.shared.documents.flatMap(\.windowControllers) {
                wc.window?.tabbingMode = newValue ? .preferred : .automatic
            }
        }
    }
    /// The folder the sidebar showed last (in the window last used), for new documents.
    static var lastFolder: URL? {
        get {
            guard let path = UserDefaults.standard.string(forKey: "LastFolder") else { return nil }
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue ? URL(fileURLWithPath: path, isDirectory: true) : nil
        }
        set { UserDefaults.standard.set(newValue?.path, forKey: "LastFolder") }
    }

    static var showSidebar: Bool {
        get { UserDefaults.standard.object(forKey: "ShowSidebar") as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: "ShowSidebar")
            NotificationCenter.default.post(name: .sidebarVisibilityChanged, object: nil)
        }
    }

    /// Text mode wraps long lines to the window (fast with very long lines; no horizontal scrolling).
    static var wrapLines: Bool {
        get { UserDefaults.standard.object(forKey: "WrapLines") as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: "WrapLines")
            NotificationCenter.default.post(name: .wrapLinesChanged, object: nil)
        }
    }

    /// View › Show Special Characters: marks for spaces, tabs, line ends and invisible characters.
    static var showSpecialCharacters: Bool {
        get { UserDefaults.standard.bool(forKey: "ShowSpecialCharacters") }
        set {
            UserDefaults.standard.set(newValue, forKey: "ShowSpecialCharacters")
            NotificationCenter.default.post(name: .specialCharactersChanged, object: nil)
        }
    }

    static func apply(relayout: Bool = true) {
        RowRenderer.shared.configure(family: fontFamily, size: fontSize, theme: Theme.named(themeID))
        NotificationCenter.default.post(name: .appearanceSettingsChanged, object: nil, userInfo: ["relayout": relayout])
    }

    /// Installed fixed-pitch families, for the font menu.
    static let monospacedFamilies: [String] = {
        let fm = NSFontManager.shared
        return fm.availableFontFamilies.filter { family in
            guard !family.hasPrefix("."), let f = NSFont(name: family, size: 12) ?? fm.font(withFamily: family, traits: [], weight: 5, size: 12)
            else { return false }
            return f.isFixedPitch || fm.traits(of: f).contains(.fixedPitchFontMask)
        }.sorted()
    }()
}

extension NSWindow {
    func applyTheme(_ t: Theme) {
        appearance = t.appearance.flatMap { NSAppearance(named: $0) }
    }
}
