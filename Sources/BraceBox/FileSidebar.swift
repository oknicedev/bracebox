import AppKit
import UniformTypeIdentifiers

/// A folder, or a file BraceBox can open (JSON or text), in the sidebar. Folder contents load the
/// first time they're expanded. Other files are left out, except `keep` (the open document).
final class FileNode {
    let url: URL
    let isDir: Bool
    let keep: URL?
    var children: [FileNode]?

    init(url: URL, isDir: Bool, keep: URL? = nil) {
        self.url = url
        self.isDir = isDir
        self.keep = keep
    }

    var name: String { url.lastPathComponent }

    /// Extensions of formats that are JSON (or JSON per line).
    static let jsonExtensions: Set<String> = [
        "json", "jsonc", "json5", "jsonl", "ndjson", "jsonld", "geojson", "topojson", "har", "webmanifest",
        "ipynb", "gltf", "arb", "avsc", "tsbuildinfo", "code-workspace", "sublime-project", "sublime-settings",
        "mcmeta",
    ]
    /// Files named without a JSON extension that hold JSON anyway.
    static let jsonNames: Set<String> = ["composer.lock", "pipfile.lock", "flake.lock", "deno.lock", "bun.lock"]
    /// Source maps are JSON; other ".map" files usually aren't.
    static let sourceMapSuffixes = [".js.map", ".mjs.map", ".cjs.map", ".css.map", ".ts.map"]

    /// Binary formats: never listed, never sniffed.
    static let binaryExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "heic", "heif", "webp", "tif", "tiff", "bmp", "ico", "icns", "psd", "sketch", "fig",
        "pdf", "rtf", "rtfd", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "pages", "numbers", "key", "epub",
        "zip", "gz", "tgz", "bz2", "xz", "7z", "rar", "dmg", "pkg", "iso", "jar", "war", "class", "pyc",
        "mp3", "m4a", "aac", "wav", "aif", "aiff", "flac", "ogg", "mp4", "m4v", "mov", "avi", "mkv", "webm",
        "woff", "woff2", "ttf", "otf", "a", "o", "dylib", "so", "exe", "dll", "bin", "sqlite", "db", "realm", "wasm",
    ]

    /// Files BraceBox can open as JSON or as plain text: JSON and text formats by extension; files
    /// with no (or an unknown) extension if their first kilobyte looks like text (no NUL bytes).
    static func isCompatible(_ url: URL) -> Bool {
        if looksLikeJSON(url) { return true }
        let ext = url.pathExtension.lowercased()
        if JSONDocument.plainTextExtensions.contains(ext) { return true }
        if binaryExtensions.contains(ext) { return false }
        guard let h = FileHandle(forReadingAtPath: url.path) else { return false }
        defer { try? h.close() }
        let head = (try? h.read(upToCount: 1024)) ?? Data()
        return !head.contains(0)
    }

    static func looksLikeJSON(_ url: URL) -> Bool {
        let name = url.lastPathComponent.lowercased()
        return jsonExtensions.contains(url.pathExtension.lowercased()) || jsonNames.contains(name)
            || sourceMapSuffixes.contains { name.hasSuffix($0) }
    }

    func loadChildren() -> [FileNode] {
        if let children { return children }
        let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey]
        let urls = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: keys,
                                                                 options: [.skipsHiddenFiles])) ?? []
        var nodes: [FileNode] = []
        nodes.reserveCapacity(min(urls.count, 10_000))
        let keepPath = keep?.standardizedFileURL.path
        for u in urls.prefix(20_000) {
            let v = try? u.resourceValues(forKeys: Set(keys))
            let dir = (v?.isDirectory ?? false) && !(v?.isPackage ?? false)
            guard dir || FileNode.isCompatible(u) || u.standardizedFileURL.path == keepPath else { continue }
            nodes.append(FileNode(url: u, isDir: dir, keep: keep))
        }
        nodes.sort { a, b in
            if a.isDir != b.isDir { return a.isDir }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
        children = nodes
        return nodes
    }
}

