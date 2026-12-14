import AppKit

/// The Find & Replace bar (⇧⌘F): two rows that float under the toolbar.
///
///     [🔍 find…            3 of 12]  [Aa] [ab] [.*]   [⌃] [⌄]                    [✕]
///     [↳ replace with…            ]  [AB]  [Replace] [Replace All]   foo → bar
///
/// It owns no search logic: the window controller reads its fields and toggles and calls back
/// through the actions set on its controls.
final class FindBar: NSView {
    let findBox = FieldBox(symbol: "magnifyingglass", placeholder: "Find")
    let replaceBox = FieldBox(symbol: "arrow.turn.down.right", placeholder: "Replace with")
    var findField: NSTextField { findBox.field }
    var replaceField: NSTextField { replaceBox.field }

    let caseToggle = ChipToggle(title: "Aa", tip: "Match Case  ⌥⇧⌘C")
    let wordToggle = ChipToggle(title: "ab", underline: true, tip: "Whole Words  ⌥⇧⌘W")
    let regexToggle = ChipToggle(title: ".*", tip: "Regular Expression  ⌥⌘R\nUse $1, $2… in the replacement")
    let preserveToggle = ChipToggle(title: "AB", tip: "Preserve Case\nfoo → bar, Foo → Bar, FOO → BAR")

    let previous = IconButton(symbol: "chevron.up", tip: "Previous Match  ⇧Return  ⇧⌘G")
    let next = IconButton(symbol: "chevron.down", tip: "Next Match  Return  ⌘G")
    let close = IconButton(symbol: "xmark", tip: "Close  Esc")
    let replaceOne = BarButton(title: "Replace", tip: "Replace this match and go to the next  Return")
    let replaceAll = BarButton(title: "Replace All", tip: "Replace every match, as one undo step  ⌥Return", prominent: true)
    /// What the current match becomes ("foo → bar"), or a note after Replace All.
    let preview = NSTextField(labelWithString: "")

    private var noteUntil: CFAbsoluteTime = 0
    private var theme = RowRenderer.shared.theme

    override init(frame: NSRect) {
        super.init(frame: frame)
        preview.lineBreakMode = .byTruncatingMiddle
        preview.cell?.usesSingleLineMode = true
        preview.setContentCompressionResistancePriority(.defaultLow - 50, for: .horizontal)
        preview.setContentHuggingPriority(.defaultLow - 50, for: .horizontal)

        let toggles = Self.row([caseToggle, wordToggle, regexToggle], spacing: 2)
        let nav = Self.row([previous, next], spacing: 0)
        let top = Self.row([findBox, toggles, nav, Self.spacer(), close], spacing: 10)
        let bottom = Self.row([replaceBox, preserveToggle, replaceOne, replaceAll, preview], spacing: 10)
        bottom.setCustomSpacing(6, after: replaceOne)
        let rows = NSStackView(views: [top, bottom])
        rows.orientation = .vertical
        rows.alignment = .leading
        rows.spacing = 6
        rows.edgeInsets = NSEdgeInsets(top: 7, left: 10, bottom: 7, right: 8)
        rows.translatesAutoresizingMaskIntoConstraints = false
        addSubview(rows)
        let sep = Hairline()
        sep.translatesAutoresizingMaskIntoConstraints = false
        addSubview(sep)
        let fieldWidth = findBox.widthAnchor.constraint(equalTo: widthAnchor, multiplier: 0.42)
        fieldWidth.priority = .defaultHigh
        NSLayoutConstraint.activate([
            rows.leadingAnchor.constraint(equalTo: leadingAnchor), rows.trailingAnchor.constraint(equalTo: trailingAnchor),
            rows.topAnchor.constraint(equalTo: topAnchor), rows.bottomAnchor.constraint(equalTo: sep.topAnchor),
            sep.leadingAnchor.constraint(equalTo: leadingAnchor), sep.trailingAnchor.constraint(equalTo: trailingAnchor),
            sep.bottomAnchor.constraint(equalTo: bottomAnchor), sep.heightAnchor.constraint(equalToConstant: 1),
            top.trailingAnchor.constraint(equalTo: rows.trailingAnchor, constant: -8),
            bottom.trailingAnchor.constraint(lessThanOrEqualTo: rows.trailingAnchor, constant: -8),
            fieldWidth,
            findBox.widthAnchor.constraint(greaterThanOrEqualToConstant: 200),
            findBox.widthAnchor.constraint(lessThanOrEqualToConstant: 520),
            replaceBox.widthAnchor.constraint(equalTo: findBox.widthAnchor),
            // The preserve-case chip sits under the toggles, the buttons under the arrows.
            preserveToggle.leadingAnchor.constraint(equalTo: caseToggle.leadingAnchor),
        ])
        findField.nextKeyView = replaceField
        replaceField.nextKeyView = findField
    }
    required init?(coder: NSCoder) { fatalError() }

