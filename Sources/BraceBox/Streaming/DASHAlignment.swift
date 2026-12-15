import Foundation

extension RenditionAlignment {
    /// "720p 3 Mbps · video-720", without the id when the label already says it.
    static func name(_ rep: DASHPlan.Rep) -> String {
        rep.label.lowercased().contains(rep.id.lowercased()) ? rep.label : "\(rep.label) · \(rep.id)"
    }

    /// DASH: every Representation's segments from the MPD (SegmentTemplate, SegmentTimeline,
    /// SegmentList, or the sidx of a SegmentBase file), compared within each AdaptationSet (players
    /// switch between those) and against the Period they're in.
    static func runDASH(_ text: String, base: URL?) async -> StreamReport {
        var r = StreamReport()
        let t0 = CFAbsoluteTimeGetCurrent()
        var plan = DASHPlan.build(text, base: base)
        let indexed = plan.allReps.filter { $0.index != nil }.count
        await plan.resolveIndexes()
        let elapsed = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        r.problems += plan.problems
        let reps = plan.allReps
        r.subtitle = "\(reps.count) representation\(reps.count == 1 ? "" : "s") in \(plan.periods.count) period\(plan.periods.count == 1 ? "" : "s") · " + (plan.dynamic ? "live" : "VOD")
            + (indexed > 0 ? String(format: " · %d segment index%@ fetched in %.0f ms", indexed, indexed == 1 ? "" : "es", elapsed) : "")
        guard !reps.isEmpty else {
            r.title = "Nothing to compare"
            r.problems.append(StreamProblem(severity: .info, line: 0, message: "The MPD has no Representations.", range: nil))
            return r
        }

        // Lanes: one per Representation id and kind, across periods (ads get their own).
        struct LaneAcc { var lane: StreamReport.Lane; var key: String }
        var lanes: [LaneAcc] = []
        var focus: Double?
        var refLine: Int?
        var liveEdges: [(rep: DASHPlan.Rep, edge: Double)] = []

        for period in plan.periods {
            for a in period.adaptations {
                let usable = a.reps.filter { $0.error == nil && !$0.segments.isEmpty }
                for rep in a.reps where rep.error != nil {
                    r.problems.append(StreamProblem(severity: .error, line: rep.line, message: "\(name(rep)): \(rep.error!)", range: nil))
                }
                guard let ref = usable.first else { continue }
                if refLine == nil && a.kind == .video { refLine = ref.line }
                let refBounds = ref.segments.dropFirst().map(\.start)
                let tol = a.kind == .audio ? 0.25 : 0.1
                for rep in usable {
                    var bad: [Double] = []
                    if rep.line != ref.line, a.kind != .text {
                        bad = rep.segments.dropFirst().map(\.start).filter { nearest($0, in: refBounds) > tol }
                    }
                    if let first = bad.first {
                        let abs0 = period.start + first
                        if focus == nil || abs0 < focus! { focus = abs0 }
                        let refNear = refBounds.min { Swift.abs($0 - first) < Swift.abs($1 - first) } ?? 0
                        let declared = a.segmentAlignment == true
                        let sev: StreamProblem.Severity = a.kind == .video ? (declared ? .error : .warning) : .info
                        r.problems.append(StreamProblem(severity: sev, line: rep.line, message: String(format: "%@: %d of %d segment boundaries don't line up with %@ in the same AdaptationSet%@. The first is at %@ (the other has one at %@): bitrate switches there skip or repeat %.0f ms.",
                            name(rep), bad.count, rep.segments.count - 1, ref.label, declared ? ", which says segmentAlignment=\"true\"" : "",
                            StreamKit.clock(abs0), StreamKit.clock(period.start + refNear), Swift.abs(first - refNear) * 1000), range: nil))
                    }
                    // Coverage of the period.
                    let first = rep.segments.first!.start
                    let end = rep.segments.last!.start + rep.segments.last!.duration
                    if !plan.dynamic, let pd = period.duration {
                        if Swift.abs(first) > 0.25 {
                            r.problems.append(StreamProblem(severity: .warning, line: rep.line, message: String(format: "%@ starts %.3f s %@ the start of its period: check presentationTimeOffset (players show a gap or cut the start).", name(rep), Swift.abs(first), first > 0 ? "after" : "before"), range: nil))
                        }
                        let allowed = a.kind == .video ? 0.25 : 0.5
                        if Swift.abs(end - pd) > max(allowed, (rep.segments.last?.duration ?? 0) * 0.5 + 0.05) && end < pd {
                            r.problems.append(StreamProblem(severity: a.kind == .text ? .info : .warning, line: rep.line, message: String(format: "%@ ends at %@, %.3f s before its period does (%@): players stall or skip at the end.", name(rep), StreamKit.clock(period.start + end), pd - end, StreamKit.clock(period.start + pd)), range: nil))
                        }
                    }
                    if plan.dynamic, a.kind != .text { liveEdges.append((rep, period.start + end)) }
                    // Lane.
                    let key = "\(a.kind)|\(rep.id)"
                    let starts = rep.segments.map { period.start + $0.start }
                    let discs = period.start > 0 ? [period.start] : []
                    if let k = lanes.firstIndex(where: { $0.key == key }) {
                        lanes[k].lane.boundaries += starts
                        lanes[k].lane.end = max(lanes[k].lane.end, period.start + end)
                        lanes[k].lane.bad += bad.map { period.start + $0 }
                        lanes[k].lane.discontinuities += discs
                        if !bad.isEmpty { lanes[k].lane.tone = .bad }
                    } else {
                        let tone: StreamReport.Tone = bad.isEmpty ? .neutral : a.kind == .video ? .bad : .neutral
                        let avg = (end - first) / Double(max(1, rep.segments.count))
                        lanes.append(LaneAcc(lane: .init(label: name(rep), detail: "\(rep.segments.count) × ~" + String(format: "%.2f s", avg) + (rep.codecs.isEmpty ? "" : " · " + rep.codecs),
                                                         kind: rep.kind, start: period.start + first, end: period.start + end, boundaries: Array(starts.dropFirst()), bad: bad.map { period.start + $0 },
                                                         discontinuities: discs, line: rep.line, uri: nil, tone: tone, reference: false), key: key))
                    }
                }
                if usable.count > 1, a.kind == .video, a.segmentAlignment == nil, !r.problems.contains(where: { $0.line == a.line }) {
                    r.problems.append(StreamProblem(severity: .info, line: a.line, message: "This AdaptationSet doesn't declare segmentAlignment; its segments do line up, so it could say segmentAlignment=\"true\".", range: nil))
                }
            }
        }
        if let rl = refLine, let k = lanes.firstIndex(where: { $0.lane.line == rl }) { lanes[k].lane.reference = true }
        for k in lanes.indices where lanes[k].lane.reference == false && lanes[k].lane.bad.isEmpty == false { lanes[k].lane.tone = .bad }

        // Live: the newest segment every Representation offers.
        if plan.dynamic, let newest = liveEdges.map(\.edge).max() {
            let target = plan.allReps.compactMap { $0.segments.map(\.duration).max() }.max() ?? 2
            for e in liveEdges where newest - e.edge > target + 0.1 {
                r.problems.append(StreamProblem(severity: .warning, line: e.rep.line, message: String(format: "%@ is %.1f s behind the newest Representation at the live edge: switching to it rebuffers or jumps back.", name(e.rep), newest - e.edge), range: nil))
            }
        }

        let issues = r.problems.filter { $0.severity >= .warning }
        let off = Set(issues.map(\.line)).count
        r.title = issues.isEmpty ? (reps.count == 1 ? "One representation, nothing to misalign" : "All \(reps.count) representations line up") : "\(off) of \(reps.count) representations don't line up"
        r.badges = [.init(text: issues.isEmpty ? "aligned" : "\(issues.count) issue\(issues.count == 1 ? "" : "s")", tone: issues.isEmpty ? .good : issues.contains { $0.severity == .error } ? .bad : .warn),
                    .init(text: plan.dynamic ? "live" : "VOD", tone: .neutral), .init(text: "DASH", tone: .neutral)]
        if plan.periods.count > 1 { r.badges.append(.init(text: "\(plan.periods.count) periods", tone: .neutral)) }
        r.cards.append(.lanes(title: plan.periods.count > 1 ? "Timelines (amber: period starts)" : "Timelines", lanes: lanes.map(\.lane), focus: focus))

        // The table: one row per Representation.
        var rows: [StreamReport.Row] = []
        for period in plan.periods {
            for a in period.adaptations {
                for rep in a.reps {
                    var cells = [name(rep), kindName(rep.kind)]
                    if plan.periods.count > 1 { cells.append("period " + (period.id ?? "\(period.line + 1)")) }
                    if let e = rep.error { cells.append("✗ " + e) } else {
                        cells.append("\(rep.segments.count) segments")
                        if let l = rep.segments.last { cells.append(StreamKit.humanDuration(l.start + l.duration - (rep.segments.first?.start ?? 0))) }
                        if rep.segments.first?.range != nil { cells.append("byte ranges") }
                    }
                    if a.protected { cells.append("encrypted") }
                    let hasIssue = r.problems.contains { $0.line == rep.line && $0.severity >= .warning }
                    rows.append(.init(cells: cells, line: rep.line, tone: hasIssue || rep.error != nil ? .bad : .neutral))
                }
            }
        }
        r.cards.append(.table(title: "Representations", columns: ["Representation", "Kind", "Segments", "Duration"], rows: rows, note: plan.dynamic ? "Live numbered templates are worked out from availabilityStartTime and the clock now." : nil))
        r.problems.sort { ($0.severity.rawValue, -$0.line) > ($1.severity.rawValue, -$1.line) }
        return r
    }
}
