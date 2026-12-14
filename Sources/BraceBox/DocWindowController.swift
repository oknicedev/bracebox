import AppKit

extension NSToolbarItem.Identifier {
    static let viewMode = Self("viewMode")
    static let fold = Self("fold")
    static let compare = Self("compare")
    static let search = Self("search")
    static let fileSidebar = Self("fileSidebar")
}

extension NSWindow.TabbingIdentifier {
    static let document = "BraceBoxDocument"
}

func symbol(_ name: String, _ label: String) -> NSImage {
    NSImage(systemSymbolName: name, accessibilityDescription: label) ?? NSImage()
}

final class DocWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate, NSSearchFieldDelegate,
    NSTextViewDelegate, NSTextStorageDelegate, NSMenuItemValidation, NSSplitViewDelegate {

    var doc: JSONDocument { document as! JSONDocument }

    let tree = TreeView(frame: NSRect(x: 0, y: 0, width: 400, height: 400))
    private let treeScroll = NSScrollView()
    private var gutter: Gutter!
    let textScroll = NSScrollView()
    private(set) var textView: NSTextView!
    private(set) var textRuler: TextRuler!
    let folding = TextFolding()
    private let textUndo = UndoManager()
    private var textLoaded = false
    private var textChanged = false
    private var textValid: Bool?
    private var liveError: (message: String, line: Int, column: Int)?

    private let replaceBar = NSStackView()
    let replaceField = NSTextField()
    private let regexToggle = NSButton(checkboxWithTitle: "Regex", target: nil, action: nil)
    private let caseToggle = NSButton(checkboxWithTitle: "Match Case", target: nil, action: nil)
    private var finder = Finder("")
    private var lastReplaceNote: String?
    private let errorBox = TintView(color: NSColor.systemRed.withAlphaComponent(0.12))
    private let errorLabel = NSTextField(labelWithString: "")
    private let pathLabel = NSTextField(labelWithString: "")
    private let infoLabel = NSTextField(labelWithString: "")
    private var modeControl: NSSegmentedControl?
    private var compareItem: NSToolbarItem?
    private var foldControl: NSSegmentedControl?
    private var searchItem: NSSearchToolbarItem?
    private var searchField: NSSearchField? { searchItem?.searchField }

    private var matches: [Int32] = [], matchLines: [Int32] = []
    private var textMatches: [NSRange] = []
    private var matchIndex = -1
    private var searchWork: DispatchWorkItem?
    private var validateWork: DispatchWorkItem?
    private var statusWork = false

    let sidebar = FileSidebar(frame: NSRect(x: 0, y: 0, width: 230, height: 400))
    let split = ThemedSplitView()
    let editorArea = EditorArea()
    private let topBars = NSStackView()
    /// Behind the replace bar and error banner: the theme's gutter tone (glass under it only for
    /// see-through themes).
    private let topGlass = NSVisualEffectView()
    private let topTint = TintView(color: .clear)
    /// The status bar's own fill (the window background under it is the system's, not the theme's).
    private let statusBG = TintView(color: .clear)
    private let frost = NSVisualEffectView()
    private let tint = TintView(color: .clear)
    /// For untitled documents: the folder the sidebar shows (inherited from the tab it came from).
    var sidebarFolderHint: URL?

    init() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 740),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                         backing: .buffered, defer: true)
        // The document runs under a transparent toolbar; the system blurs it there (as in Maps).
        w.titlebarAppearsTransparent = true
        w.minSize = NSSize(width: 520, height: 320)
        w.center()
        w.tabbingIdentifier = .document
        w.tabbingMode = Settings.openInTabs ? .preferred : .automatic
        super.init(window: w)
        shouldCascadeWindows = true
        windowFrameAutosaveName = "BraceBoxDocument"
    }
    required init?(coder: NSCoder) { fatalError() }

    deinit { NotificationCenter.default.removeObserver(self) }

    // MARK: Setup

    func setUp() {
        guard let w = window else { return }
        w.delegate = self

        for s in [treeScroll, textScroll] {
            s.hasVerticalScroller = true
            s.hasHorizontalScroller = true
            s.autohidesScrollers = true
            s.borderType = .noBorder
            s.backgroundColor = .textBackgroundColor
            s.translatesAutoresizingMaskIntoConstraints = false
        }
        treeScroll.documentView = tree
        tree.doc = doc
        tree.model = doc.model
        gutter = Gutter(scrollView: treeScroll, tree: tree)
        treeScroll.verticalRulerView = gutter
        treeScroll.hasVerticalRuler = true
        treeScroll.rulersVisible = true
        tree.gutter = gutter
        tree.onSelectionChange = { [weak self] in self?.updateStatus() }
        tree.onTypeToSearch = { [weak self] s in self?.typeToSearch(s) }
        treeScroll.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(clipResized(_:)), name: NSView.frameDidChangeNotification, object: treeScroll.contentView)

        // Plain-text editor (TextKit 1 with non-contiguous layout copes best with very large text).
        let storage = NSTextStorage()
        let layout = FoldLayoutManager()
        layout.allowsNonContiguousLayout = true
        let glyphGenerator = FoldGlyphGenerator(), typesetter = FoldTypesetter()
        layout.glyphGenerator = glyphGenerator
        layout.typesetter = typesetter
        storage.addLayoutManager(layout)
        let container = NSTextContainer(containerSize: NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = false
        layout.addTextContainer(container)
        let tv = DropTextView(frame: NSRect(x: 0, y: 0, width: 600, height: 400), textContainer: container)
        tv.minSize = .zero
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = true
        tv.autoresizingMask = [.width, .height]
        tv.font = RowRenderer.shared.font
        tv.textColor = .labelColor
        tv.backgroundColor = .textBackgroundColor
        tv.isRichText = false
        tv.importsGraphics = false
        tv.allowsUndo = true
        tv.usesFindBar = false
        tv.smartInsertDeleteEnabled = false
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isAutomaticSpellingCorrectionEnabled = false
        tv.isContinuousSpellCheckingEnabled = false
        tv.isGrammarCheckingEnabled = false
        tv.isAutomaticLinkDetectionEnabled = false
        tv.isAutomaticDataDetectionEnabled = false
        tv.isAutomaticTextCompletionEnabled = false
        tv.textContainerInset = NSSize(width: 4, height: 4)
        tv.delegate = self
        storage.delegate = self
        textScroll.documentView = tv
        textScroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(highlightVisibleJSON), name: NSView.boundsDidChangeNotification, object: textScroll.contentView)
        textView = tv
        textRuler = TextRuler(scrollView: textScroll, textView: tv)
        textScroll.verticalRulerView = textRuler
        textScroll.hasVerticalRuler = true
        textScroll.rulersVisible = true
        folding.textView = tv
        tv.pasteFilter = { [weak self] in self?.prettyPaste($0) }
        layout.delegate = folding
        layout.folding = folding
        tv.folding = folding
        textRuler.folding = folding
        folding.onChange = { [weak self] in
            guard let self else { return }
            self.textRuler.needsDisplay = true
            DispatchQueue.main.async { [weak self] in self?.highlightVisibleJSON() }
            self.foldControl?.isEnabled = self.folding.regions.count > 0
        }

        let main = editorArea
        for s in [treeScroll, textScroll] {
            main.addSubview(s)
            NSLayoutConstraint.activate([
                s.leadingAnchor.constraint(equalTo: main.leadingAnchor), s.trailingAnchor.constraint(equalTo: main.trailingAnchor),
                s.topAnchor.constraint(equalTo: main.topAnchor), s.bottomAnchor.constraint(equalTo: main.bottomAnchor),
            ])
        }

        // Error banner
        let icon = NSImageView(image: symbol("exclamationmark.triangle.fill", "Error"))
        icon.contentTintColor = .systemRed
        errorLabel.textColor = .labelColor
        errorLabel.lineBreakMode = .byTruncatingTail
        errorLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let show = NSButton(title: "Show Error", target: self, action: #selector(showError(_:)))
        show.controlSize = .small
        show.bezelStyle = .rounded
        let errRow = NSStackView(views: [icon, errorLabel, NSView(), show])
        errRow.edgeInsets = NSEdgeInsets(top: 5, left: 10, bottom: 5, right: 10)
        errRow.translatesAutoresizingMaskIntoConstraints = false
        errorBox.addSubview(errRow)
        NSLayoutConstraint.activate([
            errRow.leadingAnchor.constraint(equalTo: errorBox.leadingAnchor), errRow.trailingAnchor.constraint(equalTo: errorBox.trailingAnchor),
            errRow.topAnchor.constraint(equalTo: errorBox.topAnchor), errRow.bottomAnchor.constraint(equalTo: errorBox.bottomAnchor),
        ])
        errorBox.isHidden = true

        // Status bar
        for l in [pathLabel, infoLabel] {
            l.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            l.textColor = .secondaryLabelColor
            l.lineBreakMode = .byTruncatingMiddle
            l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        pathLabel.isSelectable = true
        infoLabel.alignment = .right
        infoLabel.setContentCompressionResistancePriority(.defaultLow + 1, for: .horizontal)
        let statusRow = NSStackView(views: [pathLabel, NSView(), infoLabel])
        statusRow.edgeInsets = NSEdgeInsets(top: 4, left: 18, bottom: 6, right: 18)
        let sep = NSBox()
        sep.boxType = .separator
        let status = NSStackView(views: [sep, statusRow])
        statusBG.translatesAutoresizingMaskIntoConstraints = false
        status.addSubview(statusBG, positioned: .below, relativeTo: nil)
        NSLayoutConstraint.activate([
            statusBG.leadingAnchor.constraint(equalTo: status.leadingAnchor), statusBG.trailingAnchor.constraint(equalTo: status.trailingAnchor),
            statusBG.topAnchor.constraint(equalTo: status.topAnchor), statusBG.bottomAnchor.constraint(equalTo: status.bottomAnchor),
        ])
        status.orientation = .vertical
        status.spacing = 0

        // Replace bar (⌥⌘F)
        replaceField.placeholderString = "Replace with"
        replaceField.delegate = self
        replaceField.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        replaceField.lineBreakMode = .byTruncatingTail
        replaceField.cell?.usesSingleLineMode = true
        replaceField.widthAnchor.constraint(greaterThanOrEqualToConstant: 220).isActive = true
        replaceField.widthAnchor.constraint(lessThanOrEqualToConstant: 420).isActive = true
        let one = NSButton(title: "Replace", target: self, action: #selector(replaceOne(_:)))
        let all = NSButton(title: "Replace All", target: self, action: #selector(replaceAll(_:)))
        for t in [regexToggle, caseToggle] { t.target = self }
        regexToggle.action = #selector(toggleRegex(_:))
        caseToggle.action = #selector(toggleMatchCase(_:))
        regexToggle.toolTip = "Treat the search as a regular expression (use $1, $2… in the replacement)"
        let done = NSButton(title: "Done", target: self, action: #selector(hideReplace(_:)))
        for b in [one, all, done] { b.bezelStyle = .rounded; b.controlSize = .small }
        for c in [regexToggle, caseToggle] { c.controlSize = .small }
        let replaceRow = NSStackView(views: [replaceField, one, all, NSView(), regexToggle, caseToggle, done])
        replaceRow.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10)
        replaceRow.spacing = 8
        let replaceSep = NSBox()
        replaceSep.boxType = .separator
        replaceBar.orientation = .vertical
        replaceBar.spacing = 0
        replaceBar.addArrangedSubview(replaceRow)
        replaceBar.addArrangedSubview(replaceSep)
        replaceRow.widthAnchor.constraint(equalTo: replaceBar.widthAnchor).isActive = true
        replaceSep.widthAnchor.constraint(equalTo: replaceBar.widthAnchor).isActive = true
        replaceBar.isHidden = true
        replaceBar.setContentHuggingPriority(.required, for: .vertical)

        // The replace bar and error banner float just below the toolbar, over the document, on a
        // header material; the document's insets grow by their height (see EditorArea).
        topBars.orientation = .vertical
        topBars.spacing = 0
        topBars.addArrangedSubview(replaceBar)
        topBars.addArrangedSubview(errorBox)
        topGlass.material = .headerView
        topGlass.blendingMode = .withinWindow
        topGlass.state = .followsWindowActiveState
        editorArea.edge.identifier = NSUserInterfaceItemIdentifier("overlay")
        main.addSubview(editorArea.edge)   // over the document, under the bars
        let overlay = NSView()   // one view holding the floating bars (so tools can find them)
        overlay.identifier = NSUserInterfaceItemIdentifier("overlay")
        overlay.translatesAutoresizingMaskIntoConstraints = false
        main.addSubview(overlay)
        for v in [topGlass, topTint, topBars] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            overlay.addSubview(v)
        }
        NSLayoutConstraint.activate([
            overlay.leadingAnchor.constraint(equalTo: topBars.leadingAnchor), overlay.trailingAnchor.constraint(equalTo: topBars.trailingAnchor),
            overlay.topAnchor.constraint(equalTo: topBars.topAnchor), overlay.bottomAnchor.constraint(equalTo: topBars.bottomAnchor),
        ])
        NSLayoutConstraint.activate([
            topBars.leadingAnchor.constraint(equalTo: main.leadingAnchor), topBars.trailingAnchor.constraint(equalTo: main.trailingAnchor),
            topBars.topAnchor.constraint(equalTo: main.safeAreaLayoutGuide.topAnchor),
            topGlass.leadingAnchor.constraint(equalTo: topBars.leadingAnchor), topGlass.trailingAnchor.constraint(equalTo: topBars.trailingAnchor),
            topGlass.topAnchor.constraint(equalTo: topBars.topAnchor), topGlass.bottomAnchor.constraint(equalTo: topBars.bottomAnchor),
            topTint.leadingAnchor.constraint(equalTo: topBars.leadingAnchor), topTint.trailingAnchor.constraint(equalTo: topBars.trailingAnchor),
            topTint.topAnchor.constraint(equalTo: topBars.topAnchor), topTint.bottomAnchor.constraint(equalTo: topBars.bottomAnchor),
        ])
        editorArea.topBars = topBars
        editorArea.scrollViews = [treeScroll, textScroll]
        let stack = NSStackView(views: [main, status])
        stack.orientation = .vertical
        stack.spacing = 0
        stack.distribution = .fill
        for v in [replaceBar, errorBox, main, status, sep, statusRow] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
        }
        for v in [main, status] as [NSView] {
            v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        for v in [replaceBar, errorBox] as [NSView] {
            v.widthAnchor.constraint(equalTo: topBars.widthAnchor).isActive = true
        }
        sep.widthAnchor.constraint(equalTo: status.widthAnchor).isActive = true
        statusRow.widthAnchor.constraint(equalTo: status.widthAnchor).isActive = true
        main.setContentHuggingPriority(.defaultLow - 10, for: .vertical)
        status.setContentHuggingPriority(.required, for: .vertical)
        errorBox.setContentHuggingPriority(.required, for: .vertical)

        // Window content: [frosted glass] [theme tint] [sidebar | editor]. The glass and tint only
        // show for see-through themes; solid themes paint their background in the editor views.
        let content = DropView(frame: NSRect(origin: .zero, size: w.contentRect(forFrameRect: w.frame).size))
        for v in [frost, tint, split] as [NSView] {
            v.frame = content.bounds
            v.autoresizingMask = [.width, .height]
            content.addSubview(v)
        }
        frost.material = .underWindowBackground
        frost.blendingMode = .behindWindow
        frost.state = .active
        split.isVertical = true
        split.dividerStyle = .thin
        split.delegate = self
        sidebar.frame.size.height = content.bounds.height
        stack.frame = NSRect(x: 231, y: 0, width: max(content.bounds.width - 231, 300), height: content.bounds.height)
        split.addArrangedSubview(sidebar)
        split.addArrangedSubview(stack)
        split.setHoldingPriority(.defaultLow + 10, forSubviewAt: 0)
        split.setHoldingPriority(.defaultLow - 10, forSubviewAt: 1)
        split.autosaveName = "BraceBoxSidebar"
        sidebar.onCompare = { [weak self] url in self?.compare(with: url) }
        sidebar.onRootChange = { [weak self] in self?.rememberFolder() }
        w.contentView = content
        applySidebarVisibility()
        updateSidebarRoot()
        NotificationCenter.default.addObserver(self, selector: #selector(sidebarVisibilityChanged(_:)), name: .sidebarVisibilityChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(applyWrap), name: .wrapLinesChanged, object: nil)
        applyWrap()

        let toolbar = NSToolbar(identifier: "BraceBoxDocument")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        w.toolbar = toolbar
        w.toolbarStyle = .unified

        NotificationCenter.default.addObserver(self, selector: #selector(fontChanged(_:)), name: .appearanceSettingsChanged, object: nil)
        applyAppearanceSettings()
        showMode()
        if doc.mode == .text, doc.parseError != nil { DispatchQueue.main.async { self.showError(nil) } }
    }

    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        pinLeftEdges()
        DispatchQueue.main.async { self.pinLeftEdges() }   // after the first layout pass
    }

    private func pinLeftEdges() {
        window?.layoutIfNeeded()
        treeScroll.pinLeftEdge()
        textScroll.pinLeftEdge()
    }

    // MARK: Toolbar

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.fileSidebar, .fold, .compare, .flexibleSpace, .search]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        switch id {
        case .viewMode:
            let c = NSSegmentedControl(labels: ["Tree", "Text"], trackingMode: .selectOne, target: self, action: #selector(modeSegment(_:)))
            c.setToolTip("Tree (⌘1)", forSegment: 0)
            c.setToolTip("Plain text (⌘2)", forSegment: 1)
            c.selectedSegment = doc.mode == .text ? 1 : 0
            modeControl = c
            let item = NSToolbarItem(itemIdentifier: id)
            item.view = c
            item.label = "View"
            return item
        case .fold:
            let c = NSSegmentedControl(images: [symbol("rectangle.compress.vertical", "Collapse All"), symbol("rectangle.expand.vertical", "Expand All")],
                                       trackingMode: .momentary, target: self, action: #selector(foldSegment(_:)))
            c.setToolTip("Collapse All (⌥⌘←)", forSegment: 0)
            c.setToolTip("Expand All (⌥⌘→)", forSegment: 1)
            c.isEnabled = folding.regions.count > 0
            foldControl = c
            let item = NSToolbarItem(itemIdentifier: id)
            item.view = c
            item.label = "Fold"
            return item
        case .fileSidebar:
            let item = NSToolbarItem(itemIdentifier: id)
            item.image = symbol("sidebar.left", "Sidebar")
            item.label = "Sidebar"
            item.toolTip = "Show or hide the folder sidebar (⌃⌘S)"
            item.isBordered = true
            item.target = self
            item.action = #selector(toggleFileSidebar(_:))
            return item
        case .compare:
            let item = NSToolbarItem(itemIdentifier: id)
            item.image = symbol("square.split.2x1", "Compare")
            item.label = "Compare"
            item.toolTip = "Compare with another file (⇧⌘K)"
            item.isBordered = true
            item.target = self
            item.action = #selector(compareWith(_:))
            item.autovalidates = false
            item.isEnabled = !doc.isPlainText
            compareItem = item
            return item
        case .search:
            let item = NSSearchToolbarItem(itemIdentifier: id)
            item.searchField = CountingSearchField()
            item.searchField.delegate = self
            item.searchField.placeholderString = Finder.useRegex ? "Search (regex)" : "Search keys and values"
            let options = NSMenu(title: "Search Options")
            options.addItem(withTitle: "Regular Expression", action: #selector(toggleRegex(_:)), keyEquivalent: "").target = self
            options.addItem(withTitle: "Match Case", action: #selector(toggleMatchCase(_:)), keyEquivalent: "").target = self
            options.addItem(.separator())
            options.addItem(withTitle: "Find and Replace…", action: #selector(showReplace(_:)), keyEquivalent: "").target = self
            item.searchField.searchMenuTemplate = options
            item.searchField.sendsSearchStringImmediately = true
            item.preferredWidthForSearchField = 260
            searchItem = item
            return item
        default:
            return nil
        }
    }

    @objc private func modeSegment(_ sender: NSSegmentedControl) {
        if !setMode(sender.selectedSegment == 1 ? .text : .tree) {
            sender.selectedSegment = doc.mode == .text ? 1 : 0
        }
    }

    @objc private func foldSegment(_ sender: NSSegmentedControl) {
        sender.selectedSegment == 0 ? collapseAll(nil) : expandAll(nil)
    }

    // MARK: Modes

    var textModeString: String? { doc.mode == .text && textLoaded ? textView.string : nil }

    private func showMode() {
        let text = doc.mode == .text
        if text && !textLoaded { loadText() }
        treeScroll.isHidden = text
        textScroll.isHidden = !text
        modeControl?.selectedSegment = text ? 1 : 0
        folding.kind = FoldScanner.kind(syntax: doc.syntax, json: !doc.isPlainText)
        foldControl?.isEnabled = folding.regions.count > 0
        compareItem?.isEnabled = !doc.isPlainText
        searchField?.placeholderString = Finder.useRegex ? "Search (regex)" : "Search"
        if text {
            tree.highlight = nil
            window?.makeFirstResponder(textView)
        } else {
            tree.model = doc.model
            tree.reload()
            window?.makeFirstResponder(tree)
        }
        matches = []; textMatches = []; matchIndex = -1
        if !(searchField?.stringValue.isEmpty ?? true) { runSearch(jump: false) }
        updateErrorBar()
        updateStatus()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.document != nil else { return }
            self.pinLeftEdges(); self.updateHighlighting(now: true)
        }
    }

    private func loadText() {
        let bytes = doc.displayBytes()
        folding.unfoldAll()
        textView.string = String(decoding: bytes, as: UTF8.self)
        folding.kind = FoldScanner.kind(syntax: doc.syntax, json: !doc.isPlainText)
        folding.rescan(now: textView.string.utf16.count < 4_000_000)
        textUndo.removeAllActions()
        textChanged = false
        textLoaded = true
        textRuler.reset()
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        textScroll.scrollToTopLeft()
        textValid = doc.isPlainText ? nil : doc.parseError != nil ? false : doc.model.isValid ? true : nil
        liveError = nil
        updateHighlighting(now: true)
    }

    /// Switches between Tree and Text. Leaving Text with invalid JSON is refused (and the error shown).
    @discardableResult
    func setMode(_ m: ViewMode) -> Bool {
        guard m != doc.mode else { return true }
        if m == .tree { NSSound.beep(); return false }   // one editor: text with folding
        if m == .text {
            let size = doc.currentBytes().count
            if !textLoaded && size > 50_000_000 {
                let a = NSAlert()
                a.messageText = "Show \(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)) as plain text?"
                a.informativeText = "The text editor is much slower than the tree on files this large, and can take a while to open."
                a.addButton(withTitle: "Show Text")
                a.addButton(withTitle: "Cancel")
                guard a.runModal() == .alertFirstButtonReturn else { return false }
            }
            doc.mode = .text
        } else {
            if textChanged || !doc.model.isValid {
                do {
                    try doc.adoptText(textView.string)
                    textChanged = false
                    textValid = true
                    liveError = nil
                } catch {
                    updateErrorBar()
                    showError(nil)
                    NSSound.beep()
                    return false
                }
            }
            doc.mode = .tree
            if (textView.textStorage?.length ?? 0) > 20_000_000 {   // free the big text copy
                textView.string = ""
                textLoaded = false
            }
        }
        showMode()
        return true
    }

    /// The file was read again (Revert to Saved): show the new text.
    func documentReloaded() {
        doc.mode = .text
        textLoaded = false
        showMode()
    }

    // MARK: Wrap lines, go to line

    @objc func toggleWrapLines(_ sender: Any?) { Settings.wrapLines.toggle() }

    /// Text mode: wrap lines to the window (Settings.wrapLines) or let them run (horizontal scrolling).
    @objc func applyWrap() {
        guard let tc = textView.textContainer else { return }
        if Settings.wrapLines {
            textScroll.hasHorizontalScroller = false
            textView.isHorizontallyResizable = false
            let width = max(50, textScroll.contentView.documentVisibleRect.width)
            textView.setFrameSize(NSSize(width: width, height: textView.frame.height))
            tc.containerSize = NSSize(width: width - 2 * textView.textContainerInset.width, height: .greatestFiniteMagnitude)
            tc.widthTracksTextView = true
        } else {
            tc.widthTracksTextView = false
            tc.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            textView.isHorizontallyResizable = true
            textScroll.hasHorizontalScroller = true
            textView.sizeToFit()
        }
        textRuler?.needsDisplay = true
        pinLeftEdges()
        highlightVisibleJSON()
    }

    /// ⌘L: asks for a line (or line:column in Text mode) and goes there.
    @objc func goToLine(_ sender: Any?) {
        guard let w = window else { return }
        let text = doc.mode == .text
        let maxLine = text ? (textLoaded ? textRuler.lineCount ?? 0 : 0) : (doc.model.isValid ? doc.model.totalLines : 0)
        guard maxLine > 0 else { NSSound.beep(); return }
        let alert = NSAlert()
        alert.messageText = "Go to Line"
        alert.informativeText = "Line 1–\(maxLine.formatted())" + (text ? ", or line:column." : ".")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        field.placeholderString = text ? "Line or line:column" : "Line"
        alert.accessoryView = field
        alert.addButton(withTitle: "Go")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: w) { [weak self] r in
            guard r == .alertFirstButtonReturn else { return }
            if self?.goTo(spec: field.stringValue) != true { NSSound.beep() }
        }
    }

    /// "120" or "120:8" (thousands separators allowed).
    @discardableResult
    func goTo(spec: String) -> Bool {
        let parts = spec.split(separator: ":", maxSplits: 1).map { $0.filter { $0.isNumber } }
        guard let first = parts.first, let line = Int(first) else { return false }
        let col = parts.count > 1 ? max(1, Int(parts[1]) ?? 1) : 1
        return goTo(line: line, column: col)
    }

    @discardableResult
    func goTo(line: Int, column: Int = 1) -> Bool {
        if doc.mode == .text {
            guard textLoaded, let count = textRuler.lineCount, count > 0 else { return false }
            let li = min(max(line, 1), count) - 1
            let len = textView.textStorage?.length ?? 0
            let start = textRuler.lineStart(li)
            let lineEnd = li + 1 < count ? textRuler.lineStart(li + 1) - 1 : len
            let loc = min(start + column - 1, max(start, lineEnd))
            let r = NSRange(location: loc, length: 0)
            folding.reveal(NSRange(location: start, length: max(0, lineEnd - start)))
            window?.makeFirstResponder(textView)
            textView.setSelectedRange(r)
            textView.scrollRangeToVisible(r)
            // Then center the line vertically.
            if let lm = textView.layoutManager, lm.numberOfGlyphs > 0 {
                let g = min(lm.glyphIndexForCharacter(at: min(loc, max(0, len - 1))), lm.numberOfGlyphs - 1)
                let frag = lm.lineFragmentRect(forGlyphAt: g, effectiveRange: nil)
                let clip = textScroll.contentView
                let y = frag.midY + textView.textContainerOrigin.y - clip.bounds.height / 2
                let maxY = max(0, textView.frame.height - clip.bounds.height)
                clip.scroll(to: NSPoint(x: clip.bounds.minX, y: min(max(0, y), maxY)))
                textScroll.reflectScrolledClipView(clip)
            }
            if lineEnd > start { textView.showFindIndicator(for: NSRange(location: start, length: min(lineEnd - start, 300))) }
            updateStatus()
            return true
        }
        let m = doc.model
        guard m.isValid, let item = m.item(atLine: Int32(min(max(line, 1), m.totalLines))) else { return false }
        let n = item < 0 ? ~item : item
        var changed = m.reveal(n)
        if item < 0 && m.flags[n] & F_FOLDED != 0 { m.setFold(n, false); changed = true }
        if changed { tree.reload() }
        tree.select(item: item, center: true)
        window?.makeFirstResponder(tree)
        return true
    }

    /// Minified JSON pasted into a new document (empty, or with all of it selected) comes out
    /// pretty-printed with 2 spaces, which is then how it saves.
    func prettyPaste(_ text: String) -> String? {
        guard doc.isNeutral else { return nil }
        let ns = textView.string as NSString
        let sel = textView.selectedRange()
        let before = ns.substring(to: sel.location), after = ns.substring(from: NSMaxRange(sel))
        guard before.allSatisfy(\.isWhitespace), after.allSatisfy(\.isWhitespace) else { return nil }
        let store = ByteStore(Array(text.utf8))
        let style = Style.detect(store.ptr, from: 0, to: store.count)
        guard style.indent == 0 else { return nil }
        let m = JSONModel(store: store)
        guard let root = try? m.parse(start: 0, end: store.count), m.isContainer(root), m.count[root] > 0 else { return nil }
        var pretty = style
        pretty.indent = 2
        pretty.trailingNewline = true
        return String(decoding: m.serialize(root, style: pretty, trailingNewline: true), as: UTF8.self)
    }

    /// A neutral (new, unsaved) document takes the language its text shows.
    private func followLanguage() {
        let ns = textView.string as NSString
        let (json, syntax) = JSONDocument.language(of: ns.substring(to: min(ns.length, 4096)))
        guard json == doc.isPlainText || syntax != doc.syntax else { return }
        applyLanguage(json: json, syntax: syntax)
    }

    private func applyLanguage(json: Bool, syntax: Syntax?) {
        doc.setLanguage(json: json, syntax: syntax, text: textView.string)
        validateWork?.cancel()
        textValid = nil
        liveError = nil
        colored = IndexSet()
        updateHighlighting(now: true)
        showMode()
    }

    /// A neutral document saved as `name.ext`: the extension picks the language, as when opening.
    func languageFromName(_ url: URL) {
        let ns = textView.string as NSString
        let store = ByteStore(Array(ns.substring(to: min(ns.length, 4096)).utf8))
        let syntax = Syntax.detect(url: url, store)
        let json = syntax == nil && !JSONDocument.looksLikePlainText(url: url, store)
        guard json == doc.isPlainText || syntax != doc.syntax else { return }
        applyLanguage(json: json, syntax: syntax)
        if json { scheduleValidation() }
    }

    /// View › Plain Text: stop (or start) treating the text as JSON.
    @objc func togglePlainText(_ sender: Any?) {
        doc.settleLanguage()
        if doc.isPlainText {
            do {
                try doc.adoptText(textView.string)
                textValid = true
                liveError = nil
            } catch {
                textValid = false
                liveError = nil   // the document's parse error has the location
            }
        } else {
            if doc.mode == .tree { guard setMode(.text) else { return } }
            doc.becomePlainText(text: textView.string)
            validateWork?.cancel()
            textValid = nil
            liveError = nil
        }
        updateHighlighting(now: true)
        showMode()
    }

    /// For tests: what the status bar's right side and the error banner show.
    var statusInfo: String { infoLabel.stringValue }
    var errorBannerVisible: Bool { !errorBox.isHidden }
    @objc func showText(_ sender: Any?) { setMode(.text) }

    // MARK: Edits

    func modelEdited(select item: Int32) {
        textLoaded = false
        if doc.mode == .text { loadText() }   // the editor shows the model's new text
        tree.model = doc.model
        tree.model.isAttached(item) ? tree.reload(selecting: item) : tree.reload()
        if !(searchField?.stringValue.isEmpty ?? true) { runSearch(jump: false) }
        updateStatus()
    }

    @objc func collapseAll(_ sender: Any?) { folding.foldAll(); textRuler.needsDisplay = true }
    @objc func expandAll(_ sender: Any?) { folding.unfoldAll(); textRuler.needsDisplay = true }

    /// View › Fold: the block on the cursor's line, or else the innermost one around the cursor.
    @objc func foldHere(_ sender: Any?) {
        folding.ensureRegions()
        let loc = textView.selectedRange().location
        let s = textView.string as NSString
        let line = s.lineRange(for: NSRange(location: min(loc, s.length), length: 0))
        let lineEnd = max(line.location, NSMaxRange(line) - 1)
        var k = folding.region(onLine: line.location, lineEnd)
        if let x = k, folding.isFolded(folding.range(ofRegion: x)) { k = nil }
        if k == nil { k = folding.innermostRegion(containing: loc) }
        guard let k else { NSSound.beep(); return }
        // Folding an already folded block's parent: walk out to the first unfolded one.
        var r = folding.range(ofRegion: k)
        var j = k
        while folding.isFolded(r), let p = (0..<j).last(where: { folding.regions.start[$0] <= r.location && folding.regions.end[$0] >= NSMaxRange(r) }) {
            j = p; r = folding.range(ofRegion: p)
        }
        folding.fold(r)
        textView.setSelectedRange(NSRange(location: r.location, length: 0))
        textView.scrollRangeToVisible(textView.selectedRange())
    }

    /// Folds the block that starts on a line (1-based; for tests and snapshots).
    func foldLine(_ n: Int) {
        folding.ensureRegions()
        guard let count = textRuler.lineCount, n >= 1, n <= count else { return }
        let st = textRuler.lineStart(n - 1)
        let end = n < count ? textRuler.lineStart(n) - 1 : (textView.string as NSString).length
        if let k = folding.region(onLine: st, end) { folding.fold(folding.range(ofRegion: k)) }
    }

    /// View › Unfold: the folds on the cursor's line (or around the cursor).
    @objc func unfoldHere(_ sender: Any?) {
        let loc = textView.selectedRange().location
        let s = textView.string as NSString
        let line = s.lineRange(for: NSRange(location: min(loc, s.length), length: 0))
        let onLine = folding.hidden.filter { $0.location >= line.location && $0.location <= NSMaxRange(line) }
        if onLine.isEmpty {
            guard let h = folding.hiddenRange(at: loc) else { NSSound.beep(); return }
            folding.unfold(h)
        } else {
            onLine.forEach { folding.unfold($0) }
        }
    }

    @objc func setIndentation(_ sender: NSMenuItem) {
        guard !doc.isPlainText else { NSSound.beep(); return }
        doc.settleLanguage()   // picking a format settles it as JSON, in that format
        var s = doc.style
        s.indent = sender.tag
        if s.indent == 0 {
            // Minify: the editor keeps showing it indented; saving writes it minified.
            setSaveStyle(s, display: doc.displayStyle, name: sender.title)
            doc.updateChangeCount(.changeDone)
            return
        }
        let text = textView.string
        let store = ByteStore(Array(text.utf8))
        let m = JSONModel(store: store)
        guard let root = try? m.parse(start: 0, end: store.count) else {
            validateText()
            showError(nil)
            NSSound.beep()
            return
        }
        let out = String(decoding: m.serialize(root, style: s, trailingNewline: s.trailingNewline), as: UTF8.self)
        let full = NSRange(location: 0, length: (text as NSString).length)
        if textView.shouldChangeText(in: full, replacementString: out) {
            textView.replaceCharacters(in: full, with: out)
            textView.didChangeText()
            textUndo.setActionName(sender.title)
        }
        setSaveStyle(s, display: s, name: sender.title)
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        textScroll.scrollToTopLeft()
    }

    /// Changes how the file saves (and how the editor's text is indented), undoable with the text.
    private func setSaveStyle(_ s: Style, display: Style, name: String) {
        let oldStyle = doc.style, oldDisplay = doc.displayStyle
        doc.style = s
        doc.setDisplayStyle(display)
        textUndo.registerUndo(withTarget: self) { $0.setSaveStyle(oldStyle, display: oldDisplay, name: name) }
        textUndo.setActionName(name)
        updateStatus()
    }

    // MARK: Text mode

    func undoManager(for view: NSTextView) -> UndoManager? { textUndo }

    func textStorage(_ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions,
                     range editedRange: NSRange, changeInLength delta: Int) {
        if editedMask.contains(.editedCharacters) {
            textRuler?.invalidate(from: editedRange.location)
            folding.textEdited(editedRange, delta: delta)
        }
    }

    func textDidChange(_ notification: Notification) {
        if doc.isNeutral { followLanguage() }
        textChanged = true
        doc.updateChangeCount(.changeDone)
        scheduleValidation()
        colored = IndexSet()
        if doc.syntax != nil { updateHighlighting() } else { highlightVisibleJSON() }
        if !(searchField?.stringValue.isEmpty ?? true) { scheduleSearch(jump: false) }
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        guard !statusWork else { return }
        statusWork = true
        DispatchQueue.main.async { self.statusWork = false; self.updateStatus() }
    }

    private var highlightWork: DispatchWorkItem?

    /// Re-colors the text: code (shell, diffs, JS, HTML, CSS, XML, YAML, playlists, subtitles) as a
    /// whole, shortly after typing stops (at once when asked); JSON by its visible lines; other plain
    /// text not at all.
    func updateHighlighting(now: Bool = false) {
        highlightWork?.cancel()
        guard textLoaded, document != nil else { return }
        guard let syntax = doc.syntax else {
            if now { colored = IndexSet() }
            if now, let lm = textView.layoutManager, let len = textView.textStorage?.length {
                lm.removeTemporaryAttribute(.foregroundColor, forCharacterRange: NSRange(location: 0, length: len))
                lm.removeTemporaryAttribute(.backgroundColor, forCharacterRange: NSRange(location: 0, length: len))
            }
            highlightVisibleJSON()
            return
        }
        if now { highlight(syntax); return }
        let w = DispatchWorkItem { [weak self] in self?.updateHighlightingNow() }
        highlightWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: w)
    }

    private func updateHighlightingNow() {
        guard textLoaded, document != nil, let syntax = doc.syntax else { return }
        highlight(syntax)
    }

    private func highlight(_ syntax: Syntax) {
        let t = RowRenderer.shared.theme
        switch syntax {
        case .shell: ShellHighlighter.apply(to: textView, theme: t)
        case .diff: DiffFileHighlighter.apply(to: textView, theme: t)
        default: CodeHighlighter.apply(to: textView, theme: t, syntax: syntax)
        }
    }

    /// Colors the JSON on screen (plus half a screen either side). Called on scroll, edits and resize.
    /// Characters already colored since the last edit or theme change: scrolling back over them
    /// costs nothing.
    private var colored = IndexSet()

    @objc func highlightVisibleJSON() {
        guard JSONHighlighter.enabled, let d = document as? JSONDocument else { return }   // closing: the scroll view can still move
        guard textLoaded, !d.isPlainText, d.mode == .text,
              let lm = textView.layoutManager, let tc = textView.textContainer else { return }
        let vis = textScroll.contentView.documentVisibleRect
        guard vis.height > 0 else { return }
        let o = textView.textContainerOrigin
        let rect = vis.offsetBy(dx: -o.x, dy: -o.y).insetBy(dx: 0, dy: -vis.height / 4)
        let g = lm.glyphRange(forBoundingRect: rect, in: tc)
        var todo = IndexSet()
        // Monospaced: a column is about one advance wide (wide characters only shift it a little,
        // and the margin of a screen either side covers that).
        let adv = max(1, ("0" as NSString).size(withAttributes: [.font: textView.font ?? RowRenderer.shared.font]).width)
        let folding = self.folding
        lm.enumerateLineFragments(forGlyphRange: g) { frag, _, _, fg, _ in
            var r = fg
            let full = lm.characterRange(forGlyphRange: fg, actualGlyphRange: nil)
            let folds = folding.hidden(in: full)
            if !folds.isEmpty {
                // A folded line: its visible text is before the ⋯ and after the fold.
                var pos = full.location
                for f in folds {
                    if f.location > pos { todo.insert(integersIn: pos..<f.location) }
                    pos = max(pos, NSMaxRange(f))
                }
                if NSMaxRange(full) > pos { todo.insert(integersIn: pos..<NSMaxRange(full)) }
                return
            }
            if fg.length > 2_000 {   // a long unwrapped line: just the part on screen, plus a screen either side
                let a = Int(max(0, (rect.minX - rect.width - frag.minX) / adv))
                let b = Int(max(0, (rect.maxX + rect.width - frag.minX) / adv)) + 1
                let lo = min(fg.location + a, NSMaxRange(fg)), hi = min(fg.location + b, NSMaxRange(fg))
                r = NSRange(location: lo, length: max(0, hi - lo))
            }
            let cr = lm.characterRange(forGlyphRange: r, actualGlyphRange: nil)
            if cr.length > 0 { todo.insert(integersIn: cr.location..<NSMaxRange(cr)) }
        }
        todo.subtract(colored)
        guard !todo.isEmpty else { return }
        let theme = RowRenderer.shared.theme
        for r in todo.rangeView { JSONHighlighter.apply(to: textView, theme: theme, range: NSRange(r)) }
        colored.formUnion(todo)
    }

    private func scheduleValidation() {
        validateWork?.cancel()
        guard !doc.isPlainText, (textView.textStorage?.length ?? 0) < 8_000_000 else { textValid = nil; liveError = nil; return }
        let w = DispatchWorkItem { [weak self] in self?.validateText() }
        validateWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: w)
    }

    private func validateText() {
        guard let d = document as? JSONDocument else { return }   // closed meanwhile
        let store = ByteStore(Array(textView.string.utf8))
        let m = JSONModel(store: store)
        do {
            _ = try m.parse(start: 0, end: store.count)
            textValid = true
            liveError = nil
            if d.isNeutral { d.restyle(store) }   // a new document saves the way it's being typed
        } catch let e as JSONParseError {
            let lc = m.lineColumn(e.offset, from: 0)
            textValid = false
            liveError = (e.message, lc.line, lc.column)
        } catch {}
        updateErrorBar()
        updateStatus()
    }

    private var currentError: (message: String, line: Int, column: Int)? {
        guard doc.mode == .text, !doc.isPlainText else { return nil }
        if textValid == true { return nil }
        if let liveError { return liveError }
        if let e = doc.parseError { return (e.message, doc.errorLine, doc.errorColumn) }
        return nil
    }

    private func updateErrorBar() {
        let err = currentError
        errorBox.isHidden = err == nil
        editorArea.needsLayout = true
        if let err { errorLabel.stringValue = "Not valid JSON · line \(err.line.formatted()), column \(err.column): \(err.message)" }
    }

    @objc func showError(_ sender: Any?) {
        guard let err = currentError, textLoaded else { return }
        let start = textRuler.offset(ofLine: err.line - 1)
        let len = textView.textStorage?.length ?? 0
        let loc = min(len, start + err.column - 1)
        let range = NSRange(location: loc, length: loc < len ? 1 : 0)
        folding.reveal(range)
        window?.makeFirstResponder(textView)
        textView.setSelectedRange(range)
        textView.scrollRangeToVisible(range)
        if range.length > 0 { textView.showFindIndicator(for: range) }
    }

    // MARK: Search

    func controlTextDidChange(_ note: Notification) {
        guard (note.object as? NSSearchField) === searchField else { return }
        scheduleSearch(jump: true)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        if control === replaceField {
            if sel == #selector(NSResponder.insertNewline(_:)) {
                NSEvent.modifierFlags.contains(.option) ? replaceAll(nil) : replaceOne(nil)
                return true
            }
            if sel == #selector(NSResponder.cancelOperation(_:)) { hideReplace(nil); return true }
            return false
        }
        guard control === searchField else { return false }
        if sel == #selector(NSResponder.insertNewline(_:)) {
            if let w = searchWork, !w.isCancelled {
                w.cancel()
                runSearch(jump: true)
            } else if NSEvent.modifierFlags.contains(.shift) {
                findPrevious(nil)
            } else {
                findNext(nil)
            }
            return true
        }
        if sel == #selector(NSResponder.cancelOperation(_:)) && (searchField?.stringValue.isEmpty ?? true) {
            if !replaceBar.isHidden { hideReplace(nil) } else { focusContent() }
            return true
        }
        return false
    }

    private func focusContent() {
        window?.makeFirstResponder(doc.mode == .text ? textView : tree)
    }

    private func scheduleSearch(jump: Bool) {
        searchWork?.cancel()
        let big = doc.mode == .tree ? doc.model.nodeCount > 400_000 : (textView.textStorage?.length ?? 0) > 4_000_000
        let delay = big ? (Finder.useRegex ? 0.45 : 0.3) : 0.06
        let w = DispatchWorkItem { [weak self] in
            self?.searchWork = nil
            self?.runSearch(jump: jump)
        }
        searchWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: w)
    }

    private func runSearch(jump: Bool) {
        lastReplaceNote = nil
        finder = Finder(searchField?.stringValue ?? "")
        let f = finder
        if doc.mode == .tree {
            tree.highlight = f.re
            let m = doc.model
            guard f.re != nil, m.isValid else {
                matches = []; matchLines = []; matchIndex = -1; tree.currentMatch = -1
                updateStatus()
                return
            }
            let previous = matchIndex >= 0 && matchIndex < matches.count ? matches[matchIndex] : -1
            (matches, matchLines) = m.search(f)
            if matches.isEmpty {
                matchIndex = -1
                tree.currentMatch = -1
            } else if jump {
                let line = m.lineOfItem(tree.selected)
                var lo = 0, hi = matchLines.count
                while lo < hi { let mid = (lo + hi) >> 1; if matchLines[mid] < line { lo = mid + 1 } else { hi = mid } }
                matchIndex = lo < matchLines.count ? lo : 0
                goToMatch()
            } else {
                matchIndex = matches.firstIndex(of: previous) ?? min(max(matchIndex, 0), matches.count - 1)
                tree.currentMatch = matches[matchIndex]
            }
        } else {
            textMatches = []
            guard let re = f.re, let s = textView.textStorage?.string else { matchIndex = -1; updateStatus(); return }
            let ns = s as NSString
            re.enumerateMatches(in: s, range: NSRange(location: 0, length: ns.length)) { r, _, stop in
                guard let r, r.range.length > 0 else { return }
                textMatches.append(r.range)
                if textMatches.count >= 100_000 { stop.pointee = true }
            }
            if textMatches.isEmpty {
                matchIndex = -1
            } else if jump {
                let at = textView.selectedRange().location
                matchIndex = textMatches.firstIndex { $0.location >= at } ?? 0
                goToMatch()
            } else {
                matchIndex = min(max(matchIndex, 0), textMatches.count - 1)
            }
        }
        updateStatus()
    }

    private func goToMatch() {
        if doc.mode == .tree {
            guard matchIndex >= 0 && matchIndex < matches.count else { return }
            let n = matches[matchIndex]
            tree.currentMatch = n
            tree.reveal(n)
        } else {
            guard matchIndex >= 0 && matchIndex < textMatches.count else { return }
            let r = textMatches[matchIndex]
            folding.reveal(r)
            textView.setSelectedRange(r)
            textView.scrollRangeToVisible(r)
            textView.showFindIndicator(for: r)
        }
        updateStatus()
    }

    private var matchCount: Int { doc.mode == .tree ? matches.count : textMatches.count }

    /// What the search field shows at its end: "3 of 12", "0", or nothing with no query.
    var searchCountText: String {
        guard let q = searchField?.stringValue, !q.isEmpty else { return "" }
        if finder.error != nil && finder.text == q { return "" }
        let c = matchCount
        if c == 0 { return "0" }
        let more = doc.mode == .text && c >= 100_000 ? "+" : ""
        return matchIndex >= 0 ? "\((matchIndex + 1).formatted()) of \(c.formatted())\(more)" : "\(c.formatted())\(more)"
    }

    @objc func findNext(_ sender: Any?) {
        if matchCount == 0 { runSearch(jump: true); return }
        matchIndex = (matchIndex + 1) % matchCount
        goToMatch()
    }

    @objc func findPrevious(_ sender: Any?) {
        if matchCount == 0 { runSearch(jump: true); return }
        matchIndex = (matchIndex - 1 + matchCount) % matchCount
        goToMatch()
    }

    @objc func showFind(_ sender: Any?) {
        guard let item = searchItem else { return }
        item.beginSearchInteraction()
        searchField?.selectText(nil)
    }

    private func typeToSearch(_ s: String) {
        guard let item = searchItem, let field = searchField else { return }
        item.beginSearchInteraction()
        field.stringValue = s
        field.currentEditor()?.selectedRange = NSRange(location: (s as NSString).length, length: 0)
        scheduleSearch(jump: true)
    }

    override func cancelOperation(_ sender: Any?) {
        if !replaceBar.isHidden { hideReplace(nil); return }
        if let f = searchField, !f.stringValue.isEmpty {
            f.stringValue = ""
            runSearch(jump: false)
        }
    }

    // MARK: Search options and replace

    private func optionsChanged() {
        regexToggle.state = Finder.useRegex ? .on : .off
        caseToggle.state = Finder.matchCase ? .on : .off
        searchField?.placeholderString = Finder.useRegex ? "Search (regex)" : "Search keys and values"
        if !(searchField?.stringValue.isEmpty ?? true) { runSearch(jump: false) }
        for case let wc as DocWindowController in NSDocumentController.shared.documents.flatMap(\.windowControllers) where wc !== self {
            wc.syncOptions()
        }
    }

    fileprivate func syncOptions() {
        regexToggle.state = Finder.useRegex ? .on : .off
        caseToggle.state = Finder.matchCase ? .on : .off
        searchField?.placeholderString = Finder.useRegex ? "Search (regex)" : "Search keys and values"
        if !(searchField?.stringValue.isEmpty ?? true) { runSearch(jump: false) }
    }

    @objc func toggleRegex(_ sender: Any?) {
        Finder.useRegex.toggle()
        optionsChanged()
    }

    @objc func toggleMatchCase(_ sender: Any?) {
        Finder.matchCase.toggle()
        optionsChanged()
    }

    @objc func showReplace(_ sender: Any?) {
        regexToggle.state = Finder.useRegex ? .on : .off
        caseToggle.state = Finder.matchCase ? .on : .off
        replaceBar.isHidden = false
        editorArea.needsLayout = true
        if searchField?.stringValue.isEmpty ?? true {
            showFind(nil)
        } else {
            window?.makeFirstResponder(replaceField)
        }
    }

    @objc func hideReplace(_ sender: Any?) {
        replaceBar.isHidden = true
        editorArea.needsLayout = true
        focusContent()
    }

    private var canReplace: Bool {
        guard finder.re != nil, matchCount > 0 else { return false }
        return doc.mode == .text ? textView.isEditable : doc.model.isValid
    }

    @objc func replaceOne(_ sender: Any?) {
        if let w = searchWork, !w.isCancelled { w.cancel(); runSearch(jump: true) }
        guard canReplace else { NSSound.beep(); return }
        if matchIndex < 0 { matchIndex = 0 }
        let r = replaceField.stringValue
        if doc.mode == .text {
            let range = textMatches[matchIndex]
            let s = textView.string
            let new: String
            if let re = finder.re, let m = re.firstMatch(in: s, range: range) {
                new = finder.regex ? re.replacementString(for: m, in: s, offset: 0, template: r) : r
            } else {
                new = r
            }
            if textView.shouldChangeText(in: range, replacementString: new) {
                textView.replaceCharacters(in: range, with: new)
                textView.didChangeText()
                textUndo.setActionName("Replace")
            }
            runSearch(jump: false)
            textView.setSelectedRange(NSRange(location: range.location + (new as NSString).length, length: 0))
            if let next = textMatches.firstIndex(where: { $0.location >= range.location + (new as NSString).length }) {
                matchIndex = next
                goToMatch()
            }
            return
        }
        let m = doc.model
        let n = matches[matchIndex]
        var skipped = 0
        doc.batch("Replace") { skipped = replaceNode(n, with: r) }
        runSearch(jump: false)
        if !matches.isEmpty { goToMatch() } else { tree.select(item: m.isAttached(n) ? n : tree.selected) }
        if skipped > 0 { lastReplaceNote = "Key not renamed: a sibling already has that name" }
        updateStatus()
    }

    /// Replaces inside one tree node; returns 1 if its key couldn't be renamed (name taken).
    private func replaceNode(_ n: Int32, with r: String) -> Int {
        let m = doc.model
        let (key, value) = m.replacement(for: n, finder, with: r)
        var skipped = 0
        if let key {
            let p = m.parent[n]
            if p >= 0 && m.keyExists(in: p, key, except: n) { skipped = 1 } else { doc.applyRename(n, to: key) }
        }
        if let value, !m.sameLiteral(n, m, value) { doc.applyReplace(n, value, name: "Replace") }
        return skipped
    }

    @objc func replaceAll(_ sender: Any?) {
        if let w = searchWork, !w.isCancelled { w.cancel(); runSearch(jump: false) }
        guard canReplace else { NSSound.beep(); return }
        let r = replaceField.stringValue
        if doc.mode == .text {
            guard let re = finder.re else { return }
            let s = textView.string
            let full = NSRange(location: 0, length: (s as NSString).length)
            let count = re.numberOfMatches(in: s, range: full)
            let template = finder.regex ? r : NSRegularExpression.escapedTemplate(for: r)
            let out = re.stringByReplacingMatches(in: s, range: full, withTemplate: template)
            if textView.shouldChangeText(in: full, replacementString: out) {
                textView.replaceCharacters(in: full, with: out)
                textView.didChangeText()
                textUndo.setActionName("Replace All")
            }
            runSearch(jump: false)
            lastReplaceNote = "Replaced \(count.formatted())"
            updateStatus()
            return
        }
        let targets = matches
        var skipped = 0
        doc.batch("Replace All") {
            for n in targets { skipped += replaceNode(n, with: r) }
        }
        runSearch(jump: false)
        lastReplaceNote = "Replaced in \((targets.count - skipped).formatted()) of \(targets.count.formatted())"
            + (skipped > 0 ? " · \(skipped.formatted()) keys kept (name taken)" : "")
        updateStatus()
    }

    // MARK: Status

    func updateStatus() {
        guard document != nil else { return }   // a deferred update after the document closed
        let m = doc.model
        var left = "", right = ""
        if doc.mode == .tree {
            if m.isValid && !m.rowItem.isEmpty {
                left = m.path(tree.selected) + "   ·   " + m.kindDescription(m.node(tree.selected))
            }
        } else if textLoaded {
            let sel = textView.selectedRange()
            let li = textRuler.lineIndex(of: sel.location)
            let col = sel.location - textRuler.lineStart(li) + 1
            left = "Line \((li + 1).formatted()), Column \(col)" + (sel.length > 0 ? "   ·   \(sel.length.formatted()) selected" : "")
        }
        if let note = lastReplaceNote {
            right = note
        } else if let q = searchField?.stringValue, !q.isEmpty {
            let c = matchCount
            if let e = finder.error, finder.text == q {
                right = e
            } else {
                right = c == 0 ? "No matches" : "\((max(matchIndex, 0) + 1).formatted()) of \(c.formatted())\(doc.mode == .text && c >= 100_000 ? "+" : "")"
            }
        } else if doc.isPlainText {
            right = doc.syntax?.label ?? (doc.isNeutral ? "" : "Plain Text")
        } else if doc.mode == .text {
            right = textValid == true ? "Valid JSON   ·   saves \(doc.style.indent == 0 ? "minified" : "with " + doc.style.label)"
                : textValid == false ? "Not valid JSON" : ""
        } else if m.isValid {
            let size = ByteCountFormatter.string(fromByteCount: Int64(m.sourceCount), countStyle: .file)
            right = "\(size)   ·   \(m.totalLines.formatted()) lines   ·   saves with \(doc.style.label)"
            if doc.loadSeconds > 0.05 { right += String(format: "   ·   opened in %.2f s", doc.loadSeconds) }
        }
        pathLabel.stringValue = left
        infoLabel.stringValue = right
        (searchField as? CountingSearchField)?.countText = searchCountText
    }

    // MARK: Compare

    @objc func compareWith(_ sender: Any?) {
        guard let w = window, prepareForCompare() else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = "Choose a file to compare with “\(doc.displayName ?? "this document")”."
        panel.prompt = "Compare"
        panel.beginSheetModal(for: w) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.compare(with: url)
        }
    }

    func compare(with url: URL) {
        guard prepareForCompare() else { return }
        Comparison.start(left: .model(doc.model.snapshot(), doc.displayName ?? "Untitled"), right: .file(url), from: window)
    }

    private func prepareForCompare() -> Bool {
        guard !doc.isPlainText else { NSSound.beep(); return false }
        if doc.mode == .text && textChanged {
            do {
                try doc.adoptText(textView.string, keepStyle: true)
                textChanged = false
            } catch {
                updateErrorBar()
                showError(nil)
                NSSound.beep()
                return false
            }
        }
        guard doc.model.isValid else { NSSound.beep(); return false }
        return true
    }

    // MARK: Misc

    @objc private func clipResized(_ note: Notification) { tree.resize() }

    @objc private func fontChanged(_ note: Notification) {
        applyAppearanceSettings()
        if note.userInfo?["relayout"] as? Bool ?? true { tree.reload() }
    }

    private func applyAppearanceSettings() {
        let R = RowRenderer.shared, t = R.theme
        window?.applyTheme(t)
        let clear = t.isTranslucent
        window?.isOpaque = !clear
        window?.backgroundColor = clear ? .clear : .windowBackgroundColor
        frost.isHidden = !(clear && t.frosted)
        tint.isHidden = !clear
        tint.color = t.background.withAlphaComponent(t.opacity)
        statusBG.color = t.canvas
        sidebar.applyTheme(t)
        split.color = clear ? t.foreground.withAlphaComponent(0.1) : t.wash(0.14)
        split.needsDisplay = true
        editorArea.edge.tint = t.background
        topGlass.isHidden = !clear
        topTint.color = t.gutter
        replaceField.drawsBackground = true
        replaceField.backgroundColor = clear ? t.foreground.withAlphaComponent(0.06) : t.background
        replaceField.textColor = t.foreground
        replaceField.placeholderAttributedString = NSAttributedString(string: "Replace with", attributes: [
            .foregroundColor: t.dim, .font: replaceField.font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize)])
        for b in [regexToggle, caseToggle] {
            b.attributedTitle = NSAttributedString(string: b.title, attributes: [
                .foregroundColor: t.foreground, .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)])
        }
        for sv in [treeScroll, textScroll] {
            sv.drawsBackground = !clear
            sv.backgroundColor = t.canvas
        }
        textView.font = R.font
        textView.textColor = t.foreground
        textView.drawsBackground = !clear
        textView.backgroundColor = t.background
        textView.insertionPointColor = t.foreground
        textView.typingAttributes = [.font: R.font, .foregroundColor: t.foreground]
        textRuler.needsDisplay = true
        gutter.needsDisplay = true
        tree.needsDisplay = true
        updateHighlighting(now: true)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        tree.needsDisplay = true
        (textView as? DropTextView)?.focusChanged()
        sidebar.refresh()
        sidebar.current = doc.fileURL
        sidebar.revealCurrent()
        rememberFolder()
    }

    /// Remembers the sidebar's folder for the next new document.
    private func rememberFolder() {
        if let r = sidebar.root, window?.isKeyWindow == true { Settings.lastFolder = r }
    }

    // MARK: Sidebar and tabs

    /// The sidebar shows the folder of this document; a new document shows the folder of the tab it
    /// was opened from, or else the last folder used.
    func updateSidebarRoot() {
        if let url = doc.fileURL {
            let folder = url.deletingLastPathComponent()
            // Keep a folder the user browsed up to, as long as it still contains this file.
            if let r = sidebar.root, folder.standardizedFileURL.path.hasPrefix(r.standardizedFileURL.path) {
                sidebar.current = url
            } else {
                sidebar.setRoot(folder)
                sidebar.current = url
            }
            Settings.lastFolder = sidebar.root   // opening a file counts as using its folder
        } else {
            sidebar.setRoot(sidebarFolderHint ?? Settings.lastFolder)
            sidebar.current = nil
        }
    }

    /// A folder dropped on the window: browse it in the sidebar (showing the sidebar if hidden).
    func showFolderInSidebar(_ url: URL) {
        if !Settings.showSidebar { Settings.showSidebar = true }
        sidebarFolderHint = url
        sidebar.setRoot(url)
    }

    // Not toggleSidebar(_:): NSSplitView and NSWindow claim that one and would disable it.
    @objc func toggleFileSidebar(_ sender: Any?) { Settings.showSidebar.toggle() }

    @objc private func sidebarVisibilityChanged(_ note: Notification) { applySidebarVisibility() }

    private var sidebarWidth: CGFloat = 230

    /// Shows or hides the sidebar by adding it to or taking it out of the split view. (Hiding it in
    /// place leaves NSSplitView's divider layer behind as a stray 1 pt line over the editor.)
    private func applySidebarVisibility() {
        let show = Settings.showSidebar
        let shown = sidebar.superview === split
        guard show != shown else { return }
        if show {
            split.insertArrangedSubview(sidebar, at: 0)
            split.setHoldingPriority(.defaultLow + 10, forSubviewAt: 0)
            split.setHoldingPriority(.defaultLow - 10, forSubviewAt: 1)
            split.adjustSubviews()
            split.setPosition(sidebarWidth, ofDividerAt: 0)
        } else {
            if sidebar.frame.width >= 150 { sidebarWidth = sidebar.frame.width }
            split.removeArrangedSubview(sidebar)
            sidebar.removeFromSuperview()
            split.adjustSubviews()
        }
        pinLeftEdges()
    }

    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat { 150 }
    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        min(480, splitView.bounds.width - 320)
    }

    /// ⌘T and the tab bar's + button: a new untitled document in a tab of this window.
    @objc override func newWindowForTab(_ sender: Any?) {
        let d = JSONDocument()
        NSDocumentController.shared.addDocument(d)
        d.makeWindowControllers()
        guard let wc = d.controller, let nw = wc.window else { return }
        wc.sidebarFolderHint = sidebar.root
        wc.updateSidebarRoot()
        window?.addTabbedWindow(nw, ordered: .above)
        nw.makeKeyAndOrderFront(nil)
    }
    func windowDidResignKey(_ notification: Notification) {
        tree.needsDisplay = true
        (textView as? DropTextView)?.focusChanged()
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(toggleWrapLines(_:)):
            item.state = Settings.wrapLines ? .on : .off
            return true
        case #selector(goToLine(_:)):
            return doc.mode == .text ? textLoaded : doc.model.isValid
        case #selector(togglePlainText(_:)):
            item.state = doc.isPlainText ? .on : .off
            return true
        case #selector(compareWith(_:)):
            return !doc.isPlainText
        case #selector(collapseAll(_:)), #selector(foldHere(_:)):
            return folding.regions.count > 0
        case #selector(expandAll(_:)), #selector(unfoldHere(_:)):
            return !folding.folded.isEmpty
        case #selector(setIndentation(_:)):
            item.state = doc.style.indent == item.tag ? .on : .off
            if doc.isPlainText { return false }
            return doc.model.isValid || doc.mode == .text
        case #selector(findNext(_:)), #selector(findPrevious(_:)):
            return !(searchField?.stringValue.isEmpty ?? true)
        case #selector(toggleFileSidebar(_:)):
            item.title = Settings.showSidebar ? "Hide Sidebar" : "Show Sidebar"
            return true
        case #selector(toggleRegex(_:)):
            item.state = Finder.useRegex ? .on : .off
            return true
        case #selector(toggleMatchCase(_:)):
            item.state = Finder.matchCase ? .on : .off
            return true
        case #selector(replaceOne(_:)), #selector(replaceAll(_:)):
            return !replaceBar.isHidden && canReplace
        case #selector(showError(_:)):
            return currentError != nil
        default:
            return true
        }
    }
}

