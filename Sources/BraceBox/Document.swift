import AppKit

enum ViewMode { case tree, text }

@objc(JSONDocument)
final class JSONDocument: NSDocument {
    private(set) var model = JSONModel(store: ByteStore(Array("{}\n".utf8)))
    private(set) var contentStart = 0
    private(set) var parseError: JSONParseError?
    private(set) var errorLine = 0, errorColumn = 0
    var style = Style()
    private(set) var originalStyle = Style()
    /// True once the tree has been edited; saving then writes the model instead of the original bytes.
    private(set) var edited = false
    var mode: ViewMode = .tree
    /// Plain text: shown and saved as-is, never parsed or validated as JSON.
    var isPlainText = false
    /// Highlighting for plain text (shell scripts), if the file is one.
    private(set) var syntax: Syntax?
    private(set) var loadSeconds: Double = 0
    /// A new document that hasn't settled on a language: it starts empty, as plain text, and
    /// follows what's typed or pasted (JSON, a script, SVG…) until it's saved or one is picked.
    private(set) var isNeutral = false

    override init() {
        super.init()
        load(ByteStore([]), started: CFAbsoluteTimeGetCurrent(), plainText: true)
        isNeutral = true
    }

    /// What a neutral document's text looks like: JSON when it starts with `{` or `[`, a format
    /// recognisable from its start (a `#!` line, `<svg`, `WEBVTT`, a diff…), otherwise plain text.
    static func language(of head: String) -> (json: Bool, syntax: Syntax?) {
        let store = ByteStore(Array(head.utf8))
        if head.allSatisfy(\.isWhitespace) { return (false, nil) }
        if !looksLikePlainText(url: nil, store) { return (true, nil) }
        return (false, Syntax.detect(url: nil, store))
    }

    /// Switches a neutral document's language (the text stays as typed; JSON saves as typed too).
    func setLanguage(json: Bool, syntax: Syntax?, text: String) {
        isPlainText = !json
        self.syntax = syntax
        parseError = nil
        mode = .text
        if json {
            let store = ByteStore(Array(text.utf8))
            style = Style.detect(store.ptr, from: 0, to: store.count)
            originalStyle = style
            displayStyle = style
        }
    }

    /// A neutral JSON document takes the indentation of its text so far.
    func restyle(_ store: ByteStore) {
        style = Style.detect(store.ptr, from: 0, to: store.count)
        originalStyle = style
        displayStyle = style
    }

    /// The language is settled (saved under a name, or picked in the View menu).
    func settleLanguage() { isNeutral = false }

    override class var autosavesInPlace: Bool { false }
    override class func canConcurrentlyReadDocuments(ofType typeName: String) -> Bool { true }

    override func makeWindowControllers() {
        let wc = DocWindowController()
        addWindowController(wc)
        wc.setUp()
    }

    var controller: DocWindowController? { windowControllers.first as? DocWindowController }

    override var fileURL: URL? {
        didSet {
            guard fileURL != oldValue else { return }
            controller?.updateSidebarRoot()
            if isNeutral, let url = fileURL {   // saved under a name: that decides the language
                isNeutral = false
                controller?.languageFromName(url)
            }
        }
    }

    // MARK: Reading

    override func read(from url: URL, ofType typeName: String) throws {
        let t0 = CFAbsoluteTimeGetCurrent()
        var store = try ByteStore.read(url)
        let shell = Syntax.detect(url: url, store)
        store = decoded(store, shell)
        load(store, started: t0, plainText: shell != nil || Self.looksLikePlainText(url: url, store))
        syntax = shell
    }

    /// How a CSV file was written when that wasn't plain UTF-8; it's saved the same way.
    private(set) var fileEncoding: FileEncoding?

    /// A CSV file's bytes in UTF-8, keeping in mind how they were written.
    private func decoded(_ store: ByteStore, _ syntax: Syntax?) -> ByteStore {
        fileEncoding = nil
        guard syntax == .csv || syntax == .tsv, let r = FileEncoding.read(UnsafeBufferPointer(start: store.ptr, count: store.count)) else { return store }
        fileEncoding = r.as
        return ByteStore(r.text)
    }

