import AppKit

/// Keeps count of files being opened (they're read in the background) so launch can tell whether
/// to start an untitled document.
final class BraceDocumentController: NSDocumentController {
    private(set) static var pendingOpens = 0
    private static var waiting: [() -> Void] = []

    /// Runs `body` once no file is being opened (at once if none is).
    static func afterPendingOpens(_ body: @escaping () -> Void) {
        if pendingOpens == 0 { body() } else { waiting.append(body) }
    }

    /// The only open document, if it's a new one nobody has typed in: opening a file replaces it.
    static func blankUntitled() -> JSONDocument? {
        let docs = NSDocumentController.shared.documents
        guard docs.count == 1, let d = docs.first as? JSONDocument, d.fileURL == nil, !d.isDocumentEdited else { return nil }
        for case let wc as DocWindowController in d.windowControllers where wc.isTextEmpty == false { return nil }
        return d
    }

    override func openDocument(withContentsOf url: URL, display displayDocument: Bool,
                               completionHandler: @escaping (NSDocument?, Bool, (any Error)?) -> Void) {
        Self.pendingOpens += 1
        let blank = displayDocument ? Self.blankUntitled() : nil
        super.openDocument(withContentsOf: url, display: displayDocument) { doc, wasOpen, error in
            completionHandler(doc, wasOpen, error)
            // The blank document goes once the file is up (still blank, and not what was opened).
            if let blank, let doc, doc !== blank, error == nil, blank.fileURL == nil, !blank.isDocumentEdited,
               blank.windowControllers.allSatisfy({ ($0 as? DocWindowController)?.isTextEmpty != false }) {
                blank.close()
            }
            Self.pendingOpens -= 1
            if Self.pendingOpens == 0 {
                let run = Self.waiting
                Self.waiting = []
                run.forEach { $0() }
            }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = buildMenu()
    }

    // Launched without a file (or the Dock icon clicked with no windows): start a new document,
    // not the Open panel (⌘O is there for that).
    func applicationShouldOpenUntitledFile(_ sender: NSApplication) -> Bool { true }

    func applicationOpenUntitledFile(_ sender: NSApplication) -> Bool {
        // Files are read in the background, so when BraceBox is launched with a file AppKit asks
        // for an untitled document while that file is still loading. Wait for it; open one only
        // if nothing else came up.
        DispatchQueue.main.async {
            BraceDocumentController.afterPendingOpens {
                guard NSDocumentController.shared.documents.isEmpty else { return }
                _ = try? NSDocumentController.shared.openUntitledDocumentAndDisplay(true)
            }
        }
        return true
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { _ = applicationOpenUntitledFile(sender) }
        return false
    }

    // MARK: Actions

    @objc func newFromClipboard(_ sender: Any?) {
        guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else { NSSound.beep(); return }
        let doc = JSONDocument()
        let store = ByteStore(Array(text.utf8))
        doc.load(store, started: CFAbsoluteTimeGetCurrent(), plainText: JSONDocument.looksLikePlainText(url: nil, store))
        NSDocumentController.shared.addDocument(doc)
        doc.makeWindowControllers()
        doc.showWindows()
    }

    @objc func compareFiles(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.message = "Choose two files to compare."
        panel.prompt = "Compare"
        guard panel.runModal() == .OK else { return }
        let urls = panel.urls
        if urls.count == 2 {
            Comparison.start(left: .file(urls[0]), right: .file(urls[1]), from: nil)
        } else if urls.count == 1 {
            let second = NSOpenPanel()
            second.message = "Choose a file to compare with “\(urls[0].lastPathComponent)”."
            second.prompt = "Compare"
            guard second.runModal() == .OK, let url = second.url else { return }
            Comparison.start(left: .file(urls[0]), right: .file(url), from: nil)
        } else {
            NSSound.beep()
        }
    }

    @objc func biggerText(_ sender: Any?) { setFontSize(RowRenderer.shared.fontSize + 1) }
    @objc func smallerText(_ sender: Any?) { setFontSize(RowRenderer.shared.fontSize - 1) }
    @objc func actualSizeText(_ sender: Any?) { setFontSize(12) }

    private func setFontSize(_ size: CGFloat) { Settings.fontSize = size }

    /// ⌘T with no document window: a new document (DocWindowController handles it otherwise).
    @objc func newWindowForTab(_ sender: Any?) { NSDocumentController.shared.newDocument(sender) }

    @objc func showSettings(_ sender: Any?) { SettingsWindowController.shared.showWindow(nil) }

    /// About is a Settings pane, as in the other OK, nice! apps.
    @objc func showAbout(_ sender: Any?) {
        SettingsWindowController.shared.show(.about, animate: false)
        SettingsWindowController.shared.showWindow(nil)
    }

    /// Checks GitHub now, or installs the update that's waiting; About shows how it goes.
    @objc func checkForUpdates(_ sender: Any?) {
        showAbout(nil)
        let u = Updater.shared
        if u.available != nil { u.installAndRestart() } else { Task { await u.check() } }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Updater.shared.start()   // once now (after a moment), then twice a day
    }

    func applicationWillTerminate(_ notification: Notification) {
        Updater.shared.appWillTerminate()   // a downloaded update goes in as BraceBox quits
    }

    @objc func showShortcuts(_ sender: Any?) {
        let a = NSAlert()
        a.messageText = "BraceBox Shortcuts"
        a.informativeText = """
        Folding
        Click a chevron in the gutter to fold or unfold; ⌥-click for everything inside.
        Click a ⋯ to unfold it.    ⌥⌘[ / ⌥⌘]  fold / unfold at the cursor
        ⌥⌘← / ⌥⌘→  collapse / expand all

        Everywhere
        ⌘F  search    ⇧⌘F  find and replace    ⌘G / ⇧⌘G  next / previous match    ⌘L  go to line
        ⌘3  plain text (no JSON checking)    ⌘+ / ⌘−  text size
        ⇧⌘K  compare with a file    ⌥⌘↑ / ⌥⌘↓  previous / next difference
        Drop a file on a window to open it; hold ⌥ to compare with it.
        """
        a.runModal()
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(checkForUpdates(_:)) {
            let u = Updater.shared
            item.title = u.available.map { "Install BraceBox \($0.version) & Restart…" } ?? "Check for Updates…"
            switch u.phase { case .checking, .downloading, .installing: return false; default: return u.canUpdateInPlace }
        }
        if item.action == #selector(newFromClipboard(_:)) {
            return NSPasteboard.general.string(forType: .string)?.isEmpty == false
        }
        return true
    }

