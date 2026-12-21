import AppKit

/// `BraceBox --selftest file.json`: drives a real document (with its window) through edits,
/// undo, redo, re-indenting and saving, and checks the results against Foundation's parser.
enum SelfTest {
    @MainActor
    static func run(_ url: URL) -> Int32 {
        FileDrop.dryRun = true   // never put up "can't open" alerts on the user's screen
        _ = BraceDocumentController()   // the first one made becomes NSDocumentController.shared
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        var failures = 0
        func check(_ ok: Bool, _ what: String) {
            print(ok ? "  ok    \(what)" : "  FAIL  \(what)")
            if !ok { failures += 1 }
        }
        func json(_ data: Data) -> NSObject? {
            try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) as? NSObject
        }

        // Special characters: which get a mark, and what the status bar calls them.
        do {
            let s = "a b\tc\r\nd\u{00A0}e\u{200B}f\u{07}g\rh\n" as NSString
            func m(_ i: Int) -> SpecialCharacters.Mark? { SpecialCharacters.mark(s.character(at: i), at: i, in: s) }
            check(m(0) == nil && m(1) == .quiet("·") && m(3) == .quiet("→"), "special: space and tab marks, letters unmarked")
            check(m(5) == SpecialCharacters.Mark.none && m(6) == .quiet("↵") && m(14) == .loud("␍") && m(16) == .quiet("¬"),
                  "special: CRLF shows once as ↵, a lone CR as ␍, LF as ¬")
            check(m(8) == .loud("⍽") && m(10) == .bar && m(12) == .loud("␇"), "special: no-break space, zero width space, bell")
            check(SpecialCharacters.describe(at: 10, in: s) == "U+200B ZERO WIDTH SPACE"
                  && SpecialCharacters.describe(at: 12, in: s) == "U+0007 BELL"
                  && SpecialCharacters.isSpecial(s.character(at: 8), at: 8, in: s) && !SpecialCharacters.isSpecial(0x20, at: 1, in: s),
                  "special: status bar names")
        }

        let original = try! Data(contentsOf: url)
        let doc = JSONDocument()
        try! doc.read(from: url, ofType: "public.json")
        doc.makeWindowControllers()
        guard let um = doc.undoManager, let wc = doc.controller else { print("no undo manager"); return 1 }
        um.groupsByEvent = false
        let m = doc.model
        func child(_ p: Int32, _ key: String) -> Int32 {
            m.children(p).first { m.keyText($0) == key } ?? -1
        }
        func step(_ body: () -> Void) { um.beginUndoGrouping(); body(); um.endUndoGrouping() }
        func save() -> Data { try! doc.data(ofType: "public.json") }

        check(save() == original, "unedited document saves byte-for-byte")

        // Expected result, built with Foundation.
        var expected = try! JSONSerialization.jsonObject(with: original) as! [String: Any]
        expected["version"] = 2
        var items = expected.removeValue(forKey: "items") as! [Any]
        items.removeFirst()
        var first = items[0] as! [String: Any]
        first["name"] = "hello world"
        items[0] = first
        expected["users"] = items
        expected["added"] = ["x": [1, 2]]

        let root = m.root
        step { doc.applyReplace(child(root, "version"), try! m.parseText("2"), name: "Edit Value") }
        step { doc.applyRename(child(root, "items"), to: "users") }
        let users = child(root, "users")
        step { doc.applyRemove(m.children(users)[0]) }
        let item0 = m.children(users)[0]
        // Inline-edit rule: text that isn't valid JSON is stored as a string.
        let typed = (try? m.parseText("hello world")) ?? m.makeString("hello world")
        step { doc.applyReplace(child(item0, "name"), typed, name: "Edit Value") }
        let added = try! m.parseText("{\"x\": [1, 2]}")
        let (o, l) = m.encodeKey("added")
        m.keyOff[added] = o; m.keyLen[added] = l
        step { doc.applyInsert(added, parent: root, after: child(root, "version"), name: "Add Item") }

        let edited = save()
        check(json(edited) == (expected as NSDictionary), "edits match Foundation's result")
        check(String(decoding: edited, as: UTF8.self).contains("\n  \"added\": {\n    \"x\": [\n      1,\n      2\n    ]\n  },"), "new item pretty-printed in place")
        let savedLines = edited.split(separator: 10, omittingEmptySubsequences: false).count - (edited.last == 10 ? 1 : 0)
        check(m.totalLines == savedLines, "line count stays in step with the saved text (\(m.totalLines) vs \(savedLines))")

        step { var s = doc.style; s.indent = 4; doc.applyStyle(s) }
        let four = save()
        check(json(four) == (expected as NSDictionary) && String(decoding: four, as: UTF8.self).contains("\n    \"added\""), "re-indent to 4 spaces")
        step { var s = doc.style; s.indent = 0; doc.applyStyle(s) }
        let mini = save()
        check(json(mini) == (expected as NSDictionary) && !mini.contains(10) || mini.last == 10 && !mini.dropLast().contains(10), "minify")

        var undos = 0
        while um.canUndo { um.undo(); undos += 1 }
        check(undos == 7, "seven undo steps (got \(undos))")
        check(save() == original, "undo everything restores the original bytes")
        while um.canRedo { um.redo() }
        check(save() == mini, "redo everything returns to the minified edit")

        // Search and fold through the window's tree.
        let (hits, _) = m.search("HELLO wor")
        check(hits.count == 1, "case-insensitive search finds the edited value")
        wc.collapseAll(nil)
        let rootKids: [Int32] = m.children(root)
        let foldableKids = rootKids.filter { (k: Int32) -> Bool in m.isContainer(k) && m.count[k] > 0 }.count
        let f0 = wc.folding
        check(f0.regions.count > 1 && f0.folded.count == f0.regions.count - 1 && f0.hidden.count == foldableKids,
              "collapse all folds every block but the root, so its children show (\(f0.hidden.count) of \(foldableKids))")
        wc.expandAll(nil)
        check(wc.folding.folded.isEmpty && wc.folding.hidden.isEmpty, "expand all unfolds everything")

        // Round trip through disk with Save As semantics.
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("bracebox-selftest.json")
        try! doc.write(to: out, ofType: "public.json")
        check(json(try! Data(contentsOf: out)) == (expected as NSDictionary), "written file parses to the expected value")
        try? FileManager.default.removeItem(at: out)

        // Find and replace, through the window controller, on a fresh copy.
        let savedRegex = Finder.useRegex, savedCase = Finder.matchCase
        defer { Finder.useRegex = savedRegex; Finder.matchCase = savedCase }
        let d2 = JSONDocument()
        try! d2.read(from: url, ofType: "public.json")
        d2.makeWindowControllers()
        let wc2 = d2.controller!
        d2.undoManager!.groupsByEvent = false
        let names = (try! JSONSerialization.jsonObject(with: original) as! [String: Any])["items"] as! [[String: Any]]
        Finder.useRegex = true; Finder.matchCase = true
        wc2.searchFor("\"user (\\d+)\"")
        wc2.replaceField.stringValue = "\"person #$1\""
        d2.undoManager!.beginUndoGrouping(); wc2.replaceAll(nil); d2.undoManager!.endUndoGrouping()
        let replaced = try! JSONSerialization.jsonObject(with: try! d2.data(ofType: "public.json")) as! [String: Any]
        let newNames = (replaced["items"] as! [[String: Any]]).map { $0["name"] as! String }
        let wanted = names.map { n -> String in
            let s = n["name"] as! String
            return s.hasPrefix("user ") ? "person #" + s.dropFirst(5) : s
        }
        check(newNames == wanted, "regex Replace All with $1 (\(newNames.filter { $0.hasPrefix("person #") }.count) names)")
        var steps = 0
        let textUndo = wc2.textView.undoManager!
        while textUndo.canUndo { textUndo.undo(); steps += 1 }
        check(steps == 1 && (try! d2.data(ofType: "public.json")) == original, "Replace All undoes in one step (\(steps))")
        Finder.useRegex = false; Finder.matchCase = true
        check(d2.model.search(Finder("OSLO")).nodes.isEmpty && !d2.model.search(Finder("Oslo")).nodes.isEmpty, "match case")
        Finder.matchCase = false
        check(!d2.model.search(Finder("OSLO")).nodes.isEmpty, "ignore case")
        check(Finder("a(", regex: true).error != nil, "invalid regex is reported")
        let ww = Finder("user", regex: false, matchCase: false, wholeWord: true, preserveCase: false)
        check(ww.matches("a user here") && ww.matches("user_x") == false && ww.matches("username") == false
              && ww.matches("(user)"), "whole words")
        check(Finder("us.r", regex: true, matchCase: false, wholeWord: true, preserveCase: false).matches("the user") , "whole words with a regex")
        let pc = Finder("foo", regex: false, matchCase: false, wholeWord: false, preserveCase: true)
        check(pc.replacingAll(in: "foo Foo FOO fOo", with: "bar")?.text == "bar Bar BAR bar"
              && pc.replacingAll(in: "foo Foo FOO", with: "bar")?.count == 3, "preserve case")
        let rx = Finder("(\\w+)@", regex: true, matchCase: false, wholeWord: false, preserveCase: false)
        check(rx.replacingAll(in: "ab@ cd@", with: "<$1>")?.text == "<ab> <cd>", "regex Replace All with groups")
        // Text mode
        wc2.setMode(.text)
        Finder.useRegex = false
        wc2.searchFor("\"version\": 1")
        wc2.replaceField.stringValue = "\"version\": 7"
        wc2.replaceAll(nil)
        let textReplaced = (try? JSONSerialization.jsonObject(with: try! d2.data(ofType: "public.json"))) as? [String: Any]
        check((textReplaced?["version"] as? Int) == 7, "text-mode Replace All")
        // Re-indenting in text mode must leave the text fully left of the line-number ruler.
        wc2.window?.setContentSize(NSSize(width: 900, height: 600))
        wc2.window?.contentView?.layoutSubtreeIfNeeded()
        let indent = NSMenuItem(); indent.tag = 4
        wc2.setIndentation(indent)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        let clip = wc2.textScroll.contentView
        check(clip.contentInsets.left > 0 && abs(clip.bounds.origin.x + clip.contentInsets.left) < 0.5,
              "text stays clear of the line numbers after Indent (x \(clip.bounds.origin.x), ruler \(clip.contentInsets.left))")

        // Sidebar shows the file's folder with the file selected.
        d2.fileURL = url   // as NSDocumentController sets it when opening
        check(wc2.sidebar.root?.standardizedFileURL == url.deletingLastPathComponent().standardizedFileURL
              && wc2.sidebar.current == url, "sidebar shows the file's folder")
        check(wc2.sidebar.backgroundTint == RowRenderer.shared.theme.canvas, "sidebar background is the theme's document colour")
        // A new document's sidebar shows the last folder used.
        let savedLast = UserDefaults.standard.string(forKey: "LastFolder")
        Settings.lastFolder = url.deletingLastPathComponent()
        let fresh = JSONDocument()
        fresh.makeWindowControllers()
        check(fresh.controller!.sidebar.root?.standardizedFileURL == url.deletingLastPathComponent().standardizedFileURL,
              "a new document's sidebar shows the last folder used")
        fresh.close()
        UserDefaults.standard.set(savedLast, forKey: "LastFolder")

        let listed = (0..<wc2.sidebar.outline.numberOfRows).compactMap { (wc2.sidebar.outline.item(atRow: $0) as? FileNode)?.name }
        let folderFiles = (try? FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)) ?? []
        let nonJSON = folderFiles.filter { !$0.hasPrefix(".") && !FileNode.isCompatible(url.deletingLastPathComponent().appendingPathComponent($0))
                                           && !((try? URL(fileURLWithPath: url.deletingLastPathComponent().path + "/" + $0).resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false) }
        check(listed.contains(url.lastPathComponent) && !listed.contains(where: nonJSON.contains),
              "sidebar lists folders and openable files (\(listed.count) shown, \(nonJSON.count) binary files hidden)")
        check(FileNode.looksLikeJSON(URL(fileURLWithPath: "a/app.js.map")) && !FileNode.looksLikeJSON(URL(fileURLWithPath: "a/link.map"))
              && FileNode.looksLikeJSON(URL(fileURLWithPath: "a/composer.lock")) && !FileNode.looksLikeJSON(URL(fileURLWithPath: "a/notes.txt")),
              "JSON file detection (source maps, lock files)")

        if let odd = folderFiles.first(where: nonJSON.contains) {
            let oddURL = url.deletingLastPathComponent().appendingPathComponent(odd)
            wc2.sidebar.current = oddURL
            let ol = wc2.sidebar.outline
            let sel = (ol.item(atRow: ol.selectedRow) as? FileNode)?.name
            wc2.sidebar.current = url
            let gone = !(0..<ol.numberOfRows).contains { (ol.item(atRow: $0) as? FileNode)?.name == odd }
            check(sel == odd && gone, "an open unlisted file still shows, selected, until you switch away")
        }

        // Custom themes: create from a built-in, edit, apply (see-through window), delete.
        let d = UserDefaults.standard
        let savedThemes = d.data(forKey: "CustomThemes"), savedTheme = d.string(forKey: "Theme")
        defer {
            if let savedThemes { d.set(savedThemes, forKey: "CustomThemes") } else { d.removeObject(forKey: "CustomThemes") }
            if let savedTheme { d.set(savedTheme, forKey: "Theme") } else { d.removeObject(forKey: "Theme") }
        }
        var mine = Theme.named("midnight").copy(named: ThemeStore.freshName(from: "Midnight"))
        mine.background = NSColor(hex: "#123456")!
        mine.opacity = 0.6
        mine.frosted = true
        ThemeStore.put(mine)
        Settings.themeID = mine.id
        let applied = RowRenderer.shared.theme
        check(applied.id == mine.id && applied.background.hexString == "#123456" && applied.opacity == 0.6
              && !applied.builtIn && applied.name == "Midnight Copy", "custom theme saved and applied")
        check(wc2.window?.isOpaque == false && wc2.window?.backgroundColor == .clear, "see-through theme makes the window see-through")
        let systemCopy = Theme.system.copy(named: "S")
        check(systemCopy.appearance != nil && systemCopy.key.hexString.count == 7, "copy of System gets fixed colors")
        ThemeStore.remove(mine.id)
        check(Settings.themeID == "system" && !Theme.all.contains(mine) && wc2.window?.isOpaque == true,
              "deleting the current theme falls back to System")

        // Tabs
        let before = wc2.window?.tabbedWindows?.count ?? 1
        wc2.newWindowForTab(nil)
        let after = wc2.window?.tabbedWindows?.count ?? 1
        let newDoc = NSDocumentController.shared.documents.last as? JSONDocument
        check(after == before + 1 && newDoc?.controller?.sidebar.root == wc2.sidebar.root,
              "New Tab adds a tab that browses the same folder (\(before) → \(after) tabs)")

        // Sidebar: select another file and press Return → it opens as a tab of this window.
        let other = url.deletingLastPathComponent().appendingPathComponent("b.json")
        if FileManager.default.fileExists(atPath: other.path) {
            let ol = wc2.sidebar.outline
            let row = (0..<ol.numberOfRows).first { (ol.item(atRow: $0) as? FileNode)?.url.lastPathComponent == "b.json" }
            if let row { ol.selectRowIndexes([row], byExtendingSelection: false) }
            let ret = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: wc2.window?.windowNumber ?? 0,
                                       context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)!
            ol.keyDown(with: ret)
            // A bare executable has no document types, so only the app bundle can finish the open.
            if Bundle.main.bundleURL.pathExtension == "app" {
                let deadline = Date().addingTimeInterval(3)
                var opened: JSONDocument?
                while opened == nil && Date() < deadline {
                    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                    opened = NSDocumentController.shared.documents.first { $0.fileURL?.lastPathComponent == "b.json" } as? JSONDocument
                }
                let tabbed = opened?.controller?.window.map { w in wc2.window?.tabbedWindows?.contains(w) ?? false } ?? false
                check(opened != nil && tabbed, "sidebar opens a file as a tab of the same window")
            } else {
                check(row != nil && wc2.sidebar.lastOpenRequest == other, "Return in the sidebar opens the selected file")
            }
        }

        // Hiding the sidebar must leave no divider behind (it used to linger as a 1 pt line).
        let widthBefore = wc2.sidebar.frame.width
        Settings.showSidebar = false
        wc2.window?.layoutIfNeeded()
        let strayDivider = (wc2.split.layer?.sublayers ?? []).contains { $0.frame.width <= 2 && !$0.isHidden }
        let editorFull = wc2.split.subviews.count == 1 && abs(wc2.split.subviews[0].frame.width - wc2.split.bounds.width) < 0.5
        Settings.showSidebar = true
        wc2.window?.layoutIfNeeded()
        check(!strayDivider && editorFull && abs(wc2.sidebar.frame.width - widthBefore) < 1,
              "hiding the sidebar leaves no divider line; showing restores its width (\(strayDivider) \(editorFull) \(widthBefore) → \(wc2.sidebar.frame.width) of \(wc2.split.bounds.width))")

