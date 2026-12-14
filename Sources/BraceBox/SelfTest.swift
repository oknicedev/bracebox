import AppKit

/// `BraceBox --selftest file.json`: drives a real document (with its window) through edits,
/// undo, redo, re-indenting and saving, and checks the results against Foundation's parser.
enum SelfTest {
    @MainActor
    static func run(_ url: URL) -> Int32 {
        FileDrop.dryRun = true   // never put up "can't open" alerts on the user's screen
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
        check(m.rowItem.count == m.count[root] + 2, "collapse all leaves the root's children")
        wc.expandAll(nil)
        check(m.rowItem.count == m.totalLines, "expand all shows every line")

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
        wc2.searchFor("^user (\\d+)$")
        wc2.replaceField.stringValue = "person #$1"
        d2.undoManager!.beginUndoGrouping(); wc2.replaceAll(nil); d2.undoManager!.endUndoGrouping()
        let replaced = try! JSONSerialization.jsonObject(with: try! d2.data(ofType: "public.json")) as! [String: Any]
        let newNames = (replaced["items"] as! [[String: Any]]).map { $0["name"] as! String }
        let wanted = names.map { n -> String in
            let s = n["name"] as! String
            return s.hasPrefix("user ") ? "person #" + s.dropFirst(5) : s
        }
        check(newNames == wanted, "regex Replace All with $1 (\(newNames.filter { $0.hasPrefix("person #") }.count) names)")
        var steps = 0
        while d2.undoManager!.canUndo { d2.undoManager!.undo(); steps += 1 }
        check(steps == 1 && (try! d2.data(ofType: "public.json")) == original, "Replace All undoes in one step")
        Finder.useRegex = false; Finder.matchCase = true
        check(d2.model.search(Finder("OSLO")).nodes.isEmpty && !d2.model.search(Finder("Oslo")).nodes.isEmpty, "match case")
        Finder.matchCase = false
        check(!d2.model.search(Finder("OSLO")).nodes.isEmpty, "ignore case")
        check(Finder("a(", regex: true).error != nil, "invalid regex is reported")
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
              "hiding the sidebar leaves no divider line; showing restores its width")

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
        check(!pj.isPlainText && pj.controller!.setMode(.tree) && pj.model.isValid, "a .txt holding JSON can be switched to JSON and shown as a tree")
        pt.close(); pj.close()

        // Shell scripts: by extension or shebang, highlighted, never validated.
        let script = "#!/usr/bin/env bash\n# deploy\nname=\"$USER\"\nif [ -n \"$1\" ]; then\n  echo 'hi' $name 42\nfi\n"
        try? Data(script.utf8).write(to: pdir.appendingPathComponent("deploy.sh"))
        try? Data(script.utf8).write(to: pdir.appendingPathComponent("deploy"))
        try? Data("#!/usr/bin/python3\nprint(1)\n".utf8).write(to: pdir.appendingPathComponent("tool"))
        func syn(_ n: String) -> Syntax? { let u = pdir.appendingPathComponent(n); return Syntax.detect(url: u, try! ByteStore.read(u)) }
        check(syn("deploy.sh") == .shell && syn("deploy") == .shell && syn("tool") == nil && syn("notes.txt") == nil,
              "shell scripts detected by .sh or a #! shell line (not by other #! lines)")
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
            gwc.tree.foldAll(true)
            let target = m.totalLines / 2
            let okTree = gwc.goTo(spec: target.formatted())   // "22 002", with a separator
            check(okTree && m.lineOfItem(gwc.tree.selected) == Int32(target) && m.rowOf(gwc.tree.selected) < m.rowItem.count
                  && m.rowItem[m.rowOf(gwc.tree.selected)] == gwc.tree.selected,
                  "Go to Line in the tree unfolds to the line and selects it")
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
            gd.close()
        }

        print(failures == 0 ? "PASS" : "\(failures) FAILED")
        return failures == 0 ? 0 : 1
    }
}
