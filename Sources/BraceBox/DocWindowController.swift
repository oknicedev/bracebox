import AppKit

extension NSToolbarItem.Identifier {
    static let viewMode = Self("viewMode")
    static let fold = Self("fold")
    static let compare = Self("compare")
    static let search = Self("search")
    static let fileSidebar = Self("fileSidebar")
    static let saveState = Self("saveState")
    static let streamInspector = Self("streamInspector")
    static let rendered = Self("rendered")
}

extension Notification.Name {
    /// A document's edited state changed: sidebars update their unsaved dots.
    static let documentEditedChanged = Notification.Name("BraceBoxDocumentEditedChanged")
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
    private let treeScroll = EdgeRevealScrollView()
    private var gutter: Gutter!
    let textScroll = EdgeRevealScrollView()
    private(set) var textView: NSTextView!
    /// Todo lists: the checklist shown over the text (which stays the document; see ChecklistView).
    let checklist = ChecklistView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
    let checklistScroll = EdgeRevealScrollView()
    /// View › Show as Checklist, once picked. Until then todo lists show as one and markdown doesn't.
    private var checklistChoice: Bool?
    /// CSV and TSV: the table shown over the text, likewise.
    let table = TableView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
    /// View › Show as Table, once picked.
    private var tableChoice: Bool?
    private(set) var textRuler: TextRuler!
    /// Lines changed since the last save (the gutter's bars) and the toolbar pill that sums them up.
    let changes = ChangeTracker()
    let savePill = SaveStatePill()
    /// The status bar's "+N −M": lines added and removed since the save; click for the diff.
    let diffStat = DiffStatButton()
    private(set) var savedDiff: TextDiffWindowController?
    let folding = TextFolding()
    private let textUndo = UndoManager()
    private(set) var textLoaded = false
    private var textChanged = false
    private var textValid: Bool?
    private var liveError: (message: String, line: Int, column: Int)?

    /// Find & Replace (⇧⌘F). While it's open its find field is the query; otherwise the toolbar's.
    let findBar = FindBar()
    var replaceField: NSTextField { findBar.replaceField }
    private var barOpen: Bool { !findBar.isHidden }
    private var finder = Finder("")
    private var lastReplaceNote: String?
    private let errorBox = TintView(color: NSColor.systemRed.withAlphaComponent(0.12))
    private let errorLabel = NSTextField(labelWithString: "")
    private let pathLabel = NSTextField(labelWithString: "")
    private let infoLabel = NSTextField(labelWithString: "")
    private var modeControl: NSSegmentedControl?
    private var compareItem: NSToolbarItem?
    private var foldControl: NSSegmentedControl?
    /// The toolbar's switch between the checklist or table and its text.
    private(set) var renderedControl: NSSegmentedControl?
    private var renderedItem: NSToolbarItem?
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
    /// Streaming: the inspector, link underlines, lens, reload/follow (see StreamSession).
    private(set) lazy var stream = StreamSession(self)
    /// Text typed since it was loaded (or last checked as JSON).
    var hasUnsavedText: Bool { textChanged }