    private static func row(_ views: [NSView], spacing: CGFloat) -> NSStackView {
        let s = NSStackView(views: views)
        s.orientation = .horizontal
        s.alignment = .centerY
        s.spacing = spacing
        return s
    }

    private static func spacer() -> NSView {
        let v = NSView()
        v.setContentHuggingPriority(.init(1), for: .horizontal)
        v.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        return v
    }

    // MARK: State

    /// The count shown at the end of the find field ("3 of 12", "No results").
    func setCount(_ text: String, problem: Bool) {
        findBox.trailing.stringValue = text
        findBox.trailing.textColor = problem ? .systemRed : theme.dim
        findBox.isError = problem && !text.isEmpty
    }

    /// Shows what the current match turns into.
    func setPreview(match: String?, becomes replacement: String?) {
        guard CFAbsoluteTimeGetCurrent() >= noteUntil else { return }
        guard let match, let replacement else { preview.stringValue = ""; return }
        let mono = NSFont.monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        func quoted(_ s: String) -> String {
            let one = s.replacingOccurrences(of: "\n", with: "⏎").replacingOccurrences(of: "\t", with: "⇥")
            return one.count > 60 ? String(one.prefix(60)) + "…" : one
        }
        let out = NSMutableAttributedString()
        out.append(NSAttributedString(string: quoted(match), attributes: [
            .font: mono, .foregroundColor: theme.dim, .strikethroughStyle: NSUnderlineStyle.single.rawValue,
            .strikethroughColor: theme.dim.withAlphaComponent(0.6)]))
        out.append(NSAttributedString(string: "  →  ", attributes: [.font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize), .foregroundColor: theme.dim]))
        if replacement.isEmpty {
            out.append(NSAttributedString(string: "removed", attributes: [
                .font: NSFontManager.shared.convert(NSFont.systemFont(ofSize: NSFont.smallSystemFontSize), toHaveTrait: .italicFontMask),
                .foregroundColor: theme.dim]))
        } else {
            out.append(NSAttributedString(string: quoted(replacement), attributes: [.font: mono, .foregroundColor: theme.string]))
        }
        preview.attributedStringValue = out
    }

    /// A short confirmation in place of the preview ("✓ Replaced 12"), for a couple of seconds.
    func flash(_ note: String) {
        noteUntil = CFAbsoluteTimeGetCurrent() + 2.4
        preview.attributedStringValue = NSAttributedString(string: "✓  " + note, attributes: [
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold), .foregroundColor: theme.string])
        preview.alphaValue = 0
        NSAnimationContext.runAnimationGroup { $0.duration = 0.18; preview.animator().alphaValue = 1 }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.4) { [weak self] in
            guard let self, CFAbsoluteTimeGetCurrent() >= self.noteUntil - 0.01 else { return }
            NSAnimationContext.runAnimationGroup({ $0.duration = 0.3; self.preview.animator().alphaValue = 0 }) {
                self.preview.stringValue = ""
                self.preview.alphaValue = 1
                self.onNoteEnded?()
            }
        }
    }
    var onNoteEnded: (() -> Void)?

    func apply(_ t: Theme) {
        theme = t
        for b in [findBox, replaceBox] { b.apply(t) }
        for c in [caseToggle, wordToggle, regexToggle, preserveToggle] { c.apply(t) }
        for b in [previous, next, close] { b.apply(t) }
        for b in [replaceOne, replaceAll] { b.apply(t) }
        (subviews.first { $0 is Hairline } as? Hairline)?.color = t.foreground.withAlphaComponent(0.1)
    }
}

