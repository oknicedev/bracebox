import AppKit

/// Thumbnails and trick play: the pictures players show when scrubbing (an I-frame playlist, a
/// thumbnail tile AdaptationSet or image playlist, else each segment's first keyframe), decoded
/// here, with what's wrong with them; a big preview of the one under the pointer (or playing);
/// click to seek the preview; and fast-forward and rewind rates for the player.
final class ThumbnailsCard: InspectorCard {
    typealias Picture = KeyframeDecoder.Picture

    private(set) var key = ""
    private var load: (() async throws -> ThumbSource?)?
    private(set) var source: ThumbSource?
    private var pictures: [Int: Result<Picture, KeyframeDecoder.ThumbError>] = [:]
    private var loading = false
    private var failure: String?
    private var task: Task<Void, Never>?
    private var hovered: Int?
    private var thumbRects: [(Int, NSRect)] = []
    private var timer: Timer?
    static let maxItems = 240

    /// The preview's time, when something is playing.
    var currentTime: (() -> Double?)?
    /// Seeks the preview; false if nothing is playing (the card jumps to the segment's line instead).
    var onSeek: ((Double) -> Bool)?
    /// Sets the playback rate (negative rewinds); nil when no player can.
    var onRate: ((Float) -> Void)?
    /// The rate now and what the player says it can do.
    var rateInfo: (() -> (rate: Float, note: String)?)?
    var autoLoad = false

    init() { super.init(title: "Thumbnails & trick play") }
    required init?(coder: NSCoder) { fatalError() }

    /// A source for the document; nothing changes if `key` (what the thumbnails depend on) is the same.
    func configure(key: String, auto: Bool, load: @escaping () async throws -> ThumbSource?) {
        self.load = load
        autoLoad = auto
        guard key != self.key else { return }
        self.key = key
        task?.cancel()
        source = nil; pictures = [:]; failure = nil; loading = false; hovered = nil
        if auto { start() }
        needsDisplay = true
    }

    func start() {
        guard let load, !loading else { return }
        loading = true
        failure = nil
        needsDisplay = true
        let k = key
        task = Task { @MainActor [weak self] in
            do {
                guard var src = try await load() else {
                    self?.finish(k, failure: "No I-frame playlist, thumbnail tiles or video segments to make thumbnails from")
                    return
                }
                if src.items.count > Self.maxItems {
                    let step = Double(src.items.count) / Double(Self.maxItems)
                    src.items = (0..<Self.maxItems).map { src.items[Int(Double($0) * step)] }
                    src.note = (src.note.map { $0 + " " } ?? "") + "Showing \(Self.maxItems) evenly spaced."
                }
                guard let self, self.key == k else { return }
                self.source = src
                self.inspector?.relayout()
                var cache: [String: [UInt8]] = [:]
                for (i, item) in src.items.enumerated() {
                    if Task.isCancelled || self.key != k { return }
                    let r = await KeyframeDecoder.picture(item, initCache: &cache)
                    guard self.key == k else { return }
                    self.pictures[i] = r
                    self.needsDisplay = true
                }
                self.finish(k, failure: nil)
            } catch {
                self?.finish(k, failure: error.localizedDescription)
            }
        }
    }

    private func finish(_ k: String, failure: String?) {
        guard key == k else { return }
        loading = false
        self.failure = failure
        inspector?.relayout()
        needsDisplay = true
    }

