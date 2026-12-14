import AppKit

/// Settings › About: the app, its version, software updates and where to find out more. The
/// same story and links as the other OK, nice! apps.
final class AboutPane: NSView {
    static let repo = URL(string: "https://github.com/oknicedev/bracebox")!
    static let site = URL(string: "https://bracebox.oknice.dev")!
    static let studio = URL(string: "https://oknice.dev")!

    // Brand colours (as in the app icon).
    static let pink = Theme.c(0xFF2FB9), teal = Theme.c(0x12C9B6), amber = Theme.c(0xFFB627)

    static var version: String {
        let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        let b = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
        return "Version \(v) (\(b))"
    }

    private let statusIcon = NSImageView()
    private let statusText = NSTextField(labelWithString: "")
    private let statusSpinner = NSProgressIndicator()
    private let statusButton = NSButton(title: "Check for Updates", target: nil, action: nil)
    private let notesButton = NSButton(title: "What’s New", target: nil, action: nil)
    private let failure = NSTextField(wrappingLabelWithString: "")
    private let copyButton = NSButton()
    private let versionPill = Pill(text: AboutPane.version)

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 520, height: 520))

        // Hero
        let icon = NSImageView(image: NSApp.applicationIconImage ?? NSImage())
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.wantsLayer = true
        icon.shadow = {
            let s = NSShadow(); s.shadowColor = NSColor.black.withAlphaComponent(0.25)
            s.shadowBlurRadius = 10; s.shadowOffset = NSSize(width: 0, height: -4); return s
        }()
        let name = GlitchTitle(text: "BraceBox", size: 30)
        let tagline = NSTextField(labelWithString: "Big files. No big deal.")
        tagline.font = .systemFont(ofSize: 15, weight: .medium)
        tagline.textColor = NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? AboutPane.teal : Theme.c(0x0B8F82) }
        let blurb = NSTextField(wrappingLabelWithString: "A fast, minimalist text editor for macOS. It colours and folds code, markup and configs, finds and replaces, compares files, knows JSON inside out, and opens huge files in seconds.")
        blurb.alignment = .center
        blurb.textColor = .secondaryLabelColor
        blurb.font = .systemFont(ofSize: 12)
        blurb.preferredMaxLayoutWidth = 400

        copyButton.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: "Copy version info")?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
        copyButton.isBordered = false
        copyButton.contentTintColor = .controlAccentColor
        copyButton.toolTip = "Copy version info (handy for bug reports)"
        copyButton.target = self
        copyButton.action = #selector(copyVersion(_:))
        let versionRow = row([versionPill, copyButton], spacing: 6)

        // Software update
        statusSpinner.style = .spinning
        statusSpinner.controlSize = .small
        statusSpinner.isDisplayedWhenStopped = false
        statusText.font = .systemFont(ofSize: 12)
        statusText.lineBreakMode = .byTruncatingTail
        statusButton.bezelStyle = .rounded
        statusButton.controlSize = .small
        statusButton.target = self
        statusButton.action = #selector(updateAction(_:))
        notesButton.bezelStyle = .inline
        notesButton.isBordered = false
        notesButton.attributedTitle = NSAttributedString(string: "What’s New", attributes: [
            .foregroundColor: NSColor.linkColor, .font: NSFont.systemFont(ofSize: 12)])
        notesButton.target = self
        notesButton.action = #selector(openNotes(_:))
        failure.font = .systemFont(ofSize: 11)
        failure.textColor = .systemRed
        failure.alignment = .center
        failure.preferredMaxLayoutWidth = 420
        let statusRow = row([statusSpinner, statusIcon, statusText, notesButton, statusButton], spacing: 7)

        let hero = NSStackView(views: [icon, name, tagline, versionRow, statusRow, failure])
        hero.orientation = .vertical
        hero.alignment = .centerX
        hero.spacing = 8
        hero.setCustomSpacing(2, after: name)
        hero.setCustomSpacing(10, after: tagline)
        hero.setCustomSpacing(10, after: versionRow)

        // Private by design
        let lock = NSImageView(image: NSImage(systemSymbolName: "lock.shield.fill", accessibilityDescription: nil)!
            .withSymbolConfiguration(.init(pointSize: 15, weight: .regular))!)
        lock.contentTintColor = .controlAccentColor
        let privacyTitle = NSTextField(labelWithString: "Private by design")
        privacyTitle.font = .systemFont(ofSize: 12, weight: .semibold)
        let privacy = NSTextField(wrappingLabelWithString: "Your files never leave your Mac: BraceBox opens, edits and compares them locally. Its only network call is a check for updates on GitHub.")
        privacy.font = .systemFont(ofSize: 12)
        privacy.textColor = .secondaryLabelColor
        privacy.preferredMaxLayoutWidth = 400
        let privacyText = NSStackView(views: [privacyTitle, privacy])
        privacyText.orientation = .vertical
        privacyText.alignment = .leading
        privacyText.spacing = 2
        // The shield sits centred on the title's line (top-aligned, the symbol rode high).
        let lockSlot = NSView()
        lock.translatesAutoresizingMaskIntoConstraints = false
        lockSlot.addSubview(lock)
        NSLayoutConstraint.activate([
            lockSlot.widthAnchor.constraint(equalTo: lock.widthAnchor),
            lock.centerXAnchor.constraint(equalTo: lockSlot.centerXAnchor),
            lock.centerYAnchor.constraint(equalTo: lockSlot.centerYAnchor),
        ])
        let card = Card(content: row([lockSlot, privacyText], spacing: 10, alignment: .top))
        lockSlot.heightAnchor.constraint(equalTo: privacyTitle.heightAnchor).isActive = true   // now in one hierarchy

        // Links
        let links = row([
            linkButton("Website", "globe", AboutPane.site, tip: AboutPane.site.host),
            linkButton("Source Code", "chevron.left.forwardslash.chevron.right", AboutPane.repo, tip: "github.com/oknicedev/bracebox"),
            linkButton("Report Issue", "ladybug", AboutPane.repo.appendingPathComponent("issues"), tip: nil),
            linkButton("MIT License", "doc.text", AboutPane.repo.appendingPathComponent("blob/main/LICENSE"), tip: nil),
        ], spacing: 8)

        // Footer
        let credit = NSTextField(labelWithAttributedString: {
            let s = NSMutableAttributedString(string: "An ", attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: NSColor.labelColor])
            s.append(NSAttributedString(string: "OK, nice!", attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .medium), .link: AboutPane.studio]))
            s.append(NSAttributedString(string: " app · Low drama, high five.", attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: NSColor.labelColor]))
            return s
        }())
        credit.isSelectable = true
        credit.allowsEditingTextAttributes = true
        let copyright = NSTextField(labelWithString: (Bundle.main.object(forInfoDictionaryKey: "NSHumanReadableCopyright") as? String)?
            .components(separatedBy: " · ").first ?? "© 2026 OK, nice!")
        copyright.font = .systemFont(ofSize: 11)
        copyright.textColor = .secondaryLabelColor
        let footer = NSStackView(views: [credit, copyright])
        footer.orientation = .vertical
        footer.spacing = 3

        let all = NSStackView(views: [hero, blurb, card, links, footer])
        all.orientation = .vertical
        all.alignment = .centerX
        all.spacing = 14
        all.setCustomSpacing(18, after: hero)
        all.setCustomSpacing(18, after: links)
        all.edgeInsets = NSEdgeInsets(top: 24, left: 24, bottom: 20, right: 24)
        all.translatesAutoresizingMaskIntoConstraints = false
        let halftone = Halftone()
        halftone.translatesAutoresizingMaskIntoConstraints = false
        addSubview(halftone)
        addSubview(all)
        NSLayoutConstraint.activate([
            all.leadingAnchor.constraint(equalTo: leadingAnchor), all.trailingAnchor.constraint(equalTo: trailingAnchor),
            all.topAnchor.constraint(equalTo: topAnchor), all.bottomAnchor.constraint(equalTo: bottomAnchor),
            widthAnchor.constraint(equalToConstant: 520),
            icon.widthAnchor.constraint(equalToConstant: 104), icon.heightAnchor.constraint(equalToConstant: 104),
            card.widthAnchor.constraint(equalToConstant: 472),
            halftone.leadingAnchor.constraint(equalTo: leadingAnchor), halftone.trailingAnchor.constraint(equalTo: trailingAnchor),
            halftone.topAnchor.constraint(equalTo: topAnchor), halftone.heightAnchor.constraint(equalToConstant: 230),
        ])
        NotificationCenter.default.addObserver(self, selector: #selector(refresh), name: .updaterChanged, object: nil)
        refresh()
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { NotificationCenter.default.removeObserver(self) }

    private func row(_ views: [NSView], spacing: CGFloat, alignment: NSLayoutConstraint.Attribute = .centerY) -> NSStackView {
        let s = NSStackView(views: views)
        s.orientation = .horizontal
        s.alignment = alignment
        s.spacing = spacing
        return s
    }

    private func linkButton(_ title: String, _ symbol: String, _ url: URL, tip: String?) -> NSButton {
        let b = LinkButton(title: title, image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil)!
            .withSymbolConfiguration(.init(pointSize: 11, weight: .medium))!, target: nil, action: nil)
        b.url = url
        b.toolTip = tip ?? url.absoluteString
        return b
    }

    // MARK: Actions

    @objc private func copyVersion(_ sender: Any?) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("BraceBox \(AboutPane.version), macOS \(ProcessInfo.processInfo.operatingSystemVersionString)", forType: .string)
        versionPill.flash("Copied")
    }

    @objc private func updateAction(_ sender: Any?) {
        let u = Updater.shared
        if u.available != nil { u.installAndRestart() } else { Task { await u.check() } }
    }

    @objc private func openNotes(_ sender: Any?) {
        if let url = Updater.shared.available?.notesURL { NSWorkspace.shared.open(url) }
    }

    // MARK: Status

    /// The software-update line, as in the other apps' About.
    @objc func refresh() {
        let u = Updater.shared
        failure.isHidden = true
        notesButton.isHidden = u.available == nil
        statusButton.isHidden = false
        statusButton.isEnabled = u.canUpdateInPlace
        statusIcon.isHidden = false
        statusSpinner.stopAnimation(nil)
        statusText.textColor = .secondaryLabelColor
        statusText.toolTip = u.lastCheckError
        func icon(_ name: String, _ tint: NSColor) {
            statusIcon.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 13, weight: .regular))
            statusIcon.contentTintColor = tint
        }
        switch u.phase {
        case .checking:
            statusIcon.isHidden = true
            statusSpinner.startAnimation(nil)
            statusText.stringValue = "Checking GitHub for a new version…"
            statusButton.isHidden = true
            return
        case .downloading, .installing:
            statusIcon.isHidden = true
            statusSpinner.startAnimation(nil)
            statusText.stringValue = u.phase == .downloading ? "Downloading BraceBox \(u.available?.version ?? "")…" : "Restarting…"
            statusButton.isHidden = true
            return
        case .ready:
            icon("arrow.down.circle.fill", .controlAccentColor)
            statusText.stringValue = "BraceBox \(u.available?.version ?? "") installs when you quit"
            statusButton.title = "Restart Now"
            return
        case .failed(let message):
            failure.stringValue = message
            failure.isHidden = false
        case .idle:
            break
        }
        if u.lastCheckError != nil {
            icon("exclamationmark.triangle.fill", .systemOrange)
            statusText.stringValue = "Couldn’t check for updates"
            statusText.textColor = .systemOrange
            statusButton.title = "Try Again"
        } else if let update = u.available {
            icon("arrow.down.circle.fill", .controlAccentColor)
            statusText.stringValue = "BraceBox \(update.version) is available"
            statusText.textColor = .labelColor
            statusButton.title = { if case .failed = u.phase { return "Try Again" }; return "Install & Restart" }()
        } else if !u.canUpdateInPlace {
            icon("arrow.triangle.2.circlepath", .secondaryLabelColor)
            statusText.stringValue = "Automatic updates are off for this copy"
            statusButton.title = "Check for Updates"
            statusButton.toolTip = "Updates work when BraceBox runs from Applications"
        } else if let last = u.lastChecked {
            icon("checkmark.circle.fill", .systemGreen)
            let f = RelativeDateTimeFormatter()
            f.unitsStyle = .short
            statusText.stringValue = "BraceBox is up to date · checked \(f.localizedString(for: last, relativeTo: Date()))"
            statusButton.title = "Check for Updates"
            statusButton.toolTip = "Look for a newer version of BraceBox on GitHub"
        } else {
            icon("arrow.triangle.2.circlepath", .secondaryLabelColor)
            statusText.stringValue = "Haven’t checked for updates yet"
            statusButton.title = "Check for Updates"
        }
    }
}