        // Rename from the sidebar, in a scratch folder.
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("bracebox-rename-\(UUID().uuidString)")
        try? fm.createDirectory(at: dir.appendingPathComponent("sub"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        for n in ["x.json", "w.json", "sub/y.json"] { try? Data("{}".utf8).write(to: dir.appendingPathComponent(n)) }
        func openDoc(_ u: URL) -> JSONDocument {
            let d = JSONDocument()
            try! d.read(from: u, ofType: "public.json")
            d.fileURL = u
            NSDocumentController.shared.addDocument(d)
            d.makeWindowControllers()
            return d
        }
        let dx = openDoc(dir.appendingPathComponent("x.json")), dy = openDoc(dir.appendingPathComponent("sub/y.json"))
        let side = dx.controller!.sidebar
        side.setRoot(dir)
        // In place, as the menu does it: edit the name field and press Return.
        if let node = (0..<side.outline.numberOfRows).compactMap({ side.outline.item(atRow: $0) as? FileNode }).first(where: { $0.name == "x.json" }) {
            side.beginRename(node)
            let field = (side.outline.view(atColumn: 0, row: side.outline.row(forItem: node), makeIfNecessary: false) as? NSTableCellView)?.textField
            let editing = field?.currentEditor() != nil
            field?.currentEditor()?.string = "z.json"
            field?.window?.makeFirstResponder(side.outline)
            let listed = (0..<side.outline.numberOfRows).compactMap { (side.outline.item(atRow: $0) as? FileNode)?.name }
            check(editing && fm.fileExists(atPath: dir.appendingPathComponent("z.json").path)
                  && !fm.fileExists(atPath: dir.appendingPathComponent("x.json").path)
                  && dx.fileURL?.lastPathComponent == "z.json" && listed.contains("z.json") && !listed.contains("x.json"),
                  "rename in place renames the file, the open document and the list")
        } else { check(false, "rename: x.json listed") }
        var refused = false
        do { try FileSidebar.rename(dir.appendingPathComponent("z.json"), to: "w.json") } catch { refused = true }
        check(refused && fm.fileExists(atPath: dir.appendingPathComponent("z.json").path), "rename never replaces an existing file")
        var badRefused = false
        do { try FileSidebar.rename(dir.appendingPathComponent("z.json"), to: "a/b.json") } catch { badRefused = true }
        check(badRefused, "rename refuses names with “/”")
        let caseOK = (try? FileSidebar.rename(dir.appendingPathComponent("z.json"), to: "Z.json")) != nil
        let dirNames = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
        check(caseOK && dirNames.contains("Z.json") && dx.fileURL?.lastPathComponent == "Z.json", "case-only rename (ok \(caseOK), names \(dirNames.sorted()), doc \(dx.fileURL?.lastPathComponent ?? "-"))")
        try? FileSidebar.rename(dir.appendingPathComponent("sub"), to: "sub2")
        check(dy.fileURL?.path == dir.appendingPathComponent("sub2/y.json").path, "renaming a folder moves open documents inside it")
        for d in [dx, dy] { d.close() }

        // Plain text: .txt (and non-JSON-looking files without an extension) open as text, unvalidated.
        let pdir = fm.temporaryDirectory.appendingPathComponent("bracebox-plain-\(UUID().uuidString)")
        try? fm.createDirectory(at: pdir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: pdir) }
        let notes = "Shopping list:\n{ eggs, milk\n- bread ]\n"
        let files: [(String, String)] = [("notes.txt", notes), ("data.txt", "{\"a\": 1}\n"), ("README", "hello\n"),
                                         ("response", "  {\"ok\": true}\n"), ("broken.json", "hello\n")]
        for (n, t) in files { try? Data(t.utf8).write(to: pdir.appendingPathComponent(n)) }
        func kind(_ n: String) -> Bool {
            let u = pdir.appendingPathComponent(n)
            return JSONDocument.looksLikePlainText(url: u, try! ByteStore.read(u))
        }
        check(kind("notes.txt") && kind("data.txt") && kind("README") && !kind("response") && !kind("broken.json"),
              "plain text detection (.txt always; no extension by content; .json never)")
        let pt = JSONDocument()
        let ptURL = pdir.appendingPathComponent("notes.txt")
        try! pt.read(from: ptURL, ofType: "public.plain-text")
        pt.fileURL = ptURL
        pt.fileModificationDate = (try? fm.attributesOfItem(atPath: ptURL.path))?[.modificationDate] as? Date   // as a real open does
        pt.makeWindowControllers()
        let pwc = pt.controller!
        pwc.window?.layoutIfNeeded()
        check(pt.isPlainText && pt.mode == .text && pwc.textView.string == notes && !pwc.errorBannerVisible
              && pwc.statusInfo == "Plain Text" && !pwc.setMode(.tree),
              "a .txt opens as plain text: no tree, no JSON error, status says Plain Text")
        let endRange = NSRange(location: (notes as NSString).length, length: 0)
        if pwc.textView.shouldChangeText(in: endRange, replacementString: "PS: call home\n") {
            pwc.textView.replaceCharacters(in: endRange, with: "PS: call home\n")
            pwc.textView.didChangeText()
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))   // past the (skipped) validation delay
        check(!pwc.errorBannerVisible && String(decoding: try! pt.data(ofType: "public.plain-text"), as: UTF8.self) == notes + "PS: call home\n",
              "edited plain text saves as typed, still without validation")
        pwc.togglePlainText(nil)
        check(!pt.isPlainText && pwc.errorBannerVisible, "View › Plain Text off: the text is checked as JSON (and this isn't)")
        pwc.togglePlainText(nil)
        check(pt.isPlainText && !pwc.errorBannerVisible && pwc.statusInfo == "Plain Text", "…and back on")
        let pj = JSONDocument()
        try! pj.read(from: pdir.appendingPathComponent("data.txt"), ofType: "public.plain-text")
        pj.makeWindowControllers()
        pj.controller!.togglePlainText(nil)
        check(!pj.isPlainText && pj.model.isValid && pj.controller!.folding.kind != nil, "a .txt holding JSON can be switched to JSON (and then folds)")
        pt.close(); pj.close()

        // Shell scripts: by extension or shebang, highlighted, never validated.
        let script = "#!/usr/bin/env bash\n# deploy\nname=\"$USER\"\nif [ -n \"$1\" ]; then\n  echo 'hi' $name 42\nfi\n"
        try? Data(script.utf8).write(to: pdir.appendingPathComponent("deploy.sh"))
        try? Data(script.utf8).write(to: pdir.appendingPathComponent("deploy"))
        try? Data("#!/usr/bin/python3\nprint(1)\n".utf8).write(to: pdir.appendingPathComponent("tool"))
        func syn(_ n: String) -> Syntax? { let u = pdir.appendingPathComponent(n); return Syntax.detect(url: u, try! ByteStore.read(u)) }
        try? Data("#!/usr/bin/ruby\nputs 1\n".utf8).write(to: pdir.appendingPathComponent("rtool"))
        check(syn("deploy.sh") == .shell && syn("deploy") == .shell && syn("tool") == .python && syn("rtool") == nil && syn("notes.txt") == nil,
              "shell scripts detected by .sh or a #! shell line (a #! python line is Python; others nothing)")
        let toks = ShellHighlighter.tokens(script as NSString).map { ((script as NSString).substring(with: $0.0), $0.1) }
        func has(_ t: String, _ k: ShellHighlighter.Kind) -> Bool { toks.contains { $0.0 == t && $0.1 == k } }
        check(has("#!/usr/bin/env bash", .comment) && has("# deploy", .comment) && has("\"$USER\"", .string) && has("$USER", .variable)
              && has("if", .keyword) && has("then", .keyword) && has("fi", .keyword) && has("'hi'", .string) && has("$name", .variable)
              && has("42", .number) && !toks.contains { $0.0 == "name" },
              "shell highlighting: comments, strings, $variables, keywords, numbers")
        // Unified diffs: .diff/.patch (or the content) open as a highlighted Diff, never validated as JSON.
        let patch = "diff --git a/f.json b/f.json\nindex 1..2 100644\n--- a/f.json\n+++ b/f.json\n@@ -1,3 +1,3 @@\n {\n--- \"a\": 1\n+++ \"a\": 2\n }\n"
        try? Data(patch.utf8).write(to: pdir.appendingPathComponent("change.patch"))
        try? Data(patch.utf8).write(to: pdir.appendingPathComponent("change"))
        check(syn("change.patch") == .diff && syn("change") == .diff && syn("notes.txt") == nil, "diffs detected by .patch/.diff or by their content")
        let dl = DiffFileHighlighter.lines(patch as NSString).map { (((patch as NSString).substring(with: $0.0)), $0.1) }
        func dhas(_ t: String, _ k: DiffFileHighlighter.Kind) -> Bool { dl.contains { $0.0 == t && $0.1 == k } }
        check(dhas("diff --git a/f.json b/f.json", .meta) && dhas("--- a/f.json", .file) && dhas("+++ b/f.json", .file) && dhas("@@ -1,3 +1,3 @@", .hunk)
              && dhas("--- \"a\": 1", .removed) && dhas("+++ \"a\": 2", .added) && !dl.contains { $0.0 == " {" || $0.0 == " }" },
              "diff highlighting: headers, hunks, and removed/added lines that look like headers")
        // More languages: detected by extension or content, and tokenized.
        let samples: [(String, String, Syntax)] = [
            ("app.js", "// c\nconst s = `a${x}`; if (/re/.test(s)) return f(1);\n", .javascript),
            ("t.ts", "interface I { id: number }\n", .typescript),
            ("p.html", "<!DOCTYPE html>\n<a href=\"x\">&amp;</a><style>.c { color: #fff; }</style><script>let a = 'b';</script>\n", .html),
            ("s.css", "/* c */\n.card > h1:hover { padding: 12px; color: var(--x) !important; }\n", .css),
            ("i.svg", "<svg viewBox=\"0 0 1 1\"><!-- c --></svg>\n", .svg),
            ("m.mpd", "<?xml version=\"1.0\"?>\n<MPD type=\"static\"></MPD>\n", .dash),
            ("c.yaml", "# c\nname: app\nport: 80\non: true\nlist: [1, two]\n", .yaml),
            ("v.m3u8", "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=300,CODECS=\"avc1\"\nlow.m3u8\n# note\n", .m3u8),
            ("c.vtt", "WEBVTT\n\nNOTE hidden\n\nid1\n00:00:01.000 --> 00:00:02.000 align:start\n<b>Hi</b>\n", .webvtt),
            ("m.srt", "1\n00:00:01,000 --> 00:00:02,000\n<i>Hi</i>\n", .srt),
            ("s.sbv", "0:00:01.000,0:00:02.000\nHi\n", .sbv),
            ("s.ass", "[Events]\n; c\nDialogue: 0,0:00:01.00,0:00:02.00,Default,,0,0,0,,{\\b1}Hi\\Nthere\n", .ass),
            ("t.py", "@cache\ndef f(x=1):  # c\n    return f\"v{x:02d}\" if x is None else r'\\d'\n", .python),
            ("n.md", "# Title\nSome **bold** and `code` and [a](u.html).\n- [x] done\n> quote\n```js\nlet a = 1;\n```\n<!-- c -->\n", .markdown),
        ]
        var detected = true, tokenized = true
        var missing: [String] = []
        for (name, text, kind) in samples {
            try? Data(text.utf8).write(to: pdir.appendingPathComponent(name))
            if syn(name) != kind { detected = false; missing.append("detect \(name)") }
            let ns = text as NSString
            let found = CodeHighlighter.tokens(ns, syntax: kind).map { (ns.substring(with: $0.0), $0.1) }
            func got(_ t: String, _ k: CodeKind) -> Bool {
                let ok = found.contains { $0.0 == t && $0.1 == k }
                if !ok { tokenized = false; missing.append("\(name): \(t)") }
                return ok
            }
            switch kind {
            case .javascript: _ = (got("// c", .comment), got("const", .keyword), got("`a${", .string), got("/re/", .string), got("f", .tag), got("1", .number), got("return", .keyword))
            case .typescript: _ = (got("interface", .keyword), got("I", .tag), got("number", .keyword))
            case .html: _ = (got("DOCTYPE", .keyword), got("a", .tag), got("href", .attribute), got("\"x\"", .string), got("&amp;", .entity), got(".c", .tag), got("color", .attribute), got("#fff", .number), got("'b'", .string), got("let", .keyword))
            case .css: _ = (got("/* c */", .comment), got(".card", .tag), got("h1", .tag), got(":hover", .attribute), got("padding", .attribute), got("12px", .number), got("var", .tag), got("!important", .keyword))
            case .svg: _ = (got("svg", .tag), got("viewBox", .attribute), got("<!-- c -->", .comment))
            case .dash: _ = (got("xml", .keyword), got("MPD", .tag), got("\"static\"", .string))
            case .yaml: _ = (got("# c", .comment), got("name", .tag), got("app", .string), got("80", .number), got("true", .keyword), got("two", .string))
            case .m3u8: _ = (got("#EXTM3U", .tag), got("#EXT-X-STREAM-INF", .tag), got("BANDWIDTH", .attribute), got("300", .number), got("\"avc1\"", .string), got("low.m3u8", .string), got("# note", .comment))
            case .webvtt: _ = (got("WEBVTT", .keyword), got("NOTE hidden", .comment), got("id1", .tag), got("00:00:01.000", .number), got("-->", .punctuation), got("align", .attribute), got("b", .tag))
            case .srt: _ = (got("1", .tag), got("00:00:01,000", .number), got("i", .tag))
            case .sbv: _ = (got("0:00:01.000", .number), got("0:00:02.000", .number))
            case .python: _ = (got("@cache", .attribute), got("def", .keyword), got("f", .tag), got("# c", .comment), got("f\"v{", .string), got(":02d}\"", .string), got("None", .keyword), got("r'\\d'", .string), got("1", .number))
            case .markdown: _ = (got("#", .punctuation), got(" Title", .tag), got("**bold**", .keyword), got("`code`", .string), got("a", .tag), got("u.html", .string), got("[x]", .keyword), got(">", .punctuation), got("```", .punctuation), got("let", .keyword), got("<!-- c -->", .comment))
            case .ass: _ = (got("[Events]", .tag), got("; c", .comment), got("Dialogue", .keyword), got("0:00:01.00", .number), got("{\\b1}", .keyword), got("\\N", .entity))
            default: break
            }
        }
        // By content alone (no extension).
        let sniffs: [(String, Syntax)] = [("#EXTM3U\n#EXTINF:4,\na.ts\n", .m3u8), ("WEBVTT\n\n00:01.000 --> 00:02.000\nx\n", .webvtt),
                                           ("<svg xmlns=\"x\"></svg>", .svg), ("<?xml version=\"1.0\"?><MPD></MPD>", .dash),
                                           ("<!DOCTYPE html><html></html>", .html), ("1\n00:00:01,000 --> 00:00:02,000\nx\n", .srt),
                                           ("[Script Info]\nTitle: x\n", .ass)]
        for (k, (text, kind)) in sniffs.enumerated() {
            let n = "sniff\(k)"
            try? Data(text.utf8).write(to: pdir.appendingPathComponent(n))
            if syn(n) != kind { detected = false; missing.append("sniff \(kind)") }
        }
        check(detected, "JS, TS, HTML, CSS, SVG, DASH, YAML, HLS, WebVTT, SRT, SBV, ASS, Python and Markdown detected by extension or content \(missing.filter { $0.hasPrefix("detect") || $0.hasPrefix("sniff") })")
        check(tokenized, "each of those languages is tokenized into the right kinds \(missing.filter { !$0.hasPrefix("detect") && !$0.hasPrefix("sniff") })")
        let pv = JSONDocument()
        try! pv.read(from: pdir.appendingPathComponent("v.m3u8"), ofType: "public.plain-text")
        pv.makeWindowControllers()
        pv.controller!.window?.layoutIfNeeded()
        let hlsColored = pv.controller!.textView.layoutManager?.temporaryAttribute(.foregroundColor, atCharacterIndex: 0, effectiveRange: nil) != nil
        check(pv.isPlainText && pv.syntax == .m3u8 && pv.controller!.statusInfo.hasSuffix("HLS Playlist") && !pv.controller!.errorBannerVisible && hlsColored,
              "an .m3u8 opens as a highlighted HLS Playlist")

        // Streaming tools.
        do {
            let srt = "1\n00:00:01,000 --> 00:00:02,500\nHello\n\n3\n00:00:03,000 --> 00:00:04,000\n<i>World</i>\n"
            let shifted = SubtitleAnalyzer.retime(srt, syntax: .srt) { $0 + 1.5 }
            check(shifted.contains("00:00:02,500 --> 00:00:04,000") && shifted.contains("00:00:04,500 --> 00:00:05,500"), "subtitles: Shift Timings moves every cue")
            check(SubtitleAnalyzer.renumber(srt).contains("\n2\n00:00:03,000"), "subtitles: Renumber Cues fixes a skipped number")
            let vtt = SubtitleAnalyzer.convert(srt, from: .srt, to: .webvtt)
            check(vtt.hasPrefix("WEBVTT") && vtt.contains("00:00:01.000 --> 00:00:02.500") && vtt.contains("<i>World</i>"), "subtitles: SRT converts to WebVTT")
            let b64 = SCTE35.spliceInsert(eventID: 42, out: true, duration: 30)
            let d = SCTE35(text: b64)
            check(d.error == nil && d.summary.contains("splice_insert") && d.summary.contains("30"), "SCTE-35: a built splice_insert decodes (CRC ok): \(d.summary)")
            check(!AdAnalyzer.fillMacros("https://a.test/t?cb=[CACHEBUSTING]").contains("[CACHEBUSTING]"), "ads: Fill Macros replaces [CACHEBUSTING]")
            let r = StreamAnalyzer.report(for: "#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:6.0,\na.ts\n#EXT-X-ENDLIST\n" as NSString, syntax: .m3u8)
            check(r?.problems.contains { $0.severity == .error && $0.line == 2 } == true, "HLS: a segment longer than the target duration is an error on its line")
            check(DocWindowController.decode(b64)?.title.hasPrefix("SCTE-35") == true, "Decode Selection recognises SCTE-35")
        }

