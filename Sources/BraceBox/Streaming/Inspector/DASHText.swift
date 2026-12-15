import Foundation

/// Subtitles and captions for the inline DASH player. The page asks for the cues around the
/// playhead of the track it shows; this fetches and decodes them (WebVTT and TTML in fMP4, text
/// segments, a sidecar file, or the CEA-608 in the video) and hands them back on the
/// presentation timeline.
@MainActor
final class DASHTextFeeder {
    /// A track the page lists: the same key in every Period it's in.
    struct Track { var key: String; var kind: String; var lang: String?; var label: String }

    var plan = DASHPlan() { didSet { if plan.periods.count != oldValue.periods.count { reset() } } }
    /// Cues for a track: (key, cues on the presentation timeline).
    var send: ((String, [MediaCue]) -> Void)?
    var onError: ((String) -> Void)?

    private var done: Set<String> = []            // key|period|segment
    private var busy: Set<String> = []
    private var inits: [String: MP4Info] = [:]
    private var cc: [String: (period: Int, next: Int, dec: CEA608)] = [:]

    func reset() { done = []; cc = [:]; inits = [:] }

    // MARK: Tracks

    nonisolated static func tracks(of plan: DASHPlan) -> [Track] {
        var out: [Track] = []
        var seen: Set<String> = []
        for p in plan.periods {
            for a in p.adaptations {
                for t in tracks(a) where !seen.contains(t.key) { seen.insert(t.key); out.append(t) }
            }
        }
        return out
    }

    nonisolated static func tracks(_ a: DASHPlan.Adaptation) -> [Track] {
        if a.kind == .video {
            return a.cea608.map { s in
                Track(key: "cc|" + s.channel, kind: "captions", lang: s.lang, label: s.channel + (s.lang.flatMap { StreamKit.languageName($0) }.map { " · \($0)" } ?? ""))
            }
        }
        guard a.kind == .text, let r = a.reps.first(where: { !$0.segments.isEmpty }) else { return [] }
        let kind = a.roles.contains("forced-subtitle") ? "forced" : a.roles.contains("caption") ? "captions" : "subtitles"
        let fmt = format(r)
        let name = a.label ?? ((a.lang.flatMap { StreamKit.languageName($0) } ?? a.lang ?? r.id) + (kind == "captions" ? " (captions)" : kind == "forced" ? " (forced)" : ""))
        return [Track(key: "t|\(a.lang ?? "")|\(kind)|\(a.label ?? "")", kind: kind, lang: a.lang, label: name + " · " + fmt)]
    }

    nonisolated static func format(_ r: DASHPlan.Rep) -> String {
        let c = r.codecs.lowercased(), m = r.mime.lowercased()
        if c.hasPrefix("wvtt") { return "WebVTT in fMP4" }
        if c.hasPrefix("stpp") { return "TTML in fMP4" }
        if m.contains("vtt") { return r.segments.count == 1 && r.initURL == nil ? "WebVTT file" : "WebVTT" }
        if m.contains("ttml") { return r.segments.count == 1 && r.initURL == nil ? "TTML file" : "TTML" }
        return m
    }

    // MARK: Cues around the playhead

    func need(_ key: String, at t: Double) {
        guard !busy.contains(key) else { return }
        busy.insert(key)
        Task { @MainActor in
            defer { busy.remove(key) }
            if key.hasPrefix("cc|") { await captions(key, at: t) } else { await text(key, at: t) }
        }
    }