// MARK: - Pieces

/// The app name with the family's off-register pink and teal ghosts behind it.
private final class GlitchTitle: NSView {
    let text: String, size: CGFloat
    init(text: String, size: CGFloat) {
        self.text = text; self.size = size
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(text)
    }
    required init?(coder: NSCoder) { fatalError() }
    private var font: NSFont { .systemFont(ofSize: size, weight: .heavy) }
    override var intrinsicContentSize: NSSize {
        let s = (text as NSString).size(withAttributes: [.font: font])
        return NSSize(width: ceil(s.width) + 4, height: ceil(s.height))
    }
    override func draw(_ dirtyRect: NSRect) {
        for (dx, color, alpha) in [(-1.2 as CGFloat, AboutPane.pink, 0.55 as CGFloat), (1.2, AboutPane.teal, 0.55), (0, NSColor.labelColor, 1)] {
            (text as NSString).draw(at: NSPoint(x: 2 + dx, y: 0), withAttributes: [.font: font, .foregroundColor: color.withAlphaComponent(alpha)])
        }
    }
}

/// A rounded capsule label ("Version 1.0 (1)") that can briefly show a note ("Copied").
private final class Pill: NSView {
    private let label = NSTextField(labelWithString: "")
    private let text: String
    init(text: String) {
        self.text = text
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 10
        label.stringValue = text
        label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        label.textColor = .secondaryLabelColor
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10), label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 3), label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
    override func updateLayer() {
        layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.07).cgColor
        layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.08).cgColor
        layer?.borderWidth = 0.5
    }
    override var wantsUpdateLayer: Bool { true }
    func flash(_ note: String) {
        label.stringValue = "✓ " + note
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak self] in self.map { $0.label.stringValue = $0.text } }
    }
}