extension TreeView {
    func reload(selecting item: Int32) {
        guard let m = model else { return }
        m.rebuildRows()
        selectWithoutScroll(item)
        resize()
        needsDisplay = true
        gutter?.refresh()
        scrollRowToVisible(selRow, center: false)
        onSelectionChange?()
    }
}

extension TextRuler {
    /// UTF-16 offset where zero-based line `index` starts.
    func offset(ofLine index: Int) -> Int {
        guard let len = textView?.textStorage?.length else { return 0 }
        var probe = 0
        while lineIndex(of: probe) < index && probe < len { probe = min(len, probe + (1 << 18)) }
        return lineStart(min(index, lineIndex(of: probe)))
    }
}

/// A plain view filled with a (dynamic) color.
/// A split view whose thin divider takes the theme's colour.
final class ThemedSplitView: NSSplitView {
    var color: NSColor?
    override var dividerColor: NSColor { color ?? super.dividerColor }
}

final class TintView: NSView {
    var color: NSColor { didSet { needsDisplay = true } }
    init(color: NSColor) {
        self.color = color
        super.init(frame: .zero)
        clipsToBounds = true
    }
    required init?(coder: NSCoder) { fatalError() }
    override func draw(_ dirtyRect: NSRect) {
        // Since macOS 14 views don't clip to their bounds and dirtyRect can reach past them:
        // fill only our own area (an opaque status bar background once covered the whole editor).
        color.setFill()
        bounds.intersection(dirtyRect).fill()
    }
}

