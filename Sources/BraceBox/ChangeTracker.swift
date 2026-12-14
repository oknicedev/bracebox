import AppKit

/// Which lines differ from the saved file, for the gutter's change bars: added (teal), changed
/// (amber); deletions are tracked too (for "−N" and Next Change) but not drawn.
///
/// The saved text is kept only as one hash per line. Edits are tracked as the span between an
/// unchanged prefix and an unchanged suffix (both exact), so after typing only that span's lines
/// are hashed and aligned with Myers' diff against the saved lines, however big the file is.
/// Undo back to the saved text, and there's nothing left to mark (`isAtBaseline`).
final class ChangeTracker {
    enum Kind: UInt8 { case added, modified, deleted }
    /// `count` lines from `line` (zero-based, current text). A deletion has count 0 and sits at
    /// the top of `line`.
    struct Mark: Equatable {
        var line: Int; var count: Int; var kind: Kind
        /// Saved lines this change replaced or deleted (for the status bar's "−").
        var removed = 0
    }

    private(set) var marks: [Mark] = []
    /// The current text matches the saved text (as far as the hashes tell).
    private(set) var isAtBaseline = true
    /// 1 normally; fades to 0 after a save, when the bars leave.
    private(set) var opacity: CGFloat = 1

    weak var storage: NSTextStorage?
    var lineIndex: (Int) -> Int = { _ in 0 }
    var lineCount: () -> Int? = { nil }
    var onUpdate: () -> Void = {}

    private var base: [UInt64]?
    private var generation = 0          // bumps on every reset and edit: stale results are dropped
    private var lo = Int.max, tail = Int.max
    private var work: DispatchWorkItem?
    private var fadeTimer: Timer?
    /// Bars of the edits just saved, kept on screen while they fade.
    private var leaving: [Mark] = []

    var hasEdits: Bool { lo != .max }

    /// The text as it is now is the saved text. With `fade`, the bars on screen fade away.
    func reset(fade: Bool = false) {
        work?.cancel()
        fadeTimer?.invalidate()
        if fade, !marks.isEmpty {
            leaving = marks
            opacity = 1
            let start = Date()
            let timer = Timer(timeInterval: 1 / 60, repeats: true) { [weak self] t in
                guard let self else { t.invalidate(); return }
                let p = min(1, Date().timeIntervalSince(start) / 0.7)
                self.opacity = 1 - CGFloat(p * p)
                if p >= 1 { t.invalidate(); self.leaving = []; self.opacity = 1 }
                self.onUpdate()
            }
            RunLoop.main.add(timer, forMode: .common)   // keeps going while a window is resized
            fadeTimer = timer
        } else {
            leaving = []
            opacity = 1
        }
        marks = []
        isAtBaseline = true
        lo = .max; tail = .max
        base = nil
        generation += 1
        resets += 1
        let r = resets
        guard let s = storage?.mutableString else { onUpdate(); return }
        if s.length < 1_000_000 {
            base = Self.realLines(Self.hashes(s, 0, s.length), endsWithNewline: Self.endsWithNewline(s))
        } else {   // hash a copy off the main thread; edits meanwhile are measured against it
            let copy = s.copy() as! NSString
            DispatchQueue.global(qos: .utility).async {
                let h = Self.realLines(Self.hashes(copy, 0, copy.length), endsWithNewline: Self.endsWithNewline(copy))
                DispatchQueue.main.async {
                    guard self.resets == r else { return }   // reset again since
                    self.base = h
                    if self.hasEdits { self.schedule() }
                }
            }
        }
        onUpdate()
    }

    private var resets = 0

    /// After an edit: `range` is the edited range in the new text.
    func noteEdit(_ range: NSRange, newLength: Int) {
        lo = min(lo, range.location)
        tail = min(tail, max(0, newLength - NSMaxRange(range)))
        generation += 1
        schedule()
    }

