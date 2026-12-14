import AppKit

/// Developer commands, run as `BraceBox --bench <file>` etc. Not shown in the app.
enum CLI {
    static let commands: Set<String> = ["--bench", "--diff", "--snapshot", "--check", "--selftest", "--textbench"]

    static func run(_ args: [String]) -> Int32 {
        switch args.first {
        case "--bench" where args.count >= 2: return bench(URL(fileURLWithPath: args[1]))
        case "--check" where args.count >= 2: return check(args.dropFirst().map { URL(fileURLWithPath: $0) })
        case "--diff" where args.count >= 3: return diff(URL(fileURLWithPath: args[1]), URL(fileURLWithPath: args[2]), dump: args.contains("--dump"))
        case "--selftest" where args.count >= 2:
            return MainActor.assumeIsolated { SelfTest.run(URL(fileURLWithPath: args[1])) }
        case "--textbench" where args.count >= 2:
            return MainActor.assumeIsolated { textBench(URL(fileURLWithPath: args[1]), highlight: !args.contains("--plain")) }
        case "--snapshot" where args.count >= 3:
            return MainActor.assumeIsolated { Snapshot.run(Array(args.dropFirst())) }
        default:
            print("usage: BraceBox --bench <file> | --check <files…> | --diff <a> <b> [--dump] | --snapshot <file> <out.png> [--dark] [--fold] [--search q] [--diff other]")
            return 2
        }
    }

    /// Text mode scrolling: opens the file in a window in Text mode and times page-by-page scrolls
    /// (each forced to draw), down and then across.
    @MainActor
    static func textBench(_ url: URL, highlight: Bool) -> Int32 {
        NSApplication.shared.setActivationPolicy(.prohibited)
        JSONHighlighter.enabled = highlight
        let savedWrap = Settings.wrapLines
        Settings.wrapLines = !CommandLine.arguments.contains("--nowrap")
        defer { Settings.wrapLines = savedWrap }
        let doc = JSONDocument()
        var t = CFAbsoluteTimeGetCurrent()
        do { try doc.read(from: url, ofType: "public.json") } catch { print(error); return 1 }
        doc.makeWindowControllers()
        defer { doc.close() }   // before the wrap setting is restored (its observers need a live document)
        guard let wc = doc.controller, let w = wc.window else { return 1 }
        w.setContentSize(NSSize(width: 1200, height: 800))
        w.layoutIfNeeded()
        print("open      \(ms(t))")
        t = CFAbsoluteTimeGetCurrent()
        wc.setMode(.text)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        let sv = wc.textScroll
        func draw() {
            if let r = sv.bitmapImageRepForCachingDisplay(in: sv.bounds) { sv.cacheDisplay(in: sv.bounds, to: r) }
        }
        draw()
        print("to text   \(ms(t))  (highlight \(highlight ? "on" : "off"), wrap \(Settings.wrapLines ? "on" : "off"))")
        let page = sv.contentView.bounds.height
        if ProcessInfo.processInfo.environment["BB_NORULER"] != nil { sv.rulersVisible = false }
        var worst = 0.0, total = 0.0, layoutT = 0.0, scrollT = 0.0
        let lm = wc.textView.layoutManager!, tc = wc.textView.textContainer!
        func step(_ p: NSPoint) {
            let s0 = CFAbsoluteTimeGetCurrent()
            sv.contentView.scroll(to: p)
            sv.reflectScrolledClipView(sv.contentView)
            let s1 = CFAbsoluteTimeGetCurrent()
            lm.ensureLayout(forBoundingRect: sv.contentView.documentVisibleRect, in: tc)
            let s2 = CFAbsoluteTimeGetCurrent()
            draw()
            let d = CFAbsoluteTimeGetCurrent() - s0
            scrollT += s1 - s0; layoutT += s2 - s1
            worst = max(worst, d); total += d
        }
        defer { print(String(format: "  of which scroll+observers %.0f ms, layout %.0f ms", scrollT * 1000, layoutT * 1000)) }
        let x0 = sv.contentView.bounds.minX
        for i in 1...40 { step(NSPoint(x: x0, y: CGFloat(i) * page * 0.5)) }
        print(String(format: "down      40 half-pages: %.0f ms total, worst %.0f ms", total * 1000, worst * 1000))
        worst = 0; total = 0
        let y = sv.contentView.bounds.minY
        for i in 1...40 { step(NSPoint(x: x0 + CGFloat(i) * 400, y: y)) }
        print(String(format: "across    40 steps:      %.0f ms total, worst %.0f ms", total * 1000, worst * 1000))
        worst = 0; total = 0
        for i in 1...20 { step(NSPoint(x: x0, y: CGFloat(i * 997 % 200) * page * 2)) }
        print(String(format: "jumps     20 far jumps:  %.0f ms total, worst %.0f ms", total * 1000, worst * 1000))
        return 0
    }