/// The editor (tree and text scroll views) under a transparent toolbar. The scroll views start
/// at the window's top so the document scrolls under the toolbar; their top inset is the toolbar's
/// height plus any bars shown below it (replace, error), kept in step on every layout.
final class EditorArea: NSView {
    weak var topBars: NSView?
    var scrollViews: [NSScrollView] = [] {
        didSet { scrollViews.forEach { $0.automaticallyAdjustsContentInsets = false } }
    }

    /// The blurred, fading band under the toolbar (and the bars below it).
    let edge = TopEdgeBlur()
    /// Room between the toolbar (or bars) and the first line, so it starts clear of the blur.
    static let margin: CGFloat = 6

    override func layout() {
        super.layout()
        updateInsets()
        let solid = (scrollViews.first?.contentInsets.top).map { $0 - Self.margin } ?? safeAreaInsets.top
        let h = solid + TopEdgeBlur.fade
        edge.frame = NSRect(x: 0, y: isFlipped ? 0 : bounds.height - h, width: bounds.width, height: h)
        edge.solidHeight = solid
    }

    func updateInsets() {
        var top = safeAreaInsets.top + Self.margin
        if let b = topBars, !b.isHidden, b.subviews.contains(where: { !$0.isHidden }) {
            b.layoutSubtreeIfNeeded()
            top += b.fittingSize.height
        }
        for s in scrollViews where abs(s.contentInsets.top - top) > 0.5 {
            let clip = s.contentView
            let atTop = clip.bounds.minY <= -s.contentInsets.top + 0.5
            s.contentInsets = NSEdgeInsets(top: top, left: 0, bottom: 0, right: 0)
            s.scrollerInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
            if atTop {   // keep the first line just below the bars
                clip.scroll(to: NSPoint(x: clip.bounds.minX, y: -s.contentView.contentInsets.top))
                s.reflectScrolledClipView(clip)
            }
        }
    }
}

