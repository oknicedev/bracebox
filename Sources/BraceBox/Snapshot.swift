import AppKit

/// Renders a document window offscreen to a PNG: `BraceBox --snapshot file out.png [--dark]
/// [--fold] [--search q] [--text] [--diff other.json] [--edit]`. Used to check the UI in CI-like
/// settings without screen access.
enum Snapshot {
    @MainActor
    static func run(_ args: [String]) -> Int32 {
        TintView.drawn = true
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.appearance = NSAppearance(named: args.contains("--dark") ? .darkAqua : .aqua)
        let url = URL(fileURLWithPath: args[0]), out = URL(fileURLWithPath: args[1])
        func value(_ flag: String) -> String? {
            guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
            return args[i + 1]
        }

        // Theme and font for this render only (nothing is saved).
        RowRenderer.shared.configure(family: value("--font") ?? "", size: CGFloat(Double(value("--size") ?? "") ?? 12),
                                     theme: Theme.named(value("--theme")))
        if args.contains("--settings") {
            // --custom: show an editable copy of the --theme (removed again afterwards).
            var temp: Theme?
            let savedTheme = UserDefaults.standard.string(forKey: "Theme")
            if args.contains("--custom") {
                var t = RowRenderer.shared.theme.copy(named: "My Theme")
                t.opacity = 0.7
                t.frosted = true
                ThemeStore.put(t)
                Settings.themeID = t.id
                temp = t
            }
            defer {
                if let temp { ThemeStore.remove(temp.id) }
                if args.contains("--custom") { UserDefaults.standard.set(savedTheme, forKey: "Theme") }
            }
            let wc = SettingsWindowController.shared
            if let p = value("--settings").flatMap(SettingsWindowController.Pane.init(rawValue:)) { wc.show(p, animate: false) }
            wc.window?.contentView?.layoutSubtreeIfNeeded()
            return save(wc.window!, to: out)
        }
        if let other = value("--diff") {
            do {
                let l = try CLI.load(url), r = try CLI.load(URL(fileURLWithPath: other))
                let result = DiffResult(left: l, right: r, leftName: url.lastPathComponent, rightName: (other as NSString).lastPathComponent)
                let wc = DiffWindowController(result: result)
                wc.window?.setFrame(NSRect(x: 0, y: 0, width: 1200, height: 700), display: false)
                wc.window?.contentView?.layoutSubtreeIfNeeded()
                wc.reload()
                wc.go(to: Int(value("--block") ?? "0") ?? 0)
                return save(wc.window!, to: out)
            } catch { print(error); return 1 }
        }

        let doc = JSONDocument()
        do { try doc.read(from: url, ofType: "public.json") } catch { print(error); return 1 }
        doc.fileURL = url
        doc.makeWindowControllers()
        guard let wc = doc.controller, let w = wc.window else { return 1 }
        w.setFrame(NSRect(x: 0, y: 0, width: CGFloat(Double(value("--width") ?? "") ?? 1000), height: CGFloat(Double(value("--height") ?? "") ?? 640)), display: false)
        if args.contains("--noinspector") { wc.setInspector(shown: false) }
        if args.contains("--inspector") { wc.setInspector(shown: true) }
        w.contentView?.layoutSubtreeIfNeeded()
        wc.tree.resize()
        if args.contains("--fold") || args.contains("--foldline") {   // line numbers of big files are counted in the background
            let deadline = Date().addingTimeInterval(20)
            while wc.textRuler.lineCount == nil && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        }
        if args.contains("--fold") { wc.collapseAll(nil) }
        if args.contains("--select") { wc.tree.selectRow(Int(value("--select") ?? "3") ?? 3) }
        if args.contains("--edit") {
            let m = doc.model
            let n = m.rowItem[min(5, m.rowItem.count - 1)]
            wc.tree.select(item: n)
            wc.tree.beginInline(n, key: false)
        }
        if args.contains("--text") { wc.setMode(.text) }
        for spec in args.indices.filter({ args[$0] == "--foldline" && $0 + 1 < args.count }).map({ args[$0 + 1] }) {
            if let n = Int(spec) { wc.foldLine(n) }
        }
        if let n = value("--indent").flatMap(Int.init) {
            let item = NSMenuItem()
            item.tag = n
            wc.setIndentation(item)
            wc.window?.contentView?.layoutSubtreeIfNeeded()
        }
        if args.contains("--regex") { Finder.useRegex = true }
        if args.contains("--changes") {   // demo edits: a changed line, an added one, a deleted one
            let tv = wc.textView!
            func lineStart(_ n: Int) -> Int {
                var loc = 0
                for _ in 0..<n { loc = NSMaxRange((tv.string as NSString).lineRange(for: NSRange(location: loc, length: 0))) }
                return loc
            }
            let l3 = (tv.string as NSString).lineRange(for: NSRange(location: lineStart(3), length: 0))
            tv.insertText(" // edited", replacementRange: NSRange(location: NSMaxRange(l3) - 1, length: 0))
            tv.insertText("    \"added\": true,\n", replacementRange: NSRange(location: lineStart(7), length: 0))
            let gone = (tv.string as NSString).lineRange(for: NSRange(location: lineStart(12), length: 0))
            tv.insertText("", replacementRange: gone)
            wc.changes.recomputeNow()
            wc.updateSavePill(animated: false)
            if args.contains("--saved") { wc.savePill.set(.saved, animated: false) }   // the pill just after a save
            let pill = wc.savePill
            pill.settle()
            pill.setFrameSize(pill.intrinsicContentSize)
            pill.alphaValue = 1
            // The toolbar isn't in the snapshot: the pill goes in a file of its own, on the window's colour.
            let size = NSSize(width: pill.bounds.width + 16, height: 38)
            let image = NSImage(size: size, flipped: true) { r in
                w.backgroundColor.setFill(); r.fill()
                NSGraphicsContext.current?.cgContext.translateBy(x: 8, y: 8)
                w.effectiveAppearance.performAsCurrentDrawingAppearance { pill.draw(pill.bounds) }
                return true
            }
            if let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) {
                try? rep.representation(using: .png, properties: [:])?.write(to: out.deletingPathExtension().appendingPathExtension("pill.png"))
            }
        }
        if args.contains("--special") {   // for this render only (the setting isn't changed)
            (wc.textView.layoutManager as? FoldLayoutManager)?.showsSpecialCharacters = true
            wc.textView.needsDisplay = true
        }
                if let q = value("--search") { wc.searchFor(q) }
        if let r = value("--replace") { wc.showReplace(nil); wc.replaceField.stringValue = r; wc.updateStatus() }
        if let n = value("--line").flatMap(Int.init) { _ = wc.goTo(line: n); wc.stream.selectionChanged(); wc.updateStatus() }
        // --edititem n: the checklist with line n being edited; --markdown: the text behind it.
        if let n = value("--edititem").flatMap(Int.init), n > 0, n <= wc.checklist.list.lines.count {
            wc.checklist.edit(at: NSMaxRange(wc.checklist.list.lines[n - 1].range))
        }
        // --check n[,n…] [--after s]: those lines' boxes clicked, caught s seconds into the animation.
        if let lines = value("--check")?.split(separator: ",").compactMap({ Int($0) }) {
            w.setFrameOrigin(NSPoint(x: -20_000, y: 0))
            w.orderFrontRegardless()
            for n in lines { wc.checklist.toggle(n - 1) }
            RunLoop.main.run(until: Date().addingTimeInterval(Double(value("--after") ?? "") ?? 0))
        }
        if args.contains("--markdown") { wc.toggleRendered(nil) }
        // --cell row,column[,row,column]: that cell of a table selected (or a range); --editcell row,column: being edited.
        if let c = value("--cell")?.split(separator: ",").compactMap({ Int($0) }), c.count >= 2 {
            wc.table.select(.init(row: c[0], column: c[1]))
            if c.count >= 4 { wc.table.select(.init(row: c[2], column: c[3]), extend: true) }
        }
        if let c = value("--editcell")?.split(separator: ",").compactMap({ Int($0) }), c.count == 2 { wc.table.edit(.init(row: c[0], column: c[1])) }
        // --tool segment (the segment at --line) or --tool align: runs it and waits for the result.
        if let tool = value("--tool") {
            if tool == "align" { wc.stream.checkAlignment() } else { wc.stream.inspectSegmentAtCursor() }
            let deadline = Date().addingTimeInterval(15)
            while wc.stream.inspector.toolKind == nil && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        }
        // --wait s: lets asynchronous work (thumbnails decoding) finish first.
        if let s = value("--wait").flatMap(Double.init) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
        if args.contains("--inspector") || wc.stream.inspectorShown {
            wc.split.adjustSubviews()
            w.contentView?.layoutSubtreeIfNeeded()
            wc.stream.inspector.relayout()
            // --icard title: scrolls the inspector to the first card whose title contains it.
            if let t = value("--icard"), let c = (wc.stream.inspector.toolCards + wc.stream.inspector.cards).first(where: { $0.title.localizedCaseInsensitiveContains(t) }) {
                let clip = wc.stream.inspector.scroll.contentView
                clip.scroll(to: NSPoint(x: 0, y: max(0, c.frame.minY - 8)))
                wc.stream.inspector.scroll.reflectScrolledClipView(clip)
            }
            if let dy = value("--iscroll").flatMap(Double.init) {
                let clip = wc.stream.inspector.scroll.contentView
                clip.scroll(to: NSPoint(x: 0, y: clip.bounds.minY + dy))
                wc.stream.inspector.scroll.reflectScrolledClipView(clip)
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        }
        w.contentView?.layoutSubtreeIfNeeded()
        if let dy = value("--scroll").flatMap(Double.init) {
            let sv = wc.showsTable ? wc.table.scroll : wc.showsChecklist ? wc.checklistScroll : wc.textScroll.isHidden ? (wc.tree.enclosingScrollView ?? wc.textScroll) : wc.textScroll
            let clip = sv.contentView
            clip.scroll(to: NSPoint(x: clip.bounds.minX, y: clip.bounds.minY + dy))
            sv.reflectScrolledClipView(clip)
            wc.tree.resize()
        }
        if args.contains("--savediff") {   // the side-by-side "unsaved changes" window instead
            wc.showUnsavedChanges(nil)
            if let d = wc.savedDiff, let dw = d.window {
                d.go(to: 0)
                dw.contentView?.layoutSubtreeIfNeeded()
                d.view.display()
                return save(dw, to: out)
            }
        }
        return save(w, to: out)
    }