    private func text(_ key: String, at t: Double) async {
        for (pi, p) in plan.periods.enumerated() {
            let end = p.duration.map { p.start + $0 } ?? .infinity
            guard end > t - 1, p.start < t + 20 else { continue }
            guard let a = p.adaptations.first(where: { Self.tracks($0).first?.key == key }),
                  let r = a.reps.first(where: { !$0.segments.isEmpty }) else { continue }
            for (si, s) in r.segments.enumerated() {
                let s0 = p.start + s.start, s1 = s0 + s.duration
                guard s1 > t - 1, s0 < t + 20 || r.segments.count == 1 else { continue }
                let id = "\(key)|\(pi)|\(si)"
                guard !done.contains(id) else { continue }
                done.insert(id)
                do {
                    let (data, _) = try await Remote.fetch(s.url, range: s.range)
                    var bytes = [UInt8](data)
                    if let range = s.range, bytes.count > range.count, range.upperBound <= bytes.count { bytes = Array(bytes[range]) }
                    var cues: [MediaCue] = []
                    var mediaTimeline = false
                    if MP4Info.looksLike(bytes) {
                        let initInfo = await initSegment(r)
                        let m = MP4Info.parse(bytes, initTracks: initInfo?.tracks ?? [], initTrex: initInfo?.trex ?? [:])
                        cues = CaptionExtract.fromMP4(m, bytes: bytes).filter { !$0.format.hasPrefix("CEA") }.flatMap(\.cues)
                        mediaTimeline = true
                    } else if let f = CaptionExtract.fromText(String(decoding: bytes, as: UTF8.self)) {
                        cues = f.cues
                        mediaTimeline = r.segments.count > 1
                    }
                    let shift = p.start - (mediaTimeline ? r.pto : 0)
                    send?(key, cues.map { var c = $0; c.start += shift; c.end = min(c.end + shift, end); return c }.filter { $0.end > $0.start })
                } catch {
                    onError?("text \(r.id): \(error.localizedDescription)")
                }
            }
        }
    }

    /// CEA-608 from the lowest Representation of the video, decoded in order from a segment before
    /// the playhead (captions are often loaded a segment before they show).
    private func captions(_ key: String, at t: Double) async {
        let channel = String(key.dropFirst(3))
        guard let pi = plan.periods.lastIndex(where: { $0.start <= t + 0.01 }) ?? plan.periods.indices.first else { return }
        let p = plan.periods[pi]
        guard let a = p.adaptations.first(where: { $0.kind == .video && $0.cea608.contains { $0.channel == channel } }),
              let r = a.reps.filter({ !$0.segments.isEmpty }).min(by: { $0.bandwidth < $1.bandwidth }) else { return }
        let local = t - p.start
        let k = r.segments.lastIndex { $0.start <= local + 0.01 } ?? 0
        var st = cc[key]
        if st == nil || st!.period != pi || st!.next > k + 5 || st!.next < k - 1 {
            st = (pi, max(0, k - 1), CEA608())
        }
        let end = p.duration.map { p.start + $0 } ?? .infinity
        while let s = st, s.next <= k + 3, s.next < r.segments.count {
            let seg = r.segments[s.next]
            do {
                let (data, _) = try await Remote.fetch(seg.url, range: seg.range)
                var bytes = [UInt8](data)
                if let range = seg.range, bytes.count > range.count, range.upperBound <= bytes.count { bytes = Array(bytes[range]) }
                var dec = s.dec
                if MP4Info.looksLike(bytes) {
                    let initInfo = await initSegment(r)
                    let m = MP4Info.parse(bytes, initTracks: initInfo?.tracks ?? [], initTrex: initInfo?.trex ?? [:])
                    let fed = CaptionExtract.feed608(m, bytes: bytes, into: &dec)
                    if s.next == r.segments.count - 1 { dec.finish(time: fed.end ?? 0) }
                }
                let shift = p.start - r.pto
                let cues = dec.take().filter { $0.channel == channel }.map { var c = $0; c.start += shift; c.end = min(c.end + shift, end); return c }
                st = (pi, s.next + 1, dec)
                cc[key] = st
                if !cues.isEmpty { send?(key, cues) }
            } catch {
                onError?("captions: \(error.localizedDescription)")
                st = (pi, s.next + 1, s.dec)
                cc[key] = st
            }
        }
    }

    private func initSegment(_ r: DASHPlan.Rep) async -> MP4Info? {
        guard let u = r.initURL else { return nil }
        let key = u.absoluteString + (r.initRange.map { "#\($0)" } ?? "")
        if let i = inits[key] { return i }
        guard let (d, _) = try? await Remote.fetch(u, range: r.initRange) else { return nil }
        let info = MP4Info.parse([UInt8](d))
        inits[key] = info
        return info
    }
}

extension MediaCue {
    /// For the page: start, end, text, CEA-608 row (or -1), settings.
    var json: [Any] { [start, end, text, row ?? -1, settings ?? ""] }
}