/// A blur for the top edge, built the way AppKit builds its own scroll edge effects: a backdrop
/// layer with a Gaussian blur, faded by a gradient mask. It's at full strength high in the toolbar
/// and eases out (smoothstep) just above the toolbar's bottom edge, so the text below stays sharp
/// and there's no line where the blur stops. A faint wash of the theme's background keeps the
/// toolbar items readable. Clicks pass through.
final class TopEdgeBlur: NSView {
    static let fade: CGFloat = 8
    /// Where the blur is at full strength and where it's gone, in points from the bars' bottom edge
    /// (negative is above it, inside the toolbar).
    static let fullAt: CGFloat = -30, clearAt: CGFloat = -4
    static let radius: Double = 16
    private let blurHost = NSView()
    private var backdrop: CALayer?
    private let mask = CAGradientLayer()
    private var fallback: NSVisualEffectView?       // only if the backdrop layer isn't available
    var tint: NSColor = .clear { didSet { wash.needsDisplay = true } }
    var solidHeight: CGFloat = 0 { didSet { if solidHeight != oldValue { needsLayout = true; wash.needsDisplay = true } } }
    private lazy var wash = Wash(owner: self)

    /// The theme colour over the blur: faint, strongest at the top, gone by the bars' edge.
    private final class Wash: NSView {
        unowned let owner: TopEdgeBlur
        init(owner: TopEdgeBlur) { self.owner = owner; super.init(frame: .zero) }
        required init?(coder: NSCoder) { fatalError() }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func draw(_ dirtyRect: NSRect) {
            let c = owner.tint
            guard c.alphaComponent > 0, bounds.height > 0 else { return }
            let h = bounds.height, a = owner.backdrop == nil ? 0.6 : 0.3
            func loc(_ fromTop: CGFloat) -> CGFloat { max(0, min(1, 1 - fromTop / h)) }
            let edge = owner.solidHeight
            NSGradient(colors: [c.withAlphaComponent(0), c.withAlphaComponent(a * 0.15), c.withAlphaComponent(a * 0.6), c.withAlphaComponent(a)],
                       atLocations: [0, loc(edge), loc(edge - 14), 1], colorSpace: .sRGB)?
                .draw(in: bounds, angle: 90)   // 90°: from the bottom (clear) up to the top
        }
    }