    static func ms(_ t: Double) -> String { String(format: "%.0f ms", (CFAbsoluteTimeGetCurrent() - t) * 1000) }

    static func load(_ url: URL) throws -> JSONModel {
        let store = try ByteStore.read(url)
        let m = JSONModel(store: store)
        let s = store.count >= 3 && store.ptr[0] == 0xEF && store.ptr[1] == 0xBB && store.ptr[2] == 0xBF ? 3 : 0
        m.root = try m.parse(start: s, end: store.count)
        return m
    }

    static func bench(_ url: URL) -> Int32 {
        var t = CFAbsoluteTimeGetCurrent()
        guard let store = try? ByteStore.read(url) else { print("cannot read"); return 1 }
        print("read      \(ms(t))  \(store.count.formatted()) bytes")
        t = CFAbsoluteTimeGetCurrent()
        let m = JSONModel(store: store)
        do { m.root = try m.parse(start: 0, end: store.count) } catch let e as JSONParseError {
            let lc = m.lineColumn(e.offset, from: 0)
            print("parse error at \(lc.line):\(lc.column): \(e.message)"); return 1
        } catch { return 1 }
        print("parse     \(ms(t))  \(m.nodeCount.formatted()) nodes, \(m.totalLines.formatted()) lines")
        t = CFAbsoluteTimeGetCurrent(); m.rebuildRows()
        print("rows      \(ms(t))  \(m.rowItem.count.formatted()) rows")
        t = CFAbsoluteTimeGetCurrent(); m.foldAll(true); m.rebuildRows()
        print("fold all  \(ms(t))  \(m.rowItem.count.formatted()) rows")
        m.foldAll(false); m.rebuildRows()
        t = CFAbsoluteTimeGetCurrent(); let r = m.search("zz9")
        print("search    \(ms(t))  \(r.nodes.count) hits")
        t = CFAbsoluteTimeGetCurrent(); let rx = m.search(Finder("^u\\d+9@", regex: true, matchCase: false))
        print("regex     \(ms(t))  \(rx.nodes.count) hits")
        t = CFAbsoluteTimeGetCurrent(); let pretty = m.serialize(m.root, style: Style(indent: 2))
        print("pretty    \(ms(t))  \(pretty.count.formatted()) bytes")
        t = CFAbsoluteTimeGetCurrent(); let mini = m.serialize(m.root, style: Style(indent: 0))
        print("minify    \(ms(t))  \(mini.count.formatted()) bytes")
        if pretty.count != 0, m.totalLines != pretty.split(separator: 10, omittingEmptySubsequences: false).count {
            print("LINE COUNT MISMATCH: model \(m.totalLines) vs text \(pretty.split(separator: 10, omittingEmptySubsequences: false).count)")
            return 1
        }
        t = CFAbsoluteTimeGetCurrent()
        let a = try? JSONSerialization.jsonObject(with: Data(bytesNoCopy: store.ptr, count: store.count, deallocator: .none), options: [.fragmentsAllowed])
        print("Foundation parse \(ms(t)) (reference)")
        let b = try? JSONSerialization.jsonObject(with: Data(mini), options: [.fragmentsAllowed])
        let same = (a as? NSObject)?.isEqual(b) ?? false
        print(same ? "roundtrip OK" : "ROUNDTRIP MISMATCH")
        return same ? 0 : 1
    }

    /// Prints "ok" or the first error for each file; used to compare against reference validators.
    static func check(_ urls: [URL]) -> Int32 {
        var bad: Int32 = 0
        for u in urls {
            do { _ = try load(u); print("ok    \(u.lastPathComponent)") } catch let e as JSONParseError {
                print("error \(u.lastPathComponent): \(e.message) @\(e.offset)"); bad = 1
            } catch { print("fail  \(u.lastPathComponent): \(error)"); bad = 1 }
        }
        return bad
    }

    static func diff(_ a: URL, _ b: URL, dump: Bool) -> Int32 {
        do {
            let l = try load(a), r = try load(b)
            let t = CFAbsoluteTimeGetCurrent()
            let d = DiffResult(left: l, right: r, leftName: a.lastPathComponent, rightName: b.lastPathComponent)
            print("diff \(ms(t)): \(d.rowL.count.formatted()) rows, \(d.blocks.count) blocks, ~\(d.changed) +\(d.added) -\(d.removed)")
            if dump {
                let R = RowRenderer.shared
                for i in 0..<d.rowL.count {
                    let ls = d.rowL[i] == BLANK ? "" : R.row(l, d.rowL[i], folds: false).string.string
                    let rs = d.rowR[i] == BLANK ? "" : R.row(r, d.rowR[i], folds: false).string.string
                    let mark = [" ", "~", "-", "+"][Int(d.status[i])]
                    print(mark, ls.padding(toLength: 40, withPad: " ", startingAt: 0), "|", rs)
                }
            }
            return 0
        } catch { print("error: \(error)"); return 1 }
    }
}
