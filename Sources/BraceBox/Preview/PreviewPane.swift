import AppKit
import UniformTypeIdentifiers
import WebKit

/// The right pane for an SVG image or a markdown document: what it looks like, as you type. A web
/// view draws it, with nothing to run or fetch: scripts are off, and the page may load only the
/// document's own image files (and images on the web once you ask for them).
final class PreviewPane: NSView, WKNavigationDelegate {
    enum Kind: Equatable { case svg, markdown }

    private(set) var kind = Kind.svg
    /// Jumps to a line (from 1) in the editor.
    var onJump: ((Int) -> Void)?
    /// A link to another file or the web was clicked.
    var onOpen: ((URL) -> Void)?
    /// The editor's place, asked for after each update.
    private(set) var web: PreviewWeb?

    private let titleLabel = NSTextField(labelWithString: "")
    private let info = NSButton(title: "", target: nil, action: nil)
    private let backdrop = NSSegmentedControl(images: [symbol("checkerboard.rectangle", "Checkerboard"), symbol("sun.max", "White"), symbol("moon", "Black")],
                                              trackingMode: .selectOne, target: nil, action: nil)
    private let zoomer = NSSegmentedControl(labels: ["−", "Fit", "+"], trackingMode: .momentary, target: nil, action: nil)
    private let remote = NSButton(title: "Load Remote Images", target: nil, action: nil)
    private let line = NSBox()
    private let queue = DispatchQueue(label: "dev.oknice.bracebox.preview", qos: .userInitiated)

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        titleLabel.font = IC.font(10, .semibold)
        info.isBordered = false
        info.alignment = .left
        info.target = self
        info.action = #selector(infoClicked)
        info.lineBreakMode = .byTruncatingTail
        info.setButtonType(.momentaryChange)
        for (c, tips, action) in [(backdrop, ["On a checkerboard", "On white", "On black"], #selector(backdropPicked)),
                                  (zoomer, ["Zoom out", "Fit to the pane", "Zoom in"], #selector(zoomPicked))] {
            c.controlSize = .small
            c.target = self
            c.action = action
            for (i, t) in tips.enumerated() { c.setToolTip(t, forSegment: i) }
        }
        backdrop.selectedSegment = 0
        remote.controlSize = .small
        remote.bezelStyle = .rounded
        remote.target = self
        remote.action = #selector(remoteClicked)
        remote.isHidden = true
        line.boxType = .separator
        for v in [titleLabel, backdrop, zoomer, remote, info, line] as [NSView] { addSubview(v) }
        applyTheme()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func makeWeb() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.setURLSchemeHandler(PreviewFiles(), forURLScheme: PreviewFiles.scheme)
        let w = PreviewWeb(frame: .zero, configuration: config)
        w.setValue(false, forKey: "drawsBackground")
        w.navigationDelegate = self
        w.onZoom = { [weak self] f in self?.zoom(by: f) }
        addSubview(w, positioned: .below, relativeTo: titleLabel)
        web = w
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    /// Lets the web view go, and the process it runs in, until `show` is called again. What was
    /// picked here (zoom, backdrop, remote images) stays.
    func sleep() {
        web?.navigationDelegate = nil
        web?.removeFromSuperview()
        web = nil
        ready = false
        shown = nil
    }

    // MARK: The document

    private struct Input { var text: String, base: URL? }
    private var input: Input?
    private var dirty = false, working = false
    /// What's on the page, put back if it's loaded again.
    private var shown: [String: Any]?
    private var ready = false
    private var pageBase: URL?
    private var loadRemote = false
    private var problem: Int?
    private var size = NSSize.zero
    private var scale: CGFloat?   // nil: fitted

    /// For tests: updates that reached the page.
    private(set) var updates = 0
    var infoText: String { info.title }
    var offersRemoteImages: Bool { !remote.isHidden }

    func show(_ kind: Kind, text: String, base: URL?) {
        let other = kind != self.kind || base != input?.base
        if other || web == nil {
            self.kind = kind
            if other { loadRemote = false; scale = nil }
            input = Input(text: text, base: base)
            if web == nil { makeWeb() }
            loadPage()
        }
        input = Input(text: text, base: base)
        titleLabel.stringValue = kind == .svg ? "PREVIEW" : "MARKDOWN PREVIEW"
        for v in [backdrop, zoomer] { v.isHidden = kind != .svg }
        if kind == .svg { remote.isHidden = true }
        needsLayout = true
        dirty = true
        work()
    }

    /// One update at a time, always of the newest text.
    private func work() {
        guard dirty, !working, let i = input else { return }
        dirty = false
        working = true
        let kind = kind, remote = loadRemote
        queue.async { [weak self] in
            let done: (PreviewPane) -> Void
            switch kind {
            case .svg:
                let s = SVGSource(i.text)
                done = { $0.take(s) }
            case .markdown:
                if i.text.utf16.count > MarkdownHTML.maxLength {
                    done = { $0.say("Too long to preview (over \(MarkdownHTML.maxLength.formatted()) characters)", problem: nil) }
                } else {
                    let m = MarkdownHTML(i.text, base: i.base, loadRemote: remote)
                    let words = i.text.split { !$0.isLetter && !$0.isNumber && $0 != "'" && $0 != "’" }.count
                    done = { $0.take(m, words: words) }
                }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.working = false
                if kind == self.kind { done(self) }
                self.work()
            }
        }
    }

    private func take(_ s: SVGSource) {
        if let p = s.problem {   // half typed: the last good picture stays
            say(p.text, problem: p.line)
            return
        }
        size = s.size
        shown = ["svg": s.data.base64EncodedString(), "w": size.width, "h": size.height]
        push()
        updateInfo(note: s.note)
    }

    private func take(_ m: MarkdownHTML, words: Int) {
        remote.isHidden = m.remoteImages == 0 || loadRemote
        remote.toolTip = "\(m.remoteImages == 1 ? "An image is" : "\(m.remoteImages) images are") on the web. Loading tells those servers you opened this."
        needsLayout = true
        shown = ["html": m.html]
        push()
        say("\(words.formatted()) word\(words == 1 ? "" : "s")", problem: nil)
    }

    private var svgNote: String?
    private func updateInfo(note: String? = nil) {
        if let note { svgNote = note.isEmpty ? nil : note }
        func n(_ v: CGFloat) -> String { Double(v).formatted(.number.precision(.fractionLength(0...2))) }
        say("\(n(size.width)) × \(n(size.height))   ·   \(Int((fitted * 100).rounded()))%" + (svgNote.map { "   ·   " + $0 } ?? ""), problem: nil)
    }

    private func say(_ s: String, problem: Int?) {
        self.problem = problem
        info.title = s
        info.contentTintColor = problem == nil ? IC.dim : IC.bad
        info.toolTip = problem == nil ? s : "\(s)\nClick to go there"
    }

    @objc private func infoClicked() { if let problem { onJump?(problem) } }

    // MARK: The page

    private func loadPage() {
        ready = false
        shown = nil
        // Relative addresses in raw HTML start from the document's folder.
        pageBase = input?.base.map { $0.isFileURL ? URL(string: PreviewFiles.address($0.deletingLastPathComponent()))! : $0 } ?? URL(string: "\(PreviewFiles.scheme)://none/")
        let images = "\(PreviewFiles.scheme): data:" + (loadRemote ? " https: http:" : "")
        web?.loadHTMLString("""
        <!DOCTYPE html><html><head><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src \(images); style-src 'unsafe-inline'; form-action 'none'; base-uri 'none'">
        <meta http-equiv="x-dns-prefetch-control" content="off"><meta name="referrer" content="no-referrer">
        <style>\(kind == .svg ? Self.svgCSS : Self.markdownCSS)</style><style id="theme">\(themeCSS)</style></head>
        <body>\(kind == .svg ? "<div id=\"stage\"><img id=\"it\" alt=\"\"></div>" : "<article id=\"it\"></article>")</body></html>
        """, baseURL: pageBase)
    }

    private func run(_ js: String, _ arguments: [String: Any] = [:]) {
        guard ready else { return }
        web?.callAsyncJavaScript(js, arguments: arguments, in: nil, in: .defaultClient) { [weak self] r in
            if case .success = r { self?.updates += 1 }
        }
    }

    private func push() {
        guard let shown else { return }
        if kind == .svg {
            run("bb.set(svg)", ["svg": shown["svg"]!])
            fit()
        } else {
            run("bb.set(html)", ["html": shown["html"]!])
        }
    }

    func webView(_ w: WKWebView, didFinish navigation: WKNavigation!) {
        ready = true
        run(kind == .svg ? "globalThis.bb = { set(s) { document.getElementById('it').src = 'data:image/svg+xml;base64,' + s } }" : Self.markdownJS)
        push()
        sendPlace()
    }

    func webViewWebContentProcessDidTerminate(_ w: WKWebView) { let s = shown; loadPage(); shown = s }

    /// Nothing navigates the preview but links within it. Others open where they belong.
    func webView(_ w: WKWebView, decidePolicyFor a: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let u = a.request.url else { decisionHandler(.cancel); return }
        func bare(_ u: URL?) -> String { (u?.absoluteString ?? "").components(separatedBy: "#")[0] }
        if a.navigationType == .other, a.targetFrame?.isMainFrame == true, !ready { decisionHandler(.allow); return }
        if a.navigationType == .linkActivated, a.targetFrame?.isMainFrame != false, u.fragment != nil, bare(u) == bare(pageBase) { decisionHandler(.allow); return }
        decisionHandler(.cancel)
        guard a.navigationType == .linkActivated else { return }
        if u.scheme == PreviewFiles.scheme {
            if u.host == PreviewFiles.host { onOpen?(PreviewFiles.file(u)) } else { NSSound.beep() }
        } else if ["http", "https", "mailto", "file"].contains(u.scheme ?? "") { onOpen?(u) }
    }

    // MARK: Zoom and backdrop (SVG)

    /// The picture's scale: picked, or what fits in the pane.
    private var fitted: CGFloat {
        if let scale { return scale }
        guard size.width > 0, size.height > 0, let web else { return 1 }
        return max(0.01, min((web.bounds.width - 40) / size.width, (web.bounds.height - 40) / size.height))
    }

    private func fit() {
        guard kind == .svg, size.width > 0 else { return }
        run("const i = document.getElementById('it'); i.style.width = w + 'px'; i.style.height = h + 'px'", ["w": size.width * fitted, "h": size.height * fitted])
    }

    func zoom(by f: CGFloat?) {
        guard kind == .svg else { return }
        let most = max(1, 16_000 / max(size.width, size.height, 1))
        scale = f.map { min(max(fitted * $0, 0.01), most) }
        fit()
        if problem == nil { updateInfo() }
    }

    @objc private func zoomPicked() { zoom(by: [1 / 1.4, nil, 1.4][max(0, zoomer.selectedSegment)]) }
    @objc private func backdropPicked() { run("document.getElementById('theme').textContent = css", ["css": themeCSS]) }
    func pickBackdrop(_ i: Int) { backdrop.selectedSegment = i; backdropPicked() }

    @objc func remoteClicked() {
        loadRemote = true
        remote.isHidden = true
        loadPage()   // what a page may load is fixed when it's made
        dirty = true
        work()
    }

    // MARK: Following the editor (markdown)

    /// Scrolls so a line of the source (from 1, with a fraction) is as far down the pane as `at`
    /// (0 the top, 1 the bottom), or to the end.
    func follow(line: Double, at: Double = 0, atEnd: Bool) {
        guard kind == .markdown, place?.line != line || place?.at != at || place?.atEnd != atEnd else { return }
        place = (line, at, atEnd)
        sendPlace()
    }

    private var place: (line: Double, at: Double, atEnd: Bool)?

    private func sendPlace() {
        guard kind == .markdown, let (line, at, atEnd) = place else { return }
        run("bb.follow(line, at, end)", ["line": line, "at": at, "end": atEnd])
    }

    private static let markdownJS = """
    globalThis.bb = {
      line: 1, at: 0, end: false, y: 0, keys: [],
      // Only the blocks that changed are replaced, so pictures don't blink and opened details stay open.
      set(html) {
        const mine = Math.abs(scrollY - this.y) < 2, it = document.getElementById('it'), t = document.createElement('template');
        t.innerHTML = html;
        const fresh = [...t.content.childNodes], old = [...it.childNodes], was = this.keys;
        const keys = fresh.map(n => (n.outerHTML ?? n.textContent).replace(/ data-l="\\d+"/g, ''));
        const most = Math.min(keys.length, was.length);
        let i = 0, j = 0;
        while (i < most && keys[i] === was[i]) i++;
        while (j < most - i && keys[keys.length - 1 - j] === was[was.length - 1 - j]) j++;
        const lines = n => n.querySelectorAll ? [n, ...n.querySelectorAll('[data-l]')].filter(e => e.dataset?.l) : [];
        const keep = (a, b) => { const m = lines(b); lines(a).forEach((e, k) => { if (m[k]) e.dataset.l = m[k].dataset.l; }); };
        for (let k = 0; k < i; k++) keep(old[k], fresh[k]);
        for (let k = 1; k <= j; k++) keep(old[old.length - k], fresh[fresh.length - k]);
        const next = j ? old[old.length - j] : null;
        old.slice(i, old.length - j).forEach(n => n.remove());
        fresh.slice(i, fresh.length - j).forEach(n => it.insertBefore(n, next));
        this.keys = keys;
        if (mine) this.go();
      },
      follow(line, at, end) { this.line = line; this.at = at; this.end = end; this.go(); },
      go() {
        let y = 0;
        if (this.end) y = document.documentElement.scrollHeight;
        else if (this.line > 1) {
          let a = null, b = null;
          for (const e of document.querySelectorAll('[data-l]')) {
            const l = +e.dataset.l;
            if (a && l < +a.dataset.l) continue;   // a footnote, shown after the text it's written before
            if (l <= this.line) a = e; else { b = e; break; }
          }
          const top = e => e.getBoundingClientRect().top + scrollY;
          if (a) {
            y = top(a);
            if (b) y += (top(b) - y) * Math.min(1, (this.line - a.dataset.l) / Math.max(1, b.dataset.l - a.dataset.l));
          }
          y -= Math.max(16, this.at * innerHeight);
        }
        scrollTo(0, y);
        this.y = scrollY;
      }
    };
    """

    // MARK: Look

    func applyTheme() {
        titleLabel.textColor = IC.dim
        if problem == nil { info.contentTintColor = IC.dim }
        info.font = IC.digits(11)
        run("document.getElementById('theme').textContent = css", ["css": themeCSS])
    }

    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); applyTheme() }