    /// A CABackdropLayer with a Gaussian blur (what NSScrollPocket uses), or nil.
    private static func makeBackdrop() -> CALayer? {
        guard let layerClass = NSClassFromString("CABackdropLayer") as? CALayer.Type,
              let filterClass = NSClassFromString("CAFilter") as? NSObject.Type else { return nil }
        let make = NSSelectorFromString("filterWithType:")
        guard filterClass.responds(to: make),
              let filter = filterClass.perform(make, with: "gaussianBlur")?.takeUnretainedValue() as? NSObject else { return nil }
        filter.setValue(radius, forKey: "inputRadius")
        filter.setValue(true, forKey: "inputNormalizeEdges")
        let layer = layerClass.init()
        layer.filters = [filter]
        layer.setValue(0.5, forKey: "scale")   // blur at half resolution, like the system does
        return layer
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        blurHost.wantsLayer = true
        addSubview(blurHost)
        if let b = Self.makeBackdrop() {
            b.mask = mask
            blurHost.layer?.addSublayer(b)
            backdrop = b
        } else {
            let v = NSVisualEffectView()
            v.blendingMode = .withinWindow
            v.material = .headerView
            v.state = .active
            blurHost.addSubview(v)
            fallback = v
        }
        addSubview(wash)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        blurHost.frame = bounds
        wash.frame = bounds
        fallback?.frame = blurHost.bounds
        guard let backdrop else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backdrop.frame = blurHost.bounds
        mask.frame = backdrop.bounds
        let h = max(bounds.height, 1)
        // Layer y runs up from the bottom (the view isn't flipped): location 1 is the top edge.
        func location(_ fromTop: CGFloat) -> Double { Double(max(0, min(1, 1 - fromTop / h))) }
        let full = max(0, solidHeight + Self.fullAt), clear = max(full + 1, solidHeight + Self.clearAt)
        var colors: [CGColor] = [NSColor.clear.cgColor, NSColor.clear.cgColor]
        var locations: [NSNumber] = [0, NSNumber(value: location(clear))]
        for i in 1...8 {   // smoothstep from clear up to full strength
            let t = CGFloat(i) / 8, eased = t * t * (3 - 2 * t)
            colors.append(NSColor.black.withAlphaComponent(eased).cgColor)
            locations.append(NSNumber(value: location(clear - (clear - full) * t)))
        }
        colors.append(NSColor.black.cgColor)
        locations.append(1)
        mask.colors = colors
        mask.locations = locations
        mask.startPoint = CGPoint(x: 0.5, y: 0)
        mask.endPoint = CGPoint(x: 0.5, y: 1)
        CATransaction.commit()
    }

    /// For tests: whether the real backdrop blur is in use.
    var usesBackdropBlur: Bool { backdrop != nil }
}
