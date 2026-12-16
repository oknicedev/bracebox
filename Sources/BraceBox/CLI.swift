import AppKit
import AVFoundation

/// Developer commands, run as `BraceBox --bench <file>` etc. Not shown in the app.
enum CLI {
    static let commands: Set<String> = ["--bench", "--diff", "--snapshot", "--check", "--selftest", "--textbench", "--liveshot", "--inspect", "--lint", "--scte35", "--templates", "--decode", "--segment", "--align", "--dashplay", "--hlsplay", "--thumbs"]

    static func run(_ args: [String]) -> Int32 {
        switch args.first {
        case "--bench" where args.count >= 2: return bench(URL(fileURLWithPath: args[1]))
        case "--check" where args.count >= 2: return check(args.dropFirst().map { URL(fileURLWithPath: $0) })
        case "--diff" where args.count >= 3: return diff(URL(fileURLWithPath: args[1]), URL(fileURLWithPath: args[2]), dump: args.contains("--dump"))
        case "--selftest" where args.count >= 2:
            return MainActor.assumeIsolated { SelfTest.run(URL(fileURLWithPath: args[1])) }
        case "--textbench" where args.count >= 2:
            return MainActor.assumeIsolated { textBench(URL(fileURLWithPath: args[1]), highlight: !args.contains("--plain")) }
        case "--liveshot" where args.count >= 3:
            return MainActor.assumeIsolated { liveShot(URL(fileURLWithPath: args[1]), out: URL(fileURLWithPath: args[2]), args: Array(args.dropFirst(3))) }
        case "--inspect" where args.count >= 2, "--lint" where args.count >= 2:
            return inspect(args.dropFirst().filter { !$0.hasPrefix("--") }.map { URL(fileURLWithPath: $0) }, full: args[0] == "--inspect")
        case "--decode" where args.count >= 2:   // what Stream › Decode Selection shows
            return MainActor.assumeIsolated {
                guard let (title, body) = DocWindowController.decode(args[1]) else { print("nothing to decode"); return 1 }
                print(title); print(body); return 0
            }
        case "--templates" where args.count >= 2:   // writes the New from Template documents to a folder
            let dir = URL(fileURLWithPath: args[1], isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            for (k, t) in StreamTemplates.all.enumerated() {
                let ext = t.syntax == .dash ? "mpd" : t.syntax == .vast ? "vast.xml" : t.syntax == .vmap ? "vmap.xml" : t.syntax.fileExtension
                try? t.text.write(to: dir.appendingPathComponent(String(format: "%02d-template.%@", k, ext)), atomically: true, encoding: .utf8)
            }
            print("wrote \(StreamTemplates.all.count) templates to \(dir.path)")
            return 0
        case "--segment" where args.count >= 2:   // what Stream › Inspect Segment shows
            return segment(Array(args.dropFirst()))
        case "--align" where args.count >= 2:     // what Stream › Check Rendition Alignment shows
            return align(args[1])
        case "--dashplay" where args.count >= 2:   // plays an MPD in the inline DASH player for a while
            return MainActor.assumeIsolated { dashPlay(Array(args.dropFirst())) }
        case "--thumbs" where args.count >= 2:     // the thumbnails the inspector shows (PNGs into --out dir)
            return thumbs(Array(args.dropFirst()))
        case "--hlsplay" where args.count >= 2:    // plays a playlist in the HLS preview for a while
            return MainActor.assumeIsolated { hlsPlay(Array(args.dropFirst())) }
        case "--scte35" where args.count >= 2:
            let d = SCTE35(text: args[1])
            print(d.report)
            return d.error == nil ? 0 : 1
        case "--snapshot" where args.count >= 3:
            return MainActor.assumeIsolated { Snapshot.run(Array(args.dropFirst())) }
        default:
            print("usage: BraceBox --bench <file> | --check <files…> | --diff <a> <b> [--dump] | --snapshot <file> <out.png> [--dark] [--fold] [--search q] [--diff other]")
            return 2
        }
    }

    /// Streaming lint: `--lint files…` prints problems (exit 1 on errors, for CI); `--inspect`
    /// also prints what the Stream Inspector shows.
    static func inspect(_ urls: [URL], full: Bool) -> Int32 {
        var failed = false
        for url in urls {
            guard let data = try? Data(contentsOf: url) else { print("\(url.path): can't read"); failed = true; continue }
            let text = String(decoding: data, as: UTF8.self)
            let store = ByteStore(Array(data))
            guard let syntax = Syntax.detect(url: url, store), let r = StreamAnalyzer.report(for: text as NSString, syntax: syntax) else {
                print("\(url.lastPathComponent): not a streaming format BraceBox inspects"); continue
            }
            print("\(url.lastPathComponent) — \(r.title)" + (r.subtitle.isEmpty ? "" : " · \(r.subtitle)"))
            if full {
                if !r.badges.isEmpty { print("  [" + r.badges.map(\.text).joined(separator: "] [") + "]") }
                var out: [String] = []
                for card in r.cards { printCard(card, &out) }
                out.forEach { print($0) }
                if let cues = r.cues { print("  cues: \(cues.count)") }
                print("  links: \(r.links.count)" + (r.links.isEmpty ? "" : " — e.g. " + r.links.prefix(3).map(\.raw).joined(separator: ", ")))
            }
            for p in r.problems {
                let tag = p.severity == .error ? "error" : p.severity == .warning ? "warning" : "note"
                print("  \(url.lastPathComponent):\(p.line + 1): \(tag): \(p.message)")
                if p.severity == .error { failed = true }
            }
        }
        return failed ? 1 : 0
    }

    /// A file path or an http(s) URL.
    static func urlArg(_ s: String) -> URL {
        if s.hasPrefix("http://") || s.hasPrefix("https://"), let u = URL(string: s) { return u }
        return URL(fileURLWithPath: s)
    }

    /// Runs async work from the (synchronous) command line.
    static func wait<T>(_ work: @escaping @Sendable () async -> T) -> T {
        let box = AsyncBox<T>()
        let sem = DispatchSemaphore(value: 0)
        Task.detached { box.value = await work(); sem.signal() }
        sem.wait()
        return box.value!
    }

    /// A report as text: what `--inspect` prints, and Open as Text shows.
    static func describe(_ r: StreamReport, name: String) -> String {
        var out = ["\(name) — \(r.title)" + (r.subtitle.isEmpty ? "" : " · \(r.subtitle)")]
        if !r.badges.isEmpty { out.append("  [" + r.badges.map(\.text).joined(separator: "] [") + "]") }
        for card in r.cards { printCard(card, &out) }
        for p in r.problems {
            let tag = p.severity == .error ? "error" : p.severity == .warning ? "warning" : "note"
            out.append("  \(name):\(p.line + 1): \(tag): \(p.message)")
        }
        return out.joined(separator: "\n")
    }

    static func printReport(_ r: StreamReport, name: String) -> Bool {
        print(describe(r, name: name))
        return !r.problems.contains { $0.severity == .error }
    }

    /// `--segment <file|url> [--init <file|url>] [--expect secs] [--codecs a,b] [--dump]`, or
    /// `--segment <playlist|manifest> --line n` to inspect the segment on that line in context.
    static func segment(_ args: [String]) -> Int32 {
        func value(_ flag: String) -> String? { args.firstIndex(of: flag).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
        let target = urlArg(args[0])
        var url = target
        var ctx = SegmentContext()
        if let l = value("--line").flatMap(Int.init) {
            guard let data = try? Data(contentsOf: target) else { print("can't read \(target.path)"); return 1 }
            let ns = String(decoding: data, as: UTF8.self) as NSString
            guard let syntax = Syntax.detect(url: target, ByteStore(Array(data))), let r = StreamAnalyzer.report(for: ns, syntax: syntax) else { print("not a playlist or manifest"); return 1 }
            let lines = TextLines(ns)
            let onLine = l >= 1 && l <= lines.ranges.count ? r.links.filter { NSLocationInRange($0.range.location, lines.ranges[l - 1]) || $0.range.location == lines.ranges[l - 1].location } : []
            guard let link = onLine.first(where: { !$0.raw.lowercased().contains("init") }) ?? onLine.first,
                  let u = StreamKit.resolve(link.raw, base: target) else { print("no link on line \(l)"); return 1 }
            url = u
            ctx = SegmentContext.from(ns, syntax: syntax, line: l - 1, segmentURL: u, base: target, links: r.links)
        }
        if let i = value("--init") { ctx.initURL = urlArg(i) }
        if let e = value("--expect").flatMap(Double.init) { ctx.expectedDuration = e }
        if let c = value("--codecs") { ctx.manifestCodecs = c.split(separator: ",").map(String.init) }
        let probeURL = url, probeCtx = ctx
        let result = wait { await SegmentProbe.run(probeURL, context: probeCtx) }
        let ok = printReport(result.report, name: result.name)
        if args.contains("--dump") { print("\n" + result.dump) }
        return ok ? 0 : 1
    }

    /// `--thumbs <m3u8|mpd> [--out dir]`: where the thumbnails come from and each one decoded.
    static func thumbs(_ args: [String]) -> Int32 {
        func value(_ flag: String) -> String? { args.firstIndex(of: flag).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
        let url = urlArg(args[0])
        guard let text = wait({ try? await Remote.fetch(url) }).map({ String(decoding: $0.0, as: UTF8.self) }) else { print("can't read \(url)"); return 1 }
        let src: ThumbSource? = wait {
            if text.contains("<MPD") { var p = DASHPlan.build(text, base: url); await p.resolveIndexes(); return ThumbnailSources.dash(p) }
            return try? await ThumbnailSources.hls(text, base: url)
        } ?? nil
        guard let src else { print("no thumbnails"); return 1 }
        print("\(src.label) · \(src.items.count) thumbnails" + (src.declared.map { " · declared \($0.width)×\($0.height)" } ?? ""))
        if let n = src.note { print("  " + n) }
        let out = value("--out").map { URL(fileURLWithPath: $0) }
        if let out { try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true) }
        var failed = 0
        let results: [Result<KeyframeDecoder.Picture, KeyframeDecoder.ThumbError>] = wait {
            var cache: [String: [UInt8]] = [:]
            var r: [Result<KeyframeDecoder.Picture, KeyframeDecoder.ThumbError>] = []
            for it in src.items { r.append(await KeyframeDecoder.picture(it, initCache: &cache)) }
            return r
        } ?? []
        for (i, (it, res)) in zip(src.items, results).enumerated() {
            switch res {
            case .success(let p):
                print(String(format: "  %3d  %@  %4d×%-4d  %@  %@", i, StreamKit.clock(it.time), p.image.width, p.image.height, p.keyframe ? "key " : "NOT KEY", p.codec))
                if let out, let dest = CGImageDestinationCreateWithURL(out.appendingPathComponent(String(format: "thumb-%03d.png", i)) as CFURL, "public.png" as CFString, 1, nil) {
                    CGImageDestinationAddImage(dest, p.image, nil); CGImageDestinationFinalize(dest)
                }
            case .failure(let e):
                failed += 1
                print(String(format: "  %3d  %@  ✗ %@", i, StreamKit.clock(it.time), e.message))
            }
        }
        return failed == 0 ? 0 : 1
    }

    /// `--hlsplay <m3u8 file|url> [--seconds n] [--text name] [--rate r]`: plays it in the HLS preview
    /// (AVPlayer), offscreen, and prints time, subtitle options and the cue showing every second.
    @MainActor
    static func hlsPlay(_ args: [String]) -> Int32 {
        func value(_ flag: String) -> String? { args.firstIndex(of: flag).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
        NSApplication.shared.setActivationPolicy(.accessory)
        var url = urlArg(args[0])
        if url.isFileURL, let served = LocalServer.shared.url(for: url, root: url.deletingLastPathComponent()) { url = served }
        let card = PlayerCard()
        let w = NSWindow(contentRect: NSRect(x: -3000, y: 0, width: 420, height: 420), styleMask: [.borderless], backing: .buffered, defer: false)
        card.frame = NSRect(x: 0, y: 0, width: 420, height: 420)
        w.contentView?.addSubview(card)
        w.orderFrontRegardless()
        card.play(url, label: url.lastPathComponent)
        card.layoutContent()
        let seconds = value("--seconds").flatMap(Double.init) ?? 6
        var maxTime = 0.0, picked = false, listed = false, seeked = false
        let t0 = Date()
        while Date().timeIntervalSince(t0) < seconds {
            RunLoop.main.run(until: Date().addingTimeInterval(1))
            guard let item = card.player?.currentItem else { break }
            let t = item.currentTime().seconds
            maxTime = max(maxTime, t.isNaN ? 0 : t)
            if !listed, card.subsPopup.numberOfItems > 1 {
                listed = true
                print("  subtitles: " + card.subsPopup.itemTitles.dropFirst().joined(separator: ", "))
            }
            if let m = value("--text"), !picked, card.subsPopup.numberOfItems > 1 { picked = true; card.selectSubtitle(m) }
            if let st = value("--seek").flatMap(Double.init), !seeked, t > 0.5 {
                seeked = true
                card.player?.seek(to: CMTime(seconds: st, preferredTimescale: 600)); print("  seek to \(st)"); continue
            }
            if let r = value("--rate").flatMap(Float.init), t > 0.5, card.player?.rate != r, seeked || value("--seek") == nil {
                card.player?.rate = r
                if let item = card.player?.currentItem { print("  rate \(r) · fast-forward \(item.canPlayFastForward) · fast reverse \(item.canPlayFastReverse) · reverse \(item.canPlayReverse)") }
            }
            print(String(format: "  %4.1fs  t=%.2f  rate=%.0f  %@", Date().timeIntervalSince(t0), t.isNaN ? 0 : t, card.player?.rate ?? 0,
                         card.selectedSubtitle.map { "\($0): " + (card.currentCue.isEmpty ? "—" : card.currentCue.replacingOccurrences(of: "\n", with: " / ")) } ?? ""))
            if item.status == .failed { print("  failed: \(item.error?.localizedDescription ?? "?") \((item.error as NSError?)?.userInfo ?? [:])"); break }
            if args.contains("--debug") { print("   status \(item.status.rawValue) errors: " + (item.errorLog()?.events.map { "\($0.errorStatusCode) \($0.errorComment ?? "")" }.joined(separator: "; ") ?? "")) }
        }
        print(maxTime > 0.5 ? "played to \(String(format: "%.2f", maxTime)) s" : "didn't play")
        return maxTime > 0.5 ? 0 : 1
    }

    /// `--dashplay <mpd file|url> [--seconds n] [--seek t] [--level n]`: plays it in the inline
    /// player, offscreen, and prints the player's state every second (exit 1 if it never plays).
    @MainActor
    static func dashPlay(_ args: [String]) -> Int32 {
        func value(_ flag: String) -> String? { args.firstIndex(of: flag).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
        NSApplication.shared.setActivationPolicy(.accessory)
        let url = urlArg(args[0])
        guard let text = wait({ try? await Remote.fetch(url) }).map({ String(decoding: $0.0, as: UTF8.self) }) else { print("can't read \(url)"); return 1 }
        var plan = DASHPlan.build(text, base: url)
        let p = plan
        plan = wait { var q = p; await q.resolveIndexes(); return q }
        let card = DASHPlayerCard()
        let w = NSWindow(contentRect: NSRect(x: -3000, y: 0, width: 420, height: 480), styleMask: [.borderless], backing: .buffered, defer: false)
        card.frame = NSRect(x: 0, y: 0, width: 420, height: 480)
        w.contentView?.addSubview(card)
        w.orderFrontRegardless()
        card.layoutContent()
        var errors: [String] = []
        card.onError = { errors.append($0) }
        var refreshes = 0
        card.onNeedMore = { [weak card] in
            Task { @MainActor in
                guard let (d, _) = try? await Remote.fetch(url) else { return }
                card?.update(DASHPlan.build(String(decoding: d, as: UTF8.self), base: url))
                refreshes += 1
            }
        }
        card.play(plan, label: url.lastPathComponent)
        let seconds = value("--seconds").flatMap(Double.init) ?? 6
        var maxTime = 0.0
        var seeked = false, textOn = false, rated = false
        let t0 = Date()
        while Date().timeIntervalSince(t0) < seconds {
            RunLoop.main.run(until: Date().addingTimeInterval(1))
            var st: [String: Any]?
            card.state { st = $0 }
            let d = Date().addingTimeInterval(2)
            while st == nil && Date() < d { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
            guard let s = st else { continue }
            let time = s["time"] as? Double ?? 0
            maxTime = max(maxTime, time)
            print(String(format: "  %4.1fs  t=%.2f  ahead=%.1f  %@×%@  rep=%@  net=%.0f kbps  ready=%@  paused=%@", Date().timeIntervalSince(t0), time, s["ahead"] as? Double ?? 0,
                         "\(s["width"] ?? 0)", "\(s["height"] ?? 0)", "\(s["rep"] ?? "-")", (s["throughput"] as? Double ?? 0) / 1000, "\(s["readyState"] ?? "?")", "\(s["paused"] ?? "?")"))
            if let cue = s["cue"] as? String, let key = s["text"] as? String, !key.isEmpty { print("         \(key): \(cue.isEmpty ? "—" : cue.replacingOccurrences(of: "\n", with: " / "))") }
            if let l = value("--level"), time > 0, Date().timeIntervalSince(t0) < 1.5 { card.web?.evaluateJavaScript("level = \(l)") }
            if let m = value("--text"), !textOn, time > 0 { textOn = true; card.selectText(m) }
            if let r = value("--rate").flatMap(Float.init), !rated, time > 1 { rated = true; card.trick(r); print("  rate \(r)") }
            if let t = value("--seek").flatMap(Double.init), !seeked, time > 1 {
                seeked = true
                card.web?.evaluateJavaScript("v.currentTime = \(t)")
                print("  seek to \(t)")
            }
        }
        for e in errors { print("  error: \(e)") }
        if refreshes > 0 { print("  \(refreshes) live refreshes") }
        print(maxTime > 0.5 ? "played to \(String(format: "%.2f", maxTime)) s" : "didn't play")
        return maxTime > 0.5 ? 0 : 1
    }

    /// `--align <master playlist file|url>`.
    static func align(_ arg: String) -> Int32 {
        let url = urlArg(arg)
        let r = wait { () -> StreamReport in
            do {
                let (data, _) = try await Remote.fetch(url)
                return await RenditionAlignment.run(String(decoding: data, as: UTF8.self), base: url)
            } catch {
                var r = StreamReport(); r.title = "Couldn't fetch the master playlist"
                r.problems = [StreamProblem(severity: .error, line: 0, message: error.localizedDescription, range: nil)]
                return r
            }
        }
        return printReport(r, name: url.lastPathComponent) ? 0 : 1
    }

    private static func printCard(_ c: StreamReport.Card, _ out: inout [String]) {
        switch c {
        case .facts(let t, let f):
            out.append("  ▸ \(t)")
            for x in f { out.append("      \(x.label): \(x.value)") }
        case .table(let t, let cols, let rows, _):
            out.append("  ▸ \(t) (\(rows.count))")
            out.append("      " + cols.joined(separator: " | "))
            for r in rows.prefix(12) { out.append("      " + r.cells.joined(separator: " | ")) }
        case .ladder(let t, let rungs):
            out.append("  ▸ \(t)")
            for r in rungs { out.append("      \(r.label)  \(r.detail)") }
        case .segments(let t, let segs, let target):
            out.append("  ▸ \(t): \(segs.count) segments, target \(target) s, \(segs.filter(\.inAd).count) in ads, \(segs.filter(\.discontinuity).count) discontinuities")
        case .breaks(let t, let total, let b):
            out.append("  ▸ \(t)" + (total.map { " (of \(StreamKit.humanDuration($0)))" } ?? ""))
            for x in b { out.append("      \(x.position)  \(x.label)" + (x.duration.map { String(format: " · %.3f s", $0) } ?? "")) }
        case .tracking(let t, let d, let ev):
            out.append("  ▸ \(t) (ad of \(d) s)")
            for e in ev { out.append("      \(e.event) ×\(e.count)" + (e.at.map { String(format: " at %.2f s", $0) } ?? " on interaction")) }
        case .scte(let t, let items):
            out.append("  ▸ \(t)")
            for i in items { out.append("      line \(i.line + 1): \(i.decoded.summary)") }
        case .note(let t, let s): out.append("  ▸ \(t): \(s)")
        case .lanes(let t, let lanes, let focus):
            out.append("  ▸ \(t)" + (focus.map { "  (first mismatch at \(StreamKit.clock($0)))" } ?? ""))
            for l in lanes {
                out.append("      \(l.reference ? "◆" : l.bad.isEmpty ? "✓" : "✗") \(l.label)  \(l.detail)" + (l.bad.isEmpty ? "" : "  · \(l.bad.count) misaligned"))
            }
        case .stage: out.append("  ▸ caption preview")
        case .player: out.append("  ▸ player")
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

    /// Shows the file in a real on-screen window, scrolls it, and captures the window as the
    /// window server composites it (toolbar glass and scroll edge blur included). A process may
    /// always capture its own windows. Used to check the window chrome; flashes a window briefly.
    @MainActor
    static func liveShot(_ url: URL, out: URL, args: [String]) -> Int32 {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        if let i = args.firstIndex(of: "--theme"), i + 1 < args.count { Settings.themeID = args[i + 1] }
        // --opacity a[,b]: a custom copy of the theme at opacity a (switched to b once the window shows).
        var opacities: [CGFloat] = []
        var custom: Theme?
        if let i = args.firstIndex(of: "--opacity"), i + 1 < args.count {
            opacities = args[i + 1].split(separator: ",").compactMap { Double($0) }.map { CGFloat($0) }
            var t = RowRenderer.shared.theme.copy(named: "Live Opacity")
            t.opacity = opacities.first ?? 1
            t.frosted = true
            ThemeStore.put(t)
            Settings.themeID = t.id
            custom = t
        }
        defer { if let custom { ThemeStore.remove(custom.id) } }
        let doc = JSONDocument()
        do { try doc.read(from: url, ofType: "public.json") } catch { print(error); return 1 }
        doc.fileURL = url
        doc.makeWindowControllers()
        defer { doc.close() }
        guard let wc = doc.controller, let w = wc.window else { return 1 }
        w.setFrame(NSRect(x: 80, y: 80, width: 1000, height: 640), display: true)
        wc.showWindow(nil)
        w.level = .floating   // on top, so it isn't treated as hidden behind other windows
        w.orderFrontRegardless()
        if args.contains("--text") { wc.setMode(.text) }
        if args.contains("--replace") { wc.showReplace(nil) }
        if args.contains("--fold") || args.contains("--foldline") {   // line numbers of big files are counted in the background
            let deadline = Date().addingTimeInterval(20)
            while wc.textRuler.lineCount == nil && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        }
        if args.contains("--fold") { wc.collapseAll(nil) }
        if args.contains("--unfold") {   // fold everything, show it, then open it all again
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            wc.expandAll(nil)
        }
        for (i, a) in args.enumerated() where a == "--foldline" && i + 1 < args.count { if let n = Int(args[i + 1]) { wc.foldLine(n) } }
        if let i = args.firstIndex(of: "--scroll"), i + 1 < args.count, let dy = Double(args[i + 1]) {
            let sv = wc.textScroll.isHidden ? (wc.tree.enclosingScrollView ?? wc.textScroll) : wc.textScroll
            let clip = sv.contentView
            clip.scroll(to: NSPoint(x: clip.bounds.minX, y: clip.bounds.minY + dy))
            sv.reflectScrolledClipView(clip)
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        w.contentView?.display()
        CATransaction.flush()
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        typealias Capture = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
        guard let h = dlopen(nil, RTLD_NOW), let sym = dlsym(h, "CGWindowListCreateImage") else { print("no capture"); return 1 }
        let capture = unsafeBitCast(sym, to: Capture.self)
        // kCGWindowListOptionIncludingWindow = 8; kCGWindowImageBoundsIgnoreFraming = 1
        guard let img = capture(.null, 8, UInt32(w.windowNumber), 1)?.takeRetainedValue() else { print("capture failed"); return 1 }
        let rep = NSBitmapImageRep(cgImage: img)
        do { try rep.representation(using: .png, properties: [:])?.write(to: out) } catch { print(error); return 1 }
        print("wrote \(out.path) (\(img.width)×\(img.height))")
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

/// Carries an async result back to synchronous code (the CLI, self-tests).
final class AsyncBox<T>: @unchecked Sendable { var value: T?; init() {} }