    @MainActor
    private static func save(_ w: NSWindow, to out: URL) -> Int32 {
        guard let view = w.contentView?.superview ?? w.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return 1 }
        view.cacheDisplay(in: view.bounds, to: rep)
        // Web views draw in a process of their own: ask them for a picture.
        var pictures: [(NSView, NSImage)] = []
        func ask(_ v: NSView) {
            if v.isHidden { return }
            if let web = v as? PreviewWeb {
                let until = Date().addingTimeInterval(8)
                while web.isLoading, Date() < until { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.6))
                var done = false
                web.takeSnapshot(with: nil) { i, _ in if let i { pictures.append((web, i)) }; done = true }
                while !done, Date() < until { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
                return
            }
            v.subviews.forEach(ask)
        }
        ask(view)
        if !pictures.isEmpty { view.cacheDisplay(in: view.bounds, to: rep) }
        // Scroll views draw their documents into separate tiles that cacheDisplay skips; paint them in.
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        func paint(_ v: NSView) {
            if v.isHidden { return }
            if let clip = v as? NSClipView, let doc = clip.documentView {
                let src = clip.documentVisibleRect
                if src.width > 0, src.height > 0, let r = doc.bitmapImageRepForCachingDisplay(in: src) {
                    doc.cacheDisplay(in: src, to: r)
                    let image = NSImage(size: src.size)
                    image.addRepresentation(r)
                    let dst = clip.convert(src, from: doc)
                    image.draw(in: view.convert(dst, from: clip), from: .zero, operation: .sourceOver, fraction: 1)
                }
            }
            v.subviews.forEach(paint)
            if let s = v as? NSScrollView {   // rulers sit above the document
                for ruler in [s.verticalRulerView].compactMap({ $0 }) where !ruler.isHidden {
                    if let r = ruler.bitmapImageRepForCachingDisplay(in: ruler.bounds) {
                        ruler.cacheDisplay(in: ruler.bounds, to: r)
                        let image = NSImage(size: ruler.bounds.size)
                        image.addRepresentation(r)
                        image.draw(in: view.convert(ruler.bounds, from: ruler))
                    }
                }
            }
        }
        paint(view)
        for (v, i) in pictures { i.draw(in: view.convert(v.bounds, from: v)) }
        // Views that float over the scroll views (replace bar, error banner) go on top again.
        func overlays(_ v: NSView) {
            if v.isHidden { return }
            if v.identifier?.rawValue == "overlay", v.bounds.height > 0, let r = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
                v.cacheDisplay(in: v.bounds, to: r)
                let image = NSImage(size: v.bounds.size)
                image.addRepresentation(r)
                image.draw(in: view.convert(v.bounds, from: v))
                return
            }
            v.subviews.forEach(overlays)
        }
        overlays(view)
        NSGraphicsContext.restoreGraphicsState()
        guard let png = rep.representation(using: .png, properties: [:]) else { return 1 }
        do { try png.write(to: out) } catch { print(error); return 1 }
        print("wrote \(out.path)")
        // The toolbar doesn't render offscreen: draw the search field (with its count) on its own.
        let docWindow = NSApp.windows.first { $0.windowController is DocWindowController }
        if let f = docWindow?.toolbar?.items.compactMap({ ($0 as? NSSearchToolbarItem)?.searchField }).first,
           !f.stringValue.isEmpty {
            let host = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 40), styleMask: [.borderless], backing: .buffered, defer: false)
            host.appearance = docWindow?.effectiveAppearance
            let probe = CountingSearchField(frame: NSRect(x: 10, y: 6, width: 280, height: 28))
            probe.stringValue = f.stringValue
            probe.countText = (f as? CountingSearchField)?.countText ?? ""
            host.contentView?.addSubview(probe)
            let v = host.contentView!
            if let r = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
                v.cacheDisplay(in: v.bounds, to: r)
                let fu = out.deletingPathExtension().appendingPathExtension("search.png")
                try? r.representation(using: .png, properties: [:])?.write(to: fu)
                print("wrote \(fu.path)")
            }
        }
        return 0
    }
}

extension DocWindowController {
    /// Test hook: gives the checklist the keyboard, with no line being edited.
    func focusChecklistForTest() { checklist.focus() }

    /// Test hook: runs a search as if typed.
    func searchFor(_ q: String) {
        guard let item = window?.toolbar?.items.compactMap({ $0 as? NSSearchToolbarItem }).first else { return }
        item.searchField.stringValue = q
        controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: item.searchField))
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
    }
}