        // Segment inspector: the parsers on the sample segments, and what the playlist says.
        do {
            func waitFor<T>(_ work: @escaping @Sendable () async -> T) -> T? {
                let box = AsyncBox<T>()
                Task.detached { box.value = await work() }
                let deadline = Date().addingTimeInterval(10)
                while box.value == nil && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
                return box.value
            }
            let segs = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../samples/streaming/segments").standardized
            if let initData = try? Data(contentsOf: segs.appendingPathComponent("init.mp4")),
               let seg = try? Data(contentsOf: segs.appendingPathComponent("seg1-emsg.m4s")),
               let ts = try? Data(contentsOf: segs.appendingPathComponent("seg1-scte.ts")) {
                let i = MP4Info.parse([UInt8](initData))
                check(i.tracks.map { $0.codec ?? "" } == ["avc1.4D400B", "mp4a.40.2"] && i.tracks.first?.timescale == 12800,
                      "segments: init segment tracks and codec strings from avcC/esds: \(i.tracks.map { $0.codec ?? "?" })")
                let m = MP4Info.parse([UInt8](seg), initTracks: i.tracks, initTrex: i.trex)
                let v = m.fragments.first { $0.track == 1 }
                check(v?.baseTime == 25600 && v?.ticks == 25600 && v?.firstSync == true, "segments: tfdt/trun give 2.000 s from 2.000 s, starting on a keyframe")
                check(m.events.count == 1 && SegmentProbe.eventText(m.events[0]).contains("time_signal"), "segments: an emsg SCTE-35 event decodes")
                let t = TSInfo.parse([UInt8](ts))
                let video = t.streams[0x100]
                check(video?.codec == "avc1.4D400B" && video?.firstKeyframe == true && abs((video?.duration ?? 0) - 2) < 0.001,
                      "segments: TS video PID codec, keyframe and duration from PTS")
                check(t.events.contains { $0.kind == "SCTE-35" && $0.summary.contains("time_signal") } && t.events.contains { $0.kind == "ID3" && $0.summary.contains("spot-1207") },
                      "segments: TS SCTE-35 section and ID3 timed metadata decode")
                let probe = waitFor { await SegmentProbe.run(segs.appendingPathComponent("seg2.m4s"), context: SegmentContext(line: 14, expectedDuration: 1.7, initURL: segs.appendingPathComponent("init.mp4"))) }
                check(probe?.report.problems.contains { $0.severity == .warning && $0.message.contains("EXTINF says 1.700") } == true, "segments: a wrong EXTINF is flagged against the media")
            } else {
                check(false, "segments: sample segments in samples/streaming/segments")
            }
            let pl = "#EXTM3U\n#EXT-X-TARGETDURATION:2\n#EXT-X-MAP:URI=\"all.mp4\",BYTERANGE=\"700@0\"\n#EXTINF:2.0,\n#EXT-X-BYTERANGE:1000@700\nall.mp4\n#EXTINF:1.5,\n#EXT-X-BYTERANGE:800\nall.mp4\n" as NSString
            let c = SegmentContext.from(pl, syntax: .m3u8, line: 8, segmentURL: URL(string: "https://a.test/all.mp4")!, base: URL(string: "https://a.test/p.m3u8"), links: [])
            check(c.range == 1700..<2500 && c.initRange == 0..<700 && c.initURL?.absoluteString == "https://a.test/all.mp4" && c.expectedDuration == 1.5 && c.targetDuration == 2,
                  "segments: byte ranges (implicit offset), init BYTERANGE and EXTINF from the playlist")
            check(MP4Info.hevcCodec("hvc1", profileTierLevel: [0x01, 0x60, 0, 0, 0, 0x90, 0, 0, 0, 0, 0, 93]) == "hvc1.1.6.L93.90", "segments: HEVC codec string from profile_tier_level")

            // Rendition alignment on playlists written to a folder.
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bb-align-\(ProcessInfo.processInfo.processIdentifier)")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            func media(_ durs: [Double], disc: Int? = nil) -> String {
                "#EXTM3U\n#EXT-X-TARGETDURATION:4\n" + durs.enumerated().map { (k, d) in (k == disc ? "#EXT-X-DISCONTINUITY\n" : "") + "#EXTINF:\(d),\ns\(k).ts\n" }.joined() + "#EXT-X-ENDLIST\n"
            }
            try? media([4, 4, 4, 4, 4, 4], disc: 3).write(to: dir.appendingPathComponent("a.m3u8"), atomically: true, encoding: .utf8)
            try? media([4, 4, 3.5, 4.5, 4, 4], disc: 3).write(to: dir.appendingPathComponent("b.m3u8"), atomically: true, encoding: .utf8)
            try? media([4, 4, 4, 4, 4, 4]).write(to: dir.appendingPathComponent("c.m3u8"), atomically: true, encoding: .utf8)
            let master = "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=3000000,RESOLUTION=1280x720\na.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=1000000,RESOLUTION=640x360\nb.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=500000,RESOLUTION=480x270\nc.m3u8\n"
            let masterURL = dir.appendingPathComponent("master.m3u8")
            if let ar = waitFor({ await RenditionAlignment.run(master, base: masterURL) }) {
                check(ar.problems.contains { $0.line == 4 && $0.message.contains("don't line up") && $0.message.contains("00:00:11.500") },
                      "alignment: a drifted boundary is an error on that variant's line")
                check(ar.problems.contains { $0.line == 6 && $0.message.contains("Discontinuities") } && !ar.problems.contains { $0.line == 2 },
                      "alignment: a missing discontinuity is caught; the reference is clean")
            } else {
                check(false, "alignment: the check finishes")
            }
            try? FileManager.default.removeItem(at: dir)

