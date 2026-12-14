import AppKit
import UniformTypeIdentifiers

extension NSToolbarItem.Identifier {
    static let generalPane = Self("general")
    static let themesPane = Self("themes")
    static let aboutPane = Self("about")
}

/// Settings (⌘,). General: font, size, tabs, default app. Themes: pick, create and edit themes.
final class SettingsWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate,
    NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    static let shared = SettingsWindowController()

    enum Pane: String { case general, themes, about }

    // General
    private let fontPopup = NSPopUpButton()
    private let sizeField = NSTextField()
    private let sizeStepper = NSStepper()
    private let tabsToggle = NSButton(checkboxWithTitle: "Open files in tabs", target: nil, action: nil)
    private let defaultLabel = NSTextField(labelWithString: "")
    private let defaultButton = NSButton(title: "Always Open JSON Files with BraceBox", target: nil, action: nil)
    private var generalPreview: (NSScrollView, TreeView)!

    // Themes
    private let themeTable = NSTableView()
    private let addButton = NSButton()
    private let removeButton = NSButton()
    private let nameField = NSTextField()
    private let lookControl = NSSegmentedControl(labels: ["Light", "Dark"], trackingMode: .selectOne, target: nil, action: nil)
    private var wells: [NSColorWell] = []
    private let opacitySlider = NSSlider(value: 100, minValue: 30, maxValue: 100, target: nil, action: nil)
    private let opacityLabel = NSTextField(labelWithString: "100 %")
    private let frostToggle = NSButton(checkboxWithTitle: "Frosted glass (blur what’s behind the window)", target: nil, action: nil)
    private let builtInNote = NSTextField(wrappingLabelWithString: "")
    private var themePreview: (NSScrollView, TreeView)!
    private var themes: [Theme] = []

    private var generalView: NSView!
    private var themesView: NSView!
    private var aboutView: AboutPane!
    private var aboutItem: NSToolbarItem?
    private(set) var pane: Pane = .general

    private static let sample = """
    {
      "name": "BraceBox",
      "version": 1.0,
      "themes": ["System", "Paper", "Midnight"],
      "fast": true,
      "frills": null,
      "font": { "family": "SF Mono", "size": 12 }
    }
    """

    init() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 420),
                         styleMask: [.titled, .closable], backing: .buffered, defer: true)
        w.isReleasedWhenClosed = false
        w.tabbingMode = .disallowed
        super.init(window: w)
        w.delegate = self
        generalView = buildGeneral()
        themesView = buildThemes()
        aboutView = AboutPane()
        let tb = NSToolbar(identifier: "BraceBoxSettings")
        tb.delegate = self
        tb.displayMode = .iconAndLabel
        w.toolbar = tb
        w.toolbarStyle = .preference
        show(.general, animate: false)
        w.center()
        NotificationCenter.default.addObserver(self, selector: #selector(settingsChanged(_:)), name: .appearanceSettingsChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(updaterChanged(_:)), name: .updaterChanged, object: nil)
    }

    /// About's toolbar icon carries a red dot while an update is waiting.
    @objc private func updaterChanged(_ note: Notification) {
        aboutItem?.image = aboutIcon(dot: Updater.shared.available != nil)
    }

    private func aboutIcon(dot: Bool) -> NSImage {
        let base = symbol("info.circle", "About")
        guard dot else { return base }
        let size = NSSize(width: 26, height: 24)
        let img = NSImage(size: size, flipped: false) { rect in
            let glyph = base.copy() as! NSImage
            let g = NSRect(x: (rect.width - glyph.size.width) / 2, y: (rect.height - glyph.size.height) / 2,
                           width: glyph.size.width, height: glyph.size.height)
            glyph.isTemplate = false
            glyph.draw(in: g)
            NSColor.secondaryLabelColor.set()
            g.fill(using: .sourceAtop)
            let d: CGFloat = 8
            NSColor.systemRed.setFill()
            NSBezierPath(ovalIn: NSRect(x: rect.maxX - d - 1, y: rect.maxY - d - 1, width: d, height: d)).fill()
            return true
        }
        img.accessibilityDescription = "About (update available)"
        return img
    }
    required init?(coder: NSCoder) { fatalError() }

    // MARK: Panes

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [.generalPane, .themesPane, .aboutPane] }
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [.generalPane, .themesPane, .aboutPane] }
    func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [.generalPane, .themesPane, .aboutPane] }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: id)
        item.target = self
        item.action = #selector(paneClicked(_:))
        if id == .generalPane {
            item.label = "General"
            item.image = symbol("gearshape", "General")
        } else if id == .aboutPane {
            item.label = "About"
            item.image = aboutIcon(dot: Updater.shared.available != nil)
            aboutItem = item
        } else {
            item.label = "Themes"
            item.image = symbol("paintpalette", "Themes")
        }
        return item
    }

    @objc private func paneClicked(_ sender: NSToolbarItem) { show(Pane(rawValue: sender.itemIdentifier.rawValue) ?? .general) }

    func show(_ p: Pane, animate: Bool = true) {
        guard let w = window else { return }
        pane = p
        let v: NSView = p == .general ? generalView : p == .themes ? themesView : aboutView
        w.toolbar?.selectedItemIdentifier = NSToolbarItem.Identifier(p.rawValue)
        w.title = p == .general ? "General" : p == .themes ? "Themes" : "About"
        if p == .about {
            aboutView.refresh()
            Updater.shared.checkIfStale()
        }
        sync()
        v.layoutSubtreeIfNeeded()
        let size = v.fittingSize
        w.contentView = NSView()
        var frame = w.frameRect(forContentRect: NSRect(origin: .zero, size: size))
        frame.origin = NSPoint(x: w.frame.minX, y: w.frame.maxY - frame.height)
        w.setFrame(frame, display: true, animate: animate && w.isVisible)
        w.contentView = v
        DispatchQueue.main.async { self.pinPreviews() }
    }

    // MARK: General

    private func buildGeneral() -> NSView {
        fontPopup.addItem(withTitle: "System Monospaced (SF Mono)")
        fontPopup.lastItem?.representedObject = ""
        fontPopup.menu?.addItem(.separator())
        for f in Settings.monospacedFamilies where f != "SF Mono" {
            fontPopup.addItem(withTitle: f)
            fontPopup.lastItem?.representedObject = f
            if let font = NSFontManager.shared.font(withFamily: f, traits: [], weight: 5, size: 13) {
                fontPopup.lastItem?.attributedTitle = NSAttributedString(string: f, attributes: [.font: font])
            }
        }
        fontPopup.target = self
        fontPopup.action = #selector(fontChosen(_:))
        fontPopup.widthAnchor.constraint(greaterThanOrEqualToConstant: 260).isActive = true

        sizeField.alignment = .right
        sizeField.formatter = {
            let f = NumberFormatter()
            f.minimum = 8; f.maximum = 32; f.maximumFractionDigits = 0
            return f
        }()
        sizeField.target = self
        sizeField.action = #selector(sizeTyped(_:))
        sizeField.widthAnchor.constraint(equalToConstant: 44).isActive = true
        sizeStepper.minValue = 8; sizeStepper.maxValue = 32; sizeStepper.increment = 1
        sizeStepper.target = self
        sizeStepper.action = #selector(sizeStepped(_:))
        let pt = NSTextField(labelWithString: "pt   ⌘+ / ⌘− work in any window")
        pt.textColor = .secondaryLabelColor
        let sizeRow = NSStackView(views: [sizeField, sizeStepper, pt])
        sizeRow.spacing = 4

        tabsToggle.target = self
        tabsToggle.action = #selector(tabsToggled(_:))
        let tabsNote = small("New windows join the front window as tabs. ⌘T opens a new tab.")

        defaultButton.target = self
        defaultButton.action = #selector(makeDefault(_:))
        defaultButton.bezelStyle = .rounded
        defaultLabel.textColor = .secondaryLabelColor
        defaultLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)

        let grid = NSGridView(views: [
            [label("Font:"), fontPopup],
            [label("Size:"), sizeRow],
            [label("Windows:"), column([tabsToggle, tabsNote])],
            [label("JSON files:"), column([defaultButton, defaultLabel])],
        ])
        grid.rowSpacing = 12
        grid.columnSpacing = 8
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 0).width = 80
        grid.rowAlignment = .firstBaseline

        generalPreview = makePreview()
        let previewScroll = generalPreview.0
        previewScroll.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            previewScroll.widthAnchor.constraint(equalToConstant: 520),
            previewScroll.heightAnchor.constraint(equalToConstant: 170),
        ])
        let stack = NSStackView(views: [grid, previewScroll])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 16
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 24, bottom: 22, right: 24)
        return stack
    }

    private func label(_ s: String) -> NSTextField { NSTextField(labelWithString: s) }

    private func small(_ s: String) -> NSTextField {
        let l = NSTextField(labelWithString: s)
        l.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        l.textColor = .secondaryLabelColor
        return l
    }

    private func column(_ views: [NSView]) -> NSStackView {
        let col = NSStackView(views: views)
        col.orientation = .vertical
        col.alignment = .leading
        col.spacing = 4
        return col
    }

    private func makePreview() -> (NSScrollView, TreeView) {
        let scroll = NSScrollView()
        let tree = TreeView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        scroll.documentView = tree
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        let gutter = Gutter(scrollView: scroll, tree: tree)
        scroll.verticalRulerView = gutter
        scroll.hasVerticalRuler = true
        scroll.rulersVisible = true
        tree.gutter = gutter
        let m = JSONModel(store: ByteStore(Array(Self.sample.utf8)))
        m.root = (try? m.parse(start: 0, end: m.store.count)) ?? -1
        tree.model = m
        return (scroll, tree)
    }

    // MARK: Themes

    private func buildThemes() -> NSView {
        let col = NSTableColumn(identifier: .init("theme"))
        themeTable.addTableColumn(col)
        themeTable.headerView = nil
        themeTable.style = .inset
        themeTable.rowHeight = 26
        themeTable.dataSource = self
        themeTable.delegate = self
        let tableScroll = NSScrollView()
        tableScroll.documentView = themeTable
        tableScroll.hasVerticalScroller = true
        tableScroll.autohidesScrollers = true
        tableScroll.borderType = .bezelBorder
        tableScroll.translatesAutoresizingMaskIntoConstraints = false

        addButton.image = symbol("plus", "New Theme")
        addButton.toolTip = "New theme, starting from the selected one"
        removeButton.image = symbol("minus", "Delete Theme")
        removeButton.toolTip = "Delete the selected theme"
        for b in [addButton, removeButton] {
            b.bezelStyle = .smallSquare
            b.target = self
            b.widthAnchor.constraint(equalToConstant: 26).isActive = true
        }
        addButton.action = #selector(addTheme(_:))
        removeButton.action = #selector(removeTheme(_:))
        let buttons = NSStackView(views: [addButton, removeButton, NSView()])
        buttons.spacing = 0
        let left = NSStackView(views: [tableScroll, buttons])
        left.orientation = .vertical
        left.spacing = 0
        left.alignment = .leading
        NSLayoutConstraint.activate([
            tableScroll.widthAnchor.constraint(equalToConstant: 200),
            tableScroll.heightAnchor.constraint(equalToConstant: 300),
            buttons.widthAnchor.constraint(equalTo: tableScroll.widthAnchor),
        ])

        nameField.delegate = self
        nameField.placeholderString = "Theme name"
        nameField.widthAnchor.constraint(equalToConstant: 260).isActive = true
        lookControl.target = self
        lookControl.action = #selector(lookChosen(_:))
        lookControl.toolTip = "The look of the window around the editor: toolbar, bars and controls"

        var colorRows: [[NSView]] = []
        let slots = Theme.colorSlots
        for i in stride(from: 0, to: slots.count, by: 2) {
            var row: [NSView] = []
            for j in i..<min(i + 2, slots.count) {
                let well = NSColorWell(style: .default)
                well.tag = j
                well.target = self
                well.action = #selector(colorChanged(_:))
                well.supportsAlpha = false
                well.widthAnchor.constraint(equalToConstant: 44).isActive = true
                wells.append(well)
                row.append(well)
                row.append(small(slots[j].label))
            }
            colorRows.append(row)
        }
        let colorGrid = NSGridView(views: colorRows)
        colorGrid.rowSpacing = 8
        colorGrid.columnSpacing = 8
        colorGrid.column(at: 2).leadingPadding = 16
        colorGrid.rowAlignment = .none
        for r in 0..<colorGrid.numberOfRows { colorGrid.row(at: r).yPlacement = .center }

        opacitySlider.target = self
        opacitySlider.action = #selector(opacityChanged(_:))
        opacitySlider.isContinuous = true
        opacitySlider.widthAnchor.constraint(equalToConstant: 180).isActive = true
        opacityLabel.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        opacityLabel.textColor = .secondaryLabelColor
        let opacityRow = NSStackView(views: [opacitySlider, opacityLabel])
        frostToggle.target = self
        frostToggle.action = #selector(frostToggled(_:))
        builtInNote.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        builtInNote.textColor = .secondaryLabelColor
        builtInNote.stringValue = "Built-in themes can’t be changed. Click + to make an editable copy."
        builtInNote.preferredMaxLayoutWidth = 380

        let form = NSGridView(views: [
            [label("Name:"), nameField],
            [label("Window:"), lookControl],
            [label("Colors:"), colorGrid],
            [label("Opacity:"), opacityRow],
            [NSGridCell.emptyContentView, frostToggle],
            [NSGridCell.emptyContentView, builtInNote],
        ])
        form.rowSpacing = 12
        form.columnSpacing = 8
        form.column(at: 0).xPlacement = .trailing
        form.rowAlignment = .firstBaseline
        form.row(at: 2).rowAlignment = .none
        form.cell(atColumnIndex: 0, rowIndex: 2).yPlacement = .top

        let top = NSStackView(views: [left, form])
        top.alignment = .top
        top.spacing = 20

        themePreview = makePreview()
        let previewScroll = themePreview.0
        previewScroll.translatesAutoresizingMaskIntoConstraints = false
        previewScroll.heightAnchor.constraint(equalToConstant: 150).isActive = true
        let stack = NSStackView(views: [top, previewScroll])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 16
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 24)
        previewScroll.widthAnchor.constraint(equalTo: top.widthAnchor).isActive = true
        return stack
    }

    private var selectedTheme: Theme? {
        let r = themeTable.selectedRow
        return r >= 0 && r < themes.count ? themes[r] : nil
    }

    func numberOfRows(in tableView: NSTableView) -> Int { themes.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let id = NSUserInterfaceItemIdentifier("themeCell")
        let cell = tableView.makeView(withIdentifier: id, owner: nil) as? ThemeCell ?? ThemeCell()
        cell.identifier = id
        cell.theme = themes[row]
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard let t = selectedTheme, t.id != Settings.themeID else { syncEditor(); return }
        Settings.themeID = t.id
    }

    private func reloadThemes() {
        themes = Theme.all
        themeTable.reloadData()
        if let i = themes.firstIndex(where: { $0.id == Settings.themeID }) {
            themeTable.selectRowIndexes([i], byExtendingSelection: false)
            themeTable.scrollRowToVisible(i)
        }
    }

    private func syncEditor() {
        let t = RowRenderer.shared.theme
        let editable = !t.builtIn
        if window?.firstResponder != nameField.currentEditor() { nameField.stringValue = t.name }
        nameField.isEditable = editable
        nameField.isEnabled = editable
        lookControl.selectedSegment = t.isDark ? 1 : 0
        lookControl.isEnabled = editable
        let look = NSAppearance(named: t.isDark ? .darkAqua : .aqua) ?? NSApp.effectiveAppearance
        for (i, well) in wells.enumerated() {
            look.performAsCurrentDrawingAppearance { well.color = t[keyPath: Theme.colorSlots[i].key].resolvedSRGB }
            well.isEnabled = editable
        }
        opacitySlider.doubleValue = Double(t.opacity * 100)
        opacitySlider.isEnabled = editable
        opacityLabel.stringValue = "\(Int((t.opacity * 100).rounded())) %"
        frostToggle.state = t.frosted ? .on : .off
        frostToggle.isEnabled = editable && t.isTranslucent
        builtInNote.isHidden = editable
        removeButton.isEnabled = editable
    }

    /// Applies an edit to the current (custom) theme.
    private func edit(_ change: (inout Theme) -> Void) {
        var t = RowRenderer.shared.theme
        guard !t.builtIn else { return }
        change(&t)
        ThemeStore.put(t)
        if let i = themes.firstIndex(of: t) {
            themes[i] = t
            themeTable.reloadData(forRowIndexes: [i], columnIndexes: [0])
        }
    }

    @objc private func colorChanged(_ sender: NSColorWell) {
        let slot = Theme.colorSlots[sender.tag]
        let c = sender.color.resolvedSRGB
        edit { $0[keyPath: slot.key] = c }
    }

    @objc private func lookChosen(_ sender: NSSegmentedControl) {
        edit { $0.appearance = sender.selectedSegment == 1 ? .darkAqua : .aqua }
    }

    @objc private func opacityChanged(_ sender: NSSlider) {
        let v = CGFloat((sender.doubleValue / 100 * 50).rounded() / 50)   // 2 % steps
        opacityLabel.stringValue = "\(Int((v * 100).rounded())) %"
        edit { $0.opacity = v }
        frostToggle.isEnabled = v < 0.995
    }

    @objc private func frostToggled(_ sender: NSButton) { edit { $0.frosted = sender.state == .on } }

    func controlTextDidChange(_ note: Notification) {
        guard (note.object as? NSTextField) === nameField else { return }
        let name = nameField.stringValue.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        edit { $0.name = name }
    }

    @objc private func addTheme(_ sender: Any?) {
        let base = RowRenderer.shared.theme
        var t = base.copy(named: ThemeStore.freshName(from: base.name))
        if base.id == "system" { t.name = ThemeStore.freshName(from: t.isDark ? "My Dark Theme" : "My Light Theme") }
        ThemeStore.put(t)
        Settings.themeID = t.id
        window?.makeFirstResponder(nameField)
        nameField.selectText(nil)
    }

    @objc private func removeTheme(_ sender: Any?) {
        guard let t = selectedTheme, !t.builtIn, let w = window else { return }
        let a = NSAlert()
        a.messageText = "Delete the theme “\(t.name)”?"
        a.informativeText = "This can’t be undone."
        a.addButton(withTitle: "Delete")
        a.addButton(withTitle: "Cancel")
        a.buttons.first?.hasDestructiveAction = true
        a.beginSheetModal(for: w) { r in
            guard r == .alertFirstButtonReturn else { return }
            ThemeStore.remove(t.id)
            self.reloadThemes()
            self.syncEditor()
        }
    }

    // MARK: Default app

    private var isAppBundle: Bool { Bundle.main.bundleURL.pathExtension == "app" }

    /// The file types BraceBox offers to open by default.
    private static let defaultTypes: [(UTType, String)] = [(.json, "JSON"), (UTType("public.patch-file") ?? .plainText, "diff and patch")]

    private func isMine(_ url: URL?) -> Bool {
        url.map { $0.standardizedFileURL == Bundle.main.bundleURL.standardizedFileURL ||
                  Bundle(url: $0)?.bundleIdentifier == Bundle.main.bundleIdentifier } ?? false
    }

    /// Shows which app opens JSON and diff files now; the button is only offered when that isn't us.
    private func syncDefault() {
        let others = Self.defaultTypes.filter { !isMine(NSWorkspace.shared.urlForApplication(toOpen: $0.0)) }
        if others.isEmpty {
            defaultLabel.stringValue = "BraceBox is the default app for JSON and diff files."
            defaultButton.isEnabled = false
        } else {
            let (type, label) = others[0]
            let current = NSWorkspace.shared.urlForApplication(toOpen: type)
            let name = current.map { FileManager.default.displayName(atPath: $0.path).replacingOccurrences(of: ".app", with: "") }
            defaultLabel.stringValue = name.map { "\(label) files open in \($0) now." } ?? "No app is set to open \(label) files."
            defaultButton.isEnabled = isAppBundle
        }
    }

    @objc private func makeDefault(_ sender: Any?) {
        defaultButton.isEnabled = false
        defaultLabel.stringValue = "Asking macOS…"
        // macOS may ask the user to confirm each change.
        let pending = Self.defaultTypes.filter { !isMine(NSWorkspace.shared.urlForApplication(toOpen: $0.0)) }.map(\.0)
        func next(_ rest: [UTType]) {
            guard let type = rest.first else { syncDefault(); return }
            NSWorkspace.shared.setDefaultApplication(at: Bundle.main.bundleURL, toOpen: type) { [weak self] error in
                DispatchQueue.main.async {
                    guard let self else { return }
                    if let error {
                        self.syncDefault()
                        if (error as NSError).code != NSUserCancelledError {
                            self.defaultLabel.stringValue = "Couldn’t change it: \(error.localizedDescription)"
                        }
                    } else {
                        next(Array(rest.dropFirst()))
                    }
                }
            }
        }
        next(pending)
    }

    func windowDidBecomeKey(_ notification: Notification) { syncDefault() }

    // MARK: Sync

    private func sync() {
        syncDefault()
        let fam = Settings.fontFamily
        if let i = fontPopup.itemArray.firstIndex(where: { ($0.representedObject as? String) == fam }) {
            fontPopup.selectItem(at: i)
        } else {
            fontPopup.selectItem(at: 0)
        }
        sizeField.integerValue = Int(RowRenderer.shared.fontSize)
        sizeStepper.integerValue = Int(RowRenderer.shared.fontSize)
        tabsToggle.state = Settings.openInTabs ? .on : .off
        if themes.map(\.id) != Theme.all.map(\.id) { reloadThemes() }
        if let i = themes.firstIndex(where: { $0.id == Settings.themeID }), themeTable.selectedRow != i {
            themeTable.selectRowIndexes([i], byExtendingSelection: false)
            themeTable.scrollRowToVisible(i)
        }
        syncEditor()
        let t = RowRenderer.shared.theme
        for (scroll, tree) in [generalPreview!, themePreview!] {
            scroll.backgroundColor = t.background
            scroll.drawsBackground = true
            scroll.appearance = t.appearance.flatMap { NSAppearance(named: $0) }
            tree.reload()
            if let m = tree.model, m.rowItem.count > 1 { tree.selectWithoutScroll(m.rowItem[1]) }
        }
    }

    private func pinPreviews() {
        generalPreview.0.scrollToTopLeft()
        themePreview.0.scrollToTopLeft()
    }

    @objc private func settingsChanged(_ note: Notification) { sync() }
    @objc private func fontChosen(_ sender: NSPopUpButton) { Settings.fontFamily = sender.selectedItem?.representedObject as? String ?? "" }
    @objc private func sizeTyped(_ sender: NSTextField) { Settings.fontSize = CGFloat(sender.integerValue) }
    @objc private func sizeStepped(_ sender: NSStepper) { Settings.fontSize = CGFloat(sender.integerValue) }
    @objc private func tabsToggled(_ sender: NSButton) { Settings.openInTabs = sender.state == .on }

    override func showWindow(_ sender: Any?) {
        sync()
        super.showWindow(sender)
        DispatchQueue.main.async { self.pinPreviews() }
    }
}