    override func layout() {
        super.layout()
        let top = safeAreaInsets.top, bar: CGFloat = 34, w = bounds.width
        titleLabel.sizeToFit()
        titleLabel.frame.origin = NSPoint(x: 16, y: top + (bar - titleLabel.frame.height) / 2)
        var x = w - 12
        for v in [zoomer, backdrop, remote] as [NSControl] where !v.isHidden {
            v.sizeToFit()
            x -= v.frame.width
            v.frame.origin = NSPoint(x: x, y: top + (bar - v.frame.height) / 2)
            x -= 8
        }
        titleLabel.isHidden = titleLabel.frame.maxX > x
        let foot: CGFloat = 26
        line.frame = NSRect(x: 0, y: bounds.height - foot, width: w, height: 1)
        info.frame = NSRect(x: 14, y: bounds.height - foot + 4, width: w - 28, height: foot - 7)
        let r = NSRect(x: 0, y: top + bar, width: w, height: max(0, bounds.height - top - bar - foot))
        if let web, web.frame != r {
            web.frame = r
            if kind == .svg, scale == nil, size.width > 0 { fit(); if problem == nil { updateInfo() } }
        }
    }

    private var themeCSS: String {
        let t = RowRenderer.shared.theme
        var out = ""
        (t.appearance.flatMap(NSAppearance.init(named:)) ?? effectiveAppearance).performAsCurrentDrawingAppearance {
            func css(_ c: NSColor, _ a: CGFloat = 1) -> String {
                let c = c.resolvedSRGB
                return String(format: "rgba(%d,%d,%d,%.3f)", Int((c.redComponent * 255).rounded()), Int((c.greenComponent * 255).rounded()), Int((c.blueComponent * 255).rounded()), c.alphaComponent * a)
            }
            if kind == .svg {
                let dark = t.isDark
                out = backdrop.selectedSegment == 1 ? "html { background: #fff }" : backdrop.selectedSegment == 2 ? "html { background: #111 }"
                    : "html { --a: \(dark ? "#2a2a2e" : "#fff"); --b: \(dark ? "#38383d" : "#e9e9ec"); background: repeating-conic-gradient(var(--b) 0 25%, var(--a) 0 50%) 0 0 / 20px 20px }"
                return
            }
            let size = 14 * RowRenderer.shared.fontSize / 12
            let mono = RowRenderer.shared.family.isEmpty ? "ui-monospace" : "\"\(RowRenderer.shared.family.replacingOccurrences(of: "\"", with: ""))\", ui-monospace"
            let comment = CodeHighlighter.color(.comment, t)
            out = """
            :root { color-scheme: \(t.isDark ? "dark" : "light"); --fg: \(css(t.foreground)); --dim: \(css(t.foreground, 0.62)); --line: \(css(t.foreground, 0.14)); --wash: \(css(t.foreground, 0.055));
              --link: \(css(t.key)); --good: \(css(t.string)); --warn: \(css(t.number)); --odd: \(css(t.literal)); --tick: \(t.isDark ? "#1c1c1e" : "#fff"); --size: \(size)px; --mono: \(mono), monospace }
            .comment { color: \(css(comment)) } .punctuation { color: \(css(t.punctuation)) } .string { color: var(--good) } .number, .entity { color: var(--warn) }
            .keyword, .attribute { color: var(--odd) } .tag { color: var(--link) }
            """
        }
        return out
    }

    private static let svgCSS = """
    html, body { margin: 0; min-height: 100vh }
    #stage { display: grid; place-items: center; min-width: 100%; width: max-content; min-height: 100vh; box-sizing: border-box; padding: 20px }
    #it { display: block }
    #it:not([src]) { visibility: hidden }
    """

    private static let markdownCSS = """
    body { margin: 0; color: var(--fg); font: var(--size)/1.6 -apple-system, system-ui; -webkit-font-smoothing: antialiased; overflow-wrap: break-word }
    article { max-width: 46em; margin: 0 auto; padding: 10px 24px 60px }
    article > :first-child { margin-top: 0 }
    h1, h2, h3, h4, h5, h6 { line-height: 1.25; margin: 1.6em 0 .6em; font-weight: 650; text-wrap: balance }
    h1 { font-size: 1.9em; letter-spacing: -.015em } h2 { font-size: 1.45em; letter-spacing: -.01em } h3 { font-size: 1.2em } h4 { font-size: 1em } h5, h6 { font-size: .9em; color: var(--dim) }
    h1, h2 { padding-bottom: .3em; border-bottom: 1px solid var(--line) }
    p, ul, ol, pre, blockquote, .table { margin: 0 0 1em }
    ul, ol { padding-left: 1.7em } li { margin: .25em 0 } li > ul, li > ol { margin-bottom: 0 } li > p { margin: .6em 0 }
    li:has(> input) { list-style: none } 
    li > input { appearance: none; box-sizing: border-box; width: 1.05em; height: 1.05em; margin: 0 .45em 0 -1.5em; vertical-align: -.17em; border: 1.5px solid var(--dim); border-radius: .3em }
    li > input:checked { border-color: var(--good); background: var(--good) }
    li > input:checked::after { content: ""; display: block; width: .26em; height: .52em; margin: .06em auto 0; border: solid var(--tick); border-width: 0 .13em .13em 0; transform: rotate(45deg) }
    .front + h1, .front + h2 { margin-top: .8em }
    a { color: var(--link); text-decoration: none } a:hover { text-decoration: underline }
    code { font-family: var(--mono); font-size: .88em; background: var(--wash); padding: .15em .35em; border-radius: 5px }
    pre { background: var(--wash); border-radius: 9px; padding: .85em 1em; overflow-x: auto; line-height: 1.5; font-family: var(--mono); font-size: .88em }
    pre code { background: none; padding: 0; font-size: 1em }
    pre.front { color: var(--dim); border: 1px dashed var(--line); background: none }
    blockquote { margin-left: 0; padding: .1em 0 .1em 1em; border-left: 3px solid var(--line); color: var(--dim) } blockquote > :last-child { margin-bottom: 0 }
    .callout { --c: var(--link); border-color: var(--c); color: var(--fg); background: color-mix(in srgb, var(--c) 8%, transparent); border-radius: 0 8px 8px 0; padding: .7em 1em }
    .callout .kind { display: block; color: var(--c) } .tip { --c: var(--good) } .important { --c: var(--odd) } .warning { --c: var(--warn) } .caution { --c: #e5484d }
    .table { overflow-x: auto } table { border-collapse: collapse; font-variant-numeric: tabular-nums }
    th, td { padding: .42em .8em; border-bottom: 1px solid var(--line); text-align: left; vertical-align: top } th { font-weight: 600; border-bottom-width: 2px } .r { text-align: right } .c { text-align: center }
    hr { border: 0; border-top: 1px solid var(--line); margin: 2em 0 }
    img { max-width: 100%; height: auto; vertical-align: middle } del { color: var(--dim) }
    .remote { display: inline-block; border: 1px dashed var(--line); border-radius: 5px; padding: 0 .5em; color: var(--dim); font-size: .88em }
    sup { line-height: 0; font-size: .75em } .ref a { padding: 0 .15em }
    .footnotes { margin-top: 2.6em; padding-top: 1em; border-top: 1px solid var(--line); font-size: .9em; color: var(--dim) } .footnotes li > p { margin: .3em 0 } .back { font-family: ui-monospace }
    .footnotes li:target, .ref a:target { background: color-mix(in srgb, var(--link) 16%, transparent); border-radius: 5px; box-shadow: 0 0 0 4px color-mix(in srgb, var(--link) 16%, transparent) }
    math { font-size: 1.12em } .math { display: flex; align-items: center; overflow-x: auto; overflow-y: hidden; padding: .35em 0 } div > .math { margin-bottom: .7em } .math > math { flex: none; margin: 0 auto } .math > .tag { flex: none; padding-left: 1.5em }
    p > .math:first-child { margin-top: 0 } .unknown, .matherror { color: #e5484d } .matherror { text-decoration: underline wavy; text-underline-offset: .25em; text-decoration-thickness: 1px; white-space: pre-wrap; text-align: left; margin: 0 auto }
    summary { cursor: default } kbd { font: .85em var(--mono); border: 1px solid var(--line); border-bottom-width: 2px; border-radius: 5px; padding: .1em .4em }
    """
}