/// A soft rounded panel.
private final class Card: NSView {
    init(content: NSView) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.cornerCurve = .continuous
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14), content.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -14),
            content.topAnchor.constraint(equalTo: topAnchor, constant: 12), content.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.035).cgColor
        layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.07).cgColor
        layer?.borderWidth = 0.5
    }
}

/// A compact filled button that opens a link.
private final class LinkButton: NSButton {
    var url: URL?
    convenience init(title: String, image: NSImage, target: AnyObject?, action: Selector?) {
        self.init(frame: .zero)
        self.title = title
        self.image = image
        imagePosition = .imageLeading
        bezelStyle = .rounded
        controlSize = .regular
        font = .systemFont(ofSize: 12)
        self.target = self
        self.action = #selector(open(_:))
    }
    @objc private func open(_ sender: Any?) { if let url { NSWorkspace.shared.open(url) } }
}

/// The family's halftone field behind the hero, fading out downwards.
private final class Halftone: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) {
        let spacing: CGFloat = 14
        var y: CGFloat = 0, rowIndex = 0
        while y < bounds.height {
            var x: CGFloat = rowIndex % 2 == 0 ? 0 : spacing / 2
            let fall = 1 - y / bounds.height
            while x < bounds.width + spacing {
                let wave = 0.5 + 0.5 * sin(Double(x) * 0.035 + Double(y) * 0.05)
                let r = spacing * 0.34 * fall * (0.4 + 0.6 * wave)
                if r > 0.4 {
                    let t = x / max(bounds.width, 1)
                    let c = AboutPane.pink.blended(withFraction: t, of: AboutPane.teal) ?? AboutPane.teal
                    c.withAlphaComponent(0.06 + 0.12 * fall).setFill()
                    NSBezierPath(ovalIn: NSRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r)).fill()
                }
                x += spacing
            }
            y += spacing; rowIndex += 1
        }
    }
}