/// A theme in the list: a little swatch of its colors, then its name.
final class ThemeCell: NSTableCellView {
    private let swatch = Swatch()
    private let name = NSTextField(labelWithString: "")
    private let badge = NSTextField(labelWithString: "")

    var theme: Theme? {
        didSet {
            guard let t = theme else { return }
            swatch.theme = t
            name.stringValue = t.name
            badge.stringValue = t.isTranslucent ? (t.frosted ? "frosted" : "clear") : ""
        }
    }

    init() {
        super.init(frame: .zero)
        badge.font = .systemFont(ofSize: NSFont.smallSystemFontSize - 1)
        badge.textColor = .tertiaryLabelColor
        name.lineBreakMode = .byTruncatingTail
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let row = NSStackView(views: [swatch, name, NSView(), badge])
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
            swatch.widthAnchor.constraint(equalToConstant: 30), swatch.heightAnchor.constraint(equalToConstant: 18),
        ])
        textField = name
    }
    required init?(coder: NSCoder) { fatalError() }

    final class Swatch: NSView {
        var theme: Theme? { didSet { needsDisplay = true } }
        override func draw(_ dirtyRect: NSRect) {
            guard let t = theme else { return }
            let look = t.appearance.flatMap { NSAppearance(named: $0) } ?? effectiveAppearance
            look.performAsCurrentDrawingAppearance {
                let r = bounds.insetBy(dx: 0.5, dy: 0.5)
                let p = NSBezierPath(roundedRect: r, xRadius: 4, yRadius: 4)
                t.background.withAlphaComponent(max(t.opacity, 0.35)).setFill()
                p.fill()
                NSColor.separatorColor.setStroke()
                p.stroke()
                for (i, c) in [t.key, t.string, t.number].enumerated() {
                    c.setFill()
                    NSBezierPath(ovalIn: NSRect(x: 5 + CGFloat(i) * 7.5, y: bounds.midY - 2.5, width: 5, height: 5)).fill()
                }
            }
        }
    }
}