/// The preview's web view: pinching, and scrolling with ⌘, zooms a picture.
final class PreviewWeb: WKWebView {
    var onZoom: ((CGFloat) -> Void)?
    override func magnify(with event: NSEvent) { onZoom?(1 + event.magnification) }
    override func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.command) { onZoom?(exp(event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 0.01 : 0.1))) } else { super.scrollWheel(with: event) }
    }
    // Files dropped here go to the window, which opens them.
    override func registerForDraggedTypes(_ newTypes: [NSPasteboard.PasteboardType]) {}
}

/// Gives the preview the image files a markdown document refers to (and no other kind of file).
final class PreviewFiles: NSObject, WKURLSchemeHandler {
    static let scheme = "bbfile", host = "disk"
    private var stopped = Set<ObjectIdentifier>()

    static func address(_ file: URL) -> String {
        var c = URLComponents()
        c.scheme = scheme
        c.host = host
        c.path = file.path + (file.hasDirectoryPath && !file.path.hasSuffix("/") ? "/" : "")
        return c.string ?? "\(scheme)://\(host)/"
    }

    static func file(_ address: URL) -> URL { URL(fileURLWithPath: address.path(percentEncoded: false)) }

    func webView(_ w: WKWebView, start task: WKURLSchemeTask) {
        let id = ObjectIdentifier(task)
        stopped.remove(id)
        guard let u = task.request.url, u.host == Self.host, case let f = Self.file(u), let type = UTType(filenameExtension: f.pathExtension), type.conforms(to: .image) else {
            task.didFailWithError(URLError(.unsupportedURL))
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let data = try? Data(contentsOf: f)
            DispatchQueue.main.async {
                guard self.stopped.remove(id) == nil else { return }
                guard let data else { task.didFailWithError(URLError(.fileDoesNotExist)); return }
                task.didReceive(URLResponse(url: u, mimeType: type.preferredMIMEType ?? "image/png", expectedContentLength: data.count, textEncodingName: nil))
                task.didReceive(data)
                task.didFinish()
            }
        }
    }