    // MARK: Remote documents (opened from a URL)

    /// Where the text came from when it was fetched over the network (Open URL, a link in a
    /// playlist). Relative references resolve against it; Reload and Follow Live fetch it again.
    var remoteURL: URL?
    /// The HTTP response it came with (status, headers, timing), for the inspector.
    var remoteInfo: RemoteInfo?

    /// Where relative references in the text point from.
    var baseURL: URL? { remoteURL ?? fileURL }

    /// Takes fetched bytes as this document's text, with the language picked from the URL and
    /// the content.
    func loadRemote(_ data: Data, url: URL, info: RemoteInfo?) {
        var store = ByteStore(Array(data))
        let syn = Syntax.detect(url: url, store) ?? Syntax.sniff(store)
        store = decoded(store, syn)
        load(store, started: CFAbsoluteTimeGetCurrent(), plainText: syn != nil || Self.looksLikePlainText(url: url, store))
        syntax = syn
        remoteURL = url
        remoteInfo = info
    }

    override var displayName: String! {
        get {
            if fileURL == nil, let u = remoteURL {
                let last = u.lastPathComponent
                return last.isEmpty || last == "/" ? (u.host ?? u.absoluteString) : last
            }
            return super.displayName
        }
        set { super.displayName = newValue }
    }

    /// The name a neutral document's Save panel suggests: by its language, `.txt` for plain text.
    var suggestedExtension: String {
        if !isPlainText { return "json" }
        return syntax?.fileExtension ?? "txt"
    }

    /// Extensions of text formats that aren't JSON: always opened as plain text.
    static let plainTextExtensions: Set<String> = Set<String>([
        "txt", "text", "md", "markdown", "log", "out", "csv", "tsv", "yaml", "yml", "xml", "html", "htm",
        "ini", "conf", "cfg", "toml", "env", "properties", "sh", "zsh", "bash", "py", "rb", "js", "mjs",
        "ts", "swift", "c", "h", "cpp", "m", "java", "kt", "go", "rs", "css", "scss", "sql", "graphql", "gql",
        "srt", "vtt", "diff", "patch",
    ]).union(Syntax.allExtensions)

    /// Text extensions → plain text; JSON extensions → JSON; anything else is JSON only if it
    /// starts like JSON (an object or array), so JSON files without an extension still work.
    static func looksLikePlainText(url: URL?, _ store: ByteStore) -> Bool {
        if let url {
            let ext = url.pathExtension.lowercased()
            if plainTextExtensions.contains(ext) { return true }
            if FileNode.looksLikeJSON(url) { return false }
        }
        var i = store.count >= 3 && store.ptr[0] == 0xEF && store.ptr[1] == 0xBB && store.ptr[2] == 0xBF ? 3 : 0
        while i < store.count, [0x20, 0x09, 0x0A, 0x0D].contains(store.ptr[i]) { i += 1 }
        guard i < store.count else { return url?.pathExtension.isEmpty == false }   // empty: JSON only by extension
        return store.ptr[i] != UInt8(ascii: "{") && store.ptr[i] != UInt8(ascii: "[")
    }

    /// Parses bytes into a fresh model. A file that isn't valid JSON still opens, in Text mode,
    /// with the error shown.
    func load(_ store: ByteStore, started t0: Double, plainText: Bool = false) {
        let m = JSONModel(store: store)
        let s = store.count >= 3 && store.ptr[0] == 0xEF && store.ptr[1] == 0xBB && store.ptr[2] == 0xBF ? 3 : 0
        contentStart = s
        isPlainText = plainText
        isNeutral = false
        syntax = nil
        if plainText {
            parseError = nil
            mode = .text
            model = m
            edited = false
            loadSeconds = CFAbsoluteTimeGetCurrent() - t0
            return
        }
        do {
            m.root = try m.parse(start: s, end: store.count)
            m.rebuildRows()
            parseError = nil
            mode = .text
        } catch let e as JSONParseError {
            parseError = e
            (errorLine, errorColumn) = m.lineColumn(e.offset, from: s)
            mode = .text
        } catch {}
        style = Style.detect(store.ptr, from: s, to: store.count)
        originalStyle = style
        model = m
        edited = false
        loadSeconds = CFAbsoluteTimeGetCurrent() - t0
    }