// MARK: - Pieces

/// A rounded, themed text field with an icon in front and a note (the match count) at its end.
/// The border lights up in the theme's accent while you type in it, and turns red for a bad pattern.
final class FieldBox: NSView {
    let field = NSTextField()
    let trailing = NSTextField(labelWithString: "")
    private let icon = NSImageView()
    private var theme = RowRenderer.shared.theme
    private let placeholder: String
    var isFocused = false { didSet { if isFocused != oldValue { restyle(animated: true) } } }
    var isError = false { didSet { if isError != oldValue { restyle(animated: true) } } }

    init(symbol: String, placeholder: String) {
        self.placeholder = placeholder
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .medium))
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        field.lineBreakMode = .byTruncatingTail
        field.cell?.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.setAccessibilityLabel(placeholder)
        trailing.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
        trailing.alignment = .right
        trailing.setContentHuggingPriority(.required, for: .horizontal)
        trailing.setContentCompressionResistancePriority(.required, for: .horizontal)
        field.setContentHuggingPriority(.defaultLow - 1, for: .horizontal)
        for v in [icon, field, trailing] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 26),
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 14),
            field.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 5),
            field.centerYAnchor.constraint(equalTo: centerYAnchor),
            trailing.leadingAnchor.constraint(equalTo: field.trailingAnchor, constant: 6),
            trailing.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -9),
            trailing.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    // Clicking anywhere in the box (the icon, the padding) types in the field.
    override func mouseDown(with event: NSEvent) { window?.makeFirstResponder(field) }

    func apply(_ t: Theme) {
        theme = t
        field.textColor = t.foreground
        field.placeholderAttributedString = NSAttributedString(string: placeholder, attributes: [
            .foregroundColor: t.dim, .font: field.font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize)])
        icon.contentTintColor = t.dim
        trailing.textColor = t.dim
        restyle(animated: false)
    }

    private func restyle(animated: Bool) {
        let t = theme
        let fill = t.isTranslucent ? t.foreground.withAlphaComponent(0.07) : t.background
        let border = isError ? NSColor.systemRed.withAlphaComponent(0.85)
            : isFocused ? t.key.withAlphaComponent(0.85) : t.foreground.withAlphaComponent(0.14)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(!animated)
            CATransaction.setAnimationDuration(0.15)
            layer?.backgroundColor = fill.cgColor
            layer?.borderColor = border.cgColor
            layer?.shadowColor = (isError ? NSColor.systemRed : t.key).cgColor
            layer?.shadowOpacity = isFocused || isError ? 0.35 : 0
            layer?.shadowRadius = 3
            layer?.shadowOffset = .zero
            CATransaction.commit()
        }
        icon.contentTintColor = isFocused ? t.key : t.dim
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        restyle(animated: false)
    }
}

/// An option chip ("Aa", ".*"): quiet when off, filled with the theme's accent when on.
final class ChipToggle: NSButton {
    private var theme = RowRenderer.shared.theme
    private var hovering = false { didSet { needsDisplay = true } }
    private let label: String
    private let underline: Bool

    init(title: String, underline: Bool = false, tip: String) {
        label = title
        self.underline = underline
        super.init(frame: .zero)
        setButtonType(.pushOnPushOff)
        isBordered = false
        self.title = ""
        toolTip = tip
        setAccessibilityLabel(tip.components(separatedBy: "  ").first)
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([widthAnchor.constraint(equalToConstant: 26), heightAnchor.constraint(equalToConstant: 22)])
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
    }
    required init?(coder: NSCoder) { fatalError() }

    var isOn: Bool {
        get { state == .on }
        set { state = newValue ? .on : .off; needsDisplay = true }
    }