    func webView(_ w: WKWebView, stop task: WKURLSchemeTask) { stopped.insert(ObjectIdentifier(task)) }
}

/// An SVG's text, checked and measured for the preview.
struct SVGSource {
    var data = Data()
    /// The size it asks for, or its viewBox's.
    var size = NSSize(width: 300, height: 150)
    var problem: (text: String, line: Int)?
    var note = ""

    init(_ text: String) {
        let d = Reader(), p = XMLParser(data: Data(text.utf8))
        p.delegate = d
        let ok = p.parse()
        guard ok, d.root == "svg" || d.root.hasSuffix(":svg") else {
            let line = max(1, d.failure?.line ?? p.lineNumber)
            let why = text.allSatisfy(\.isWhitespace) ? "Nothing to show yet" : ok ? "The root element is <\(d.root)>, not <svg>" : Self.explain(d.failure?.error ?? p.parserError as NSError?)
            problem = (ok || text.isEmpty ? why : "Line \(line): \(why)", ok ? 1 : line)
            return
        }
        let box = (d.attributes["viewBox"] ?? "").split { $0 == " " || $0 == "," || $0.isNewline || $0 == "\t" }.compactMap { Double($0) }
        let w = Self.length(d.attributes["width"]), h = Self.length(d.attributes["height"])
        if box.count == 4, box[2] > 0, box[3] > 0 {
            let ratio = box[2] / box[3]
            size = NSSize(width: w ?? h.map { $0 * ratio } ?? box[2], height: h ?? w.map { $0 / ratio } ?? box[3])
        } else { size = NSSize(width: w ?? 300, height: h ?? 150) }
        var notes: [String] = []
        var source = text
        if d.root == "svg", d.attributes["xmlns"] == nil, let r = text.range(of: "<svg(?=[\\s>/])", options: .regularExpression) {
            // Fine inside a web page, but not as a file. Shown anyway.
            source.insert(contentsOf: " xmlns=\"http://www.w3.org/2000/svg\"", at: r.upperBound)
            notes.append("no xmlns, so other apps may not open it")
        }
        if d.linked { notes.append("linked images aren't shown") }
        note = notes.joined(separator: "; ")
        // The text is UTF-8 here, whatever the file's declaration says.
        if source.hasPrefix("<?xml"), let e = source.range(of: "?>") { source.removeSubrange(source.startIndex..<e.upperBound) }
        data = Data(source.utf8)
    }