            // DASH: the segment plan, the alignment check and what the inline player is given.
            let alignDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../samples/streaming/align").standardized
            if let mp = try? String(contentsOf: alignDir.appendingPathComponent("multi-period.mpd"), encoding: .utf8) {
                let base = alignDir.appendingPathComponent("multi-period.mpd")
                let plan = DASHPlan.build(mp, base: base)
                let p1 = plan.periods.first?.adaptations.first?.reps
                let r360 = p1?.first { $0.id == "360p" }
                let last = plan.periods.last?.adaptations.first?.reps.first
                check(plan.periods.map(\.start) == [0, 60, 75] && r360?.segments.count == 15 && r360?.segments[6].start == 23.6
                      && last?.segments.first?.start == 0 && last?.segments.first?.url.lastPathComponent == "1080p-60000.m4s",
                      "DASH: periods, timelines and presentationTimeOffset in the segment plan")
                if let ar = waitFor({ await RenditionAlignment.run(mp, base: base) }) {
                    check(ar.problems.contains { $0.severity == .error && $0.line == 20 && $0.message.contains("segmentAlignment") }
                          && ar.problems.contains { $0.severity == .warning && $0.line == 27 && $0.message.contains("before its period") },
                          "DASH alignment: a drifting Representation and audio ending early")
                }
                let json = plan.playerJSON { u, _ in "bbdash://local/seg/" + u.lastPathComponent }
                let o = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
                let periods = o?["periods"] as? [[String: Any]]
                check(periods?.count == 3 && (periods?[0]["video"] as? [Any])?.count == 3 && (o?["duration"] as? Double) == 135,
                      "DASH player: the plan it's given")
            } else {
                check(false, "DASH: samples/streaming/align/multi-period.mpd")
            }
            let list = """
            <MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static" mediaPresentationDuration="PT10S"><BaseURL>https://cdn.test/a/</BaseURL>
            <Period><AdaptationSet mimeType="video/mp4"><Representation id="v" bandwidth="1" codecs="avc1.4d401e"><BaseURL>v.mp4</BaseURL>
            <SegmentList timescale="1" duration="4"><Initialization range="0-99"/><SegmentURL mediaRange="100-199"/><SegmentURL mediaRange="200-299"/><SegmentURL mediaRange="300-399"/></SegmentList>
            </Representation></AdaptationSet></Period></MPD>
            """
            let lp = DASHPlan.build(list, base: nil).allReps.first
            check(lp?.segments.map(\.duration) == [4, 4, 2] && lp?.segments[1].range == 200..<300 && lp?.initRange == 0..<100
                  && lp?.segments[0].url.absoluteString == "https://cdn.test/a/v.mp4",
                  "DASH: SegmentList byte ranges, BaseURLs, and the last segment ending with the period")
            let ast = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-11))
            let live = """
            <MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="dynamic" availabilityStartTime="\(ast)" timeShiftBufferDepth="PT6S"><Period start="PT0S">
            <AdaptationSet mimeType="video/mp4"><SegmentTemplate timescale="1" duration="2" startNumber="10" media="s$Number$.m4s"/>
            <Representation id="v" bandwidth="1"/></AdaptationSet></Period></MPD>
            """
            let lv = DASHPlan.build(live, base: URL(string: "https://cdn.test/x.mpd")).allReps.first
            check(lv?.segments.last?.number == 14 && lv?.segments.count == 3, "DASH: a live numbered template's window ends at the live edge (\(lv?.segments.map { $0.number ?? 0 } ?? []))")

            // Subtitles and captions: the manifest cards, the decoders, the players' tracks.
            let capDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../samples/streaming/captions").standardized
            func bytes(_ n: String) -> [UInt8] { (try? Data(contentsOf: capDir.appendingPathComponent(n))).map { [UInt8]($0) } ?? [] }
            let badMaster = """
            #EXTM3U
            #EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="s",NAME="English",LANGUAGE="en",URI="en.m3u8"
            #EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="s",NAME="English forced",LANGUAGE="en",FORCED=YES,URI="enf.m3u8"
            #EXT-X-MEDIA:TYPE=CLOSED-CAPTIONS,GROUP-ID="c",NAME="CC",LANGUAGE="en",INSTREAM-ID="CC5"
            #EXT-X-STREAM-INF:BANDWIDTH=1000000,RESOLUTION=640x360,CODECS="avc1.4d401e",SUBTITLES="s",CLOSED-CAPTIONS="c"
            a.m3u8
            #EXT-X-STREAM-INF:BANDWIDTH=2000000,RESOLUTION=1280x720,CODECS="avc1.4d401f",CLOSED-CAPTIONS=NONE
            b.m3u8
            """
            let bm = HLSAnalyzer.report(badMaster as NSString)
            let subsCard = bm.cards.contains { if case .table(let t, _, let rows, _) = $0 { return t == "Subtitles & captions" && rows.count == 3 }; return false }
            check(subsCard && bm.problems.contains { $0.line == 2 && $0.message.contains("AUTOSELECT") }
                  && bm.problems.contains { $0.line == 3 && $0.message.contains("CC5") }
                  && bm.problems.contains { $0.severity == .error && $0.message.contains("CLOSED-CAPTIONS=NONE") }
                  && bm.problems.contains { $0.line == 6 && $0.message.contains("no SUBTITLES group") },
                  "captions: HLS subtitle and caption renditions, forced without AUTOSELECT, bad INSTREAM-ID, NONE on some variants")
            let ceaOK = CaptionInfo.parseCEA("CC1=eng;CC3=deu", is708: false).map { "\($0.channel)=\($0.lang ?? "")" } == ["CC1=eng", "CC3=deu"]
                && CaptionInfo.parseCEA("eng;spa", is708: false).map(\.channel) == ["CC1", "CC3"]
                && CaptionInfo.parseCEA("1=lang:eng;2=lang:deu,war:1", is708: true).map { $0.lang ?? "" } == ["eng", "deu"]
                && CaptionInfo.parseCEA("CC9=eng", is708: false).isEmpty
            let capMPD = (try? String(contentsOf: capDir.appendingPathComponent("captions.mpd"), encoding: .utf8)) ?? ""
            let dm = DASHAnalyzer.report(capMPD as NSString)
            let dashRows = dm.cards.compactMap { c -> Int? in if case .table(let t, _, let rows, _) = c, t == "Subtitles & captions" { return rows.count }; return nil }.first
            check(ceaOK && dashRows == 5 && dm.problems.filter({ $0.severity != .info }).isEmpty,
                  "captions: DASH text AdaptationSets and the cea-608 Accessibility descriptor (\(dashRows ?? 0) tracks)")

            var dec = CEA608()
            for (i, p) in CEA608.popOnPairs(["HELLO", "WORLD"]).enumerated() { dec.feed(field: 0, p.0, p.1, time: Double(i) / 30) }
            let shownAt = Double(CEA608.popOnPairs(["HELLO", "WORLD"]).count - 2) / 30
            for p in CEA608.clearPairs { dec.feed(field: 0, p.0, p.1, time: 2) }
            dec.finish(time: 3)
            check(dec.cues.count == 1 && dec.cues[0].text == "HELLO\nWORLD" && abs(dec.cues[0].start - shownAt) < 0.001 && dec.cues[0].end == 2 && dec.cues[0].row == 12,
                  "captions: CEA-608 pop-on (doubled control codes, PACs, EOC, EDM) \(dec.cues.map(\.text))")
            let ts0 = CaptionExtract.fromTS(bytes("video0.ts"))
            check(ts0?.cues.first.map { $0.channel == "CC1" && $0.text == "HELLO FROM CC1" && abs($0.start - (1.4 + 14.0 / 30)) < 0.01 && abs($0.end - 3.4) < 0.01 } == true
                  && ts0?.cues.contains { $0.channel == "CC3" && $0.text.hasPrefix("ROLL ONE") } == true,
                  "captions: CEA-608 from the H.264 SEI of an MPEG-TS segment, pop-on and roll-up")
            let wInit = MP4Info.parse(bytes("wvtt-en-init.mp4"))
            let w2 = bytes("wvtt-en-2.m4s")
            let wc = CaptionExtract.fromMP4(MP4Info.parse(w2, initTracks: wInit.tracks, initTrex: wInit.trex), bytes: w2).first?.cues
            let tInit = MP4Info.parse(bytes("ttml-es-init.mp4"))
            let t1 = bytes("ttml-es-1.m4s")
            let tc = CaptionExtract.fromMP4(MP4Info.parse(t1, initTracks: tInit.tracks, initTrex: tInit.trex), bytes: t1).first?.cues
            check(wc?.map(\.text) == ["Subtitle one", "Subtitle two\nacross a boundary"] && wc?.first?.end == 2.5 && wc?.last?.start == 3 && wc?.last?.end == 4
                  && tc?.map(\.text) == ["Subtítulo uno"] && tc?.first?.start == 0.5,
                  "captions: WebVTT (wvtt) and TTML (stpp) samples in fMP4")
            let vtt = CaptionExtract.fromText(String(decoding: bytes("subs-en-1.vtt"), as: UTF8.self))
            check(vtt?.cues.count == 2 && abs((vtt?.timestampMap.flatMap(CaptionExtract.timestampOffset) ?? 0) - 1.4) < 1e-9, "captions: a WebVTT segment and its X-TIMESTAMP-MAP")
            let capPlan = DASHPlan.build(capMPD, base: capDir.appendingPathComponent("captions.mpd"))
            let tracks = DASHTextFeeder.tracks(of: capPlan)
            check(tracks.map(\.kind) == ["captions", "captions", "subtitles", "subtitles", "captions"] && tracks.first?.key == "cc|CC1",
                  "captions: the DASH player's tracks (\(tracks.map(\.label)))")

            // Thumbnails: an I-frame playlist's byte ranges, a TS keyframe, a JPEG tile.
            let iframes = ThumbnailSources.media(String(decoding: bytes("iframes.m3u8"), as: UTF8.self), base: capDir.appendingPathComponent("iframes.m3u8"), own: true)
            let first = iframes.items.first
            var pic: CGImage?
            if let f = first, let r = f.range { if case .success(let p) = KeyframeDecoder.ts(Array(bytes(f.url.lastPathComponent)[r])) { pic = p.image } }
            var tile: CGImage?
            if case .success(let p) = KeyframeDecoder.tile(bytes("tiles.jpg"), (1, 2, 4, 3)) { tile = p.image }
            check(iframes.kind == .iframes && iframes.items.count == 12 && iframes.items[5].time == 5 && pic?.width == 160 && pic?.height == 90 && tile?.width == 160,
                  "thumbnails: I-frame playlist byte ranges decode to 160×90 keyframes; a sprite's tile")
            let dashThumbs = ThumbnailSources.dash(capPlan)
            check(dashThumbs?.kind == .tiles && dashThumbs?.items.count == 12 && dashThumbs?.items[7].tile.map { $0.col == 3 && $0.row == 1 } == true,
                  "thumbnails: a DASH thumbnail_tile AdaptationSet")
            check(LocalServer.range("0-99", count: 500) == 0..<100 && LocalServer.range("-10", count: 50) == 40..<50 && LocalServer.range("600-", count: 500) == nil,
                  "local preview server: Range requests")
        }
        pv.close()
        let pd = JSONDocument()
        try! pd.read(from: pdir.appendingPathComponent("change.patch"), ofType: "public.patch-file")
        pd.makeWindowControllers()
        pd.controller!.window?.layoutIfNeeded()
        let tinted = pd.controller!.textView.layoutManager?.temporaryAttribute(.backgroundColor, atCharacterIndex: (patch as NSString).range(of: "+++ \"a").location, effectiveRange: nil) != nil
        check(pd.isPlainText && pd.syntax == .diff && pd.controller!.statusInfo == "Diff" && !pd.controller!.errorBannerVisible && tinted,
              "a .patch file opens as a highlighted Diff")
        pd.close()
        let sh = JSONDocument()
        let shURL = pdir.appendingPathComponent("deploy")
        try! sh.read(from: shURL, ofType: "public.plain-text")
        sh.makeWindowControllers()
        let swc = sh.controller!
        swc.window?.layoutIfNeeded()
        var colored = false
        if let lm = swc.textView.layoutManager {
            colored = lm.temporaryAttribute(.foregroundColor, atCharacterIndex: 0, effectiveRange: nil) != nil
        }
        check(sh.isPlainText && sh.syntax == .shell && swc.statusInfo == "Shell Script" && !swc.errorBannerVisible && colored,
              "a script without an extension opens as a highlighted Shell Script")
        chmod(shURL.path, 0o755)
        sh.fileURL = shURL
        do {
            try sh.writeSafely(to: shURL, ofType: "public.plain-text", for: .saveOperation)
        } catch { print("  save error", error) }
        let perms = ((try? fm.attributesOfItem(atPath: shURL.path))?[.posixPermissions] as? Int) ?? 0
        check(perms & 0o111 == 0o111 && (try? String(contentsOf: shURL, encoding: .utf8)) == script,
              "saving a script keeps it executable (mode \(String(perms, radix: 8)))")
        sh.close()
        let pListed = Set((try? fm.contentsOfDirectory(atPath: pdir.path)) ?? []).filter { FileNode.isCompatible(pdir.appendingPathComponent($0)) }
        try? Data([0x89, 0x50, 0x4E, 0x47, 0, 0, 1]).write(to: pdir.appendingPathComponent("blob"))
        try? Data([1, 2]).write(to: pdir.appendingPathComponent("pic.png"))
        check(pListed.isSuperset(of: ["notes.txt", "README", "deploy.sh", "deploy", "tool", "broken.json"])
              && !FileNode.isCompatible(pdir.appendingPathComponent("blob")) && !FileNode.isCompatible(pdir.appendingPathComponent("pic.png")),
              "the sidebar lists every text file BraceBox can open, not binaries")

        // JSON in Text mode is colored (visible lines), plain text isn't.
        let jd = JSONDocument()
        try! jd.read(from: url, ofType: "public.json")
        jd.makeWindowControllers()
        let jwc = jd.controller!
        jwc.window?.setContentSize(NSSize(width: 900, height: 600))
        jwc.window?.layoutIfNeeded()
        jwc.setMode(.text)
        jwc.window?.layoutIfNeeded()
        jwc.updateHighlighting(now: true)
        let jtext = jwc.textView.string as NSString
        let keyAt = jtext.range(of: "\"").location
        let lmJ = jwc.textView.layoutManager!
        let keyColor = lmJ.temporaryAttribute(.foregroundColor, atCharacterIndex: keyAt, effectiveRange: nil) as? NSColor
        let jsample = "{\"a\": [1, -2.5e3, true, null, \"x\\\"y\"]}" as NSString
        let jt = JSONHighlighter.tokens(jsample, in: NSRange(location: 0, length: jsample.length))
        let kinds = jt.map { $0.1 }
        check(keyColor == RowRenderer.shared.theme.key && kinds.contains(.key) && kinds.filter { $0 == .number }.count == 2
              && kinds.filter { $0 == .literal }.count == 2 && kinds.contains(.string),
              "JSON in Text mode is colored: keys, strings, numbers, literals (key color set: \(keyColor != nil))")
        // Dropped files open; dropped folders go to the sidebar; the text view doesn't take file paths.
        let dropDir = fm.temporaryDirectory.appendingPathComponent("bracebox-drop-\(UUID().uuidString)")
        try? fm.createDirectory(at: dropDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dropDir) }
        let dropFile = dropDir.appendingPathComponent("dropped.json")
        try? Data("{}".utf8).write(to: dropFile)
        let pb = NSPasteboard(name: NSPasteboard.Name("bracebox-test-\(UUID().uuidString)"))
        pb.clearContents()
        pb.writeObjects([dropFile as NSURL, dropDir as NSURL])
        let textBefore = jwc.textView.string
        let handled = FileDrop.handle(FileDrop.urls(pb), in: jwc.window, compare: false)
        check(handled && FileDrop.lastOpened.map(\.lastPathComponent) == ["dropped.json"]
              && jwc.sidebar.root?.standardizedFileURL == dropDir.standardizedFileURL && jwc.textView.string == textBefore
              && jwc.textView is DropTextView && jwc.window?.contentView is DropView,
              "dropping files opens them (folders go to the sidebar), the text stays as it was")
        pb.releaseGlobally()
        jd.close()

        // The search field shows the match count; it follows Next.
        do {
            let sd = JSONDocument()
            try! sd.read(from: url, ofType: "public.json")
            sd.makeWindowControllers()
            let swc2 = sd.controller!
            let field = swc2.window?.toolbar?.items.compactMap { ($0 as? NSSearchToolbarItem)?.searchField }.first as? CountingSearchField
            field?.stringValue = "user"
            swc2.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
            RunLoop.main.run(until: Date().addingTimeInterval(0.6))
            let first = field?.countText ?? "-"
            swc2.findNext(nil)
            let second = field?.countText ?? "-"
            field?.stringValue = "zzzz-nothing"
            swc2.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
            RunLoop.main.run(until: Date().addingTimeInterval(0.6))
            let none = field?.countText ?? "-"
            field?.stringValue = ""
            swc2.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
            RunLoop.main.run(until: Date().addingTimeInterval(0.6))
            check(field != nil && first.hasPrefix("1 of ") && second.hasPrefix("2 of ") && none == "0" && field?.countText == "",
                  "search field shows the match count (\(first), then \(second), \(none) for no matches)")
            sd.close()
        }

        // A new document is blank and neutral, then follows what's typed until it's saved.
        do {
            let nd = JSONDocument()
            nd.makeWindowControllers()
            let nwc = nd.controller!
            check(nwc.textView.string.isEmpty && nd.isPlainText && nd.syntax == nil && nd.isNeutral && !nd.isDocumentEdited,
                  "a new document is empty plain text, with no language")
            check(nwc.statusInfo.isEmpty || !nwc.statusInfo.contains("JSON"), "…and the status bar doesn't call it JSON")
            check(nd.suggestedExtension == "txt", "a blank document suggests .txt when saved")
            nwc.textView.insertText("{\"a\": [1, 2]}", replacementRange: NSRange(location: 0, length: 0))
            check(!nd.isPlainText && nd.isNeutral && nd.suggestedExtension == "json", "typing { makes it JSON (saved as .json)")
            RunLoop.main.run(until: Date().addingTimeInterval(0.5))
            check(nwc.statusInfo.contains("Valid JSON"), "…and it's validated (\(nwc.statusInfo))")
            check(String(decoding: try! nd.data(ofType: "public.json"), as: UTF8.self) == "{\"a\": [1, 2]}", "…and saves as typed")
            nwc.textView.insertText("\n", replacementRange: NSRange(location: 1, length: 0))
            nwc.textView.insertText("    ", replacementRange: NSRange(location: 2, length: 0))
            RunLoop.main.run(until: Date().addingTimeInterval(0.5))
            check(nwc.statusInfo.contains("4 spaces") && String(decoding: try! nd.data(ofType: "public.json"), as: UTF8.self).hasPrefix("{\n    \"a\""),
                  "…typed with 4-space indents, it saves that way (\(nwc.statusInfo))")
            nwc.textView.selectAll(nil)
            nwc.textView.insertText("#!/bin/bash\necho hi\n", replacementRange: nwc.textView.selectedRange())
            check(nd.isPlainText && nd.syntax == .shell && nd.suggestedExtension == "sh", "pasting a script over it makes it a shell script")
            nwc.textView.selectAll(nil)
            nwc.textView.insertText("<svg xmlns=\"http://www.w3.org/2000/svg\">\n</svg>\n", replacementRange: nwc.textView.selectedRange())
            check(nd.syntax == .svg, "…or SVG")
            nwc.textView.selectAll(nil)
            nwc.textView.delete(nil)
            check(nd.isPlainText && nd.syntax == nil, "clearing it makes it neutral plain text again")
            nwc.textView.insertText("name: app\nport: 1\n", replacementRange: NSRange(location: 0, length: 0))
            nd.fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("bracebox-neutral-\(getpid()).yaml")
            check(!nd.isNeutral && nd.syntax == .yaml, "saving it as .yaml settles it as YAML")
            nwc.textView.insertText("{", replacementRange: NSRange(location: 0, length: 0))
            check(nd.isPlainText && nd.syntax == .yaml, "once saved, typing no longer changes its language")
            nd.fileURL = nil
            nd.close()
            // Minified JSON pasted into a new document is pretty-printed (and saves that way).
            let pd = JSONDocument()
            pd.makeWindowControllers()
            let pwc = pd.controller!
            let pb = NSPasteboard.general
            let savedPB = pb.string(forType: .string)
            let mini = #"{"id":7,"tags":["a","b"],"on":true}"#
            pb.clearContents(); pb.setString(mini, forType: .string)
            pwc.textView.paste(nil)
            let pretty = "{\n  \"id\": 7,\n  \"tags\": [\n    \"a\",\n    \"b\"\n  ],\n  \"on\": true\n}\n"
            check(pwc.textView.string == pretty && !pd.isPlainText, "minified JSON pasted into a new document is pretty-printed")
            RunLoop.main.run(until: Date().addingTimeInterval(0.5))
            check(String(decoding: try! pd.data(ofType: "public.json"), as: UTF8.self) == pretty && pwc.statusInfo.contains("2 spaces"),
                  "…and saves pretty-printed (\(pwc.statusInfo))")
            pwc.textView.undoManager?.undo()
            check(pwc.textView.string.isEmpty, "undo takes the paste back in one step")
            pwc.textView.insertText("x ", replacementRange: NSRange(location: 0, length: 0))
            pwc.textView.paste(nil)
            check(pwc.textView.string == "x " + mini, "pasted next to other text, it goes in as is")
            pwc.textView.selectAll(nil)
            pb.clearContents(); pb.setString("[1,2", forType: .string)
            pwc.textView.paste(nil)
            check(pwc.textView.string == "[1,2", "invalid JSON is pasted as is")
            if let savedPB { pb.clearContents(); pb.setString(savedPB, forType: .string) }
            pd.close()
            // A file opened from disk is never neutral.
            check(!doc.isNeutral, "an opened file has its language from the start")
        }

        // CSV: read leniently, shown as a table, and only the edited cells change.
        do {
            func grid(_ s: String) -> [[String]] { let t = DelimitedText(s as NSString); return (0..<t.rows).map { t.fields($0).map(\.value) } }
            check(grid("a,b\r\n1,\"x, \"\"y\"\"\"\r\n,\r\n") == [["a", "b"], ["1", "x, \"y\""], ["", ""]], "csv: quotes, CRLF and empty fields")
            check(grid("a,b\n\"1\n2\",3") == [["a", "b"], ["1\n2", "3"]] && DelimitedText("a\n\"1\n2\"\nz" as NSString).lines == [1, 2, 4], "csv: line breaks in quotes, with the right line numbers")
            check(grid("name;x;y\na;1,5;2,5\nb;3,5;4,5\n") == [["name", "x", "y"], ["a", "1,5", "2,5"], ["b", "3,5", "4,5"]], "csv: semicolons, with decimal commas")
            check(grid("a\tb, c\n1\t2\n")[0] == ["a", "b, c"] && grid("sep=|\na|b\n") == [["a", "b"]] && grid("a\rb\r") == [["a"], ["b"]] && grid("") == [], "csv: tabs, sep= lines, old Mac line breaks, nothing")
            let broken = DelimitedText("a,b\nc,\"d\ne,f\n" as NSString)
            check(broken.rows == 3 && broken.unclosed == 1 && broken.fields(2).map(\.value) == ["e", "f"] && broken.set([2: [0: "x"]]) == nil, "csv: a quote that's never closed doesn't swallow the rest")
            let yes = ["1", "-3.5", "1,234.50", "1 234,5", "$9.99", "12 %", "1e-5", "(5)", "0.5", ".5", "0", "€ 12"], no = ["", "-", "1.2.3", "2024-01-02", "007", "070 123 45 67", "12:30", "1a", "e5", "1,2,3", "$"]
            check(yes.filter { !DelimitedText.isNumber($0) }.isEmpty && no.filter(DelimitedText.isNumber).isEmpty, "csv: what's a number (\(yes.filter { !DelimitedText.isNumber($0) }) \(no.filter(DelimitedText.isNumber)))")
            check(DelimitedText.sum(["0.1", "0.2", ""], decimalComma: false) == Decimal(string: "0.3") && DelimitedText.sum(["1,5", "1"], decimalComma: true) == Decimal(string: "2.5")
                  && DelimitedText.sum(["1,500", "1"], decimalComma: false) == nil && DelimitedText.sum(["1.500", "1,5"], decimalComma: true) == nil && DelimitedText.sum(["1", "x"], decimalComma: false) == nil, "csv: sums only what can be read one way")
            check(DelimitedText("id,name\n1,a" as NSString).looksHeaded && DelimitedText("land,2020,2021\nx,1,2" as NSString).looksHeaded && !DelimitedText("1,a\n2,b" as NSString).looksHeaded, "csv: tells a header from data")

            // Any text, any edit: the cell gets the value, every other cell keeps its own.
            var seed: UInt64 = 42
            func random(_ n: Int) -> Int { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Int((seed >> 33) % UInt64(n)) }
            let bits = ["a", "b", ",", ",", "\"", "\"\"", "\n", "\r\n", " ", "å", "👍", "1", "\",", ",\""], values = ["", "x", "a,b", "q\"q", "l1\nl2", "👎", " "]
            var wrong: [String] = [], tried = 0
            for _ in 0..<4000 {
                let s = (0..<(1 + random(24))).map { _ in bits[random(bits.count)] }.joined()
                let t = DelimitedText(s as NSString, delimiter: 0x2C)
                guard t.rows > 0 else { continue }
                let r = random(t.rows + 1), c = random(t.columns + 1), v = values[random(values.count)]
                guard let e = t.set([r: [c: v]]) else { if t.unclosed == nil { wrong.append("refused \(s.debugDescription)") }; continue }
                tried += 1
                let after = DelimitedText((s as NSString).replacingCharacters(in: e.range, with: e.text) as NSString, delimiter: 0x2C)
                var want = (0..<t.rows).map { t.fields($0).map(\.value) }
                if r == want.count { want.append([String](repeating: "", count: max(t.columns, c + 1))) }
                while want[r].count <= c { want[r].append("") }
                want[r][c] = v
                let got = (0..<after.rows).map { after.fields($0).map(\.value) }
                if got != want { wrong.append("\(s.debugDescription) [\(r),\(c)]=\(v.debugDescription) → \(got)") }
            }
            check(wrong.isEmpty && tried > 2000, "csv: \(tried) random edits change their cell and nothing else \(wrong.prefix(3))")

            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bracebox-csv-\(getpid())")
            try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            func opened(_ bytes: Data, _ name: String = "a.csv") -> (JSONDocument, DocWindowController) {
                let u = dir.appendingPathComponent(name)
                try! bytes.write(to: u)
                let d = JSONDocument()
                try! d.read(from: u, ofType: "public.comma-separated-values-text")
                d.fileURL = u
                d.makeWindowControllers()
                d.controller!.window!.contentView!.layoutSubtreeIfNeeded()
                return (d, d.controller!)
            }
            func data(_ d: JSONDocument) -> Data { try! d.data(ofType: "public.comma-separated-values-text") }
            func saved(_ d: JSONDocument) -> String { String(decoding: data(d), as: UTF8.self) }
            func wait(_ s: Double = 0.05) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
            func mouse(_ wc: DocWindowController, _ row: Int, _ column: Int, clicks: Int = 1, _ flags: NSEvent.ModifierFlags = []) {
                let e = NSEvent.mouseEvent(with: .leftMouseDown, location: wc.table.center(row, column), modifierFlags: flags, timestamp: 0,
                                           windowNumber: wc.window!.windowNumber, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1)!
                wc.table.part(row).mouseDown(with: e)
            }
            func key(_ wc: DocWindowController, _ code: UInt16, _ c: String = "", _ flags: NSEvent.ModifierFlags = []) {
                wc.table.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: wc.window!.windowNumber,
                                                        context: nil, characters: c, charactersIgnoringModifiers: c, isARepeat: false, keyCode: code)!)
            }
            func type(_ wc: DocWindowController, _ s: String) { wc.table.editorView.insertText(s, replacementRange: NSRange(location: NSNotFound, length: 0)) }

            let text = "id,name,amount\r\n1,\"Ann\",10.5\r\n2, Bo ,20\r\n3,\"C, D\"\r\n"
            let (d, wc) = opened(Data(text.utf8))
            let t = wc.table
            check(d.syntax == .csv && wc.showsTable && !t.isHidden && wc.textScroll.isHidden && t.headed, "csv: a .csv file opens as a table")
            check(saved(d) == text && !d.isDocumentEdited && t.summary == "3 rows, 3 columns", "csv: …untouched by that (\(t.summary))")
            check(t.numeric == [true, false, true] && t.scroll.frame.minY >= wc.editorArea.safeAreaInsets.top, "csv: number columns found, table below the toolbar")
            mouse(wc, 1, 1)
            check(t.summary == "Line 2   ·   name" && wc.window?.firstResponder === t, "csv: a click selects a cell (\(t.summary))")
            check((wc.textView.string as NSString).substring(with: wc.textView.selectedRange()) == "\"Ann\"", "csv: …and puts the text's cursor there")
            mouse(wc, 1, 1, clicks: 2)
            check(t.editing == .init(row: 1, column: 1) && t.editorView.string == "Ann" && wc.window?.firstResponder === t.editorView, "csv: a double-click edits it, without the quotes")
            type(wc, "a \"B\"")
            check(d.isDocumentEdited && saved(d) == text, "csv: an edit under way counts as a change")
            t.editorView.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
            check(!d.isDocumentEdited && t.editing == nil && saved(d) == text, "csv: Esc drops it")
            mouse(wc, 1, 1, clicks: 2)
            type(wc, "a \"B\"")
            t.editorView.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            check(saved(d) == text.replacingOccurrences(of: "\"Ann\"", with: "\"Anna \"\"B\"\"\"") && t.selection?.head == .init(row: 2, column: 1), "csv: Return writes it and moves down (\(saved(d).debugDescription))")
            t.undo(nil)
            mouse(wc, 1, 1, clicks: 2)
            type(wc, "x")
            wait(0.3)
            check(d.isDocumentEdited, "csv: the undone text being clean doesn't hide an edit under way")
            t.editorView.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
            check(saved(d) == text && !d.isDocumentEdited && t.selection?.head == .init(row: 1, column: 1), "csv: undo takes it back, in one step")
            key(wc, 7, "x")
            t.editorView.doCommand(by: #selector(NSResponder.insertTab(_:)))
            check(saved(d).contains("1,\"x\",10.5") && t.selection?.head == .init(row: 1, column: 2), "csv: typing replaces the cell, Tab goes on")
            t.undo(nil)
            mouse(wc, 3, 2)
            key(wc, 18, "7")
            d.controller?.commitCell()
            check(saved(d).hasSuffix("3,\"C, D\",7\r\n"), "csv: a missing field is added")
            t.undo(nil)
            mouse(wc, 1, 2); mouse(wc, 2, 2, .shift)
            check(t.summary == "2 × 1 cells selected   ·   Sum \(Decimal(string: "30.5")!.formatted())", "csv: a range shows its sum (\(t.summary))")
            let pb = NSPasteboard.general, savedPB = pb.string(forType: .string)
            mouse(wc, 2, 1); mouse(wc, 3, 2, .shift)
            t.copy(nil)
            check(pb.string(forType: .string) == " Bo \t20\nC, D\t", "csv: copies cells as tab-separated text")
            key(wc, 51)
            check(saved(d) == "id,name,amount\r\n1,\"Ann\",10.5\r\n2,,\r\n3,\"\"\r\n", "csv: ⌫ clears them (\(saved(d).debugDescription))")
            t.undo(nil)
            pb.clearContents(); pb.setString("p\tq\nr,s\tt\n", forType: .string)
            mouse(wc, 3, 1)
            t.paste(nil)
            check(saved(d).hasSuffix("3,\"p\",q\r\n,\"r,s\",t\r\n") && t.selection?.rows == 3...4, "csv: pasted cells spread out, adding a row (\(saved(d).debugDescription))")
            t.undo(nil)
            if let savedPB { pb.clearContents(); pb.setString(savedPB, forType: .string) }
            mouse(wc, 2, 0)
            t.insertRowBelow(nil)
            check(saved(d).contains("20\r\n,,\r\n3,") && t.selection?.head.row == 3, "csv: adds a row")
            t.deleteRows(nil)
            check(saved(d) == text, "csv: deletes a row")
            while d.isDocumentEdited, wc.textView.undoManager?.canUndo == true { t.undo(nil) }
            mouse(wc, 0, 1, clicks: 2)
            type(wc, "s")
            d.controller?.commitCell()
            check(saved(d).hasPrefix("id,names,amount"), "csv: a column can be renamed in the header")
            t.undo(nil)
            wc.searchFor("bo")
            wait(0.2)
            wc.findNext(nil)
            check(t.selection?.head == .init(row: 2, column: 1), "csv: search goes to the cell")
            wc.searchFor("")
            _ = wc.goTo(line: 4)
            check(t.selection?.head.row == 3, "csv: so does Go to Line")
            wc.toggleRendered(nil)
            check(!wc.showsTable && t.isHidden && !wc.textScroll.isHidden, "csv: View › Show as Table off shows the text")
            wc.toggleRendered(nil)
            check(wc.showsTable && t.selection?.head.row == 3, "csv: …and back, at the same place")
            d.updateChangeCount(.changeCleared)
            d.close()

            // Spreadsheets' own encodings survive an edit.
            for (name, bytes, label) in [("Windows-1252", "namn;ort\r\nÅsa;Malmö\r\n".data(using: .windowsCP1252)!, "Windows-1252"),
                                         ("a byte-order mark", Data([0xEF, 0xBB, 0xBF]) + Data("namn;ort\r\nÅsa;Malmö\r\n".utf8), "UTF-8 with BOM"),
                                         ("UTF-16", Data([0xFF, 0xFE]) + "namn;ort\r\nÅsa;Malmö\r\n".data(using: .utf16LittleEndian)!, "UTF-16")] {
                let (ed, ewc) = opened(bytes)
                let before = data(ed), shown = ewc.table.data.fields(1).map(\.value)
                ewc.table.edit(.init(row: 1, column: 1), with: "Växjö")
                ewc.commitCell()
                let e = ed.fileEncoding!
                let after = String(data: data(ed).dropFirst(e.mark.count), encoding: e.encoding)
                check(before == bytes && shown == ["Åsa", "Malmö"] && e.label == label && after == "namn;ort\r\nÅsa;Växjö\r\n" && data(ed).starts(with: e.mark), "csv: \(name) is read, and written back the same way")
                ed.updateChangeCount(.changeCleared)
                ed.close()
            }
            let (td, twc) = opened(Data("a\tb\n1\t2\n".utf8), "a.tsv")
            check(td.syntax == .tsv && twc.showsTable && twc.table.data.columns == 2, "csv: .tsv too")
            td.close()
            let (zd, zwc) = opened(Data(), "empty.csv")
            check(zwc.showsTable && zwc.table.summary == "0 rows, 0 columns", "csv: an empty file is an empty table (\(zwc.table.summary))")
            zd.close()

            // Size.
            var big = "id,name,email,amount,date\n"
            for i in 0..<400_000 { big += "\(i),Person \(i),\"p\(i)@example.com\",\(i % 977).25,2026-01-02\n" }
            let t0 = CFAbsoluteTimeGetCurrent()
            let (bd, bwc) = opened(Data(big.utf8), "big.csv")
            let t1 = CFAbsoluteTimeGetCurrent()
            bwc.table.edit(.init(row: 200_000, column: 1), with: "X")
            bwc.commitCell()
            let t2 = CFAbsoluteTimeGetCurrent()
            check(bwc.table.data.rows == 400_001 && bwc.table.data.fields(200_000)[1].value == "X" && t2 - t1 < 1.5,
                  String(format: "csv: 400,000 rows (%.0f MB) open in %.2f s, an edit takes %.0f ms", Double(big.utf8.count) / 1e6, t1 - t0, (t2 - t1) * 1000))
            bd.updateChangeCount(.changeCleared)
            bd.close()
        }

        // Previews: SVG and markdown beside the text, following it. And the switch to plain text.
        do {
            func html(_ s: String, _ remote: Bool = false) -> MarkdownHTML { MarkdownHTML(s, base: URL(fileURLWithPath: "/tmp/docs/a.md"), loadRemote: remote) }
            let lists = html("- [x] a\n- [ ] b\n  1. c\n").html
            check(lists.contains("checked> a") && lists.contains("disabled> b") && lists.contains("<li value=\"1\" data-l=\"3\">"), "preview: checkboxes and nested lists, with their lines (\(lists.debugDescription))")
            let cells = html("| a | b | c |\n|:-|-:|-|\n| 1 |  | 3 |\n| 4 |\n").html
            check(cells.components(separatedBy: "<td").count == 7 && cells.contains("<th class=\"r\">b"), "preview: empty table cells keep their place (\(cells.debugDescription))")
            let front = html("---\ntitle: x\n---\n# Hi\n\n# Hi\n").html
            check(front.contains("class=\"front\"") && front.contains("<h1 data-l=\"4\">") && front.contains("id=\"hi-1\""), "preview: front matter, and headings to link to (\(front.debugDescription))")
            let risky = html("<script>x</script>\n\na <iframe src=x></iframe> [l](javascript:x) `<b>`\n").html
            check(!risky.contains("<script") && !risky.contains("<iframe") && !risky.contains("href=\"javascript") && risky.contains("&lt;b&gt;"), "preview: nothing that runs gets through (\(risky.debugDescription))")
            let pics = "![a](https://x.test/a.png) ![b](b.png)\n\n<img alt=\"c\" src=\"https://x.test/c.png\">\n"
            check(html(pics).remoteImages == 2 && !html(pics).html.contains("x.test/c") && !html(pics).html.contains("<img src=\"https") && html(pics).html.contains("bbfile://disk/tmp/docs/b.png")
                  && html(pics, true).html.components(separatedBy: "=\"https://x.test").count == 3, "preview: images on the web wait until asked for (\(html(pics).html.debugDescription))")
            let notes = html("A[^b] b[^1] c[^B] d[^no].\n\n[^1]: One, see[^deep].\n[^b]: Two\n  goes on.\n\n    And more.\n\n[^unused]: Never\n[^deep]: Deep `[^1]`\n\nEnd `[^1]`\n").html
            check(notes.contains("id=\"fnref-1\">1</a>") && notes.contains("id=\"fnref-2\">2</a>") && notes.contains("id=\"fnref-1-2\">1</a>") && notes.contains("d[^no]."), "footnotes: numbered as they're referred to; unknown ones stay text (\(notes.debugDescription))")
            check(notes.components(separatedBy: "<li id=\"fn-").count == 4 && notes.contains("<li id=\"fn-1\"><p data-l=\"4\">Two\ngoes on.</p>") && notes.contains("<p data-l=\"7\">And more. <a class=\"back\" href=\"#fnref-1\"") && notes.contains("href=\"#fnref-1-2\"")
                  && notes.contains("<li id=\"fn-3\"><p data-l=\"10\">Deep <code>[^1]</code>") && !notes.contains("Never"), "footnotes: …and collected at the end, with their own paragraphs, lines and ways back")
            check(notes.contains("<p data-l=\"12\">End <code>[^1]</code></p>"), "footnotes: …leaving code and the lines after them alone")
            func inline(_ s: String) -> String { html(s + "\n").html }
            check(inline("$x^2$").contains("<math><msup><mi>x</mi><mn>2</mn></msup></math>"), "math: inline (\(inline("$x^2$")))")
            check(["costs $5 or $10", "$ x $", "\\$x\\$", "`$x$`", "$HOME/$USER", "a$b$c", "[a](b$c$d)", "https://a.test/$x$"].allSatisfy { !inline($0).contains("<math") }, "math: prices, code, variables and links aren't math")
            check(inline("> $$\n> a_b\n> $$").contains("<math display=\"block\"><msub>") && inline("```math\n\\frac{1}{2}\n```").contains("<mfrac>") && inline("$a*b$ and $c*d$").contains("<math><mi>a</mi><mo>∗</mo>") && inline("$`a_b`$").contains("<msub>"), "math: in blocks, quotes and fences, and its signs aren't markdown's")
            check(html("# $a$\n\n$$\na\n\\\\\nb\n$$\n\nEnd\n").html.contains("<p data-l=\"9\">End"), "math: …and later lines keep their numbers")
            let fine = ["\\frac12", "\\sqrt[3]{x}", "\\sum_{i=0}^n i", "\\left( \\frac{a}{b} \\right]", "\\begin{pmatrix} 1 & 2 \\\\ 3 & 4 \\end{pmatrix}", "\\begin{cases} 1 & \\text{if $x$} \\end{cases}", "f''(x)", "\\mathbb{R}", "{a \\over b}", "x % note"]
            check(fine.allSatisfy { TeX.problem($0) == nil && !TeX.html($0, display: true).contains("unknown") }, "math: reads \(fine.filter { TeX.problem($0) != nil || TeX.html($0, display: true).contains("unknown") })")
            let wrong = ["\\frac{1}{", "a_1_2", "\\left( x", "x & y", "}", "\\begin{matrix} 1", "\\begin{matrix} 1 \\end{cases}", "\\", "x^", String(repeating: "{", count: 5000)]
            check(wrong.allSatisfy { TeX.problem($0) != nil }, "math: says what's wrong with \(wrong.filter { TeX.problem($0) == nil })")
            check(TeX.html("\\foo x", display: false).contains("class=\"unknown\"") && !TeX.html("\\text{<script>} \\textcolor{red;background:url(y)}{z} \\tag{<b>}", display: true).contains("<script") && !TeX.html("\\textcolor{red;background:url(y)}{z}", display: true).contains("url("), "math: nothing gets through it but math")
            let many = String(repeating: "$a$ ", count: 20_000), t0 = Date()
            _ = html(many)
            check(Date().timeIntervalSince(t0) < 4, "math: 20,000 of them don't take long (\(Date().timeIntervalSince(t0)) s)")
            do {
                let src = "a $x_1 + y_2$ *b* $5 [^1]\n\n$$\n\\alpha_i * 2 * 3\n$$\n\n[^1]: note *x*\n", ns = src as NSString
                let found = CodeHighlighter.tokens(ns, syntax: .markdown).map { (ns.substring(with: $0.0), $0.1) }
                check(found.contains { $0 == ("\\alpha", .keyword) } && found.contains { $0 == ("[^1]", .keyword) } && found.contains { $0 == ("[^1]:", .keyword) } && found.filter { $0.0 == "$$" }.count == 2
                      && !found.contains { $0.0.contains("2 *") || $0.0.contains("_1 +") }, "math and footnotes: coloured in the text (\(found))")
            }
            let good = "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 20 10\" width=\"1in\">\n<g>\n<rect width=\"20\" height=\"10\" fill=\"red\"/>\n</g>\n</svg>\n"
            check(SVGSource(good).size == NSSize(width: 96, height: 48) && SVGSource(good).problem == nil, "preview: an SVG's size from its width and viewBox")
            check(SVGSource(good.replacingOccurrences(of: "</g>", with: "</h>")).problem?.line == 4 && SVGSource("<html/>").problem != nil && SVGSource("").problem != nil, "preview: says which line of an SVG is wrong (\(SVGSource(good.replacingOccurrences(of: "</g>", with: "</h>")).problem?.text ?? "-"))")

            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bracebox-preview-\(getpid())")
            try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let savedChoice = UserDefaults.standard.object(forKey: "Preview")
            defer { try? FileManager.default.removeItem(at: dir); UserDefaults.standard.set(savedChoice, forKey: "Preview") }
            UserDefaults.standard.removeObject(forKey: "Preview")
            func opened(_ text: String, _ name: String) -> (JSONDocument, DocWindowController) {
                let u = dir.appendingPathComponent(name)
                try! Data(text.utf8).write(to: u)
                let d = JSONDocument()
                try! d.read(from: u, ofType: "public.plain-text")
                d.fileURL = u
                d.makeWindowControllers()
                d.controller!.window!.contentView!.layoutSubtreeIfNeeded()
                return (d, d.controller!)
            }
            func until(_ ok: () -> Bool) -> Bool {
                let end = Date().addingTimeInterval(10)
                while !ok(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.03)) }
                return ok()
            }
            func page(_ wc: DocWindowController, _ js: String) -> String {
                var out: String?
                wc.stream.inspector.preview?.web?.callAsyncJavaScript("return String(\(js))", arguments: [:], in: nil, in: .defaultClient) { r in
                    if case .success(let v) = r { out = v as? String ?? "" } else { out = "error" }
                }
                _ = until { out != nil }
                return out ?? "timeout"
            }
            func type(_ wc: DocWindowController, _ s: String, at: Int) { wc.textView.insertText(s, replacementRange: NSRange(location: at, length: 0)) }

            let (sd, swc) = opened(good, "a.svg")
            check(swc.stream.inspectorShown && swc.stream.inspector.showsPreview, "preview: an SVG opens with its preview")
            check(until { Int(page(swc, "document.getElementById('it').naturalWidth")) ?? 0 > 0 }, "preview: …which draws it (\(page(swc, "document.getElementById('it').naturalWidth")))")
            let before = page(swc, "document.getElementById('it').src.length")
            type(swc, "<circle r=\"3\"/>", at: (good as NSString).range(of: "</g>").location)
            check(until { !["error", "timeout", before].contains(page(swc, "document.getElementById('it').src.length")) }, "preview: …and follows typing")
            let last = page(swc, "document.getElementById('it').src.length")
            type(swc, "<", at: (good as NSString).range(of: "</g>").location)
            check(until { swc.stream.inspector.preview!.infoText.hasPrefix("Line 4") } && page(swc, "document.getElementById('it').src.length") == last, "preview: half a tag keeps the last good picture, and says where (\(swc.stream.inspector.preview!.infoText))")
            sd.updateChangeCount(.changeCleared); sd.close()

            let long = "# Top\n\n" + (1...300).map { "Paragraph \($0)\n" }.joined(separator: "\n") + "\n![p](a.svg)\n"
            let (md, mwc) = opened(long, "a.md")
            check(until { page(mwc, "document.querySelectorAll('p').length") == "301" }, "preview: markdown opens with its preview")
            check(until { page(mwc, "document.querySelector('img').naturalWidth") == "96" }, "preview: …with the images beside it")
            mwc.sleep()
            check(mwc.asleep && mwc.stream.inspector.preview?.web == nil, "memory: a window out of sight lets its preview's web view go")
            mwc.wake()
            check(!mwc.asleep && until { page(mwc, "document.querySelectorAll('p').length") == "301" }, "memory: …and has it back when it's looked at")
            _ = page(mwc, "document.querySelectorAll('p')[200].id = 'mark'")
            type(mwc, "New line\n\n", at: 7)
            check(until { page(mwc, "document.querySelectorAll('p').length") == "302" } && page(mwc, "document.querySelectorAll('p')[201].id + document.querySelectorAll('p')[201].dataset.l") == "mark405", "preview: an edit replaces only its block, and the rest keep their lines (\(page(mwc, "document.querySelectorAll('p')[201].id + document.querySelectorAll('p')[201].dataset.l")))")
            let at = (mwc.textView.string as NSString).range(of: "Paragraph 150\n")
            mwc.textView.layoutManager!.ensureLayout(for: mwc.textView.textContainer!)
            let y = mwc.textView.layoutManager!.boundingRect(forGlyphRange: at, in: mwc.textView.textContainer!).minY + mwc.textView.textContainerOrigin.y
            mwc.textScroll.contentView.scroll(to: NSPoint(x: 0, y: y - mwc.textScroll.contentInsets.top))
            let seen = "[...document.querySelectorAll('p')].find(e => e.getBoundingClientRect().bottom > 16).textContent"
            check(until { page(mwc, seen).hasSuffix(" 150") }, "preview: scrolls along with the text (\(page(mwc, seen)))")
            // The cursor's line sits as far down the preview as it does in the editor.
            let clip = mwc.textScroll.contentView.bounds, inset = mwc.textScroll.contentInsets.top
            let lm = mwc.textView.layoutManager!, tc = mwc.textView.textContainer!
            let g = lm.glyphIndex(for: NSPoint(x: 0, y: clip.minY + inset - mwc.textView.textContainerOrigin.y + (clip.height - inset) * 0.6), in: tc)
            let cursorLine = (mwc.textView.string as NSString).lineRange(for: NSRange(location: lm.characterIndexForGlyph(at: g), length: 0))
            let cursorText = (mwc.textView.string as NSString).substring(with: cursorLine).trimmingCharacters(in: .whitespacesAndNewlines)
            mwc.textView.setSelectedRange(NSRange(location: cursorLine.location, length: 0))
            let editorFrac = (lm.boundingRect(forGlyphRange: lm.glyphRange(forCharacterRange: cursorLine, actualCharacterRange: nil), in: tc).minY + mwc.textView.textContainerOrigin.y - clip.minY - inset) / (clip.height - inset)
            let where_ = "(() => { const e = [...document.querySelectorAll('p')].find(e => e.textContent === \(String(reflecting: cursorText))); return e ? e.getBoundingClientRect().top / innerHeight : -1 })()"
            check(!cursorText.isEmpty && until { abs((Double(page(mwc, where_)) ?? -1) - Double(editorFrac)) < 0.08 }, "preview: the cursor's line is as high in the preview as in the text (\(cursorText): \(editorFrac) vs \(page(mwc, where_)))")
            mwc.toggleStreamInspector(nil)
            check(!mwc.stream.inspectorShown && !Settings.preview, "preview: ⌘I hides it")
            md.updateChangeCount(.changeCleared); md.close()
            let (nd, nwc) = opened("# Hi\n", "b.md")
            check(!nwc.stream.inspectorShown, "preview: …and it stays hidden for the next one")
            nd.close()

            Settings.preview = true
            var widths: [CGFloat] = []
            for i in 0..<4 {
                let (d, wc) = opened("# Hi\n", "w\(i).md")
                RunLoop.main.run(until: Date().addingTimeInterval(0.1))
                widths.append(wc.sidebar.frame.width)
                wc.setInspector(shown: false)
                widths.append(wc.sidebar.frame.width)
                wc.setInspector(shown: true)
                widths.append(wc.sidebar.frame.width)
                d.close()
            }
            check(widths.allSatisfy { abs($0 - widths[0]) < 1 }, "preview: leaves the sidebar's width alone (\(widths))")

            for (name, text) in [("a.csv", "a,b\n1,2\n"), ("a.todo", "- [ ] one\n")] {
                let (d, wc) = opened(text, name)
                let c = wc.renderedControl
                check(c?.isEnabled == true && c?.selectedSegment == 0 && wc.rendered != nil, "switch: \(name) has one in the toolbar, on its rendered side")
                c?.selectedSegment = 1
                c?.sendAction(c?.action, to: c?.target)
                check(wc.rendered == nil && !wc.textScroll.isHidden && wc.textView.string == text && !d.isDocumentEdited, "switch: …that shows the plain text")
                wc.togglePlainText(nil)
                check(wc.rendered != nil && c?.selectedSegment == 0, "switch: …and ⌘3 goes back, keeping it in step")
                d.close()
            }
            do {
                let (d, wc) = opened("<?xml version=\"1.0\"?>\n<MPD xmlns=\"urn:mpeg:dash:schema:mpd:2011\"><Period/></MPD>\n", "a.mpd")
                check(wc.stream.inspector.dashCard.web == nil && wc.stream.inspector.playerIfMade == nil, "memory: no player until something plays")
                d.close()
                weak var gone: NSView?
                autoreleasepool {
                    let (d, wc) = opened("# Hi\n", "gone.md")
                    gone = wc.textView
                    wc.window!.orderOut(nil)
                    d.close()
                }
                _ = until {
                    NSApp.postEvent(NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0)!, atStart: false)
                    autoreleasepool { if let e = NSApp.nextEvent(matching: .any, until: Date(), inMode: .default, dequeue: true) { NSApp.sendEvent(e) } }
                    return gone == nil
                }
                check(gone == nil, "memory: a closed window is gone, its views too")
            }
            let (jd, jwc) = opened("{\"a\": 1}", "a.json")
            check(jwc.renderedControl?.isEnabled != true, "switch: not for JSON")
            jd.close()
        }

        // Tab: indents as the document does.
        do {
            func found(_ t: String) -> Indentation? { Indentation.detect(t as NSString) }
            let py2 = "def f(x):\n  if x:\n    return 1\n  return 2\n", py4 = "class A:\n    def f(self):\n        pass\n\n    def g(self):\n        pass\n"
            check(found(py2) == .spaces(2) && found(py4) == .spaces(4) && found("a {\n\tb {\n\t\tc;\n\t}\n}\n") == .tab, "tab: reads 2 spaces, 4 spaces and tabs")
            check(found("/**\n * Doc\n * more\n */\nfunction f() {\n    return 1;\n}\n") == .spaces(4) && found("- a\n  - b\n    - c\n") == .spaces(2), "tab: comment stars and nested lists don't fool it")
            check(found("one\ntwo\n") == nil && found("") == nil && found("a\n\n  \n\t\nb\n") == nil, "tab: nothing to go on in unindented text")
            check(found("a\n\tb\n\tc\n    d\n") == .tab && found("a\n  b\n  c\n\td\n") == .spaces(2), "tab: mixed files go with the majority")

            func tab(_ u: Indentation, _ t: String, _ r: NSRange) -> String {
                let e = u.tab(in: t as NSString, selection: r)
                return (t as NSString).replacingCharacters(in: e.range, with: e.text)
            }
            check(tab(.spaces(2), "ab", NSRange(location: 0, length: 0)) == "  ab" && tab(.spaces(2), "abc", NSRange(location: 1, length: 0)) == "a bc"
                  && tab(.spaces(4), "  x", NSRange(location: 2, length: 0)) == "    x" && tab(.tab, "x", NSRange(location: 0, length: 0)) == "\tx",
                  "tab: a caret gets spaces to the next stop, or a tab")
            check(tab(.spaces(2), "hello", NSRange(location: 1, length: 3)) == "h o", "tab: a selection within a line is typed over, as before")
            let three = "a\n\nb\nc\n"
            let e = Indentation.spaces(2).tab(in: three as NSString, selection: NSRange(location: 0, length: 5))
            check(tab(.spaces(2), three, NSRange(location: 0, length: 5)) == "  a\n\n  b\nc\n" && e.selection == NSRange(location: 0, length: 8),
                  "tab: across lines, each one is indented (blank ones left alone) and stays selected (\(tab(.spaces(2), three, NSRange(location: 0, length: 5)).debugDescription))")
            check(tab(.spaces(2), "a\nb\n", NSRange(location: 0, length: 2)) == "  a\nb\n", "tab: a selection ending at a line's start leaves that line out")
            func untab(_ u: Indentation, _ t: String, _ r: NSRange) -> (String, NSRange)? {
                guard let e = u.untab(in: t as NSString, selection: r) else { return nil }
                return ((t as NSString).replacingCharacters(in: e.range, with: e.text), e.selection)
            }
            check(untab(.spaces(2), "    x\n", NSRange(location: 5, length: 0)).map { $0.0 == "  x\n" && $0.1.location == 3 } == true
                  && untab(.spaces(4), "  x\r\n\ty\r\n", NSRange(location: 0, length: 9)).map { $0.0 == "x\r\ny\r\n" } == true
                  && untab(.spaces(2), "x\n", NSRange(location: 1, length: 0)) == nil, "tab: ⇧Tab takes one level off, keeping the caret with its text")

            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bracebox-tab-\(getpid())")
            try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            func opened(_ text: String, _ name: String) -> (JSONDocument, DocWindowController) {
                let u = dir.appendingPathComponent(name)
                try! Data(text.utf8).write(to: u)
                let d = JSONDocument()
                try! d.read(from: u, ofType: "public.plain-text")
                d.fileURL = u
                d.makeWindowControllers()
                d.controller!.window!.contentView!.layoutSubtreeIfNeeded()
                return (d, d.controller!)
            }
            for (name, text, at, want) in [("a.py", py2, 9, "def f(x): \n"), ("g.py", py2, 0, "  def"), ("b.c", "int f() {\n\treturn 1;\n}\n", 9, "int f() {\t\n"),
                                           ("c.tsv", "a  b\n  c\td\n", 0, "\ta  b\n"), ("d.yaml", "a: 1\n", 0, "  a: 1\n"), ("e.txt", "notes\n", 0, "\tnotes\n")] {
                let (d, wc) = opened(text, name)
                if wc.showsTable || wc.rendered != nil { wc.togglePlainText(nil) }
                wc.textView.setSelectedRange(NSRange(location: at, length: 0))
                wc.textView.doCommand(by: #selector(NSResponder.insertTab(_:)))
                check(wc.textView.string.hasPrefix(want), "tab: in \(name), Tab inserts \(wc.indentation) (\(wc.textView.string.prefix(14).debugDescription))")
                d.updateChangeCount(.changeCleared); d.close()
            }
            let (d, wc) = opened(py2, "f.py")
            wc.textView.setSelectedRange(NSRange(location: 0, length: (py2 as NSString).length))
            wc.textView.doCommand(by: #selector(NSResponder.insertTab(_:)))
            let indented = wc.textView.string
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))   // separate key presses
            wc.textView.doCommand(by: #selector(NSResponder.insertBacktab(_:)))
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            let back = wc.textView.string
            wc.textView.undoManager?.undo()
            check(indented == "  def f(x):\n    if x:\n      return 1\n    return 2\n" && back == py2 && wc.textView.string == indented,
                  "tab: lines indent and outdent as one undo step each (\(indented.debugDescription) \(back.debugDescription) \(wc.textView.string.debugDescription))")
            d.updateChangeCount(.changeCleared); d.close()
        }

        // Todo lists: lenient about how they're written, shown as a checklist, saved as markdown.
        do {
            func item(_ s: String) -> (Bool, String)? {
                let l = TodoList(s as NSString)
                guard let f = l.lines.first, f.isItem else { return nil }
                return (f.isChecked, l.content(0))
            }
            let open = ["-[ ] Item 1", "-[] Item 1", "-[ ]Item 1", "-[]Item 1", "- [ ] Item 1", "- [] Item 1", "* [ ]  Item 1", "+ [  ] Item 1", "  -  [ ] Item 1", "\t-[] Item 1", "1. [ ] Item 1", "[ ] Item 1"]
            check(open.allSatisfy { item($0).map { !$0.0 && $0.1 == "Item 1" } ?? false }, "todo: every spacing of an open item is read")
            let closed = ["-[X] Item 2", "-[x] Item 2", "- [x] Item 2", "-[X]Item 2", "- [ x ] Item 2", "* [X] Item 2"]
            check(closed.allSatisfy { item($0).map { $0.0 && $0.1 == "Item 2" } ?? false }, "todo: …and of a finished one")
            check(["- Item", "-[x](a.html)", "- [link](a.html)", "[x]: http://a", "-[y] Item", "text [ ] more", "-["].allSatisfy { item($0) == nil }, "todo: links, bullets and text aren't items")
            check(["-[] ", "-[ ] ", "- [ ] ", "-[x] a", "\n-[]a"].allSatisfy { JSONDocument.language(of: $0).syntax == .todo }
                  && ["-[]", "-[ ]", "- [", "[ ] a", "[]", "- a", "--[] "].allSatisfy { JSONDocument.language(of: $0).syntax != .todo }, "todo: what starts a list, and what doesn't (yet)")

            // Quick Look's page (Space in Finder).
            let page = TodoHTML.page("# Trip\n-[x] Book <b>it</b>\n  - [ ] Pack `a<b`\n    note\n- [ ] Call [her](javascript:x)\n\nEnd & done\n", title: "a<b>.todo")
            check(page.contains("1 of 3 done") && page.contains("2 to go") && page.contains(">1/3</span>") && page.contains("33%")
                  && page.contains("class=\"item done\" style=\"--depth:0\"") && page.contains("style=\"--depth:1\"><span class=\"box\"></span><span class=\"t\">Pack <code>a&lt;b</code>")
                  && page.contains("<div class=\"sub\" style=\"--depth:1\">note</div>"), "todo: Quick Look shows the checklist, with its progress, nesting and notes")
            check(!page.contains("<b>it") && page.contains("Book &lt;b&gt;it&lt;/b&gt;") && !page.contains("javascript") && page.contains("<u>her</u>") && page.contains("<title>a&lt;b&gt;.todo</title>")
                  && page.contains("default-src 'none'") && !page.contains("<script"), "todo: …as text only: no tags, scripts or links get through")
            check(TodoHTML.page("- [x] a\n- [X] b\n", title: "t").contains("All done") && TodoHTML.page("just text\n", title: "t").contains("Nothing to do yet")
                  && TodoHTML.page((0..<20).map { "- [ ] \($0)" }.joined(separator: "\n"), title: "t", maxLines: 5).contains("The first 5 of 20 lines"), "todo: …all done, nothing to do, and long lists cut short")
            check(TodoHTML.text(Data([0xEF, 0xBB, 0xBF] + Array("- [ ] ä".utf8))) == "- [ ] ä" && TodoHTML.text(Data([0xFF, 0xFE, 0x2D, 0x00])) == "-" && TodoHTML.text(Data([0x2D, 0x20, 0xE4])) == "- ä",
                  "todo: …reading UTF-8, UTF-16 and Windows-1252")

            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bracebox-todo-\(getpid())")
            try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            func opened(_ text: String, _ name: String = "a.todo") -> (JSONDocument, DocWindowController) {
                let u = dir.appendingPathComponent(name)
                try! Data(text.utf8).write(to: u)
                let d = JSONDocument()
                try! d.read(from: u, ofType: "public.plain-text")
                d.fileURL = u
                d.makeWindowControllers()
                d.controller!.window!.contentView!.layoutSubtreeIfNeeded()
                return (d, d.controller!)
            }
            func saved(_ d: JSONDocument) -> String { String(decoding: try! d.data(ofType: "public.plain-text"), as: UTF8.self) }
            func wait(_ s: Double = 0.05) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
            func click(_ wc: DocWindowController, _ p: NSPoint) {
                let q = wc.checklist.convert(p, to: nil)
                for t in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    let e = NSEvent.mouseEvent(with: t, location: q, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                               windowNumber: wc.window!.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
                    if t == .leftMouseDown { NSApp.postEvent(NSEvent.mouseEvent(with: .leftMouseUp, location: q, modifierFlags: [], timestamp: e.timestamp, windowNumber: e.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 0)!, atStart: false) }   // ends the editor's own tracking
                    t == .leftMouseDown ? wc.checklist.mouseDown(with: e) : wc.checklist.mouseUp(with: e)
                }
                wait()
            }
            func type(_ wc: DocWindowController, _ s: String) {
                for c in s { (wc.window!.firstResponder as! NSTextView).insertText(String(c), replacementRange: NSRange(location: NSNotFound, length: 0)) }
            }
            func press(_ wc: DocWindowController, _ sel: Selector) { (wc.window!.firstResponder as! NSTextView).doCommand(by: sel); wait() }

            // A .todo file: clicks change one character, everything else stays as written.
            let text = "# Shop\r\n-[] Milk\r\n-[X]Eggs\r\n  * [ ]  Bread  \r\nnote\r\n"
            let (d, wc) = opened(text)
            check(d.syntax == .todo && wc.showsChecklist && !wc.checklistScroll.isHidden && wc.textScroll.isHidden, "todo: a .todo file opens as a checklist")
            check(saved(d) == text && !d.isDocumentEdited, "todo: …untouched by that")
            check(wc.checklist.summary == "1 of 3 done", "todo: …with its progress (\(wc.checklist.summary))")
            click(wc, wc.checklist.boxCenter(line: 1)!)
            check(saved(d) == text.replacingOccurrences(of: "-[] Milk", with: "-[X] Milk") && d.isDocumentEdited, "todo: clicking a box checks it in the markdown (X, as this list writes it)")
            click(wc, wc.checklist.boxCenter(line: 2)!)
            check(saved(d).contains("-[ ]Eggs\r\n"), "todo: clicking a checked one clears it")
            click(wc, wc.checklist.boxCenter(line: 3)!)
            check(saved(d).contains("  * [X]  Bread  \r\n"), "todo: a nested one too, spacing kept")
            for _ in 0..<3 { wc.checklist.undo(nil) }
            check(saved(d) == text, "todo: each click is one undo step")
            wait(0.4)
            check(!d.isDocumentEdited, "todo: undone to the start, the file isn't edited")
            // Editing in place.
            click(wc, NSPoint(x: wc.checklist.boxCenter(line: 1)!.x + 200, y: wc.checklist.boxCenter(line: 1)!.y))
            check(wc.checklist.editing == 1 && wc.window?.firstResponder === wc.checklist.editorView, "todo: clicking an item's text edits it")
            press(wc, #selector(NSResponder.moveToEndOfLine(_:)))
            type(wc, ", oat")
            check(saved(d).contains("-[] Milk, oat\r\n"), "todo: typing goes into the markdown")
            press(wc, #selector(NSResponder.deleteBackward(_:)))
            check(saved(d).contains("-[] Milk, oa\r\n"), "todo: …and ⌫")
            press(wc, #selector(NSResponder.insertNewline(_:)))
            type(wc, "Tea")
            check(saved(d).contains("-[] Milk, oa\r\n-[] Tea\r\n-[X]Eggs"), "todo: Return adds an item in the same style (\(saved(d).debugDescription))")
            press(wc, #selector(NSResponder.insertTab(_:)))
            check(saved(d).contains("\r\n  -[] Tea\r\n") && wc.checklist.list.lines[2].depth == 1 && wc.checklist.editing == 2, "todo: Tab nests it")
            press(wc, #selector(NSResponder.insertBacktab(_:)))
            check(saved(d).contains("\r\n-[] Tea\r\n"), "todo: ⇧Tab takes it out again")
            press(wc, #selector(NSResponder.moveToBeginningOfLine(_:)))
            press(wc, #selector(NSResponder.deleteBackward(_:)))
            check(saved(d).contains("-[] Milk, oaTea\r\n-[X]Eggs") && wc.checklist.editorView.selectedRange().location == 8, "todo: ⌫ at the start joins it to the one before")
            var steps = 0
            while wc.textView.undoManager!.canUndo, steps < 30 { wc.checklist.undo(nil); steps += 1 }
            check(saved(d) == text && steps <= 8, "todo: undo takes it all back, typing in runs (\(steps) steps)")
            // Keys with no line being edited.
            wc.checklist.select(line: 1)
            func key(_ code: UInt16, _ ch: String, _ mods: NSEvent.ModifierFlags = []) -> NSEvent {
                NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: 0, windowNumber: wc.window!.windowNumber, context: nil, characters: ch, charactersIgnoringModifiers: ch, isARepeat: false, keyCode: code)!
            }
            wc.focusChecklistForTest()
            wc.checklist.keyDown(with: key(49, " "))
            check(saved(d).contains("-[X] Milk"), "todo: Space checks the selected item")
            check(wc.checklist.performKeyEquivalent(with: key(36, "\r", .command)) && saved(d).contains("-[ ] Milk"), "todo: ⌘Return unchecks it")
            wc.checklist.keyDown(with: key(51, "\u{7F}"))
            check(!saved(d).contains("Milk") && saved(d).hasPrefix("# Shop\r\n-[X]Eggs"), "todo: ⌫ deletes it")
            wc.checklist.addItem(nil)
            type(wc, "Jam")
            check(saved(d).hasSuffix("note\r\n-[ ] Jam\r\n") || saved(d).hasSuffix("note\r\n-[] Jam\r\n"), "todo: Add item goes at the end (\(saved(d).suffix(24).debugDescription))")
            // Pasted lines become items.
            wc.checklist.editorView.insertText(" a\n- [x] b\nc", replacementRange: NSRange(location: NSNotFound, length: 0))
            wait()
            check(saved(d).contains("] Jam a\r\n- [x] b\r\n-[") && wc.checklist.list.total == 5, "todo: pasted lines become items (\(saved(d).suffix(50).debugDescription))")
            _ = wc.window!.firstResponder!.tryToPerform(Selector(("undo:")), with: nil)   // as Edit › Undo
            check(!saved(d).contains("- [x] b") && saved(d).contains("] Jam\r\n"), "todo: Edit › Undo, while editing, takes the paste back")
            wc.checklist.focus()
            click(wc, wc.checklist.deleteCenter(line: 2)!)
            check(!saved(d).contains("Bread") && saved(d).contains("-[X]Eggs\r\nnote"), "todo: the × deletes an item")
            let boxes = (wc.checklist.accessibilityChildren() ?? []).compactMap { $0 as? NSAccessibilityElement }.filter { $0.accessibilityRole() == .checkBox }
            check(boxes.map { $0.accessibilityLabel() } == ["Eggs", "Jam"] && boxes[0].accessibilityValue() as? Int == 1, "todo: VoiceOver sees checkboxes")
            _ = boxes[1].accessibilityPerformPress()
            check(saved(d).contains("[X] Jam"), "todo: …and can check them")
            // Search, replace and Go to Line act on the checklist.
            wc.searchFor("eggs")
            check(wc.checklist.selected == 1 && wc.searchCountText == "1 of 1", "todo: search selects the item it's in (\(wc.searchCountText))")
            wc.searchFor("")
            wc.goTo(line: 3)
            check(wc.checklist.selected == 2 && wc.checklist.editing == nil, "todo: Go to Line too")
            // The markdown itself, on request.
            wc.toggleRendered(nil)
            check(!wc.showsChecklist && !wc.textScroll.isHidden && wc.checklistScroll.isHidden && wc.window?.firstResponder === wc.textView, "todo: Show as Checklist switches to the markdown")
            wc.toggleRendered(nil)
            check(wc.showsChecklist && wc.textScroll.isHidden, "todo: …and back")
            d.updateChangeCount(.changeCleared)
            d.close()

            // A new document turns into a checklist as "-[] " is typed, with the cursor in the item.
            for start in ["-[] ", "-[ ] "] {
                let nd = JSONDocument()
                nd.makeWindowControllers()
                let nwc = nd.controller!
                nwc.window!.makeFirstResponder(nwc.textView)
                type(nwc, String(start.dropLast()))
                let before = nwc.showsChecklist
                type(nwc, " ")
                check(!before && nwc.showsChecklist && nd.syntax == .todo && nwc.checklist.editing == 0, "todo: typing \(start.debugDescription) in a new document makes it a checklist")
                type(nwc, "Milk")
                press(nwc, #selector(NSResponder.insertNewline(_:)))
                type(nwc, "Eggs")
                check(saved(nd) == start + "Milk\n" + start + "Eggs", "todo: …typing carries on in it (\(saved(nd).debugDescription))")
                check(nd.suggestedExtension == "todo", "todo: …and it suggests .todo when saved")
                if start == "-[] " {
                    nd.fileURL = dir.appendingPathComponent("new.todo")
                    check(nwc.showsChecklist && !nd.isNeutral, "todo: saved as .todo it's still a checklist")
                } else {
                    nd.fileURL = dir.appendingPathComponent("new.md")
                    check(nwc.showsChecklist && nd.syntax == .markdown, "todo: …as .md too")
                }
                nd.fileURL = nil
                nd.updateChangeCount(.changeCleared)
                nd.close()
            }
            let ud = JSONDocument()
            ud.makeWindowControllers()
            let uwc = ud.controller!
            uwc.window!.makeFirstResponder(uwc.textView)
            type(uwc, "-[] a")
            var n = 0
            while uwc.textView.undoManager!.canUndo, n < 10 { if uwc.showsChecklist { uwc.checklist.undo(nil) } else { uwc.textView.undoManager!.undo() }; n += 1 }
            check(uwc.textView.string.isEmpty && !uwc.showsChecklist && uwc.window?.firstResponder === uwc.textView, "todo: undone to nothing, a new document is plain text again")
            ud.updateChangeCount(.changeCleared)
            ud.close()

            let (md, mwc) = opened("- [ ] a\n", "b.md")
            check(!mwc.showsChecklist && !mwc.textScroll.isHidden, "todo: a .md file opens as text")
            mwc.toggleRendered(nil)
            check(mwc.showsChecklist, "todo: …and shows as a checklist on request")
            md.close()
            let (ed, ewc) = opened("", "empty.todo")
            check(ewc.showsChecklist && ewc.checklist.summary == "No items", "todo: an empty .todo file is an empty checklist")
            ewc.checklist.addItem(nil)
            type(ewc, "First")
            check(saved(ed) == "- [ ] First", "todo: …whose first item is standard markdown")
            ed.updateChangeCount(.changeCleared)
            ed.close()
            let t0 = CFAbsoluteTimeGetCurrent()
            let (bd, bwc) = opened((0..<5_000).map { "- [\($0 % 3 == 0 ? "x" : " ")] Item number \($0) of a long list\n" }.joined())
            let t1 = CFAbsoluteTimeGetCurrent()
            bwc.checklist.toggle(1)
            let t2 = CFAbsoluteTimeGetCurrent()
            check(bwc.checklist.list.done == 1668 && t1 - t0 < 2 && t2 - t1 < 0.15, String(format: "todo: 5,000 items open in %.2f s, a click takes %.0f ms", t1 - t0, (t2 - t1) * 1000))
            bd.updateChangeCount(.changeCleared)
            bd.close()
        }

        // One editor: minified JSON is shown pretty-printed, saved minified; text folds.
        do {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bracebox-fold-\(getpid())")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let mini = #"{"id":7,"tags":["a","b"],"stream":{"hls":"x.m3u8","dash":{"url":"m.mpd"}},"n":1}"#
            let mu = dir.appendingPathComponent("mini.json")
            try? Data(mini.utf8).write(to: mu)
            let md = JSONDocument()
            try! md.read(from: mu, ofType: "public.json")
            md.makeWindowControllers()
            let mwc = md.controller!
            mwc.window?.setContentSize(NSSize(width: 900, height: 600))
            mwc.window?.layoutIfNeeded()
            let shown = mwc.textView.string
            check(shown.hasPrefix("{\n  \"id\": 7,\n  \"tags\": [\n    \"a\","), "minified JSON opens pretty-printed")
            check(String(decoding: try! md.data(ofType: "public.json"), as: UTF8.self) == mini, "…and saves minified, as the file was")
            check(!md.isDocumentEdited, "opening it pretty-printed doesn't count as an edit")
            let ns = shown as NSString
            let insertAt = ns.range(of: "\"n\": 1").location + 6
            mwc.textView.insertText("2", replacementRange: NSRange(location: insertAt, length: 0))
            check(String(decoding: try! md.data(ofType: "public.json"), as: UTF8.self) == mini.replacingOccurrences(of: "\"n\":1", with: "\"n\":12"),
                  "edits in the pretty text save minified")
            let f = mwc.folding
            check(f.regions.count == 4, "JSON fold regions: the root, an array and two objects (\(f.regions.count))")
            // Fold "stream" (line 7): its lines disappear, the text stays.
            let streamLine = (mwc.textView.string as NSString).substring(to: (mwc.textView.string as NSString).range(of: "\"stream\"").location).filter { $0 == "\n" }.count + 1
            mwc.foldLine(streamLine)
            let folded = f.hidden.first
            let text = mwc.textView.string as NSString
            check(f.hidden.count == 1 && folded.map { text.character(at: $0.location - 1) == 0x7B && text.character(at: NSMaxRange($0)) == 0x7D } == true
                  && mwc.textView.string.contains("\"dash\""), "folding hides the block's inside ({⋯}) without removing text")
            let lm = mwc.textView.layoutManager!
            lm.ensureLayout(for: mwc.textView.textContainer!)
            let open = folded!.location - 1, close = NSMaxRange(folded!)
            let sameLine = lm.lineFragmentRect(forGlyphAt: lm.glyphIndexForCharacter(at: open), effectiveRange: nil).minY
                == lm.lineFragmentRect(forGlyphAt: lm.glyphIndexForCharacter(at: close), effectiveRange: nil).minY
            check(sameLine, "a folded block shows on one line, from { to }")
            // The cursor steps over a fold instead of into it.
            mwc.textView.setSelectedRange(NSRange(location: folded!.location, length: 0))
            mwc.textView.moveRight(nil)
            check(mwc.textView.selectedRange().location == NSMaxRange(folded!), "→ steps over a fold")
            mwc.textView.moveLeft(nil)
            check(mwc.textView.selectedRange().location == folded!.location, "← steps back over it")
            // Copying across a fold copies the hidden text too.
            mwc.textView.setSelectedRange(NSRange(location: open, length: close - open + 1))
            let pb = NSPasteboard.general
            let savedPB = pb.string(forType: .string)
            mwc.textView.copy(nil)
            check(pb.string(forType: .string)?.contains("\"hls\"") == true, "copying across a fold includes the folded text")
            if let savedPB { pb.clearContents(); pb.setString(savedPB, forType: .string) }
            // Typing before a fold moves it; typing inside its range opens it.
            mwc.textView.insertText(" ", replacementRange: NSRange(location: 1, length: 0))
            check(f.hidden.first == NSRange(location: folded!.location + 1, length: folded!.length), "an edit before a fold moves it along")
            mwc.textView.undoManager?.undo()
            // Typing on a folded block's line (after its } or a Return at its start) opens it first.
            for (what, at) in [("a character after the }", { (h: NSRange) in NSMaxRange(h) + 1 }),
                               ("Return at the line's start", { (h: NSRange) in (mwc.textView.string as NSString).lineRange(for: NSRange(location: h.location, length: 0)).location })] {
                f.unfoldAll()
                mwc.foldLine(streamLine)
                guard let h = f.hidden.first else { check(false, "fold for typing test"); continue }
                let loc = at(h)
                let typed = what.hasPrefix("Return") ? "\n" : "x"
                mwc.textView.setSelectedRange(NSRange(location: loc, length: 0))
                mwc.textView.insertText(typed, replacementRange: mwc.textView.selectedRange())
                let t2 = mwc.textView.string as NSString
                lm.ensureLayout(for: mwc.textView.textContainer!)
                let headerY = lm.lineFragmentRect(forGlyphAt: lm.glyphIndexForCharacter(at: t2.range(of: "\"stream\"").location), effectiveRange: nil).minY
                let hlsY = lm.lineFragmentRect(forGlyphAt: lm.glyphIndexForCharacter(at: t2.range(of: "\"hls\"").location), effectiveRange: nil).minY
                check(f.hidden.isEmpty && t2.substring(with: NSRange(location: loc, length: 1)) == typed && hlsY > headerY
                      && mwc.textView.selectedRange().location == loc + 1,
                      "typing \(what) of a folded block opens it, then types")
                mwc.textView.undoManager?.undo()
            }
            f.unfoldAll()
            mwc.foldLine(streamLine)
            // Search reveals folded matches.
            mwc.collapseAll(nil)
            mwc.searchFor("m.mpd")
            RunLoop.main.run(until: Date().addingTimeInterval(0.4))
            let hit = mwc.textView.selectedRange()
            check(hit.length > 0 && f.hiddenRange(at: hit.location) == nil, "a search match inside a fold is unfolded")
            md.close()

            // A big fold: folding costs the same whatever its size (no layout of what it hides).
            do {
                var big = "{\n  \"meta\": 1,\n  \"a\": {\n"
                big.reserveCapacity(4_000_000)
                for i in 0..<100_000 { big += "    \"key\(i)\": [1, 2, \"value \(i)\"],\n" }
                big += "    \"z\": 0\n  }, \"after\": 1,\n  \"b\": 2\n}\n"
                let bu = dir.appendingPathComponent("bigfold.json")
                try? Data(big.utf8).write(to: bu)
                let bd = JSONDocument()
                try! bd.read(from: bu, ofType: "public.json")
                bd.makeWindowControllers()
                let bwc = bd.controller!
                bwc.window?.setContentSize(NSSize(width: 900, height: 600))
                bwc.window?.layoutIfNeeded()
                bwc.folding.rescan(now: true)
                let t0 = CFAbsoluteTimeGetCurrent()
                bwc.foldLine(3)
                bwc.textView.display()
                let foldTime = CFAbsoluteTimeGetCurrent() - t0
                let bf = bwc.folding, blm = bwc.textView.layoutManager!
                let bns = bwc.textView.string as NSString
                check(bf.hidden.count == 1 && bf.hidden[0].length > 3_500_000, "a block of \((bf.hidden.first?.length ?? 0).formatted()) characters folds")
                check(foldTime < 2, "…in \(String(format: "%.2f", foldTime)) s, laid out and drawn")
                let open = bf.hidden[0].location - 1, close = NSMaxRange(bf.hidden[0])
                let headerRect = blm.lineFragmentRect(forGlyphAt: blm.glyphIndexForCharacter(at: open), effectiveRange: nil)
                let headerUsed = blm.lineFragmentUsedRect(forGlyphAt: blm.glyphIndexForCharacter(at: open), effectiveRange: nil)
                let closeRect = blm.lineFragmentRect(forGlyphAt: blm.glyphIndexForCharacter(at: close), effectiveRange: nil)
                check(closeRect.minY == headerRect.minY && closeRect.minX >= headerUsed.maxX + bf.placeholderWidth - 0.5,
                      "its closing line sits beside the header, after the ⋯ (\(Int(closeRect.minX)) ≥ \(Int(headerUsed.maxX + bf.placeholderWidth)))")
                let nextLine = bns.range(of: "\"b\": 2").location
                let nextRect = blm.lineFragmentRect(forGlyphAt: blm.glyphIndexForCharacter(at: nextLine), effectiveRange: nil)
                check(nextRect.minY == headerRect.maxY, "…and the line after it follows right below")
                check(blm.numberOfGlyphs == bns.length, "glyphs still match characters one to one (\(blm.numberOfGlyphs) for \(bns.length))")
                // A click on the closing part lands there (it shares the header's line).
                let gClose = blm.glyphIndexForCharacter(at: close)
                let pt = NSPoint(x: closeRect.minX + blm.location(forGlyphAt: gClose).x + 1, y: closeRect.midY)
                var frac: CGFloat = 0
                let hit = blm.characterIndex(for: pt, in: bwc.textView.textContainer!, fractionOfDistanceBetweenInsertionPoints: &frac)
                check(hit == close, "a click on the closing } finds it (\(hit) for \(close))")
                let pillPt = bf.placeholders(in: bwc.textView.visibleRect).first.map { NSPoint(x: $0.0.midX, y: $0.0.midY) }
                check(pillPt.flatMap { bf.placeholder(at: $0) } == bf.hidden[0], "the ⋯ is where a click opens it")
                // A click on the header row's chevron opens it again (the row's glyph lookup can land
                // on the closing line or the hidden text, which share it).
                if let ruler = bwc.textRuler as TextRuler? {
                    let rowY = headerRect.midY + bwc.textView.textContainerOrigin.y
                    let at = ruler.convert(NSPoint(x: 1, y: rowY), from: bwc.textView)
                    check(ruler.line(at: NSPoint(x: ruler.ruleThickness - 8, y: at.y)) == 2, "the chevron on a folded row belongs to the header's line (\(String(describing: ruler.line(at: NSPoint(x: ruler.ruleThickness - 8, y: at.y)))))")
                    check(ruler.visibleLine(of: close) == 2 && ruler.visibleLine(of: open + 100) == 2, "…as do its hidden text and closing line")
                    let ev = NSEvent.mouseEvent(with: .leftMouseDown, location: ruler.convert(NSPoint(x: ruler.ruleThickness - 8, y: at.y), to: nil),
                                                modifierFlags: [], timestamp: 0, windowNumber: bwc.window!.windowNumber, context: nil,
                                                eventNumber: 0, clickCount: 1, pressure: 1)!
                    ruler.mouseDown(with: ev)
                    check(bf.hidden.isEmpty, "clicking that chevron unfolds it")
                    bwc.foldLine(3)
                    bwc.textView.display()
                }
                // Collapse All folds it too (no size limit), and Expand All lays the lines out again.
                bwc.expandAll(nil)
                bwc.collapseAll(nil)
                check(bf.hidden.contains { $0.length > 3_500_000 }, "Collapse All folds big blocks too")
                bwc.expandAll(nil)
                blm.ensureLayout(forBoundingRect: bwc.textView.visibleRect, in: bwc.textView.textContainer!)   // as drawing does
                let unfolded = blm.lineFragmentRect(forGlyphAt: blm.glyphIndexForCharacter(at: bns.range(of: "\"key1\"").location), effectiveRange: nil)
                check(bf.hidden.isEmpty && unfolded.minY > headerRect.maxY && unfolded.height > 0, "unfolding lays its lines out again (\(bf.hidden.count), \(unfolded), header \(headerRect))")
                bd.close()
            }

            // YAML folds by indentation (lists under a key at the same indent too), XML by element.
            let yaml = "name: app\nservers:\n- host: a\n  port: 1\n- host: b\nscript: |\n  echo hi\n  run\n"
            let yr = FoldScanner.regions(yaml as NSString, kind: .indent(yaml: true))
            let yheads = (0..<yr.count).map { (yaml as NSString).substring(with: (yaml as NSString).lineRange(for: NSRange(location: yr.start[$0] - 1, length: 0))) }
            check(yheads == ["servers:\n", "- host: a\n", "script: |\n"], "YAML fold regions follow indentation (\(yheads))")
            let xml = "<MPD>\n  <Period id=\"0\">\n    <AdaptationSet/>\n    <!-- <x>\n -->\n  </Period>\n</MPD>\n"
            let xr = FoldScanner.regions(xml as NSString, kind: .tags(html: false))
            check(xr.count == 2 && (xml as NSString).substring(from: xr.end[1]).hasPrefix("</Period>"), "XML fold regions are elements (self-closing and comments skipped)")
            let html = "<ul>\n<li>a<br>\n<img src=x>\n</ul>\n<script>\nif (a < b) {}\n</script>\n"
            let hr = FoldScanner.regions(html as NSString, kind: .tags(html: true))
            check(hr.count == 2, "HTML: void elements don't open blocks and script text isn't parsed as tags (\(hr.count))")
            let js = "function f() {\n  // }\n  const s = \"}\";\n  return [\n    1\n  ];\n}\n"
            check(FoldScanner.regions(js as NSString, kind: .brackets(comments: true, singleQuotes: true, lineComments: true)).count == 2,
                  "JS fold regions skip braces in comments and strings")
        }

        // Go to Line, in both modes; Wrap Lines.
        do {
            let gd = JSONDocument()
            try! gd.read(from: url, ofType: "public.json")
            gd.makeWindowControllers()
            let gwc = gd.controller!
            gwc.window?.setContentSize(NSSize(width: 900, height: 600))
            gwc.window?.layoutIfNeeded()
            let m = gd.model
            var mapOK = true
            for l in stride(from: Int32(1), through: Int32(m.totalLines), by: Int(max(1, Int32(m.totalLines) / 997))) {
                if let it = m.item(atLine: l), m.lineOfItem(it) == l { continue }
                mapOK = false; break
            }
            check(mapOK && m.item(atLine: 0) == nil && m.item(atLine: Int32(m.totalLines) + 1) == nil
                  && m.item(atLine: Int32(m.totalLines)) == ~m.root, "every pretty-printed line maps to its tree row")
            gwc.collapseAll(nil)
            let target = m.totalLines / 2
            let okFolded = gwc.goTo(spec: target.formatted())   // "22 002", with a separator
            let at = gwc.textView.selectedRange().location
            let atLine = (gwc.textView.string as NSString).substring(to: at).filter { $0 == "\n" }.count + 1
            check(okFolded && atLine == target && gwc.folding.hiddenRange(at: at) == nil,
                  "Go to Line unfolds what hides the line and puts the cursor there (line \(atLine) of \(target))")
            gwc.expandAll(nil)
            gwc.setMode(.text)
            let okText = gwc.goTo(spec: "120:5")
            let sel = gwc.textView.selectedRange().location
            let ns = gwc.textView.string as NSString
            let lineNo = ns.substring(to: sel).filter { $0 == "\n" }.count + 1
            let lineStart = ns.lineRange(for: NSRange(location: sel, length: 0)).location
            let visible = gwc.textScroll.contentView.documentVisibleRect
            let lm = gwc.textView.layoutManager!
            let caret = lm.lineFragmentRect(forGlyphAt: lm.glyphIndexForCharacter(at: sel), effectiveRange: nil)
                .offsetBy(dx: 0, dy: gwc.textView.textContainerOrigin.y)
            check(okText && lineNo == 120 && sel - lineStart == 4 && visible.contains(NSPoint(x: visible.midX, y: caret.midY)),
                  "Go to Line in Text mode puts the caret at line:column, on screen (line \(lineNo), column \(sel - lineStart + 1))")
            check(!gwc.goTo(spec: "abc"), "Go to Line ignores input that isn't a number")
            let saved = Settings.wrapLines
            Settings.wrapLines = false
            let unwrapped = gwc.textView.textContainer!.widthTracksTextView == false && gwc.textScroll.hasHorizontalScroller
            Settings.wrapLines = true
            let wrapped = gwc.textView.textContainer!.widthTracksTextView && !gwc.textScroll.hasHorizontalScroller
                && gwc.textView.frame.width <= gwc.textScroll.contentView.documentVisibleRect.width + 1
            Settings.wrapLines = saved
            check(unwrapped && wrapped, "View › Wrap Lines switches wrapping on and off")
            // Text mode: the current line gets a band that follows the cursor.
            if let tv = gwc.textView as? DropTextView {
                gwc.setMode(.text)
                let ns = tv.string as NSString
                let line3 = ns.lineRange(for: NSRange(location: 0, length: 0)).upperBound
                let line3b = ns.lineRange(for: NSRange(location: line3, length: 0)).upperBound
                tv.setSelectedRange(NSRange(location: 0, length: 0))
                let r1 = tv.currentLineRect
                tv.setSelectedRange(NSRange(location: line3b + 1, length: 0))
                let r3 = tv.currentLineRect
                let lh = tv.layoutManager!.defaultLineHeight(for: tv.font!)
                check(r1 != nil && r3 != nil && abs((r3!.minY - r1!.minY) - 2 * lh) < 1 && abs(r1!.height - lh) < 1
                      && r1!.minX == 0 && r1!.width >= tv.bounds.width,
                      "Text mode highlights the current line across the full width, following the cursor")
                gwc.setMode(.tree)
            }
            // A view's fill stays inside its bounds (an opaque status bar once painted over the editor).
            do {
                let tvw = TintView(color: .red)
                tvw.frame = NSRect(x: 10, y: 10, width: 20, height: 20)
                let host = NSView(frame: NSRect(x: 0, y: 0, width: 40, height: 40))
                host.addSubview(tvw)
                let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
                let shift = NSAffineTransform()
                shift.translateX(by: 10, yBy: 10)   // the view's origin in the host
                shift.concat()
                tvw.draw(NSRect(x: -10, y: -10, width: 40, height: 40))   // a dirty rect past its bounds
                NSGraphicsContext.restoreGraphicsState()
                let scale = CGFloat(rep.pixelsWide) / host.bounds.width
                let inside = rep.colorAt(x: Int(20 * scale), y: Int(20 * scale))?.redComponent ?? 0   // the view's middle
                let outside = rep.colorAt(x: Int(3 * scale), y: Int(3 * scale))?.alphaComponent ?? 1    // a corner outside it
                check(inside > 0.9 && outside < 0.01, "tint views fill only their own bounds, whatever rect they're asked to draw")
                tvw.wantsLayer = true
                tvw.updateLayer()
                let shown = tvw.layer?.backgroundColor.flatMap { NSColor(cgColor: $0)?.usingColorSpace(.deviceRGB) }
                check(tvw.wantsUpdateLayer && (shown?.redComponent ?? 0) > 0.9 && tvw.layer?.contents == nil, "tint views: on screen, a colour on the layer instead of a bitmap")
            }
            // The blur under the toolbar: real backdrop blur, over the document, under the bars.
            let area = gwc.editorArea, edge = area.edge
            area.layoutSubtreeIfNeeded()
            let order = area.subviews
            let docIndex = order.lastIndex { $0 is NSScrollView } ?? -1
            let edgeIndex = order.firstIndex { $0 === edge } ?? -1
            let barsIndex = order.firstIndex { $0.identifier?.rawValue == "overlay" && $0 !== edge } ?? -1
            check(edge.usesBackdropBlur && edgeIndex > docIndex && barsIndex > edgeIndex
                  && edge.frame.height > (gwc.textScroll.contentInsets.top) && edge.hitTest(NSPoint(x: 5, y: 5)) == nil,
                  "the toolbar blur is a backdrop blur over the document, under the bars, and lets clicks through")
            gd.close()
        }

        // Unsaved changes: gutter marks from a line diff against the saved text, the toolbar pill,
        // and undoing back to the saved text makes the document clean again.
        do {
            typealias M = ChangeTracker.Mark
            let h = { (xs: [String]) in xs.map { ChangeTracker.hashes($0 as NSString, 0, ($0 as NSString).length)[0] } }
            let saved = h(["a", "b", "c", "d", "e"])
            check(ChangeTracker.marks(base: saved, b0: 0, b1: 5, current: h(["a", "B", "c", "x", "d"]), firstLine: 0)
                  == [M(line: 1, count: 1, kind: .modified, removed: 1), M(line: 3, count: 1, kind: .added), M(line: 5, count: 0, kind: .deleted, removed: 1)],
                  "changes: modified, added and deleted lines")

            let url = fm.temporaryDirectory.appendingPathComponent("bracebox-changes-\(UUID().uuidString).txt")
            let lines = (1...40).map { "line \($0)" }
            try! (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
            let d = JSONDocument()
            try! d.read(from: url, ofType: "public.plain-text")
            d.fileURL = url
            d.makeWindowControllers()
            guard let c = d.controller else { print("no controller"); return 1 }
            c.window?.toolbar?.items.forEach { _ = $0 }
            let tv = c.textView!, ns = { tv.string as NSString }
            func at(_ line: Int) -> Int { ns().range(of: "line \(line)\n").location }
            check(c.changes.marks.isEmpty && !d.isDocumentEdited && c.savePill.state == .clean, "changes: none when opened")
            if let item = c.window?.toolbar?.items.first(where: { $0.itemIdentifier == .saveState }) {
                if #available(macOS 26.0, *) {
                    check(!item.isBordered && !item.isHidden && c.savePill.intrinsicContentSize.width <= 1,
                          "changes: the saved-state slot has no capsule of its own and is 1 pt wide when opened")
                } else if #available(macOS 15.0, *) {
                    check(item.isHidden, "changes: no saved-state slot in the toolbar when opened")
                }
            }
            // The pill drawn before its toolbar slot has a size (the crash on ⌘S without changes):
            // nothing to draw, and no exception from a check mark through NaN points.
            do {
                let pill = SaveStatePill(frame: .zero)
                pill.set(.saved, animated: false)
                let img = NSImage(size: NSSize(width: 10, height: 10), flipped: true) { _ in pill.draw(pill.bounds); return true }
                _ = img.tiffRepresentation
                let stat = DiffStatButton(frame: .zero)
                stat.set(added: 1, removed: 2)
                let img2 = NSImage(size: NSSize(width: 10, height: 10), flipped: false) { _ in stat.draw(stat.bounds); return true }
                _ = img2.tiffRepresentation
                check(true, "changes: the Saved pill and the +/− button draw safely before they have a size")
            }
            // Leaving, the pill shrinks while it fades; its slot is hidden only once it's narrow.
            do {
                let pill = SaveStatePill(frame: .zero)
                var widths: [CGFloat] = [], hiddenAt: CGFloat = -1, shownAt: CGFloat = -1
                pill.onVisibilityChange = { v in if v { shownAt = pill.intrinsicContentSize.width } else { hiddenAt = pill.intrinsicContentSize.width } }
                pill.set(.edited(changes: 2, untitled: false), animated: false)
                let full = pill.intrinsicContentSize.width
                pill.set(.clean)
                let end = Date().addingTimeInterval(2)
                while hiddenAt < 0 && Date() < end {
                    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
                    widths.append(pill.intrinsicContentSize.width)
                }
                let steady = zip(widths, widths.dropFirst()).allSatisfy { $0 >= $1 }
                check(shownAt == 1 && full > 100 && hiddenAt <= 1 && steady && Set(widths).count > 3,
                      "changes: the pill shrinks away while fading, then its slot goes (\(Int(full)) → \(Int(hiddenAt)), \(Set(widths).count) steps)")
            }

            // ⌘S with nothing changed (it used to crash): saves, says Saved, stays clean.
            d.save(nil)
            let saveEnd = Date().addingTimeInterval(2)
            while c.savePill.state != .saved && Date() < saveEnd { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
            check(c.savePill.state == .saved && !d.isDocumentEdited && c.changes.marks.isEmpty,
                  "changes: ⌘S on an unchanged file saves and says Saved (\(c.savePill.state))")
            c.savePill.set(.clean, animated: false)
            do {   // the same for a JSON file, with its window (and toolbar) on screen
                let ju = fm.temporaryDirectory.appendingPathComponent("bracebox-save-\(UUID().uuidString).json")
                try! original.write(to: ju)
                let jd = JSONDocument()
                try! jd.read(from: ju, ofType: "public.json")
                jd.fileURL = ju
                jd.fileType = "public.json"
                jd.makeWindowControllers()
                jd.controller?.showWindow(nil)
                RunLoop.main.run(until: Date().addingTimeInterval(0.3))
                jd.save(nil)
                let end = Date().addingTimeInterval(3)
                while Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
                check(!jd.isDocumentEdited && (try? Data(contentsOf: ju)) == original,
                      "changes: ⌘S on an unchanged JSON file keeps it byte for byte")
                jd.close()
                try? fm.removeItem(at: ju)
            }
            tv.insertText("!", replacementRange: NSRange(location: at(3) + 6, length: 0))          // line 3 changed
            tv.insertText("new\n", replacementRange: NSRange(location: at(10), length: 0))         // a line before line 10
            tv.insertText("", replacementRange: NSRange(location: at(30), length: ("line 30\n" as NSString).length))   // line 30 gone
            c.changes.recomputeNow()
            check(c.changes.marks == [M(line: 2, count: 1, kind: .modified, removed: 1), M(line: 9, count: 1, kind: .added), M(line: 30, count: 0, kind: .deleted, removed: 1)],
                  "changes: typing marks the changed, added and deleted lines (\(c.changes.marks))")
            check(d.isDocumentEdited && c.savePill.state == .edited(changes: 3, untitled: false), "changes: the pill says Edited · 3 changes")
            if #available(macOS 15.0, *), !ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0)),
               let item = c.window?.toolbar?.items.first(where: { $0.itemIdentifier == .saveState }) {
                check(!item.isHidden, "changes: the pill's toolbar slot shows while edited")
                d.updateChangeCount(.changeCleared)
                let fadeEnd = Date().addingTimeInterval(2)
                while !item.isHidden && Date() < fadeEnd { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
                check(item.isHidden, "changes: …and is gone (no empty slot) when there's nothing to say")
                d.updateChangeCount(.changeDone)
                c.updateSavePill(animated: false)
            }
            check(c.changes.kind(atLine: 2) == .modified && c.changes.kind(atLine: 3) == nil && c.changes.deletion(atLine: 30),
                  "changes: per-line lookups for the gutter")
            tv.setSelectedRange(NSRange(location: 0, length: 0))
            c.nextChange(nil)
            let l1 = c.textRuler.lineIndex(of: tv.selectedRange().location)
            c.nextChange(nil)
            let l2 = c.textRuler.lineIndex(of: tv.selectedRange().location)
            check(l1 == 2 && l2 == 9, "changes: Next Change goes from one to the next (\(l1 + 1), \(l2 + 1))")
            for _ in 0..<3 { tv.undoManager?.undo() }
            c.changes.recomputeNow()
            check(tv.string == lines.joined(separator: "\n") + "\n" && c.changes.marks.isEmpty && !d.isDocumentEdited && c.savePill.state == .clean,
                  "changes: undoing everything makes the document clean again")
            tv.insertText("edit ", replacementRange: NSRange(location: 0, length: 0))
            c.changes.recomputeNow()
            var saveError: Error? = NSError(domain: "pending", code: 0)
            d.save(to: url, ofType: "public.plain-text", for: .saveOperation) { saveError = $0 }
            let until = Date().addingTimeInterval(3)
            while saveError != nil && (saveError as NSError?)?.domain == "pending" && Date() < until { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
            check(saveError == nil && !d.isDocumentEdited && c.savePill.state == .saved && c.changes.changeCount == 0
                  && c.changes.kind(atLine: 0) == .modified && c.changes.opacity <= 1,
                  "changes: saving says Saved, and the old bars start to fade")
            tv.insertText("x", replacementRange: NSRange(location: 0, length: 0))
            c.changes.recomputeNow()
            check(c.changes.marks == [M(line: 0, count: 1, kind: .modified, removed: 1)] && d.isDocumentEdited, "changes: measured from the save, not the open")
            // Typed at the end of a file that ends with a newline: every new line counts, blank ones too.
            let endLoc = (tv.string as NSString).length
            tv.insertText("more\n\nlast", replacementRange: NSRange(location: endLoc, length: 0))
            c.changes.recomputeNow()
            check(c.changes.marks.last == M(line: 40, count: 3, kind: .added), "changes: lines added at the end, blank ones included (\(c.changes.marks))")
            check(c.changes.addedLines == 4 && c.changes.removedLines == 1 && !c.diffStat.isHidden,
                  "changes: the status bar counts +\(c.changes.addedLines) −\(c.changes.removedLines)")
            c.showUnsavedChanges(nil)
            let sd = c.savedDiff
            check(sd != nil && sd!.diff.added == 4 && sd!.diff.removed == 1 && sd!.diff.blocks.count == 2
                  && sd!.diff.text(side: 0, sd!.diff.rowL[0]) == "edit line 1" && sd!.diff.text(side: 1, sd!.diff.rowR[0]) == "xedit line 1"
                  && sd!.diff.status[0] == 1,
                  "changes: side by side, the saved file against the text now")
            check(TextDiffView.changedSpan("xedit line 1", "edit line 1") == (0, 1), "changes: the changed part of a line is picked out")
            tv.insertText("y", replacementRange: NSRange(location: 0, length: 0))
            c.changes.recomputeNow()
            check(sd?.diff.added == 4 && sd?.diff.text(side: 1, 0) == "yxedit line 1", "changes: the side-by-side view follows typing")
            sd?.close()
            check(c.savedDiff == nil, "changes: closing it lets go")
            d.updateChangeCount(.changeCleared)
            d.close()
            try? fm.removeItem(at: url)
        }

        // A file opened from the sidebar: the new tab's sidebar shows the same folder, expanded the
        // same way, scrolled to the same place.
        do {
            let fm = FileManager.default
            let dir = fm.temporaryDirectory.appendingPathComponent("bracebox-sidebar-\(getpid())")
            try? fm.createDirectory(at: dir.appendingPathComponent("sub"), withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: dir) }
            for i in 0..<120 { try? Data("{\"i\": \(i)}".utf8).write(to: dir.appendingPathComponent(String(format: "f%03d.json", i))) }
            try? Data("{}".utf8).write(to: dir.appendingPathComponent("sub/inner.json"))
            func window(_ u: URL) -> (JSONDocument, DocWindowController) {
                let d = JSONDocument()
                try! d.read(from: u, ofType: "public.json")
                d.fileURL = u   // as opening it does
                d.makeWindowControllers()
                let c = d.controller!
                c.window?.setContentSize(NSSize(width: 900, height: 500))
                c.window?.layoutIfNeeded()
                return (d, c)
            }
            let (d1, c1) = window(dir.appendingPathComponent("f000.json"))
            let sb1 = c1.sidebar
            sb1.revealCurrent()
            // Scroll part-way down (not on a row boundary).
            let clip1 = sb1.subviews.compactMap { $0 as? NSScrollView }.first!.contentView
            clip1.scroll(to: NSPoint(x: 0, y: 913.5))
            sb1.subviews.compactMap { $0 as? NSScrollView }.first!.reflectScrolledClipView(clip1)
            let before = clip1.bounds.origin
            let target = dir.appendingPathComponent("f070.json")
            FileSidebar.handoff = (target, sb1.viewState!)
            let (d2, c2) = window(target)
            c2.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification))
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            let clip2 = c2.sidebar.subviews.compactMap { $0 as? NSScrollView }.first!.contentView
            check(c2.sidebar.root == sb1.root && abs(clip2.bounds.origin.y - before.y) < 0.5 && before.y > 100
                  && c2.sidebar.current?.lastPathComponent == "f070.json",
                  "a file opened from the sidebar keeps the list where it was (\(before.y) → \(clip2.bounds.origin.y))")
            // Refreshing keeps the exact scroll position too.
            sb1.refresh()
            check(abs(clip1.bounds.origin.y - before.y) < 0.5, "refreshing the sidebar doesn't move the list (\(clip1.bounds.origin.y))")
            d1.close(); d2.close()
        }

        // Opening a file replaces a lone new document nobody typed in, and leaves one with text alone.
        if Bundle.main.bundleIdentifier == nil {
            print("  skip  opening files through the document controller (run from BraceBox.app to test)")
        } else if NSDocumentController.shared is BraceDocumentController {
            let dc = NSDocumentController.shared
            dc.documents.forEach { $0.close() }
            func newDoc() -> JSONDocument {
                let d = JSONDocument()
                dc.addDocument(d)
                d.makeWindowControllers()
                d.showWindows()
                return d
            }
            func open(_ u: URL) -> NSDocument? {
                var done = false, got: NSDocument?
                dc.openDocument(withContentsOf: u, display: true) { d, _, e in
                    got = d; done = true
                    if let e { print("  (open failed: \(e.localizedDescription))") }
                }
                let until = Date().addingTimeInterval(10)
                while !done && Date() < until { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
                return got
            }
            let blank = newDoc()
            let first = open(url)
            check(first != nil && !dc.documents.contains(blank) && dc.documents.count == 1,
                  "opening a file closes the blank new document")
            dc.documents.forEach { $0.close() }
            let todo = FileManager.default.temporaryDirectory.appendingPathComponent("bracebox-\(getpid()).todo")
            try! Data("-[] a\n".utf8).write(to: todo)
            let td = open(todo) as? JSONDocument
            check(td?.controller?.showsChecklist == true && td?.fileType == "dev.oknice.bracebox.todo", "todo: opened as a Todo List document (\(td?.fileType ?? "-"))")
            td?.controller?.checklist.toggle(0)
            td?.save(nil)
            let until = Date().addingTimeInterval(5)
            while td?.isDocumentEdited == true && Date() < until { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
            check((try? String(contentsOf: todo, encoding: .utf8)) == "-[x] a\n", "todo: ⌘S writes the markdown to the file")
            td?.close()
            try? FileManager.default.removeItem(at: todo)
            let csv = FileManager.default.temporaryDirectory.appendingPathComponent("bracebox-\(getpid()).csv")
            try! Data("a,b\n1,2\n".utf8).write(to: csv)
            let cd = open(csv) as? JSONDocument
            check(cd?.controller?.showsTable == true, "csv: opened as a table (\(cd?.fileType ?? "-"))")
            cd?.controller?.table.edit(.init(row: 1, column: 1))
            check(cd?.isDocumentEdited == false, "csv: not a change until it's typed")
            cd?.controller?.table.editorView.insertText("3,45", replacementRange: NSRange(location: 0, length: 1))
            check(cd?.isDocumentEdited == true && cd?.controller?.table.editing != nil, "csv: a cell half typed counts as a change")
            cd?.save(nil)
            let csvUntil = Date().addingTimeInterval(5)
            while cd?.isDocumentEdited == true && Date() < csvUntil { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
            check((try? String(contentsOf: csv, encoding: .utf8)) == "a,b\n1,\"3,45\"\n" && cd?.isDocumentEdited == false, "csv: ⌘S with a cell half typed saves it too")
            cd?.close()
            try? FileManager.default.removeItem(at: csv)
            dc.documents.forEach { $0.close() }
            let typed = newDoc()
            typed.controller?.textView.insertText("notes", replacementRange: NSRange(location: 0, length: 0))
            let second = open(url)
            check(second != nil && dc.documents.contains(typed) && dc.documents.count == 2,
                  "a new document with text in it stays open")
            typed.controller?.textView.undoManager?.removeAllActions()
            typed.updateChangeCount(.changeCleared)
            dc.documents.forEach { $0.close() }
        } else {
            check(false, "the self-test runs with BraceBox's document controller")
        }

        print(failures == 0 ? "PASS" : "\(failures) FAILED")
        return failures == 0 ? 0 : 1
    }
}
