import Foundation

/// What the Stream Inspector shows for a document: a headline, badges, cards (facts, tables,
/// charts, previews), problems and the links in the text. Built by the analyzers from the text
/// alone (no network), so it's cheap to rebuild after every pause in typing.
struct StreamReport {
    var title = ""
    var subtitle = ""
    var badges: [Badge] = []
    var cards: [Card] = []
    var problems: [StreamProblem] = []
    var links: [StreamLink] = []
    /// Subtitle cues, when the document is subtitles (drives the caption stage).
    var cues: [SubCue]? = nil
    /// What the player plays: the document itself (an HLS playlist) or nothing.
    var playable = false

    struct Badge { var text: String; var tone: Tone }
    enum Tone { case neutral, accent, good, warn, bad }

    struct Fact { var label: String; var value: String; var line: Int? = nil }

    struct Row {
        var cells: [String]
        var line: Int?
        /// A reference to open in a tab (a playlist, a subtitle file, a wrapper's ad tag…).
        var open: String? = nil
        /// A reference to play in the preview.
        var play: String? = nil
        var tone: Tone = .neutral
        var detail: String? = nil
    }

    struct Rung {
        var bandwidth: Double
        var label: String
        var detail: String
        var line: Int
        var uri: String?
        var kind: StreamKit.Media = .video
    }

    struct Segment {
        var duration: Double
        var line: Int
        var discontinuity = false
        var gap = false
        var inAd = false
        var encrypted = false
        var marker: String? = nil   // a cue-out/in or daterange starts here
    }

    struct Break {
        var time: Double?        // seconds into the content; nil when only a position is known
        var position: String     // "pre-roll", "00:12:00", "50%", "#2", "post-roll"
        var label: String
        var duration: Double?
        var line: Int
        var kind: Kind
        enum Kind { case pre, mid, post, unknown }
    }

    struct TrackingEvent {
        var event: String
        var at: Double?          // seconds into the ad
        var count: Int
        var line: Int
        var urls: [String]
    }

    /// One rendition on a shared timeline (the alignment check): its segment boundaries, with the
    /// ones that don't line up with the reference marked.
    struct Lane {
        var label: String
        var detail: String
        var kind: StreamKit.Media
        var start: Double
        var end: Double
        var boundaries: [Double]          // segment starts after the first
        var bad: [Double] = []            // boundaries with no partner in the reference
        var discontinuities: [Double] = []
        var line: Int?
        var uri: String?
        var tone: Tone = .neutral
        var reference = false
    }

    enum Card {
        case lanes(title: String, lanes: [Lane], focus: Double?)
        case facts(String, [Fact])
        case table(title: String, columns: [String], rows: [Row], note: String?)
        case ladder(String, [Rung])
        case segments(title: String, segments: [Segment], target: Double)
        case breaks(title: String, total: Double?, breaks: [Break])
        case tracking(title: String, duration: Double, events: [TrackingEvent])
        case scte(title: String, items: [(line: Int, text: String, decoded: SCTE35)])
        case stage
        case player
        case note(String, String)
    }

    mutating func problem(_ sev: StreamProblem.Severity, _ line: Int, _ msg: String, _ range: NSRange? = nil) {
        problems.append(StreamProblem(severity: sev, line: line, message: msg, range: range))
    }
}

/// One subtitle cue, whatever the format.
struct SubCue {
    var index: Int
    var id: String?
    var start: Double
    var end: Double
    var text: String            // as written (tags included), lines joined with "\n"
    var settings: [String: String] = [:]   // WebVTT cue settings, ASS style/alignment
    var line: Int               // the timing line (zero-based)
    var textLine: Int           // the first text line
    var timingRange: NSRange? = nil

    var duration: Double { end - start }
    /// The text without tags: what a viewer reads.
    var plain: String {
        var s = text.replacingOccurrences(of: "<[^>]*>", with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: "\\{\\\\[^}]*\\}", with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: "\\N", with: "\n").replacingOccurrences(of: "\\n", with: "\n").replacingOccurrences(of: "\\h", with: " ")
        return MiniXML.decode(s)
    }
}

/// Picks the analyzer for a document.
enum StreamAnalyzer {
    static let maxLength = 6_000_000

    static func handles(_ syntax: Syntax?) -> Bool {
        guard let s = syntax else { return false }
        switch s {
        case .m3u8, .dash, .vast, .vmap, .webvtt, .srt, .sbv, .ass, .ttml: return true
        default: return false
        }
    }

    static func report(for text: NSString, syntax: Syntax?) -> StreamReport? {
        guard let syntax, text.length <= maxLength else { return nil }
        switch syntax {
        case .m3u8: return HLSAnalyzer.report(text)
        case .dash: return DASHAnalyzer.report(text)
        case .vast, .vmap: return AdAnalyzer.report(text)
        case .webvtt, .srt, .sbv, .ass, .ttml: return SubtitleAnalyzer.report(text, syntax: syntax)
        default: return nil
        }
    }
}

/// Lines of a text with their UTF-16 ranges (ends exclude line breaks).
struct TextLines {
    var ranges: [NSRange] = []
    let ns: NSString
    init(_ ns: NSString) {
        self.ns = ns
        let n = ns.length
        var i = 0
        var buf = [unichar](repeating: 0, count: n)
        ns.getCharacters(&buf, range: NSRange(location: 0, length: n))
        var start = 0
        while i < n {
            if buf[i] == 0x0A || buf[i] == 0x0D {
                ranges.append(NSRange(location: start, length: i - start))
                if buf[i] == 0x0D, i + 1 < n, buf[i + 1] == 0x0A { i += 1 }
                start = i + 1
            }
            i += 1
        }
        if start < n || n == 0 || (n > 0 && start == n) { ranges.append(NSRange(location: start, length: n - start)) }
    }
    var count: Int { ranges.count }
    subscript(i: Int) -> String { ns.substring(with: ranges[i]) }
    /// The line holding a character offset.
    func line(of loc: Int) -> Int {
        var lo = 0, hi = ranges.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) >> 1
            if ranges[mid].location <= loc { lo = mid } else { hi = mid - 1 }
        }
        return max(0, lo)
    }
}