/// The folder of the current file, as a browsable tree. Clicking a file opens it (in a tab when
/// tabs are on); a document that's already open is brought forward instead.
final class FileSidebar: NSView, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate, NSTextFieldDelegate {
    /// The file to highlight (the window's document).
    var current: URL? {
        didSet {
            guard current != oldValue else { return }
            // A non-JSON file that's open still shows, so rebuild with it kept.
            if root != nil, let c = current, !FileNode.isCompatible(c) || (oldValue.map { !FileNode.isCompatible($0) } ?? false) {
                refresh()
            }
            revealCurrent()
        }
    }
    var onCompare: ((URL) -> Void)?
    private(set) var root: URL?

    /// How the list looks: its folder, what's expanded and where it's scrolled to.
    struct ViewState {
        let root: URL
        let expanded: Set<URL>
        let origin: NSPoint
    }

    var viewState: ViewState? {
        root.map { ViewState(root: $0, expanded: expandedURLs(), origin: scroll.contentView.bounds.origin) }
    }

    /// A file the sidebar just opened, with how the sidebar looked when it was clicked: the window
    /// (or tab) that shows the file takes on the same view, so the list doesn't move.
    static var handoff: (url: URL, state: ViewState)?

    /// The handoff for `url`, if the sidebar just opened it.
    static func handoff(for url: URL?) -> ViewState? {
        guard let url, let h = handoff, samePath(h.url, url) else { return nil }
        return h.state
    }

    /// Whether two file URLs name the same file (`/var/…` and `/private/var/…` do).
    static func samePath(_ a: URL, _ b: URL) -> Bool {
        a.standardizedFileURL.resolvingSymlinksInPath().path == b.standardizedFileURL.resolvingSymlinksInPath().path
    }

    /// Whether `file` is inside `folder` (symlinks resolved).
    static func contains(_ folder: URL, _ file: URL) -> Bool {
        let f = folder.standardizedFileURL.resolvingSymlinksInPath().path
        return file.standardizedFileURL.resolvingSymlinksInPath().path.hasPrefix(f == "/" ? "/" : f + "/")
    }

    /// While set, selecting the current file doesn't scroll the list.
    private var holdScroll = false

    /// Shows `state` with `file` selected, without scrolling to it.
    func adopt(_ state: ViewState, current file: URL) {
        holdScroll = true
        defer { holdScroll = false }
        if state.root.standardizedFileURL != root { setRoot(state.root) }
        expand(top, state.expanded)
        current = file
        revealCurrent()
        restore(state.origin)
        // Again once the window has laid out the list (a new window has no size yet).
        DispatchQueue.main.async { [weak self] in self?.restore(state.origin) }
    }