    private func schedule() {
        work?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.recompute() }
        work = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: w)
    }

    /// Runs the diff now (tests, snapshots).
    func recomputeNow() { work?.cancel(); recompute(sync: true) }

    private func recompute(sync: Bool = false) {
        guard let base, let s = storage?.mutableString else { return }
        guard hasEdits else { publish([], atBaseline: true); return }
        let L = s.length
        let a0 = min(lo, L)
        let hi = max(a0, L - min(tail, L))
        // Widen to whole lines: lines before `start` and after `end` are the saved ones, unchanged.
        let start = a0 == 0 ? 0 : {
            let r = s.range(of: "\n", options: .backwards, range: NSRange(location: 0, length: a0))
            return r.location == NSNotFound ? 0 : r.location + 1
        }()
        let end = hi >= L ? L : {
            let r = s.range(of: "\n", options: [], range: NSRange(location: hi, length: L - hi))
            return r.location == NSNotFound ? L : r.location
        }()
        let first = lineIndex(start)
        // The empty "line" after a final newline isn't a line: leave it out on both sides, so a
        // blank line typed at the end counts as added rather than matching it.
        let phantom = Self.endsWithNewline(s)
        guard let all = lineCount() else { return }
        let total = all - (phantom ? 1 : 0)
        let g = generation
        let finish: ([UInt64]) -> Void = { [weak self] hashed in
            guard let self, self.generation == g else { return }
            let cur = end == L ? Self.realLines(hashed, endsWithNewline: phantom) : hashed
            let suffix = total - first - cur.count
            let b1 = base.count - suffix
            guard suffix >= 0, b1 >= first else {   // shouldn't happen: mark the span as changed
                self.publish([Mark(line: first, count: cur.count, kind: .modified, removed: max(0, base.count - first))], atBaseline: false)
                return
            }
            let marks = Self.marks(base: base, b0: first, b1: b1, current: cur, firstLine: first)
            self.publish(marks, atBaseline: marks.isEmpty && base.count == total)
        }
        if sync || end - start < 1_000_000 {
            finish(Self.hashes(s, start, end))
        } else {
            let piece = s.substring(with: NSRange(location: start, length: end - start)) as NSString
            DispatchQueue.global(qos: .userInitiated).async {
                let h = Self.hashes(piece, 0, piece.length)
                DispatchQueue.main.async { finish(h) }
            }
        }
    }

    /// Every recompute is reported, even with the same marks: a line already marked may have
    /// changed again (the side-by-side view shows its text).
    private func publish(_ m: [Mark], atBaseline: Bool) {
        marks = m
        isAtBaseline = atBaseline
        onUpdate()
    }

    /// Changes between saved lines base[b0..<b1] and the current ones, which start at `firstLine`.
    static func marks(base: [UInt64], b0: Int, b1: Int, current: [UInt64], firstLine: Int) -> [Mark] {
        guard let ops = DiffResult.myers(base, b0, b1, current, 0, current.count, maxD: 4000) else {
            return current.isEmpty ? [Mark(line: firstLine, count: 0, kind: .deleted, removed: b1 - b0)]
                : [Mark(line: firstLine, count: current.count, kind: b1 > b0 ? .modified : .added, removed: b1 - b0)]
        }
        var out: [Mark] = []
        var dels = 0, ins = 0, insStart = 0
        func flush(at next: Int) {
            if ins > 0 { out.append(Mark(line: firstLine + insStart, count: ins, kind: dels > 0 ? .modified : .added, removed: dels)) }
            else if dels > 0 { out.append(Mark(line: firstLine + next, count: 0, kind: .deleted, removed: dels)) }
            dels = 0; ins = 0
        }
        for (i, j) in ops {
            if i >= 0 && j >= 0 { flush(at: j) }
            else if j >= 0 { if ins == 0 { insStart = j }; ins += 1 }
            else { dels += 1 }
        }
        flush(at: current.count)
        return out
    }

    static func endsWithNewline(_ s: NSString) -> Bool { s.length == 0 || s.character(at: s.length - 1) == 10 }

    /// `hashes` of a span reaching the end of the text, without the empty piece after a final newline.
    static func realLines(_ h: [UInt64], endsWithNewline: Bool) -> [UInt64] { endsWithNewline ? Array(h.dropLast()) : h }

    /// One FNV-1a hash per line of s[from..<to] (`from` starts a line; lines end at "\n").
    static func hashes(_ s: NSString, _ from: Int, _ to: Int) -> [UInt64] {
        var out: [UInt64] = []
        out.reserveCapacity(max(16, (to - from) / 40))
        let seed: UInt64 = 0xcbf29ce484222325, prime: UInt64 = 0x100000001b3
        var h = seed
        let chunk = 1 << 16
        var buf = [unichar](repeating: 0, count: chunk)
        var pos = from
        while pos < to {
            let n = min(chunk, to - pos)
            buf.withUnsafeMutableBufferPointer { b in
                s.getCharacters(b.baseAddress!, range: NSRange(location: pos, length: n))
                for i in 0..<n {
                    let c = b[i]
                    if c == 10 { out.append(h); h = seed } else { h = (h ^ UInt64(c)) &* prime }
                }
            }
            pos += n
        }
        out.append(h)
        return out
    }

    // MARK: Lookups for drawing

    private var shown: [Mark] { leaving.isEmpty ? marks : leaving }

    /// The added/changed mark covering `line`, if any.
    func kind(atLine line: Int) -> Kind? {
        let m = shown
        var lo = 0, hi = m.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if m[mid].line + max(m[mid].count, 1) <= line { lo = mid + 1 } else { hi = mid }
        }
        var k = lo
        while k < m.count && m[k].line <= line {
            if m[k].count > 0 && line < m[k].line + m[k].count { return m[k].kind }
            k += 1
        }
        return nil
    }

    /// Lines were deleted just above `line`.
    func deletion(atLine line: Int) -> Bool {
        shown.contains { $0.kind == .deleted && $0.line == line }   // few marks: a scan is fine
    }

    /// Any change on lines `range` (a folded region's inside).
    func hasChange(in range: ClosedRange<Int>) -> Bool {
        shown.contains { m in
            m.kind == .deleted ? range.contains(m.line) : m.line <= range.upperBound && m.line + m.count - 1 >= range.lowerBound
        }
    }

    /// Lines with a change, for "N changes" and next/previous change.
    var changeCount: Int { marks.count }
    /// Lines added and removed since the save, counted like `git diff --stat` (a changed line is one of each).
    var addedLines: Int { marks.reduce(0) { $0 + $1.count } }
    var removedLines: Int { marks.reduce(0) { $0 + $1.removed } }

    func next(after line: Int) -> Int? { marks.first { $0.line > line }?.line ?? marks.first?.line }
    func previous(before line: Int) -> Int? { marks.last { $0.line < line }?.line ?? marks.last?.line }

    static func color(_ k: Kind) -> NSColor {
        switch k {
        case .added: return AboutPane.teal
        case .modified: return AboutPane.amber
        case .deleted: return AboutPane.pink
        }
    }
}