    /// A length in px. Percentages and font-relative units have none of their own.
    static func length(_ s: String?) -> Double? {
        guard let s = s?.trimmingCharacters(in: .whitespaces).lowercased(), !s.isEmpty else { return nil }
        let units: [(String, Double)] = [("px", 1), ("pt", 96.0 / 72), ("pc", 16), ("mm", 96 / 25.4), ("cm", 96 / 2.54), ("in", 96), ("q", 96 / 101.6)]
        for (u, f) in units where s.hasSuffix(u) { return Double(s.dropLast(u.count).trimmingCharacters(in: .whitespaces)).flatMap { $0 > 0 ? $0 * f : nil } }
        return Double(s).flatMap { $0 > 0 && $0.isFinite ? $0 : nil }
    }

    private static func explain(_ e: NSError?) -> String {
        switch e.flatMap({ XMLParser.ErrorCode(rawValue: $0.code) }) {
        case .tagNameMismatchError: return "a closing tag doesn't match the one it closes"
        case .prematureDocumentEndError, .documentStartError, .emptyDocumentError: return "the document isn't finished"
        case .attributeRedefinedError: return "an attribute is there twice"
        case .attributeNotStartedError, .attributeHasNoValueError, .attributeNotFinishedError: return "an attribute's value needs quotes"
        case .undeclaredEntityError, .entityReferenceMissingSemiError, .entityReferenceWithoutNameError, .parsedEntityRefNoNameError: return "an entity isn't known (a plain & is written &amp;)"
        case .extraContentError: return "there's something after the closing </svg>"
        case .lessThanSymbolInAttributeError: return "a < in an attribute is written &lt;"
        case .gtRequiredError, .ltRequiredError, .ltSlashRequiredError, .spaceRequiredError: return "a tag isn't finished"
        default: return "not valid XML"
        }
    }

    private final class Reader: NSObject, XMLParserDelegate {
        var root = "", attributes: [String: String] = [:], linked = false
        /// The first thing that went wrong: what follows comes from it.
        var failure: (error: NSError, line: Int)?
        func parser(_ p: XMLParser, parseErrorOccurred e: Error) { if failure == nil { failure = (e as NSError, p.lineNumber) } }
        func parser(_ p: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes a: [String: String]) {
            if root.isEmpty { root = name; attributes = a }
            if name == "image" || name.hasSuffix(":image"), let h = a["href"] ?? a["xlink:href"], !h.hasPrefix("data:"), !h.hasPrefix("#") { linked = true }
        }
    }
}