    private func restore(_ origin: NSPoint) {
        let clip = scroll.contentView
        outline.tile()   // size the list for its rows first (a new window hasn't yet)
        clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: origin, size: clip.bounds.size)).origin)
        scroll.reflectScrolledClipView(clip)
    }
    /// Called after the folder shown changes.
    var onRootChange: (() -> Void)?

    let outline = SidebarOutline()
    private let scroll = NSScrollView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let upButton = NSButton()
    private let emptyBox = NSStackView()
    private let noneLabel = NSTextField(labelWithString: "Nothing BraceBox can open here")
    private var top = FileNode(url: URL(fileURLWithPath: "/"), isDir: true)
    private var watcher: DispatchSourceFileSystemObject?
    private var reloadPending = false
    private static var iconCache: [String: NSImage] = [:]

    override init(frame: NSRect) {
        super.init(frame: frame)
        build()
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { watcher?.cancel() }

    /// The sidebar's background: the theme's document colour (see-through themes: nothing, so the
    /// window's tint shows, as behind the document).
    private let bg = TintView(color: .clear)

    func applyTheme(_ t: Theme) {
        bg.color = t.canvas
    }
    var backgroundTint: NSColor { bg.color }

    /// Open files with unsaved changes get an amber dot after their name.
    @objc private func editedStatesChanged(_ note: Notification) {
        outline.enumerateAvailableRowViews { row, r in
            guard let n = outline.item(atRow: r) as? FileNode,
                  let cell = row.view(atColumn: 0) as? FileCell else { return }
            cell.setUnsaved(Self.hasUnsavedDocument(n.url), animated: true)
        }
    }

    static func hasUnsavedDocument(_ url: URL) -> Bool {
        NSDocumentController.shared.documents.contains { d in
            d.isDocumentEdited && d.fileURL.map { samePath($0, url) } == true
        }
    }

    private func build() {
        NotificationCenter.default.addObserver(self, selector: #selector(editedStatesChanged(_:)), name: .documentEditedChanged, object: nil)
        bg.translatesAutoresizingMaskIntoConstraints = false
        addSubview(bg)

        titleLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
        titleLabel.textColor = .secondaryLabelColor
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        upButton.image = symbol("arrow.up", "Enclosing Folder")
        upButton.isBordered = false
        upButton.bezelStyle = .accessoryBarAction
        upButton.toolTip = "Show the enclosing folder"
        upButton.target = self
        upButton.action = #selector(goUp(_:))
        let chooseButton = NSButton(image: symbol("folder", "Choose Folder"), target: self, action: #selector(chooseFolder(_:)))
        chooseButton.isBordered = false
        chooseButton.bezelStyle = .accessoryBarAction
        chooseButton.toolTip = "Choose a folder to browse…"
        let header = NSStackView(views: [titleLabel, NSView(), upButton, chooseButton])
        header.spacing = 2
        header.edgeInsets = NSEdgeInsets(top: 6, left: 14, bottom: 4, right: 8)
        header.translatesAutoresizingMaskIntoConstraints = false
        addSubview(header)

        let col = NSTableColumn(identifier: .init("name"))
        col.resizingMask = .autoresizingMask
        outline.addTableColumn(col)
        outline.outlineTableColumn = col
        outline.headerView = nil
        outline.style = .sourceList
        outline.rowSizeStyle = .custom
        outline.rowHeight = 22
        outline.indentationPerLevel = 12
        outline.autoresizesOutlineColumn = false
        outline.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        outline.backgroundColor = .clear
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.action = #selector(clicked(_:))
        outline.onOpen = { [weak self] in self?.openSelected() }
        let menu = NSMenu()
        menu.delegate = self
        outline.menu = menu
        scroll.documentView = outline
        scroll.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 6, right: 0)
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)

        let note = NSTextField(wrappingLabelWithString: "Save this file to browse its folder here.")
        note.textColor = .secondaryLabelColor
        note.alignment = .center
        note.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        let choose = NSButton(title: "Choose Folder…", target: self, action: #selector(chooseFolder(_:)))
        choose.controlSize = .small
        emptyBox.orientation = .vertical
        emptyBox.spacing = 8
        emptyBox.addArrangedSubview(note)
        emptyBox.addArrangedSubview(choose)
        emptyBox.translatesAutoresizingMaskIntoConstraints = false
        addSubview(emptyBox)
        noneLabel.textColor = .tertiaryLabelColor
        noneLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        noneLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(noneLabel)

        NSLayoutConstraint.activate([
            bg.leadingAnchor.constraint(equalTo: leadingAnchor), bg.trailingAnchor.constraint(equalTo: trailingAnchor),
            bg.topAnchor.constraint(equalTo: topAnchor), bg.bottomAnchor.constraint(equalTo: bottomAnchor),
            header.leadingAnchor.constraint(equalTo: leadingAnchor), header.trailingAnchor.constraint(equalTo: trailingAnchor),
            header.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor),   // below the (transparent) toolbar
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor), scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: header.bottomAnchor), scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            emptyBox.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            emptyBox.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            emptyBox.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -20),
            noneLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            noneLabel.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 24),
        ])
        setRoot(nil)
    }

    // MARK: Root

    func setRoot(_ url: URL?) {
        let url = url?.standardizedFileURL
        if url == root, url != nil { return }
        root = url
        titleLabel.stringValue = url.map { FileManager.default.displayName(atPath: $0.path) } ?? "No Folder"
        titleLabel.toolTip = url?.path
        upButton.isEnabled = url.map { $0.path != "/" } ?? false
        scroll.isHidden = url == nil
        emptyBox.isHidden = url != nil
        watch(url)
        top = FileNode(url: url ?? URL(fileURLWithPath: "/"), isDir: true, keep: current)
        if url != nil { _ = top.loadChildren() } else { top.children = [] }
        outline.reloadData()
        updateNone()
        revealCurrent()
        onRootChange?()
    }

    private func updateNone() { noneLabel.isHidden = root == nil || !(top.children ?? []).isEmpty }

    /// Re-reads the folders on screen, keeping what's expanded and selected.
    func refresh() {
        guard root != nil, renaming == nil else { return }   // don't pull the cell out from under an edit
        let expanded = expandedURLs()
        let selected = (outline.item(atRow: outline.selectedRow) as? FileNode)?.url
        let origin = scroll.contentView.bounds.origin
        top = FileNode(url: top.url, isDir: true, keep: current)
        _ = top.loadChildren()
        outline.reloadData()
        updateNone()
        expand(top, expanded)
        if let selected, let n = node(for: selected) {
            outline.selectRowIndexes([outline.row(forItem: n)], byExtendingSelection: false)
        }
        restore(origin)   // exactly where it was, not snapped to a row
    }

    private func expandedURLs() -> Set<URL> {
        var s = Set<URL>()
        for r in 0..<outline.numberOfRows {
            if let n = outline.item(atRow: r) as? FileNode, n.isDir, outline.isItemExpanded(n) { s.insert(n.url) }
        }
        return s
    }

    private func expand(_ parent: FileNode, _ urls: Set<URL>) {
        for c in parent.children ?? [] where c.isDir && urls.contains(c.url) {
            outline.expandItem(c)
            expand(c, urls)
        }
    }

    private func node(for url: URL) -> FileNode? {
        var level = top.children ?? []
        let target = url.standardizedFileURL.pathComponents
        while true {
            guard let n = level.first(where: { target.starts(with: $0.url.standardizedFileURL.pathComponents) }) else { return nil }
            if n.url.standardizedFileURL.pathComponents == target { return n }
            guard n.isDir else { return nil }
            level = n.loadChildren()
        }
    }

    /// Expands down to the current file and selects it.
    func revealCurrent() {
        guard let current, root != nil, let n = node(for: current) else {
            outline.deselectAll(nil)
            return
        }
        var chain: [FileNode] = []
        var level = top.children ?? []
        let target = current.standardizedFileURL.pathComponents
        while let p = level.first(where: { target.starts(with: $0.url.standardizedFileURL.pathComponents) }), p !== n {
            chain.append(p)
            level = p.loadChildren()
        }
        for p in chain { outline.expandItem(p) }
        let row = outline.row(forItem: n)
        guard row >= 0 else { return }
        outline.selectRowIndexes([row], byExtendingSelection: false)
        if !holdScroll { outline.scrollRowToVisible(row) }
    }

    private func watch(_ url: URL?) {
        watcher?.cancel()
        watcher = nil
        guard let url else { return }
        let fd = open(url.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete, .extend], queue: .main)
        src.setEventHandler { [weak self] in
            guard let self, !self.reloadPending else { return }
            self.reloadPending = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                self.reloadPending = false
                self.refresh()
            }
        }
        src.setCancelHandler { close(fd) }
        src.resume()
        watcher = src
    }

    // MARK: Actions

    @objc private func goUp(_ sender: Any?) {
        guard let root, root.path != "/" else { return }
        setRoot(root.deletingLastPathComponent())
    }

    @objc private func chooseFolder(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.directoryURL = root
        panel.prompt = "Browse"
        panel.message = "Choose a folder to show in the sidebar."
        let done: (NSApplication.ModalResponse) -> Void = { [weak self] r in
            if r == .OK, let u = panel.url { self?.setRoot(u) }
        }
        if let w = window { panel.beginSheetModal(for: w, completionHandler: done) } else { done(panel.runModal()) }
    }

    @objc private func clicked(_ sender: Any?) {
        let row = outline.clickedRow
        guard row >= 0, let n = outline.item(atRow: row) as? FileNode else { return }
        if n.isDir {
            outline.isItemExpanded(n) ? outline.collapseItem(n) : outline.expandItem(n)
        } else {
            openFile(n.url)
        }
    }

    private func openSelected() {
        guard let n = outline.item(atRow: outline.selectedRow) as? FileNode else { return }
        if n.isDir {
            outline.isItemExpanded(n) ? outline.collapseItem(n) : outline.expandItem(n)
        } else {
            openFile(n.url)
        }
    }

    /// The last file the sidebar asked to open (for tests).
    private(set) var lastOpenRequest: URL?

    private func openFile(_ url: URL) {
        if url.standardizedFileURL == current?.standardizedFileURL { return }
        lastOpenRequest = url
        if let st = viewState { Self.handoff = (url, st) }
        FileDrop.open(url)
    }

    // MARK: Context menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let row = outline.clickedRow
        guard row >= 0, let n = outline.item(atRow: row) as? FileNode else { return }
        func add(_ title: String, _ action: @escaping () -> Void) {
            let item = NSMenuItem(title: title, action: #selector(MenuAction.run(_:)), keyEquivalent: "")
            let box = MenuAction(action)
            item.target = box
            item.representedObject = box
            menu.addItem(item)
        }
        if n.isDir {
            add("Show This Folder") { [weak self] in self?.setRoot(n.url) }
        } else {
            add("Open") { [weak self] in self?.openFile(n.url) }
            if let onCompare, n.url.standardizedFileURL != current?.standardizedFileURL {
                add("Compare with Current File") { onCompare(n.url) }
            }
        }
        add(n.isDir ? "Rename Folder…" : "Rename…") { [weak self] in self?.beginRename(n) }
        menu.addItem(.separator())
        add("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([n.url]) }
        add("Copy Path") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(n.url.path, forType: .string)
        }
    }

    // MARK: Rename

    private var renaming: (node: FileNode, field: NSTextField)?
    private var renameCancelled = false

    /// Edits the name in place, like Finder: the name is selected without its extension.
    func beginRename(_ n: FileNode) {
        let row = outline.row(forItem: n)
        guard row >= 0, let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSTableCellView,
              let tf = cell.textField else { return }
        outline.selectRowIndexes([row], byExtendingSelection: false)
        outline.scrollRowToVisible(row)
        renaming = (n, tf)
        renameCancelled = false
        tf.isEditable = true
        tf.isSelectable = true
        tf.drawsBackground = true
        tf.backgroundColor = .textBackgroundColor
        tf.textColor = .labelColor
        tf.lineBreakMode = .byClipping
        tf.delegate = self
        guard window?.makeFirstResponder(tf) == true, let editor = tf.currentEditor() else { return }
        let name = n.name as NSString
        let ext = n.isDir ? "" : name.pathExtension
        let stem = ext.isEmpty ? name.length : name.length - (ext as NSString).length - 1
        editor.selectedRange = NSRange(location: 0, length: max(stem, 0))
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        guard let r = renaming, control === r.field else { return false }
        if sel == #selector(NSResponder.cancelOperation(_:)) {
            renameCancelled = true
            window?.makeFirstResponder(outline)
            return true
        }
        if sel == #selector(NSResponder.insertNewline(_:)) {
            window?.makeFirstResponder(outline)
            return true
        }
        return false
    }

    func controlTextDidEndEditing(_ note: Notification) {
        guard let (n, tf) = renaming, (note.object as? NSTextField) === tf else { return }
        renaming = nil
        tf.isEditable = false
        tf.isSelectable = false
        tf.drawsBackground = false
        tf.lineBreakMode = .byTruncatingMiddle
        tf.textColor = .labelColor
        let newName = tf.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        tf.stringValue = n.name
        guard !renameCancelled, !newName.isEmpty, newName != n.name else { refresh(); return }
        do {
            let dest = try Self.rename(n.url, to: newName)
            refresh()
            if let moved = node(for: dest) {
                let row = outline.row(forItem: moved)
                if row >= 0 { outline.selectRowIndexes([row], byExtendingSelection: false); outline.scrollRowToVisible(row) }
            }
        } catch {
            if FileDrop.dryRun { return }
            if let w = window { NSAlert(error: error).beginSheetModal(for: w) } else { NSApp.presentError(error) }
        }
    }

    enum RenameError: LocalizedError {
        case badName(String), exists(String)
        var errorDescription: String? {
            switch self {
            case .badName(let n): return "“\(n)” can’t be used as a name."
            case .exists(let n): return "There’s already an item named “\(n)” here."
            }
        }
        var recoverySuggestion: String? {
            switch self {
            case .badName: return "Names can’t contain “/” or be “.” or “..”."
            case .exists: return "Choose a different name."
            }
        }
    }

    /// Renames a file or folder next to itself, never replacing anything, and moves open documents
    /// (the file itself, or files inside a renamed folder) along with it. Returns the new URL.
    @discardableResult
    static func rename(_ src: URL, to newName: String) throws -> URL {
        guard !newName.contains("/"), newName != ".", newName != "..", !newName.contains("\u{0}") else {
            throw RenameError.badName(newName)
        }
        let dst = src.deletingLastPathComponent().appendingPathComponent(newName)
        // Compare real paths: the same file can be reached as /var/… and /private/var/….
        let old = src.resolvingSymlinksInPath().path
        let dstReal = dst.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(newName).path
        let caseOnly = dst.path.lowercased() == src.path.lowercased()
        var failure: Error?
        var coordError: NSError?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(writingItemAt: src, options: .forMoving, writingItemAt: dst, options: .forReplacing,
                               error: &coordError) { from, to in
            coordinator.item(at: from, willMoveTo: to)
            // RENAME_EXCL refuses to replace an existing item; a case-only change on a
            // case-insensitive volume is the same item, so plain rename(2) is right there.
            // (The coordinator hands back `to` matched to the existing item's spelling, so a case-only
            // change must use the name as typed.)
            let rc = caseOnly ? Darwin.rename(from.path, dst.path) : renamex_np(from.path, to.path, UInt32(RENAME_EXCL))
            if rc != 0 {
                failure = errno == EEXIST ? RenameError.exists(newName)
                    : NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: src.path])
                return
            }
            coordinator.item(at: from, didMoveTo: to)
        }
        if let failure { throw failure }
        if let coordError { throw coordError }
        for d in NSDocumentController.shared.documents {
            guard let u = d.fileURL?.deletingLastPathComponent().resolvingSymlinksInPath()
                    .appendingPathComponent(d.fileURL!.lastPathComponent).path else { continue }
            if u == old || u == dstReal {
                d.fileURL = dst
            } else if u.hasPrefix(old + "/") {
                d.fileURL = URL(fileURLWithPath: dst.path + String(u.dropFirst(old.count)))
            } else { continue }
            d.windowControllers.forEach { $0.synchronizeWindowTitleWithDocumentName() }
        }
        return dst
    }

    // MARK: Data source / delegate

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        ((item as? FileNode) ?? top).loadChildren().count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        ((item as? FileNode) ?? top).loadChildren()[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? FileNode)?.isDir ?? false
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let n = item as? FileNode else { return nil }
        let id = NSUserInterfaceItemIdentifier("file")
        let cell = outlineView.makeView(withIdentifier: id, owner: nil) as? FileCell ?? {
            let c = FileCell()
            c.identifier = id
            let iv = NSImageView()
            let tf = NSTextField(labelWithString: "")
            tf.lineBreakMode = .byTruncatingMiddle
            for v in [iv, tf] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; c.addSubview(v) }
            c.imageView = iv
            c.textField = tf
            NSLayoutConstraint.activate([
                iv.leadingAnchor.constraint(equalTo: c.leadingAnchor, constant: 2),
                iv.centerYAnchor.constraint(equalTo: c.centerYAnchor),
                iv.widthAnchor.constraint(equalToConstant: 16), iv.heightAnchor.constraint(equalToConstant: 16),
                tf.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 6),
                tf.centerYAnchor.constraint(equalTo: c.centerYAnchor),
                c.dot.leadingAnchor.constraint(equalTo: tf.trailingAnchor, constant: 5),
                c.dot.trailingAnchor.constraint(lessThanOrEqualTo: c.trailingAnchor, constant: -4),
                c.dot.centerYAnchor.constraint(equalTo: c.centerYAnchor),
                c.dot.widthAnchor.constraint(equalToConstant: 7), c.dot.heightAnchor.constraint(equalToConstant: 7),
            ])
            tf.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            return c
        }()
        cell.textField?.stringValue = n.name
        cell.textField?.textColor = .labelColor
        cell.imageView?.image = icon(for: n)
        cell.setUnsaved(!n.isDir && Self.hasUnsavedDocument(n.url), animated: false)
        cell.toolTip = n.url.path
        return cell
    }

    private func icon(for n: FileNode) -> NSImage {
        let key = n.isDir ? "/dir" : n.url.pathExtension.lowercased()
        if let i = Self.iconCache[key] { return i }
        let i: NSImage
        if n.isDir {
            i = NSWorkspace.shared.icon(for: .folder)
        } else {
            i = NSWorkspace.shared.icon(for: UTType(filenameExtension: key) ?? .data)
        }
        i.size = NSSize(width: 16, height: 16)
        Self.iconCache[key] = i
        return i
    }
}