    /// Treat the text as plain text from now on (no validation, no tree).
    func becomePlainText(text: String) {
        isPlainText = true
        syntax = Syntax.detect(url: fileURL, ByteStore(Array(text.prefix(256).utf8)))
        parseError = nil
        mode = .text
    }

    /// How the editor shows the text: minified JSON is pretty-printed with 2 spaces; anything
    /// else is shown as it is. Saving writes `style` (the file's own, or one picked in Format).
    private(set) var displayStyle = Style()

    func setDisplayStyle(_ s: Style) { displayStyle = s }

    /// The text for the editor.
    func displayBytes() -> [UInt8] {
        if !isPlainText, model.isValid, style.indent == 0 {
            var s = style
            s.indent = 2
            s.trailingNewline = true
            displayStyle = s
            return model.serialize(model.root, style: s, trailingNewline: true)
        }
        displayStyle = style
        return currentBytes()
    }

    /// The editor's text as saved: re-indented to `style` when that differs from how it's shown
    /// (and the text is valid JSON), otherwise as typed.
    func savedText(_ text: String) -> Data {
        if !isPlainText, style != displayStyle {
            let store = ByteStore(Array(text.utf8))
            let m = JSONModel(store: store)
            if let root = try? m.parse(start: 0, end: store.count) {
                return Data(m.serialize(root, style: style, trailingNewline: style.trailingNewline))
            }
        }
        return fileEncoding?.write(text) ?? Data(text.utf8)
    }

    /// Adopts text typed in Text mode. Throws (with the error located) if it isn't valid JSON.
    /// `keepStyle` keeps saving in the current style (the text is just the editor's view of it).
    func adoptText(_ text: String, keepStyle: Bool = false) throws {
        isPlainText = false
        syntax = nil
        let store = ByteStore(Array(text.utf8))
        let m = JSONModel(store: store)
        do {
            m.root = try m.parse(start: 0, end: store.count)
        } catch let e as JSONParseError {
            parseError = e
            (errorLine, errorColumn) = m.lineColumn(e.offset, from: 0)
            throw e
        }
        m.rebuildRows()
        parseError = nil
        contentStart = 0
        if !keepStyle {
            style = Style.detect(store.ptr, from: 0, to: store.count)
            originalStyle = style
        }
        model = m
        edited = false
        undoManager?.removeAllActions()
    }

    /// The document's text as it would be saved (or shown in Text mode).
    func currentBytes() -> [UInt8] {
        if model.isValid && (edited || style != originalStyle) {
            return model.serialize(model.root, style: style, trailingNewline: style.trailingNewline)
        }
        return Array(UnsafeBufferPointer(start: model.store.ptr + contentStart, count: model.sourceCount - contentStart))
    }

    // MARK: Writing

    override func data(ofType typeName: String) throws -> Data {
        if mode == .text, let text = controller?.textModeString { return savedText(text) }
        if model.isValid && (edited || style != originalStyle) {
            return Data(model.serialize(model.root, style: style, trailingNewline: style.trailingNewline))
        }
        return Data(bytes: model.store.ptr, count: model.sourceCount)
    }

    override func save(to url: URL, ofType typeName: String, for op: NSDocument.SaveOperationType,
                       completionHandler: @escaping (Error?) -> Void) {
        super.save(to: url, ofType: typeName, for: op) { [weak self] error in
            if error == nil, op != .autosaveElsewhereOperation, op != .autosaveAsOperation, op != .saveToOperation {
                self?.controller?.documentSaved()
            }
            completionHandler(error)
        }
    }

    // A cell still being edited is part of the document: it goes into the text first.
    override func save(withDelegate delegate: Any?, didSave: Selector?, contextInfo: UnsafeMutableRawPointer?) {
        controller?.commitCell()
        super.save(withDelegate: delegate, didSave: didSave, contextInfo: contextInfo)
    }

    override func runModalSavePanel(for op: NSDocument.SaveOperationType, delegate: Any?, didSave: Selector?, contextInfo: UnsafeMutableRawPointer?) {
        controller?.commitCell()
        super.runModalSavePanel(for: op, delegate: delegate, didSave: didSave, contextInfo: contextInfo)
    }