    func stopTimer() { timer?.invalidate(); timer = nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stopTimer()
        guard window != nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self, self.currentTime?() != nil || self.onRate != nil else { return }
            self.needsDisplay = true
        }
    }

    // MARK: Drawing

    private func item(at t: Double) -> Int? {
        guard let s = source, !s.items.isEmpty else { return nil }
        return s.items.lastIndex { $0.time <= t + 0.01 } ?? 0
    }

    override func render(_ width: CGFloat, drawing: Bool) -> CGFloat {
        var y: CGFloat = 10
        let decoded = pictures.values.filter { if case .success = $0 { return true }; return false }.count
        let trailing = loading ? "decoding \(pictures.count) of \(source?.items.count ?? 0)…" : source.map { "\($0.items.count)" }
        drawTitle(&y, width, drawing: drawing, trailing: trailing)
        let w = width - 2 * Self.pad
        if drawing { thumbRects = [] }

        guard let src = source else {
            if let f = failure {
                y += text(str(f, IC.font(11), IC.dim), x: Self.pad, y: y, width: w, drawing: drawing) + 6
            }
            if !loading {
                let s = str(failure == nil ? "Load thumbnails" : "Try again", IC.font(11.5, .medium), IC.accent)
                let h = text(s, x: Self.pad, y: y, width: w, drawing: drawing)
                if drawing { hit(NSRect(x: Self.pad, y: y, width: s.size().width, height: h), .custom { [weak self] in self?.start() }, tip: "Fetch and decode the keyframes players use for scrubbing") }
                y += h + 4
                y += text(str("From the I-frame playlist, the thumbnail tiles, or the first keyframe of each segment.", IC.font(10.5), IC.dim), x: Self.pad, y: y, width: w, drawing: drawing) + 4
            } else {
                y += text(str("Finding the thumbnails…", IC.font(11), IC.dim), x: Self.pad, y: y, width: w, drawing: drawing) + 4
            }
            y = renderTrick(y, w, drawing: drawing)
            return y + 8
        }

        var head = src.label
        if let d = src.declared { head += " · declared \(d.width)×\(d.height)" }
        if let bw = src.bandwidth, bw > 0 { head += " · " + StreamKit.bitrate(bw) }
        y += text(str(head, IC.font(11, .medium), IC.fg), x: Self.pad, y: y, width: w, drawing: drawing, maxLines: 2) + 4

        // Big preview: the thumbnail under the pointer, else the one playing. Whether it's there
        // never depends on the pointer, so hovering doesn't move the grid out from under it.
        let playing = currentTime?().flatMap(item(at:))
        if decoded > 0 || playing != nil, !src.items.isEmpty {
            let i = min(hovered ?? playing ?? 0, src.items.count - 1)
            let ph = min(w * 9 / 16, 200)
            let pr = NSRect(x: Self.pad, y: y, width: w, height: ph)
            if drawing {
                NSColor.black.setFill()
                NSBezierPath(roundedRect: pr, xRadius: 6, yRadius: 6).fill()
                switch pictures[i] {
                case .success(let p)?: drawImage(p.image, in: pr)
                case .failure?: icon("xmark.octagon", in: pr, color: IC.bad, drawing: true)
                case nil: break
                }
            }
            y += ph + 4
            let it = src.items[i]
            var cap = StreamKit.clock(it.time) + " · " + StreamKit.humanDuration(it.duration)
            switch pictures[i] {
            case .success(let p)?:
                cap += " · \(p.image.width)×\(p.image.height) · \(p.codec)"
                if !p.keyframe { cap += " · not a keyframe" }
                if it.tile == nil { cap += " · " + ByteCountFormatter.string(fromByteCount: Int64(p.bytes), countStyle: .file) }
            case .failure(let e)?: cap += " · ✗ " + e.message
            case nil: cap += " · …"
            }
            cap += "\n" + it.url.lastPathComponent + (it.range.map { " @\($0.lowerBound) (\($0.count) bytes)" } ?? "") + (it.tile.map { " · tile \($0.col + 1),\($0.row + 1)" } ?? "")
            // Always three lines high, however long this caption is.
            let capFont = IC.digits(10.5)
            text(str(cap, capFont, IC.dim), x: Self.pad, y: y, width: w, drawing: drawing, maxLines: 3)
            y += ceil(capFont.ascender - capFont.descender + capFont.leading) * 3 + 1 + 6
        }

        // Grid.
        let cols = max(3, Int(w / 86))
        let gap: CGFloat = 4
        let tw = floor((w - gap * CGFloat(cols - 1)) / CGFloat(cols))
        let aspect: CGFloat = pictures.values.lazy.compactMap { if case .success(let p) = $0 { return CGFloat(p.image.height) / CGFloat(max(1, p.image.width)) }; return nil }.first ?? 9 / 16
        let th = round(tw * aspect)
        for (i, it) in src.items.enumerated() {
            let r = NSRect(x: Self.pad + CGFloat(i % cols) * (tw + gap), y: y + CGFloat(i / cols) * (th + 16 + gap), width: tw, height: th)
            guard drawing else { continue }
            thumbRects.append((i, r))
            IC.faint.setFill()
            NSBezierPath(roundedRect: r, xRadius: 4, yRadius: 4).fill()
            switch pictures[i] {
            case .success(let p)?:
                drawImage(p.image, in: r)
                if !p.keyframe { mark(r, "not key", IC.warn) }
            case .failure?: icon("xmark.octagon", in: r, color: IC.bad, drawing: true)
            case nil: break
            }
            if i == playing || i == hovered {
                (i == playing ? IC.accent : IC.dim).setStroke()
                let b = NSBezierPath(roundedRect: r.insetBy(dx: 0.5, dy: 0.5), xRadius: 4, yRadius: 4); b.lineWidth = i == playing ? 2 : 1; b.stroke()
            }
            let label = StreamKit.clock(it.time, short: true, ms: it.time.truncatingRemainder(dividingBy: 1) > 0.001)
            (label as NSString).draw(at: NSPoint(x: r.minX + 1, y: r.maxY + 1), withAttributes: [.font: IC.digits(9.5), .foregroundColor: i == playing ? IC.accent : IC.dim])
            let tip: String
            if case .failure(let e)? = pictures[i] { tip = e.message } else { tip = "Seek the preview to " + StreamKit.clock(it.time, short: true, ms: true) }
            hit(r, .custom { [weak self] in self?.clicked(i) }, tip: tip)
        }
        let rows = (src.items.count + cols - 1) / cols
        y += CGFloat(rows) * (th + 16 + gap) + 2

        // What the thumbnails say about the stream.
        var notes: [String] = []
        let fails = pictures.values.compactMap { if case .failure(let e) = $0 { return e.message }; return nil }
        if !fails.isEmpty { notes.append("✗ \(fails.count) couldn't be decoded: " + Array(Set(fails)).prefix(2).joined(separator: "; ")) }
        let notKey = pictures.values.filter { if case .success(let p) = $0 { return !p.keyframe }; return false }.count
        if notKey > 0 { notes.append("⚠︎ \(notKey) don't start with a keyframe: scrubbing there shows nothing until the next one") }
        if let d = src.declared, let p = pictures.values.lazy.compactMap({ if case .success(let p) = $0 { return p }; return nil }).first,
           d.width > 0, (d.width, d.height) != (p.image.width, p.image.height) {
            notes.append("⚠︎ Declared \(d.width)×\(d.height), the pictures are \(p.image.width)×\(p.image.height)")
        }
        if src.kind == .iframes, let bw = src.bandwidth, bw > 0 {
            let bytes = src.items.indices.compactMap { i -> Int? in if case .success(let p)? = pictures[i] { return src.items[i].range?.count ?? p.bytes }; return nil }
            let secs = src.items.indices.filter { if case .success? = pictures[$0] { return true }; return false }.map { src.items[$0].duration }.reduce(0, +)
            if secs > 0, !bytes.isEmpty {
                let actual = Double(bytes.reduce(0, +)) * 8 / secs
                if actual > bw * 1.1 { notes.append(String(format: "⚠︎ The I-frames average %@, more than the declared BANDWIDTH %@", StreamKit.bitrate(actual), StreamKit.bitrate(bw))) }
            }
        }
        if let n = src.note { notes.append(n) }
        if !notes.isEmpty { y += text(str(notes.joined(separator: "\n"), IC.font(10.5), IC.dim), x: Self.pad, y: y, width: w, drawing: drawing) + 6 }
        y = renderTrick(y, w, drawing: drawing)
        return y + 8
    }

    /// Fast-forward and rewind rates for the preview.
    private func renderTrick(_ y0: CGFloat, _ w: CGFloat, drawing: Bool) -> CGFloat {
        guard onRate != nil else { return y0 }
        guard let info = rateInfo?() else {
            return y0 + text(str("Play the preview (⌥⌘P) for trick play: fast-forward and rewind, as players do with these thumbnails.", IC.font(10.5), IC.dim), x: Self.pad, y: y0 + 2, width: w, drawing: drawing) + 4
        }
        var y = y0 + 2
        let rates: [Float] = [-8, -4, -2, 1, 2, 4, 8, 16]
        var x = Self.pad
        let font = IC.digits(10.5, .medium)
        for r in rates {
            let label = r == 1 ? "▶︎ 1×" : (r < 0 ? "◀︎◀︎ \(Int(-r))×" : "\(Int(r))× ▶︎▶︎")
            let s = (label as NSString).size(withAttributes: [.font: font])
            let rr = NSRect(x: x, y: y, width: s.width + 12, height: 18)
            if rr.maxX > Self.pad + w { break }
            if drawing {
                (info.rate == r ? IC.accent : IC.faint).setFill()
                NSBezierPath(roundedRect: rr, xRadius: 9, yRadius: 9).fill()
                (label as NSString).draw(at: NSPoint(x: rr.minX + 6, y: rr.minY + 2), withAttributes: [.font: font, .foregroundColor: info.rate == r ? NSColor.white : IC.fg])
                hit(rr, .custom { [weak self] in self?.onRate?(r); self?.needsDisplay = true }, tip: r == 1 ? "Normal speed" : r < 0 ? "Rewind at \(Int(-r))×" : "Fast-forward at \(Int(r))×")
            }
            x = rr.maxX + 4
        }
        y += 22
        y += text(str(info.note, IC.font(10.5), IC.dim), x: Self.pad, y: y, width: w, drawing: drawing) + 2
        return y
    }

    private func drawImage(_ img: CGImage, in r: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let a = CGFloat(img.width) / CGFloat(max(1, img.height))
        var fit = r
        if r.width / r.height > a { fit.size.width = r.height * a; fit.origin.x = r.midX - fit.width / 2 }
        else { fit.size.height = r.width / a; fit.origin.y = r.midY - fit.height / 2 }
        ctx.saveGState()
        NSBezierPath(roundedRect: r, xRadius: 4, yRadius: 4).addClip()
        // The view is flipped: draw the image upright.
        ctx.translateBy(x: fit.minX, y: fit.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.interpolationQuality = .high
        ctx.draw(img, in: CGRect(origin: .zero, size: fit.size))
        ctx.restoreGState()
    }

    private func mark(_ r: NSRect, _ s: String, _ c: NSColor) {
        let a: [NSAttributedString.Key: Any] = [.font: IC.font(9, .semibold), .foregroundColor: NSColor.white]
        let sz = (s as NSString).size(withAttributes: a)
        let b = NSRect(x: r.minX + 2, y: r.minY + 2, width: sz.width + 6, height: sz.height + 2)
        c.setFill(); NSBezierPath(roundedRect: b, xRadius: 3, yRadius: 3).fill()
        (s as NSString).draw(at: NSPoint(x: b.minX + 3, y: b.minY + 1), withAttributes: a)
    }

    private func clicked(_ i: Int) {
        guard let s = source, i < s.items.count else { return }
        if onSeek?(s.items[i].time) == true { return }
        if let l = s.items[i].line { inspector?.perform(.jump(l), from: self) }
    }

    // MARK: Hover preview

    override func mouseMoved(with e: NSEvent) {
        super.mouseMoved(with: e)
        let p = convert(e.locationInWindow, from: nil)
        let h = thumbRects.first { $0.1.contains(p) }?.0
        if h != hovered { hovered = h; needsDisplay = true }
    }

    override func mouseExited(with e: NSEvent) {
        super.mouseExited(with: e)
        if hovered != nil { hovered = nil; needsDisplay = true }
    }
}