/// Return/Enter opens the selected file.
final class SidebarOutline: NSOutlineView {
    var onOpen: (() -> Void)?
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 76 { onOpen?(); return }
        super.keyDown(with: event)
    }
}

/// Lets a menu item run a closure.
final class MenuAction: NSObject {
    let action: () -> Void
    init(_ action: @escaping () -> Void) { self.action = action }
    @objc func run(_ sender: Any?) { action() }
}

/// A sidebar row: icon, name, and an amber dot while the file is open with unsaved changes.
final class FileCell: NSTableCellView {
    let dot = UnsavedDot()

    override init(frame: NSRect) {
        super.init(frame: frame)
        dot.translatesAutoresizingMaskIntoConstraints = false
        addSubview(dot)
        dot.alphaValue = 0
    }
    required init?(coder: NSCoder) { fatalError() }

    func setUnsaved(_ on: Bool, animated: Bool) {
        guard dot.isOn != on else { return }
        dot.isOn = on
        dot.toolTip = on ? "Unsaved changes" : nil
        if animated {
            NSAnimationContext.runAnimationGroup { $0.duration = 0.2; dot.animator().alphaValue = on ? 1 : 0 }
        } else {
            dot.alphaValue = on ? 1 : 0
        }
    }
}

final class UnsavedDot: NSView {
    var isOn = false
    override func draw(_ dirtyRect: NSRect) {
        AboutPane.amber.setFill()
        NSBezierPath(ovalIn: bounds.insetBy(dx: 0.5, dy: 0.5)).fill()
    }
}