    // MARK: Menu

    private func buildMenu() -> NSMenu {
        let main = NSMenu()
        let name = "BraceBox"

        func item(_ title: String, _ action: Selector?, _ key: String = "", _ mods: NSEvent.ModifierFlags = [.command], tag: Int = 0) -> NSMenuItem {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
            i.keyEquivalentModifierMask = mods
            i.tag = tag
            return i
        }
        func submenu(_ title: String, _ items: [NSMenuItem]) -> NSMenu {
            let m = NSMenu(title: title)
            items.forEach(m.addItem)
            let host = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            host.submenu = m
            main.addItem(host)
            return m
        }
        let arrow = { (k: Int) in String(Character(UnicodeScalar(k)!)) }

        _ = submenu(name, [
            item("About \(name)", #selector(showAbout(_:)), ""),
            item("Check for Updates…", #selector(checkForUpdates(_:)), ""),
            .separator(),
            item("Settings…", #selector(showSettings(_:)), ","),
            .separator(),
            item("Hide \(name)", #selector(NSApplication.hide(_:)), "h"),
            item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            item("Show All", #selector(NSApplication.unhideAllApplications(_:)), ""),
            .separator(),
            item("Quit \(name)", #selector(NSApplication.terminate(_:)), "q"),
        ])

        _ = submenu("File", [
            item("New", #selector(NSDocumentController.newDocument(_:)), "n"),
            item("New Tab", #selector(newWindowForTab(_:)), "t"),
            item("New from Clipboard", #selector(newFromClipboard(_:)), "v", [.command, .option]),
            item("Open…", #selector(NSDocumentController.openDocument(_:)), "o"),   // AppKit adds Open Recent below
            .separator(),
            item("Compare With…", #selector(DocWindowController.compareWith(_:)), "k", [.command, .shift]),
            item("Compare Two Files…", #selector(compareFiles(_:)), "k", [.command, .shift, .option]),
            .separator(),
            item("Close", #selector(NSWindow.performClose(_:)), "w"),
            item("Save", #selector(NSDocument.save(_:)), "s"),
            item("Save As…", #selector(NSDocument.saveAs(_:)), "s", [.command, .shift]),
            item("Revert to Saved", #selector(NSDocument.revertToSaved(_:)), ""),
        ])

        let find = NSMenuItem(title: "Find", action: nil, keyEquivalent: "")
        let findMenu = NSMenu(title: "Find")
        findMenu.addItem(item("Find…", #selector(DocWindowController.showFind(_:)), "f"))
        findMenu.addItem(item("Find Next", #selector(DocWindowController.findNext(_:)), "g"))
        findMenu.addItem(item("Find Previous", #selector(DocWindowController.findPrevious(_:)), "g", [.command, .shift]))
        findMenu.addItem(item("Find and Replace…", #selector(DocWindowController.showReplace(_:)), "f", [.command, .shift]))
        let altReplace = item("Find and Replace…", #selector(DocWindowController.showReplace(_:)), "f", [.command, .option])
        altReplace.isHidden = true   // the old shortcut keeps working
        altReplace.allowsKeyEquivalentWhenHidden = true
        findMenu.addItem(altReplace)
        findMenu.addItem(item("Use Selection for Find", #selector(DocWindowController.useSelectionForFind(_:)), "e"))
        findMenu.addItem(item("Replace", #selector(DocWindowController.replaceOne(_:)), ""))
        findMenu.addItem(item("Replace All", #selector(DocWindowController.replaceAll(_:)), ""))
        findMenu.addItem(.separator())
        findMenu.addItem(item("Match Case", #selector(DocWindowController.toggleMatchCase(_:)), "c", [.command, .option, .shift]))
        findMenu.addItem(item("Whole Words", #selector(DocWindowController.toggleWholeWord(_:)), "w", [.command, .option, .shift]))
        findMenu.addItem(item("Regular Expression", #selector(DocWindowController.toggleRegex(_:)), "r", [.command, .option]))
        findMenu.addItem(item("Preserve Case", #selector(DocWindowController.togglePreserveCase(_:)), ""))
        find.submenu = findMenu
        _ = submenu("Edit", [
            item("Undo", Selector(("undo:")), "z"),
            item("Redo", Selector(("redo:")), "z", [.command, .shift]),
            .separator(),
            item("Cut", #selector(NSText.cut(_:)), "x"),
            item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Paste", #selector(NSText.paste(_:)), "v"),
            item("Delete", #selector(NSText.delete(_:)), ""),
            item("Select All", #selector(NSText.selectAll(_:)), "a"),
            .separator(),
            find,
        ])

        _ = submenu("Format", [
            item("Indent with 2 Spaces", #selector(DocWindowController.setIndentation(_:)), "", tag: 2),
            item("Indent with 4 Spaces", #selector(DocWindowController.setIndentation(_:)), "", tag: 4),
            item("Indent with Tabs", #selector(DocWindowController.setIndentation(_:)), "", tag: -1),
            item("Minify", #selector(DocWindowController.setIndentation(_:)), "", tag: 0),
        ])

        _ = submenu("View", [
            item("Hide Sidebar", #selector(DocWindowController.toggleFileSidebar(_:)), "s", [.command, .control]),
            .separator(),
            item("Plain Text", #selector(DocWindowController.togglePlainText(_:)), "3"),
            item("Wrap Lines", #selector(DocWindowController.toggleWrapLines(_:)), "w", [.command, .control]),
            item("Show Special Characters", #selector(DocWindowController.toggleSpecialCharacters(_:)), "i", [.command, .option]),
            item("Go to Line…", #selector(DocWindowController.goToLine(_:)), "l"),
            item("Show Unsaved Changes", #selector(DocWindowController.showUnsavedChanges(_:)), "u", [.command, .option]),
            item("Next Change", #selector(DocWindowController.nextChange(_:)), arrow(NSDownArrowFunctionKey), [.command, .control, .option]),
            item("Previous Change", #selector(DocWindowController.previousChange(_:)), arrow(NSUpArrowFunctionKey), [.command, .control, .option]),
            .separator(),
            item("Fold", #selector(DocWindowController.foldHere(_:)), "[", [.command, .option]),
            item("Unfold", #selector(DocWindowController.unfoldHere(_:)), "]", [.command, .option]),
            item("Collapse All", #selector(DocWindowController.collapseAll(_:)), arrow(NSLeftArrowFunctionKey), [.command, .option]),
            item("Expand All", #selector(DocWindowController.expandAll(_:)), arrow(NSRightArrowFunctionKey), [.command, .option]),
            .separator(),
            item("Only Show Changes", #selector(DiffWindowController.toggleOnlyChanges(_:)), ""),
            item("Previous Difference", #selector(DiffWindowController.previousDifference(_:)), arrow(NSUpArrowFunctionKey), [.command, .option]),
            item("Next Difference", #selector(DiffWindowController.nextDifference(_:)), arrow(NSDownArrowFunctionKey), [.command, .option]),
            .separator(),
            item("Bigger", #selector(biggerText(_:)), "+"),
            item("Smaller", #selector(smallerText(_:)), "-"),
            item("Actual Size", #selector(actualSizeText(_:)), "0"),
            .separator(),
            item("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control]),
        ])

        let window = submenu("Window", [
            item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
            item("Zoom", #selector(NSWindow.performZoom(_:)), ""),
            .separator(),
            item("Bring All to Front", #selector(NSApplication.arrangeInFront(_:)), ""),
        ])
        NSApp.windowsMenu = window

        let help = submenu("Help", [item("BraceBox Shortcuts", #selector(showShortcuts(_:)), "/")])
        NSApp.helpMenu = help
        return main
    }
}