    override func canClose(withDelegate delegate: Any, shouldClose: Selector?, contextInfo: UnsafeMutableRawPointer?) {
        controller?.commitCell()
        super.canClose(withDelegate: delegate, shouldClose: shouldClose, contextInfo: contextInfo)
    }

    override func revert(toContentsOf url: URL, ofType typeName: String) throws {
        try super.revert(toContentsOf: url, ofType: typeName)
        controller?.documentReloaded()
    }

    override func prepareSavePanel(_ savePanel: NSSavePanel) -> Bool {
        savePanel.allowsOtherFileTypes = true
        savePanel.isExtensionHidden = false
        if fileURL == nil, remoteURL != nil {
            savePanel.allowedContentTypes = []
            savePanel.nameFieldStringValue = displayName
        } else if isNeutral {
            savePanel.allowedContentTypes = []   // any name; suggest one that fits the text
            savePanel.nameFieldStringValue = (displayName as NSString).deletingPathExtension + "." + suggestedExtension
        }
        return true
    }

    // MARK: Edits (each registers its own inverse with the undo manager)

    func applyReplace(_ old: Int32, _ new: Int32, name: String) {
        model.replace(old, with: new)
        undoManager?.registerUndo(withTarget: self) { $0.applyReplace(new, old, name: name) }
        undoManager?.setActionName(name)
        didEdit(select: new)
    }

    func applyInsert(_ n: Int32, parent p: Int32, after prev: Int32, name: String) {
        model.link(n, parent: p, after: prev)
        undoManager?.registerUndo(withTarget: self) { $0.applyRemove(n, name: name) }
        undoManager?.setActionName(name)
        didEdit(select: n)
    }

    func applyRemove(_ n: Int32, name: String = "Delete") {
        let m = model
        let prevSib = m.prevSibling(n)
        let after: Int32 = m.next[n] >= 0 ? m.next[n] : prevSib >= 0 ? prevSib : m.parent[n]
        let (p, prev) = m.unlink(n)
        undoManager?.registerUndo(withTarget: self) { $0.applyInsert(n, parent: p, after: prev, name: name) }
        undoManager?.setActionName(name)
        didEdit(select: after)
    }

    func applyRename(_ n: Int32, to text: String) {
        let (o, l) = model.encodeKey(text)
        applyRename(n, off: o, len: l)
    }

    private func applyRename(_ n: Int32, off: UInt32, len: UInt32) {
        let oldOff = model.keyOff[n], oldLen = model.keyLen[n]
        model.keyOff[n] = off
        model.keyLen[n] = len
        undoManager?.registerUndo(withTarget: self) { $0.applyRename(n, off: oldOff, len: oldLen) }
        undoManager?.setActionName("Rename Key")
        didEdit(select: n)
    }

    func applyStyle(_ s: Style) {
        let old = style
        guard s != old else { return }
        style = s
        undoManager?.registerUndo(withTarget: self) { $0.applyStyle(old) }
        undoManager?.setActionName("Change Indentation")
        controller?.updateStatus()
    }

    private var batchDepth = 0
    private var batchPending = false
    private var batchSelect: Int32 = -1

    /// Runs many edits as one: the view refreshes once at the end, and undo/redo of the whole
    /// group also refreshes only once (the begin/end markers register their own inverses).
    func batch(_ name: String, _ body: () -> Void) {
        beginBatch()
        body()
        endBatch()
        undoManager?.setActionName(name)
    }

    private func beginBatch() {
        undoManager?.registerUndo(withTarget: self) { $0.endBatch() }
        batchDepth += 1
    }

    private func endBatch() {
        batchDepth -= 1
        if batchDepth == 0 && batchPending {
            batchPending = false
            controller?.modelEdited(select: batchSelect)
        }
        undoManager?.registerUndo(withTarget: self) { $0.beginBatch() }
    }

    private func didEdit(select item: Int32) {
        edited = true
        if batchDepth > 0 {
            batchPending = true
            batchSelect = item
            return
        }
        controller?.modelEdited(select: item)
    }
}