    func apply(_ t: Theme) { theme = t; needsDisplay = true }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func draw(_ dirtyRect: NSRect) {
        let t = theme
        let r = bounds.insetBy(dx: 1, dy: 1)
        let path = NSBezierPath(roundedRect: r, xRadius: 5, yRadius: 5)
        if isOn {
            t.key.withAlphaComponent(0.22).setFill(); path.fill()
            t.key.withAlphaComponent(0.65).setStroke(); path.lineWidth = 1; path.stroke()
        } else if hovering || isHighlighted {
            t.foreground.withAlphaComponent(isHighlighted ? 0.16 : 0.09).setFill(); path.fill()
        }
        let color: NSColor = isOn ? t.key : t.foreground.withAlphaComponent(hovering ? 0.85 : 0.6)
        let font = NSFont.monospacedSystemFont(ofSize: 11.5, weight: isOn ? .bold : .semibold)
        let s = NSMutableAttributedString(string: label)
        let all = NSRange(location: 0, length: s.length)
        s.addAttribute(.font, value: font, range: all)
        s.addAttribute(.foregroundColor, value: color, range: all)
        if underline { s.addAttribute(.underlineStyle, value: NSNumber(value: NSUnderlineStyle.single.rawValue), range: all) }
        let size = s.size()
        s.draw(at: NSPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2))
    }
}

/// A small borderless symbol button (previous, next, close) with a hover backdrop.
final class IconButton: NSButton {
    private var theme = RowRenderer.shared.theme
    private var hovering = false { didSet { needsDisplay = true } }

    init(symbol: String, tip: String) {
        super.init(frame: .zero)
        isBordered = false
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip.components(separatedBy: "  ").first)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .semibold))
        imagePosition = .imageOnly
        toolTip = tip
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([widthAnchor.constraint(equalToConstant: 24), heightAnchor.constraint(equalToConstant: 22)])
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
    }
    required init?(coder: NSCoder) { fatalError() }

    func apply(_ t: Theme) { theme = t; contentTintColor = t.foreground.withAlphaComponent(0.75); needsDisplay = true }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override var isEnabled: Bool { didSet { alphaValue = isEnabled ? 1 : 0.35 } }

    override func draw(_ dirtyRect: NSRect) {
        if isEnabled && (hovering || isHighlighted) {
            theme.foreground.withAlphaComponent(isHighlighted ? 0.16 : 0.09).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 5, yRadius: 5).fill()
        }
        super.draw(dirtyRect)
    }
}

/// A compact themed push button; the prominent one is tinted with the theme's accent.
final class BarButton: NSButton {
    private var theme = RowRenderer.shared.theme
    private var hovering = false { didSet { needsDisplay = true } }
    private let label: String
    private let prominent: Bool

    init(title: String, tip: String, prominent: Bool = false) {
        label = title
        self.prominent = prominent
        super.init(frame: .zero)
        isBordered = false
        self.title = ""
        toolTip = tip
        setAccessibilityLabel(title)
        translatesAutoresizingMaskIntoConstraints = false
        let w = ceil((title as NSString).size(withAttributes: [.font: Self.font]).width) + 22
        NSLayoutConstraint.activate([widthAnchor.constraint(equalToConstant: w), heightAnchor.constraint(equalToConstant: 24)])
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
    }
    required init?(coder: NSCoder) { fatalError() }

    private static let font = NSFont.systemFont(ofSize: 12, weight: .medium)

    func apply(_ t: Theme) { theme = t; needsDisplay = true }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override var isEnabled: Bool { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        let t = theme
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
        let base = prominent ? t.key : t.foreground
        let fill = !isEnabled ? 0.05 : isHighlighted ? 0.3 : hovering ? 0.2 : (prominent ? 0.14 : 0.08)
        base.withAlphaComponent(fill).setFill()
        path.fill()
        base.withAlphaComponent(isEnabled ? (prominent ? 0.5 : 0.16) : 0.08).setStroke()
        path.lineWidth = 1
        path.stroke()
        let color = !isEnabled ? t.foreground.withAlphaComponent(0.3) : prominent ? t.key : t.foreground
        let s = NSAttributedString(string: label, attributes: [.font: Self.font, .foregroundColor: color])
        let size = s.size()
        s.draw(at: NSPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2))
    }
}

final class Hairline: NSView {
    var color: NSColor = .separatorColor { didSet { needsDisplay = true } }
    override func draw(_ dirtyRect: NSRect) { color.setFill(); bounds.fill() }
}
