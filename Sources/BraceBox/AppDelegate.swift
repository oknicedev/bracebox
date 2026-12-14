import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = buildMenu()
    }

    // Launched without a file (or the Dock icon clicked with no windows): offer the Open panel.
    func applicationShouldOpenUntitledFile(_ sender: NSApplication) -> Bool {
        DispatchQueue.main.async { NSDocumentController.shared.openDocument(nil) }
        return false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { NSDocumentController.shared.openDocument(nil) }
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

    @objc func showShortcuts(_ sender: Any?) {
        let a = NSAlert()
        a.messageText = "BraceBox Shortcuts"
        a.informativeText = """
        Tree
        ↑ ↓  move    ← →  fold / unfold (⌥ for everything inside)
        Space  toggle fold    ⌥-click a chevron  fold recursively
        Return  edit value    ⇧Return  rename key
        ⌘Return  add item    ⌘D  duplicate    ⌫  delete
        ⌘C  copy value    ⌥⌘C  copy path    ⌘Z  undo
        Start typing to search.

        Editing a value: type JSON (42, true, {"a": 1}), or anything else to store it as a string.

        Everywhere
        ⌘1 / ⌘2  Tree / Text    ⌘F  search    ⌘G / ⇧⌘G  next / previous match
        ⌥⌘← / ⌥⌘→  collapse / expand all    ⌘+ / ⌘−  text size
        ⇧⌘K  compare with a file    ⌥⌘↑ / ⌥⌘↓  previous / next difference
        Drop a file on a window to open it; hold ⌥ to compare with it.
        """
        a.runModal()
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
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
            item("About \(name)", #selector(NSApplication.orderFrontStandardAboutPanel(_:)), ""),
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
        findMenu.addItem(item("Find and Replace…", #selector(DocWindowController.showReplace(_:)), "f", [.command, .option]))
        findMenu.addItem(item("Replace", #selector(DocWindowController.replaceOne(_:)), ""))
        findMenu.addItem(item("Replace All", #selector(DocWindowController.replaceAll(_:)), ""))
        findMenu.addItem(.separator())
        findMenu.addItem(item("Regular Expression", #selector(DocWindowController.toggleRegex(_:)), "r", [.command, .option]))
        findMenu.addItem(item("Match Case", #selector(DocWindowController.toggleMatchCase(_:)), "c", [.command, .option, .shift]))
        find.submenu = findMenu
        _ = submenu("Edit", [
            item("Undo", Selector(("undo:")), "z"),
            item("Redo", Selector(("redo:")), "z", [.command, .shift]),
            .separator(),
            item("Cut", #selector(NSText.cut(_:)), "x"),
            item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Copy Path", #selector(TreeView.copyPath(_:)), "c", [.command, .option]),
            item("Paste", #selector(NSText.paste(_:)), "v"),
            item("Delete", #selector(NSText.delete(_:)), ""),
            item("Select All", #selector(NSText.selectAll(_:)), "a"),
            .separator(),
            item("Edit Value", #selector(TreeView.editValue(_:)), ""),
            item("Rename Key", #selector(TreeView.renameKey(_:)), ""),
            item("Add Item", #selector(TreeView.addItem(_:)), "\r"),
            item("Duplicate", #selector(TreeView.duplicateItem(_:)), "d"),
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
            item("Tree", #selector(DocWindowController.showTree(_:)), "1"),
            item("Text", #selector(DocWindowController.showText(_:)), "2"),
            item("Plain Text", #selector(DocWindowController.togglePlainText(_:)), "3"),
            item("Wrap Lines", #selector(DocWindowController.toggleWrapLines(_:)), "w", [.command, .control]),
            item("Go to Line…", #selector(DocWindowController.goToLine(_:)), "l"),
            .separator(),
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