    init() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 740),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                         backing: .buffered, defer: true)
        // 8 bits a channel: the default on wide-colour screens is 16, twice the memory for every
        // tab's drawing. (The web and video previews draw for themselves, in full.)
        w.depthLimit = .twentyfourBitRGB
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

        for s in [treeScroll, textScroll, checklistScroll] {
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
        tv.indentation = { [weak self] in self?.indentation ?? .tab }
        tv.linkClick = { [weak self] in self?.stream.clickLink(at: $0) ?? false }
        tv.isLink = { [weak self] in self?.stream.link(at: $0) != nil }
        w.acceptsMouseMovedEvents = true
        layout.delegate = folding
        layout.folding = folding
        tv.folding = folding
        textRuler.folding = folding
        changes.storage = storage
        changes.lineIndex = { [weak self] in self?.textRuler.lineIndex(of: $0) ?? 0 }
        changes.lineCount = { [weak self] in self?.textRuler.lineCount }
        changes.onUpdate = { [weak self] in self?.changesUpdated() }
        textRuler.changes = changes
        folding.onChange = { [weak self] in
            guard let self else { return }
            self.textRuler.needsDisplay = true
            DispatchQueue.main.async { [weak self] in self?.highlightVisibleJSON() }
            self.foldControl?.isEnabled = self.folding.regions.count > 0
        }

        checklist.source = tv
        checklist.undo = textUndo
        checklist.onStatus = { [weak self] in self?.textViewDidChangeSelection(Notification(name: NSTextView.didChangeSelectionNotification)) }
        checklistScroll.hasHorizontalScroller = false
        checklistScroll.documentView = checklist
        checklistScroll.isHidden = true
        checklistScroll.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(checklistResized(_:)), name: NSView.frameDidChangeNotification, object: checklistScroll.contentView)

        table.source = tv
        table.undo = textUndo
        table.onStatus = checklist.onStatus
        table.onPending = { [weak self] on in   // a cell being edited counts as a change, for closing and quitting
            self?.doc.updateChangeCount(on ? .changeDone : .changeUndone)
            on ? self?.updateSavePill() : self?.changesUpdated()
        }
        table.isHidden = true
        table.translatesAutoresizingMaskIntoConstraints = false

        let main = editorArea
        main.table = table
        for s in [treeScroll, textScroll, checklistScroll, table] as [NSView] {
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
        diffStat.target = self
        diffStat.action = #selector(showUnsavedChanges(_:))
        diffStat.isHidden = true
        let statusRow = NSStackView(views: [pathLabel, NSView(), diffStat, infoLabel])
        statusRow.setCustomSpacing(12, after: diffStat)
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

        // Find & Replace bar (⇧⌘F)
        for f in [findBar.findField, findBar.replaceField] { f.delegate = self }
        let actions: [(NSButton, Selector)] = [
            (findBar.caseToggle, #selector(toggleMatchCase(_:))), (findBar.wordToggle, #selector(toggleWholeWord(_:))),
            (findBar.regexToggle, #selector(toggleRegex(_:))), (findBar.preserveToggle, #selector(togglePreserveCase(_:))),
            (findBar.previous, #selector(findPrevious(_:))), (findBar.next, #selector(findNext(_:))),
            (findBar.close, #selector(hideReplace(_:))),
            (findBar.replaceOne, #selector(replaceOne(_:))), (findBar.replaceAll, #selector(replaceAll(_:))),
        ]
        for (b, a) in actions { b.target = self; b.action = a }
        findBar.onNoteEnded = { [weak self] in self?.updateStatus() }
        findBar.isHidden = true
        findBar.setContentHuggingPriority(.required, for: .vertical)
        syncChips()

        // The replace bar and error banner float just below the toolbar, over the document, on a
        // header material; the document's insets grow by their height (see EditorArea).
        topBars.orientation = .vertical
        topBars.spacing = 0
        topBars.addArrangedSubview(findBar)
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
        editorArea.scrollViews = [treeScroll, textScroll, checklistScroll]
        let stack = NSStackView(views: [main, status])
        stack.orientation = .vertical
        stack.spacing = 0
        stack.distribution = .fill
        for v in [findBar, errorBox, main, status, sep, statusRow] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
        }
        for v in [main, status] as [NSView] {
            v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        for v in [findBar, errorBox] as [NSView] {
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
        NotificationCenter.default.addObserver(self, selector: #selector(applySpecialCharacters), name: .specialCharactersChanged, object: nil)
        applySpecialCharacters()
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
        DispatchQueue.main.async {
            self.pinLeftEdges()   // after the first layout pass
            self.sightChanged()   // it can open behind other tabs and never be seen
        }
    }

    private func pinLeftEdges() {
        window?.layoutIfNeeded()
        treeScroll.pinLeftEdge()
        textScroll.pinLeftEdge()
    }

    // MARK: Toolbar

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.fileSidebar, .fold, .compare, .rendered, .flexibleSpace, .search, .saveState, .streamInspector]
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
        case .rendered:
            let c = NSSegmentedControl(images: [symbol("tablecells", "Table"), symbol("text.alignleft", "Plain text")],
                                       trackingMode: .selectOne, target: self, action: #selector(renderedSegment(_:)))
            c.setToolTip("Show as plain text (⇧⌘L)", forSegment: 1)
            renderedControl = c
            let item = NSToolbarItem(itemIdentifier: id)
            item.view = c
            item.label = "View As"
            renderedItem = item
            syncRenderedControl()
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
        case .saveState:
            let item = NSToolbarItem(itemIdentifier: id)
            savePill.onClick = { [weak self] pill in self?.showSaveMenu(pill) }
            if #available(macOS 26.0, *) {
                // No glass capsule of the toolbar's own: the pill draws its own, and the toolbar's
                // would appear and vanish all at once around it. With none, the slot can stay put
                // (1 pt wide when empty) and the pill's width animation is the whole story.
                item.isBordered = false
            } else if #available(macOS 15.0, *) {
                savePill.onVisibilityChange = { [weak item] visible in item?.isHidden = !visible }
                item.isHidden = savePill.state == .clean
            }
            item.view = savePill
            item.label = "Saved State"
            item.visibilityPriority = .high
            updateSavePill(animated: false)
            return item
        case .fileSidebar:
            let item = NSToolbarItem(itemIdentifier: id)
            item.image = symbol("sidebar.left", "Sidebar")
            item.label = "Sidebar"
            item.toolTip = "Show or hide the folder sidebar (⌘D)"
            item.isBordered = true
            item.target = self
            item.action = #selector(toggleFileSidebar(_:))
            return item
        case .streamInspector:
            let item = NSToolbarItem(itemIdentifier: id)
            item.image = symbol("sidebar.right", "Preview and Stream Inspector")
            item.label = "Inspector"
            item.toolTip = "Show or hide the preview or Stream Inspector (⌘I)"
            item.isBordered = true
            item.target = self
            item.action = #selector(toggleStreamInspector(_:))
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
            options.addItem(withTitle: "Whole Words", action: #selector(toggleWholeWord(_:)), keyEquivalent: "").target = self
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

    @objc private func renderedSegment(_ sender: NSSegmentedControl) {
        if (sender.selectedSegment == 0) != (rendered != nil) { toggleRendered(nil) }
    }

    /// The switch is there for documents that have something to switch to, showing which it is.
    private func syncRenderedControl() {
        guard let c = renderedControl, let item = renderedItem else { return }
        let table = canShowTable, can = table || showsChecklist || (canShowChecklist && doc.syntax == .todo)
        let name = table ? "Table" : "Checklist"
        c.setImage(symbol(table ? "tablecells" : "checklist", name), forSegment: 0)
        c.setToolTip("Show as \(table ? "a table" : "a checklist") (⇧⌘L)", forSegment: 0)
        c.selectedSegment = rendered != nil ? 0 : 1
        c.isEnabled = can
        if #available(macOS 15.0, *) { item.isHidden = !can }
    }

    @objc private func foldSegment(_ sender: NSSegmentedControl) {
        sender.selectedSegment == 0 ? collapseAll(nil) : expandAll(nil)
    }

    // MARK: Modes

    var textModeString: String? { doc.mode == .text && textLoaded ? textView.string : nil }

    private func showMode() {
        let text = doc.mode == .text
        if text && !textLoaded { loadText() }
        let list = showsChecklist, cells = showsTable
        treeScroll.isHidden = text
        textScroll.isHidden = !text || list || cells
        table.isHidden = !cells
        if cells { table.reload() }
        if list, checklistScroll.isHidden { checklist.reset() } else if list { checklist.reload() }
        checklistScroll.isHidden = !list
        modeControl?.selectedSegment = text ? 1 : 0
        folding.kind = FoldScanner.kind(syntax: doc.syntax, json: !doc.isPlainText)
        foldControl?.isEnabled = folding.regions.count > 0
        syncRenderedControl()
        compareItem?.isEnabled = !doc.isPlainText
        searchField?.placeholderString = Finder.useRegex ? "Search (regex)" : "Search"
        if text {
            tree.highlight = nil
            focusContent()
        } else {
            tree.model = doc.model
            tree.reload()
            window?.makeFirstResponder(tree)
        }
        matches = []; textMatches = []; matchIndex = -1
        if !query.isEmpty { runSearch(jump: false) }
        updateErrorBar()
        updateStatus()
        if text { stream.documentChanged() }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.document != nil else { return }
            self.pinLeftEdges(); self.updateHighlighting(now: true)
        }
    }

    // MARK: Checklist and table

    /// What's up instead of the text, if anything.
    var rendered: RenderedText? { showsChecklist ? checklist : showsTable ? table : nil }

    private var canShowTable: Bool {
        doc.mode == .text && textLoaded && (doc.syntax == .csv || doc.syntax == .tsv)
            && (textView.textStorage?.length ?? 0) <= DelimitedText.maxLength
    }

    /// The table is up instead of the text.
    var showsTable: Bool { canShowTable && tableChoice != false }

    /// A cell being edited goes into the text (before saving, closing or switching views).
    func commitCell() { if showsTable { table.commit() } }

    /// Whether the text is a todo list, or markdown (which can have one in it), and not too big for it.
    private var canShowChecklist: Bool {
        doc.mode == .text && textLoaded && (doc.syntax == .todo || doc.syntax == .markdown)
            && (textView.textStorage?.length ?? 0) <= CodeHighlighter.maxLength
    }

    /// The checklist is up instead of the text.
    var showsChecklist: Bool { canShowChecklist && (checklistChoice ?? (doc.syntax == .todo)) }

    /// View › Show as Checklist, or as Table: that, or the text it's made from.
    @objc func toggleRendered(_ sender: Any?) {
        if canShowTable {
            commitCell()
            tableChoice = !showsTable
        } else if canShowChecklist {
            checklistChoice = !showsChecklist
        } else { NSSound.beep(); return }
        showMode()
        if rendered == nil { textView.scrollRangeToVisible(textView.selectedRange()) }
        else if showsTable { table.reveal(textView.selectedRange()) }
    }

    @objc private func checklistResized(_ note: Notification) {
        checklist.setFrameSize(NSSize(width: checklistScroll.contentView.bounds.width, height: checklist.frame.height))
        checklist.fit()
    }

    private func loadText() {
        let bytes = doc.displayBytes()
        checklistScroll.isHidden = true   // showMode brings it back, starting afresh
        table.reset()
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
        changes.reset()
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

    @objc func toggleSpecialCharacters(_ sender: Any?) { Settings.showSpecialCharacters.toggle() }

    @objc func applySpecialCharacters() {
        (textView.layoutManager as? FoldLayoutManager)?.showsSpecialCharacters = Settings.showSpecialCharacters
        textView.needsDisplay = true
        updateStatus()
    }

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
            if let rendered {
                textView.setSelectedRange(r)
                rendered.reveal(r)
                focusContent()
                updateStatus()
                return true
            }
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
        // A checklist stays one until it's empty, whatever its first line becomes.
        if showsChecklist, ns.length > 0 { return }
        let (json, syntax) = JSONDocument.language(of: ns.substring(to: min(ns.length, 4096)))
        guard json == doc.isPlainText || syntax != doc.syntax else { return }
        applyLanguage(json: json, syntax: syntax)
        if showsChecklist { checklist.edit(at: textView.selectedRange().location) }   // "-[] " typed: carry on in the item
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
        if showsChecklist, syntax == .markdown { checklistChoice = true }   // saved as .md: still a checklist here
        applyLanguage(json: json, syntax: syntax)
        if json { scheduleValidation() }
    }

    /// View › Plain Text: stop (or start) treating the text as JSON.
    /// For todo lists and CSV, between the checklist or table and their text.
    @objc func togglePlainText(_ sender: Any?) {
        doc.settleLanguage()
        if rendered != nil || canShowTable || (canShowChecklist && doc.syntax == .todo) { toggleRendered(sender); return }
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
        if !query.isEmpty { runSearch(jump: false) }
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

    /// What Tab inserts: the indentation the text already uses; failing that, the format's own
    /// (JSON as it's shown, YAML in two spaces), four spaces for code, and a tab for plain text.
    /// Tab-separated data always gets a tab.
    var indentation: Indentation {
        let syntax = doc.syntax
        if syntax == .tsv { return .tab }
        if let found = Indentation.detect(textView.string as NSString) { return found }
        if !doc.isPlainText { return doc.displayStyle.indent < 0 ? .tab : .spaces(max(doc.displayStyle.indent, 2)) }
        switch syntax {
        case .yaml: return .spaces(2)
        case nil, .csv, .todo, .m3u8, .webvtt, .srt, .sbv, .ass, .diff: return .tab
        default: return .spaces(4)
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

    // MARK: Saved state

    override func setDocumentEdited(_ dirtyFlag: Bool) {
        super.setDocumentEdited(dirtyFlag)
        updateSavePill()
        NotificationCenter.default.post(name: .documentEditedChanged, object: document)
    }

    /// The document was written to its file: the gutter's bars fade, the pill says "Saved".
    func documentSaved() {
        changes.reset(fade: true)
        savedDiff?.refresh(saved: (textView.string as NSString).copy() as? NSString)
        savePill.set(.saved)
        updateSavePill()
    }

    func updateSavePill(animated: Bool = true) {
        guard document != nil else { return }
        if doc.isDocumentEdited {
            savePill.set(.edited(changes: doc.mode == .text ? changes.changeCount : 0, untitled: doc.fileURL == nil), animated: animated)
        } else if savePill.state != .saved {
            savePill.set(.clean, animated: animated)
        }
    }

    private func changesUpdated() {
        guard document != nil else { return }   // a late update after the document closed
        textRuler?.needsDisplay = true
        updateDiffStat()
        savedDiff?.refresh()
        // Undone (or retyped) back to exactly what's saved: the document isn't edited any more.
        if changes.isAtBaseline, doc.isDocumentEdited, doc.mode == .text, textLoaded, doc.fileURL != nil,
           !doc.edited, doc.style == doc.originalStyle, !table.pending {
            doc.updateChangeCount(.changeCleared)
        }
        updateSavePill()
    }

    private func updateDiffStat() {
        let show = doc.mode == .text && textLoaded && doc.fileURL != nil && changes.changeCount > 0
        diffStat.set(added: changes.addedLines, removed: changes.removedLines)
        if diffStat.isHidden == show {
            diffStat.isHidden = !show
        }
    }

    /// Saved ↔ now, side by side. The saved side is read from the file, shown as BraceBox shows it
    /// (so a minified file compares pretty-printed, as it's edited).
    @objc func showUnsavedChanges(_ sender: Any?) {
        guard doc.mode == .text, textLoaded else { return }
        if let d = savedDiff { d.refresh(); d.showWindow(nil); d.go(to: 0); return }
        var saved: NSString = ""
        if let url = doc.fileURL {
            let disk = JSONDocument()
            do {
                try disk.read(from: url, ofType: doc.fileType ?? "public.plain-text")
                saved = String(decoding: disk.displayBytes(), as: UTF8.self) as NSString
            } catch {
                NSSound.beep()
                return
            }
        }
        let d = TextDiffWindowController(source: self, saved: saved)
        savedDiff = d
        d.showWindow(nil)
        DispatchQueue.main.async { d.go(to: 0) }
    }

    func savedDiffClosed(_ d: TextDiffWindowController) { if savedDiff === d { savedDiff = nil } }

    private func showSaveMenu(_ pill: NSView) {
        let menu = NSMenu()
        func add(_ title: String, _ sel: Selector, _ key: String = "", _ mods: NSEvent.ModifierFlags = .command, target: AnyObject? = nil) {
            let i = menu.addItem(withTitle: title, action: sel, keyEquivalent: key)
            i.keyEquivalentModifierMask = mods
            i.target = target
        }
        add(doc.fileURL == nil ? "Save…" : "Save", #selector(NSDocument.save(_:)), "s", target: doc)
        if doc.mode == .text, changes.changeCount > 0 {
            menu.addItem(.separator())
            if doc.fileURL != nil { add("Show Changes Side by Side", #selector(showUnsavedChanges(_:)), target: self) }
            add("Next Change", #selector(nextChange(_:)), target: self)
            add("Previous Change", #selector(previousChange(_:)), target: self)
        }
        if doc.fileURL != nil {
            menu.addItem(.separator())
            add("Revert to Saved…", #selector(NSDocument.revertToSaved(_:)), target: doc)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: pill.bounds.maxY + 4), in: pill)
    }

    @objc func nextChange(_ sender: Any?) { goToChange(forward: true) }
    @objc func previousChange(_ sender: Any?) { goToChange(forward: false) }

    private func goToChange(forward: Bool) {
        guard doc.mode == .text, textLoaded else { return }
        changes.recomputeNow()
        let here = textRuler.lineIndex(of: textView.selectedRange().location)
        guard let line = forward ? changes.next(after: here) : changes.previous(before: here) else { NSSound.beep(); return }
        _ = textRuler.lineCount   // line starts scanned to the end
        let loc = min(textRuler.lineStart(line), (textView.string as NSString).length)
        if let rendered {
            textView.setSelectedRange(NSRange(location: loc, length: 0))
            rendered.reveal(NSRange(location: loc, length: 0))
            focusContent()
            return
        }
        _ = folding.unfoldLines(touching: NSRange(location: loc, length: 0))
        textView.setSelectedRange(NSRange(location: loc, length: 0))
        textView.scrollRangeToVisible(NSRange(location: loc, length: 0))
        window?.makeFirstResponder(textView)
        textView.showFindIndicator(for: (textView.string as NSString).lineRange(for: NSRange(location: loc, length: 0)))
    }

    // MARK: Text mode

    func undoManager(for view: NSTextView) -> UndoManager? { textUndo }

    func textStorage(_ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions,
                     range editedRange: NSRange, changeInLength delta: Int) {
        if editedMask.contains(.editedCharacters) {
            textRuler?.invalidate(from: editedRange.location)
            folding.textEdited(editedRange, delta: delta)
            changes.noteEdit(editedRange, newLength: textStorage.length)
        }
    }

    func textDidChange(_ notification: Notification) {
        if doc.isNeutral { followLanguage() }
        rendered?.reload()
        textChanged = true
        doc.updateChangeCount(.changeDone)
        scheduleValidation()
        colored = IndexSet()
        if doc.syntax != nil { updateHighlighting() } else { highlightVisibleJSON() }
        if !query.isEmpty { scheduleSearch(jump: false) }
        stream.textChanged()
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        guard !statusWork else { return }
        statusWork = true
        DispatchQueue.main.async {
            self.statusWork = false
            guard self.document != nil else { return }
            self.updateStatus()
            self.stream.selectionChanged()
        }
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
        stream.decorate()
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

    /// True for a document with no text (a new one nobody has typed in).
    var isTextEmpty: Bool { textView == nil || textView.string.isEmpty }

    /// What's being searched for: the bar's find field while the bar is open, else the toolbar's.
    var query: String { barOpen ? findBar.findField.stringValue : (searchField?.stringValue ?? "") }

    func controlTextDidChange(_ note: Notification) {
        let o = note.object as AnyObject?
        if o === findBar.findField {
            searchField?.stringValue = findBar.findField.stringValue   // the toolbar field follows
            scheduleSearch(jump: true)
        } else if o === findBar.replaceField {
            lastReplaceNote = nil
            updatePreview()
        } else if o === searchField {
            scheduleSearch(jump: true)
        }
    }

    func controlTextDidBeginEditing(_ note: Notification) { barFocusChanged() }
    func controlTextDidEndEditing(_ note: Notification) { DispatchQueue.main.async { self.barFocusChanged() } }

    /// Lights up the bar field being typed in.
    private func barFocusChanged() {
        let editor = window?.firstResponder as? NSTextView
        let editing = editor?.isFieldEditor == true ? editor?.delegate as AnyObject? : nil
        findBar.findBox.isFocused = editing === findBar.findField
        findBar.replaceBox.isFocused = editing === findBar.replaceField
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        let newline = sel == #selector(NSResponder.insertNewline(_:))
        let altNewline = sel == #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:))   // ⌥Return
        let cancel = sel == #selector(NSResponder.cancelOperation(_:))
        if control === findBar.replaceField {
            if altNewline || (newline && NSEvent.modifierFlags.contains(.option)) { replaceAll(nil); return true }
            if newline { replaceOne(nil); return true }
            if cancel { hideReplace(nil); return true }
            return false
        }
        if control === findBar.findField {
            if newline || altNewline {
                if let w = searchWork, !w.isCancelled { w.cancel(); runSearch(jump: true) }
                else if NSEvent.modifierFlags.contains(.shift) { findPrevious(nil) } else { findNext(nil) }
                return true
            }
            if cancel { hideReplace(nil); return true }
            return false
        }
        guard control === searchField else { return false }
        if newline {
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
        if cancel && (searchField?.stringValue.isEmpty ?? true) {
            focusContent()
            return true
        }
        return false
    }

    private func focusContent() {
        if let rendered { rendered.focus(); return }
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
        finder = Finder(query)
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
            if let rendered {
                rendered.reveal(r)
            } else {
                textView.scrollRangeToVisible(r)
                textView.showFindIndicator(for: r)
            }
        }
        updateStatus()
    }

    private var matchCount: Int { doc.mode == .tree ? matches.count : textMatches.count }

    /// What the search field shows at its end: "3 of 12", "0", or nothing with no query.
    var searchCountText: String {
        let q = query
        guard !q.isEmpty else { return "" }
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
        if barOpen {   // the bar's field is the search field while it's open
            window?.makeFirstResponder(findBar.findField)
            findBar.findField.selectText(nil)
            return
        }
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
        if barOpen { hideReplace(nil); return }
        if let f = searchField, !f.stringValue.isEmpty {
            f.stringValue = ""
            runSearch(jump: false)
        }
    }

    // MARK: Search options and replace

    private func optionsChanged() {
        syncOptions()
        for case let wc as DocWindowController in NSDocumentController.shared.documents.flatMap(\.windowControllers) where wc !== self {
            wc.syncOptions()
        }
    }

    fileprivate func syncOptions() {
        syncChips()
        if !query.isEmpty { runSearch(jump: false) } else { updatePreview() }
    }

    private func syncChips() {
        findBar.caseToggle.isOn = Finder.matchCase
        findBar.wordToggle.isOn = Finder.wholeWord
        findBar.regexToggle.isOn = Finder.useRegex
        findBar.preserveToggle.isOn = Finder.preserveCase
        findBar.findBox.field.placeholderAttributedString = NSAttributedString(
            string: Finder.useRegex ? "Find (regular expression)" : Finder.wholeWord ? "Find whole words" : "Find",
            attributes: [.foregroundColor: RowRenderer.shared.theme.dim, .font: findBar.findField.font ?? NSFont.systemFont(ofSize: 13)])
        searchField?.placeholderString = Finder.useRegex ? "Search (regex)" : "Search"
    }

    @objc func toggleRegex(_ sender: Any?) {
        Finder.useRegex.toggle()
        optionsChanged()
    }

    @objc func toggleMatchCase(_ sender: Any?) {
        Finder.matchCase.toggle()
        optionsChanged()
    }

    @objc func toggleWholeWord(_ sender: Any?) {
        Finder.wholeWord.toggle()
        optionsChanged()
    }

    @objc func togglePreserveCase(_ sender: Any?) {
        Finder.preserveCase.toggle()
        optionsChanged()
    }

    /// The selection, if it's something worth searching for (one line, not too long).
    private var selectionQuery: String? { selectionQuery(keepingCurrentMatch: false) }

    private func selectionQuery(keepingCurrentMatch: Bool) -> String? {
        guard doc.mode == .text, textLoaded else { return nil }
        let r = textView.selectedRange()
        guard r.length > 0 && r.length <= 400 else { return nil }
        // The selection is just the match you're on: keep the search as it is (it may be a pattern).
        if keepingCurrentMatch && !query.isEmpty && finder.text == query && textMatches.contains(r) { return nil }
        let s = (textView.string as NSString).substring(with: r)
        guard !s.contains("\n") else { return nil }
        return Finder.useRegex ? NSRegularExpression.escapedPattern(for: s) : s
    }

    /// Search for the selected text (⌘E).
    @objc func useSelectionForFind(_ sender: Any?) {
        guard let q = selectionQuery else { NSSound.beep(); return }
        if barOpen { findBar.findField.stringValue = q }
        searchField?.stringValue = q
        runSearch(jump: false)
        if let i = textMatches.firstIndex(where: { $0.location == textView.selectedRange().location }) {
            matchIndex = i
            updateStatus()
        }
    }

    /// Opens Find & Replace (⇧⌘F). A selection becomes the search; with something to search for
    /// the cursor goes to Replace, otherwise to Find. Pressed again, it goes back to Find.
    @objc func showReplace(_ sender: Any?) {
        let wasOpen = barOpen
        let seed = selectionQuery(keepingCurrentMatch: true)
        if !wasOpen {
            findBar.findField.stringValue = searchField?.stringValue ?? ""
            if let item = searchItem, item.searchField.currentEditor() != nil { item.endSearchInteraction() }
            if #available(macOS 15.0, *) { searchItem?.isHidden = true }
            findBar.alphaValue = 0
            findBar.isHidden = false
            editorArea.needsLayout = true
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.16
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                findBar.animator().alphaValue = 1
            }
        }
        syncChips()
        if let seed, seed != findBar.findField.stringValue {
            findBar.findField.stringValue = seed
            searchField?.stringValue = seed
            searchWork?.cancel()
            runSearch(jump: false)
            if let i = textMatches.firstIndex(where: { $0.location == textView.selectedRange().location }) { matchIndex = i }
        } else if !query.isEmpty {
            runSearch(jump: false)
        }
        updateStatus()
        let inFind = (window?.firstResponder as? NSTextView)?.delegate === findBar.findField
        if query.isEmpty || (wasOpen && !inFind && seed == nil) {
            window?.makeFirstResponder(findBar.findField)
            findBar.findField.selectText(nil)
        } else {
            window?.makeFirstResponder(findBar.replaceField)
            findBar.replaceField.selectText(nil)
        }
        barFocusChanged()
    }

    @objc func hideReplace(_ sender: Any?) {
        guard barOpen else { return }
        searchField?.stringValue = findBar.findField.stringValue
        findBar.isHidden = true
        if #available(macOS 15.0, *) { searchItem?.isHidden = false }
        editorArea.needsLayout = true
        focusContent()
        updateStatus()
    }

    private var canReplace: Bool {
        guard finder.re != nil, matchCount > 0 else { return false }
        return doc.mode == .text ? textView.isEditable : doc.model.isValid
    }

    /// The bar's "foo → bar" for the current match.
    private func updatePreview() {
        guard barOpen else { return }
        guard doc.mode == .text, matchIndex >= 0, matchIndex < textMatches.count, let re = finder.re else {
            findBar.setPreview(match: nil, becomes: nil)
            return
        }
        let s = textView.string, r = textMatches[matchIndex]
        guard NSMaxRange(r) <= (s as NSString).length, let m = re.firstMatch(in: s, range: r) else {
            findBar.setPreview(match: nil, becomes: nil)
            return
        }
        findBar.setPreview(match: (s as NSString).substring(with: m.range),
                           becomes: finder.replacement(for: m, in: s, with: replaceField.stringValue))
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
                new = finder.replacement(for: m, in: s, with: r)
            } else {
                new = r
            }
            if textView.shouldChangeText(in: range, replacementString: new) {
                textView.replaceCharacters(in: range, with: new)
                textView.didChangeText()
                textUndo.setActionName("Replace")
            }
            searchWork?.cancel()
            runSearch(jump: false)
            let after = range.location + (new as NSString).length
            textView.setSelectedRange(NSRange(location: after, length: 0))
            if let next = textMatches.firstIndex(where: { $0.location >= after }) ?? (textMatches.isEmpty ? nil : 0) {
                matchIndex = next
                goToMatch()
            }
            if textMatches.isEmpty { findBar.flash("All replaced") }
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
            let s = textView.string
            guard let (out, count) = finder.replacingAll(in: s, with: r) else { return }
            let full = NSRange(location: 0, length: (s as NSString).length)
            let keep = textView.selectedRange().location
            let scroll = textScroll.contentView.bounds.origin
            if textView.shouldChangeText(in: full, replacementString: out) {
                textView.replaceCharacters(in: full, with: out)
                textView.didChangeText()
                textUndo.setActionName("Replace All")
            }
            // Stay where you were rather than jumping to the end of the new text.
            textView.setSelectedRange(NSRange(location: min(keep, (out as NSString).length), length: 0))
            textScroll.contentView.scroll(to: scroll)
            textScroll.reflectScrolledClipView(textScroll.contentView)
            runSearch(jump: false)
            let note = "Replaced \(count.formatted()) \(count == 1 ? "match" : "matches")"
            lastReplaceNote = note
            findBar.flash(note)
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
        } else if let rendered {
            left = rendered.summary
        } else if textLoaded {
            let sel = textView.selectedRange()
            let li = textRuler.lineIndex(of: sel.location)
            let col = sel.location - textRuler.lineStart(li) + 1
            left = "Line \((li + 1).formatted()), Column \(col)" + (sel.length > 0 ? "   ·   \(sel.length.formatted()) selected" : "")
            // With special characters shown, name the one at the cursor (or the one selected).
            if Settings.showSpecialCharacters, sel.length <= 2 {
                let ns = textView.string as NSString
                if sel.location < ns.length, SpecialCharacters.isSpecial(ns.character(at: sel.location), at: sel.location, in: ns),
                   sel.length == 0 || ns.rangeOfComposedCharacterSequence(at: sel.location) == sel,
                   let name = SpecialCharacters.describe(at: sel.location, in: ns) {
                    left += "   ·   " + name
                }
            }
        }
        if let note = lastReplaceNote {
            right = note
        } else if case let q = query, !q.isEmpty {
            let c = matchCount
            if let e = finder.error, finder.text == q {
                right = e
            } else {
                right = c == 0 ? "No matches" : "\((max(matchIndex, 0) + 1).formatted()) of \(c.formatted())\(doc.mode == .text && c >= 100_000 ? "+" : "")"
            }
        } else if doc.isPlainText {
            right = doc.syntax?.label ?? (doc.isNeutral ? "" : "Plain Text")
            if let e = doc.fileEncoding { right = e.label + "   ·   " + right }
        } else if doc.mode == .text {
            right = textValid == true ? "Valid JSON   ·   saves \(doc.style.indent == 0 ? "minified" : "with " + doc.style.label)"
                : textValid == false ? "Not valid JSON" : ""
        } else if m.isValid {
            let size = ByteCountFormatter.string(fromByteCount: Int64(m.sourceCount), countStyle: .file)
            right = "\(size)   ·   \(m.totalLines.formatted()) lines   ·   saves with \(doc.style.label)"
            if doc.loadSeconds > 0.05 { right += String(format: "   ·   opened in %.2f s", doc.loadSeconds) }
        }
        if doc.mode == .text, textLoaded {
            if let lens = stream.lens() { left += "   ·   " + lens }
            if let n = stream.statusNote { right = n }
            else if stream.following { right = "● Following live" + (right.isEmpty ? "" : "   ·   " + right) }
            else if query.isEmpty, let r = stream.report, !r.problems.isEmpty {
                let e = r.problems.filter { $0.severity == .error }.count, w = r.problems.filter { $0.severity == .warning }.count
                var parts: [String] = []
                if e > 0 { parts.append("\(e) error\(e == 1 ? "" : "s")") }
                if w > 0 { parts.append("\(w) warning\(w == 1 ? "" : "s")") }
                if !parts.isEmpty { right = parts.joined(separator: ", ") + "   ·   " + right }
            }
        }
        pathLabel.stringValue = left
        pathLabel.toolTip = left.count > 60 ? left : nil
        infoLabel.stringValue = right
        (searchField as? CountingSearchField)?.countText = searchCountText
        updateFindUI()
    }

    /// The bar's count and preview, the buttons' states, and the match highlights in the text.
    private func updateFindUI() {
        let q = query
        let tv = textView as? DropTextView
        if doc.mode == .text, !q.isEmpty, finder.text == q, finder.re != nil {
            let current = matchIndex >= 0 && matchIndex < textMatches.count ? textMatches[matchIndex] : nil
            tv?.setFindMatches(textMatches, current: current)
            rendered?.setFindMatches(textMatches, current: current)
        } else {
            tv?.setFindMatches([], current: nil)
            checklist.setFindMatches([], current: nil)
            table.setFindMatches([], current: nil)
        }
        guard barOpen else { return }
        if q.isEmpty {
            findBar.setCount("", problem: false)
        } else if let e = finder.error, finder.text == q {
            findBar.setCount(e, problem: true)
        } else if matchCount == 0 {
            findBar.setCount(searchWork == nil ? "No results" : "", problem: searchWork == nil)
        } else {
            findBar.setCount(searchCountText, problem: false)
        }
        let has = matchCount > 0
        findBar.previous.isEnabled = has
        findBar.next.isEnabled = has
        findBar.replaceOne.isEnabled = canReplace
        findBar.replaceAll.isEnabled = canReplace
        updatePreview()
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
        findBar.apply(t)
        syncChips()
        for sv in [treeScroll, textScroll, checklistScroll] {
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
        checklist.applyTheme()
        table.applyTheme()
        stream.inspector.applyTheme()
        updateHighlighting(now: true)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        wake()   // before it's first drawn
        tree.needsDisplay = true
        checklist.needsDisplay = true
        (textView as? DropTextView)?.focusChanged()
        if let url = doc.fileURL, let st = FileSidebar.handoff(for: url) {
            FileSidebar.handoff = nil   // opened from a sidebar: look the same, don't scroll
            sidebar.adopt(st, current: url)
        } else {
            sidebar.refresh()
            sidebar.current = doc.fileURL
            sidebar.revealCurrent()
        }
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
        if let url = doc.fileURL, let st = FileSidebar.handoff(for: url),
           FileSidebar.contains(st.root, url) {
            sidebar.adopt(st, current: url)   // opened from a sidebar: same folder, same view
            Settings.lastFolder = sidebar.root
        } else if let url = doc.fileURL {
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

    private func isInspectorDivider(_ i: Int) -> Bool {
        let v = split.arrangedSubviews
        return i + 1 < v.count && v[i + 1] === stream.inspector
    }

    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        if isInspectorDivider(dividerIndex) {
            let left = sidebar.superview === split ? sidebar.frame.maxX : 0
            return max(left + 320, splitView.bounds.width - 760)
        }
        return 150
    }
    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        if isInspectorDivider(dividerIndex) { return splitView.bounds.width - 300 }
        let right = stream.inspectorShown ? stream.inspector.frame.width : 0
        return min(480, splitView.bounds.width - 320 - right)
    }

    /// The inspector's divider takes its grab area from the inspector's side only, so it never
    /// covers the editor's scroller on its left.
    func splitView(_ splitView: NSSplitView, effectiveRect proposedEffectiveRect: NSRect, forDrawnRect drawnRect: NSRect, ofDividerAt dividerIndex: Int) -> NSRect {
        guard isInspectorDivider(dividerIndex) else { return proposedEffectiveRect }
        return NSRect(x: drawnRect.minX, y: drawnRect.minY, width: drawnRect.width + 5, height: drawnRect.height)
    }

    // MARK: Stream Inspector

    @objc func toggleStreamInspector(_ sender: Any?) {
        setInspector(shown: !stream.inspectorShown)
        if stream.previewKind != nil { Settings.preview = stream.inspectorShown }
    }

    /// Adds the inspector to the right of the editor, or takes it away (as the sidebar).
    func setInspector(shown: Bool) {
        let ins = stream.inspector
        guard shown != (ins.superview === split) else { stream.inspectorShown = shown; return }
        stream.inspectorShown = shown
        // Adding or removing a pane resizes them all: the sidebar's width is the user's.
        let side = sidebar.superview === split ? sidebar.frame.width : nil
        defer {
            if let side, abs(sidebar.frame.width - side) > 0.5 { split.setPosition(side, ofDividerAt: 0) }
            pinLeftEdges()
        }
        if shown {
            // A preview gets half of the room there is.
            let room = split.bounds.width - (sidebar.superview === split ? sidebar.frame.width : 0)
            let want = stream.previewKind == nil ? stream.inspectorWidth : max(stream.inspectorWidth, min(760, room / 2))
            let width = min(want, max(300, room - 420))
            ins.frame = NSRect(x: split.bounds.width - width, y: 0, width: width, height: split.bounds.height)
            split.addArrangedSubview(ins)
            let n = split.arrangedSubviews.count
            split.setHoldingPriority(.defaultLow + 5, forSubviewAt: n - 1)
            split.adjustSubviews()
            if let side { split.setPosition(side, ofDividerAt: 0) }
            split.setPosition(split.bounds.width - width - split.dividerThickness, ofDividerAt: n - 2)
            stream.showReport()
        } else {
            if ins.frame.width >= 280 { stream.inspectorWidth = ins.frame.width }
            split.removeArrangedSubview(ins)
            ins.removeFromSuperview()
            split.adjustSubviews()
        }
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
    func windowWillClose(_ notification: Notification) {
        stream.close()
        stream.inspector.preview?.sleep()
        MemoryRelief.soon()
    }

    // MARK: Out of sight

    /// The window has been out of sight for a while and let the preview's web view go, with the
    /// process it runs in. It's made again when the window is back.
    private(set) var asleep = false
    private var unseenSince: Date?
    /// A tab behind another goes to sleep soon. A window that's only covered takes longer: it can
    /// come back into view without being picked first.
    static var napAfter: (hidden: TimeInterval, covered: TimeInterval) = (15, 300)
    private static var watch: Timer?

    func windowDidChangeOcclusionState(_ notification: Notification) { sightChanged() }
    func windowDidMiniaturize(_ notification: Notification) { sightChanged() }

    private func sightChanged() {
        if window?.occlusionState.contains(.visible) == true { unseenSince = nil; wake() }
        Self.watchOver()
    }

    /// Looks every few seconds at which windows can't be seen, as long as one of them is awake.
    private static func watchOver() {
        guard watch == nil else { return }
        let t = Timer(timeInterval: 5, repeats: true) { _ in
            var waiting = false
            for d in NSDocumentController.shared.documents {
                guard let wc = (d as? JSONDocument)?.controller, let w = wc.window, !wc.asleep else { continue }
                guard !w.occlusionState.contains(.visible) else { wc.unseenSince = nil; continue }
                waiting = true
                let since = wc.unseenSince ?? Date()
                wc.unseenSince = since
                let hidden = w.isMiniaturized || NSApp.isHidden || w.tabGroup.map { $0.selectedWindow !== w } == true
                if -since.timeIntervalSinceNow >= (hidden ? napAfter.hidden : napAfter.covered) { wc.sleep() }
            }
            if !waiting { watch?.invalidate(); watch = nil }
        }
        t.tolerance = 2
        RunLoop.main.add(t, forMode: .common)
        watch = t
    }

    func sleep() {
        guard let w = window, document != nil, !asleep, !w.occlusionState.contains(.visible) else { return }
        guard !stream.inspector.isPlaying, !stream.following, w.attachedSheet == nil else { return }
        asleep = true
        stream.inspector.preview?.sleep()
        MemoryRelief.soon()
    }

    func wake() {
        guard asleep else { return }
        asleep = false
        unseenSince = nil
        if stream.inspectorShown { stream.showReport() }
    }

    @objc func reloadRemote(_ sender: Any?) { stream.reload() }
    @objc func toggleFollowLive(_ sender: Any?) { stream.toggleFollow() }
    @objc func playStreamDocument(_ sender: Any?) { stream.playDocument() }
    @objc func inspectSegmentAtCursor(_ sender: Any?) { stream.inspectSegmentAtCursor() }
    @objc func checkRenditionAlignment(_ sender: Any?) { stream.checkAlignment() }

    @objc func openLinkAtCursor(_ sender: Any?) {
        guard textLoaded, stream.clickLink(at: textView.selectedRange().location) else { NSSound.beep(); return }
    }

    func windowDidResignKey(_ notification: Notification) {
        sightChanged()
        tree.needsDisplay = true
        (textView as? DropTextView)?.focusChanged()
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(toggleWrapLines(_:)):
            item.state = Settings.wrapLines ? .on : .off
            return true
        case #selector(showUnsavedChanges(_:)):
            return doc.mode == .text && textLoaded && doc.fileURL != nil && changes.changeCount > 0
        case #selector(nextChange(_:)), #selector(previousChange(_:)):
            return doc.mode == .text && textLoaded && changes.changeCount > 0
        case #selector(toggleSpecialCharacters(_:)):
            item.state = Settings.showSpecialCharacters ? .on : .off
            return true
        case #selector(goToLine(_:)):
            return doc.mode == .text ? textLoaded : doc.model.isValid
        case #selector(togglePlainText(_:)):
            item.state = doc.isPlainText && rendered == nil ? .on : .off
            return true
        case #selector(toggleRendered(_:)):
            item.title = canShowTable ? "Show as Table" : "Show as Checklist"
            item.state = rendered != nil ? .on : .off
            return canShowTable || canShowChecklist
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
            return !query.isEmpty
        case #selector(useSelectionForFind(_:)):
            return selectionQuery != nil
        case #selector(toggleWholeWord(_:)):
            item.state = Finder.wholeWord ? .on : .off
            return true
        case #selector(togglePreserveCase(_:)):
            item.state = Finder.preserveCase ? .on : .off
            return true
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
            return barOpen && canReplace
        case #selector(showError(_:)):
            return currentError != nil
        case #selector(toggleStreamInspector(_:)):
            item.title = (stream.inspectorShown ? "Hide " : "Show ") + (stream.previewKind != nil ? "Preview" : "Stream Inspector")
            return true
        default:
            return validateStreamTool(item) ?? stream.validate(item)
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

/// A scroll view whose overlay scrollers come back, and stay, while the pointer is near the right
/// (or bottom) edge. macOS fades overlay scrollers about a second after scrolling stops; in a long
/// document that's often before the pointer gets there to grab one.
final class EdgeRevealScrollView: NSScrollView {
    /// How close to the edge (in points) counts as reaching for the scroller.
    static let reach: CGFloat = 28
    private lazy var watcher = EdgeWatcher(owner: self)
    private var area: NSTrackingArea?

    private final class EdgeWatcher: NSResponder {
        unowned let owner: EdgeRevealScrollView
        private var last: TimeInterval = 0
        init(owner: EdgeRevealScrollView) { self.owner = owner; super.init() }
        required init?(coder: NSCoder) { fatalError() }
        override func mouseEntered(with event: NSEvent) { check(event) }
        override func mouseMoved(with event: NSEvent) { check(event) }
        private func check(_ event: NSEvent) {
            guard owner.scrollerStyle == .overlay, NSEvent.pressedMouseButtons == 0 else { return }
            let p = owner.convert(event.locationInWindow, from: nil)
            let b = owner.bounds
            let nearRight = owner.hasVerticalScroller && p.x >= b.maxX - EdgeRevealScrollView.reach
            let nearBottom = owner.hasHorizontalScroller && (owner.isFlipped ? p.y >= b.maxY - EdgeRevealScrollView.reach : p.y <= b.minY + EdgeRevealScrollView.reach)
            guard nearRight || nearBottom else { return }
            // Re-flash at most a few times a second: each flash restarts the fade timer.
            let now = ProcessInfo.processInfo.systemUptime
            guard now - last > 0.25 else { return }
            last = now
            owner.flashScrollers()
        }
    }

    /// With overlay scrollers AppKit shows only the scroller of the axis that's moving, so a scroll
    /// that drifts sideways brings up the horizontal one and fades the vertical one. Show both
    /// whenever the view scrolls, so the vertical one is there to grab.
    private var lastFlash: TimeInterval = 0
    override func reflectScrolledClipView(_ cView: NSClipView) {
        super.reflectScrolledClipView(cView)
        guard scrollerStyle == .overlay, hasVerticalScroller, hasHorizontalScroller, window != nil,
              let doc = documentView, doc.frame.height > cView.bounds.height else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastFlash > 0.2 else { return }
        lastFlash = now
        flashScrollers()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let a = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
                               owner: watcher, userInfo: nil)
        addTrackingArea(a)
        area = a
    }
}

/// A plain view filled with a (dynamic) color.
/// A split view whose thin divider takes the theme's colour.
final class ThemedSplitView: NSSplitView {
    var color: NSColor?
    override var dividerColor: NSColor { color ?? super.dividerColor }
}

/// A flat colour. It's the layer's own background, not a picture of one: that would cost as much
/// memory as the window has pixels, several times per window.
final class TintView: NSView {
    var color: NSColor { didSet { needsDisplay = true } }
    /// Set for pictures made offscreen, which leave out what only a layer shows.
    static var drawn = false
    /// A colour on the layer costs nothing; drawing it would take a bitmap of the view's size.
    override var wantsUpdateLayer: Bool { !Self.drawn }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance { layer?.backgroundColor = color.cgColor }
    }
    init(color: NSColor) {
        self.color = color
        super.init(frame: .zero)
        clipsToBounds = true
    }
    required init?(coder: NSCoder) { fatalError() }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    override func draw(_ dirtyRect: NSRect) {   // printing and offscreen pictures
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
    weak var table: TableView?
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
        table?.topInset = top - Self.margin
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

/// Gives memory that's free inside the app back to the system. After a lot has been let go, much of
/// it is in pages the allocator would otherwise keep for later.
enum MemoryRelief {
    private static var work: DispatchWorkItem?
    static func soon() {
        work?.cancel()
        let w = DispatchWorkItem { DispatchQueue.global(qos: .utility).async { malloc_zone_pressure_relief(nil, 0) } }
        work = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: w)
    }
}
