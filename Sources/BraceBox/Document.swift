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

    override init() {
        super.init()
        load(ByteStore(Array("{}\n".utf8)), started: CFAbsoluteTimeGetCurrent())
    }

    override class var autosavesInPlace: Bool { false }
    override class func canConcurrentlyReadDocuments(ofType typeName: String) -> Bool { true }

    override func makeWindowControllers() {
        let wc = DocWindowController()
        addWindowController(wc)
        wc.setUp()
    }

    var controller: DocWindowController? { windowControllers.first as? DocWindowController }

    override var fileURL: URL? {
        didSet { if fileURL != oldValue { controller?.updateSidebarRoot() } }
    }

    // MARK: Reading

    override func read(from url: URL, ofType typeName: String) throws {
        let t0 = CFAbsoluteTimeGetCurrent()
        let store = try ByteStore.read(url)
        let shell = Syntax.detect(url: url, store)
        load(store, started: t0, plainText: shell != nil || Self.looksLikePlainText(url: url, store))
        syntax = shell
    }

    /// Extensions of text formats that aren't JSON: always opened as plain text.
    static let plainTextExtensions: Set<String> = [
        "txt", "text", "md", "markdown", "log", "out", "csv", "tsv", "yaml", "yml", "xml", "html", "htm",
        "ini", "conf", "cfg", "toml", "env", "properties", "sh", "zsh", "bash", "py", "rb", "js", "mjs",
        "ts", "swift", "c", "h", "cpp", "m", "java", "kt", "go", "rs", "css", "scss", "sql", "graphql", "gql",
        "srt", "vtt", "diff", "patch",
    ]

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
            mode = .tree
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

    /// Adopts text typed in Text mode. Throws (with the error located) if it isn't valid JSON.
    func adoptText(_ text: String) throws {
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
        style = Style.detect(store.ptr, from: 0, to: store.count)
        originalStyle = style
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
        if mode == .text, let text = controller?.textModeString { return Data(text.utf8) }
        if model.isValid && (edited || style != originalStyle) {
            return Data(model.serialize(model.root, style: style, trailingNewline: style.trailingNewline))
        }
        return Data(bytes: model.store.ptr, count: model.sourceCount)
    }

    override func prepareSavePanel(_ savePanel: NSSavePanel) -> Bool {
        savePanel.allowsOtherFileTypes = true
        savePanel.isExtensionHidden = false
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
