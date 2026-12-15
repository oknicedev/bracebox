import AppKit

/// The Stream menu's tools: decoding, encoding, subtitle retiming and conversion, playlist and
/// ad helpers. Each edit is one undoable step.
extension DocWindowController {
    private var subtitleSyntax: Syntax? {
        guard let s = doc.syntax, [.webvtt, .srt, .sbv, .ass, .ttml].contains(s) else { return nil }
        return s
    }

    /// Replaces the whole text (keeping the cursor and scroll position) as one undoable edit.
    func replaceText(_ new: String, action: String) {
        guard textLoaded, new != textView.string else { NSSound.beep(); return }
        let full = NSRange(location: 0, length: (textView.string as NSString).length)
        let keep = textView.selectedRange().location
        let clip = textScroll.contentView, origin = clip.bounds.origin
        if textView.shouldChangeText(in: full, replacementString: new) {
            textView.replaceCharacters(in: full, with: new)
            textView.didChangeText()
            textView.undoManager?.setActionName(action)
        }
        textView.setSelectedRange(NSRange(location: min(keep, (new as NSString).length), length: 0))
        clip.scroll(to: origin)
        textScroll.reflectScrolledClipView(clip)
    }

    private func replaceSelection(_ new: String, action: String) {
        let r = textView.selectedRange()
        guard textView.shouldChangeText(in: r, replacementString: new) else { return }
        textView.replaceCharacters(in: r, with: new)
        textView.didChangeText()
        textView.undoManager?.setActionName(action)
        textView.setSelectedRange(NSRange(location: r.location, length: (new as NSString).length))
    }

    /// Opens text as a new untitled document in a tab of this window.
    func openInNewTab(_ text: String, syntax: Syntax?) {
        let d = JSONDocument()
        let store = ByteStore(Array(text.utf8))
        d.load(store, started: CFAbsoluteTimeGetCurrent(), plainText: syntax != nil || JSONDocument.looksLikePlainText(url: nil, store))
        if let syntax { d.setLanguage(json: false, syntax: syntax, text: text) }
        NSDocumentController.shared.addDocument(d)
        d.makeWindowControllers()
        guard let nwc = d.controller, let nw = nwc.window else { return }
        nwc.sidebarFolderHint = sidebar.root
        nwc.updateSidebarRoot()
        if Settings.openInTabs { window?.addTabbedWindow(nw, ordered: .above) }
        nw.makeKeyAndOrderFront(nil)
    }

    /// Asks for one line of text in a sheet-like alert; nil if cancelled.
    func ask(_ title: String, info: String, value: String, placeholder: String = "") -> String? {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = info
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = value
        field.placeholderString = placeholder
        a.accessoryView = field
        a.addButton(withTitle: "OK")
        a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = field
        guard a.runModal() == .alertFirstButtonReturn else { return nil }
        return field.stringValue.trimmingCharacters(in: .whitespaces)
    }

    // MARK: Decode / encode

    /// The selection, or else the token under the cursor (no spaces, quotes or commas).
    private var selectionOrToken: String? {
        guard textLoaded else { return nil }
        let ns = textView.string as NSString
        var r = textView.selectedRange()
        if r.length == 0 {
            let stop = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'<>,"))
            var a = r.location, b = r.location
            while a > 0, let u = Unicode.Scalar(ns.character(at: a - 1)), !stop.contains(u) { a -= 1 }
            while b < ns.length, let u = Unicode.Scalar(ns.character(at: b)), !stop.contains(u) { b += 1 }
            r = NSRange(location: a, length: b - a)
            // An attribute value: keep what's after `=`.
            var s = ns.substring(with: r)
            if let eq = s.firstIndex(of: "="), !SCTE35.looksLike(s), s.distance(from: s.startIndex, to: eq) < 40,
               s[s.index(after: eq)...].count > 8 { s = String(s[s.index(after: eq)...]) }
            return s.isEmpty ? nil : s
        }
        return ns.substring(with: r)
    }

    /// Everything we can say about a blob: SCTE-35, PSSH, JWT, base64 text, URL-encoding, hex.
    static func decode(_ raw: String) -> (title: String, body: String)? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if SCTE35.looksLike(s) {
            let d = SCTE35(text: s)
            if d.error == nil { return ("SCTE-35: " + d.summary, d.report) }
        }
        if let p = StreamKit.describePSSH(s) { return ("PSSH box", p) }
        let parts = s.split(separator: ".")
        if parts.count == 3, s.hasPrefix("eyJ") {
            func b64(_ x: Substring) -> String? {
                var t = x.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
                while t.count % 4 != 0 { t += "=" }
                return Data(base64Encoded: t).flatMap { String(data: $0, encoding: .utf8) }
            }
            if let h = b64(parts[0]), let p = b64(parts[1]) {
                var body = "Header\n" + pretty(h) + "\n\nPayload\n" + pretty(p)
                if let exp = p.range(of: "\"exp\":"), let n = Double(p[exp.upperBound...].prefix { $0.isNumber }) {
                    let d = Date(timeIntervalSince1970: n)
                    body += "\n\nExpires " + d.formatted(date: .abbreviated, time: .standard) + (d < Date() ? " (expired)" : "")
                }
                return ("JSON Web Token (signature not checked)", body)
            }
        }
        if s.contains("%"), let u = s.removingPercentEncoding, u != s { return ("URL-decoded", u) }
        if s.range(of: "^(0x)?[0-9A-Fa-f]+$", options: .regularExpression) != nil, s.count % 2 == 0, s.count >= 8 {
            let hex = s.hasPrefix("0x") ? String(s.dropFirst(2)) : s
            var bytes: [UInt8] = []
            var i = hex.startIndex
            while i < hex.endIndex { let j = hex.index(i, offsetBy: 2); bytes.append(UInt8(hex[i..<j], radix: 16) ?? 0); i = j }
            let text = String(bytes: bytes, encoding: .utf8).flatMap { $0.allSatisfy { !$0.isASCII || $0.isPrintable } ? $0 : nil }
            return ("Hex: \(bytes.count) bytes" + (bytes.count == 16 ? " (an AES-128 key or KID?)" : ""),
                    (text.map { "As text: \($0)\n\n" } ?? "") + Remote.hexDump(Data(bytes)))
        }
        var t = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while t.count % 4 != 0 { t += "=" }
        if s.count >= 4, let data = Data(base64Encoded: t) {
            if let text = String(data: data, encoding: .utf8), text.unicodeScalars.allSatisfy({ $0.value >= 0x20 || $0 == "\n" || $0 == "\r" || $0 == "\t" }) {
                return ("Base64: \(data.count) bytes of text", pretty(text))
            }
            return ("Base64: \(data.count) bytes" + (data.count == 16 ? " (an AES-128 key or KID?)" : ""), Remote.hexDump(data))
        }
        return nil
    }

    private static func pretty(_ json: String) -> String {
        guard let d = json.data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: d),
              let p = try? JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .sortedKeys]) else { return json }
        return String(decoding: p, as: UTF8.self)
    }

    @objc func decodeSelection(_ sender: Any?) {
        guard let s = selectionOrToken, let (title, body) = Self.decode(s) else {
            NSSound.beep()
            stream.note("Nothing to decode here: select SCTE-35, PSSH, a JWT, base64, hex or %-encoded text")
            return
        }
        let a = NSAlert()
        a.messageText = title
        let scroll = NSTextView.scrollableTextView()
        scroll.frame = NSRect(x: 0, y: 0, width: 520, height: min(420, CGFloat(body.components(separatedBy: "\n").count) * 15 + 20))
        if let tv = scroll.documentView as? NSTextView {
            tv.string = body
            tv.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            tv.isEditable = false
            tv.textContainerInset = NSSize(width: 4, height: 6)
        }
        scroll.borderType = .bezelBorder
        a.accessoryView = scroll
        a.addButton(withTitle: "OK")
        a.addButton(withTitle: "Copy")
        a.addButton(withTitle: "Open in New Tab")
        let r = a.runModal()
        if r == .alertSecondButtonReturn {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(body, forType: .string)
        } else if r == .alertThirdButtonReturn {
            openInNewTab(body, syntax: nil)
        }
    }

    @objc func base64EncodeSelection(_ sender: Any?) {
        let r = textView.selectedRange()
        guard textLoaded, r.length > 0 else { NSSound.beep(); return }
        replaceSelection(Data((textView.string as NSString).substring(with: r).utf8).base64EncodedString(), action: "Base64 Encode")
    }

    @objc func base64DecodeSelection(_ sender: Any?) {
        let r = textView.selectedRange()
        guard textLoaded, r.length > 0 else { NSSound.beep(); return }
        var t = (textView.string as NSString).substring(with: r).trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while t.count % 4 != 0 { t += "=" }
        guard let d = Data(base64Encoded: t), let s = String(data: d, encoding: .utf8) else { NSSound.beep(); stream.note("Not base64 of UTF-8 text (try Decode Selection)"); return }
        replaceSelection(s, action: "Base64 Decode")
    }

    @objc func urlEncodeSelection(_ sender: Any?) {
        let r = textView.selectedRange()
        guard textLoaded, r.length > 0 else { NSSound.beep(); return }
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        guard let e = (textView.string as NSString).substring(with: r).addingPercentEncoding(withAllowedCharacters: allowed) else { return }
        replaceSelection(e, action: "URL Encode")
    }

    @objc func urlDecodeSelection(_ sender: Any?) {
        let r = textView.selectedRange()
        guard textLoaded, r.length > 0, let d = (textView.string as NSString).substring(with: r).removingPercentEncoding else { NSSound.beep(); return }
        replaceSelection(d, action: "URL Decode")
    }

    // MARK: Subtitles

    /// Timing lines touched by the selection, or nil (every cue) without one.
    private var selectedCueLines: Set<Int>? {
        let r = textView.selectedRange()
        guard r.length > 0 else { return nil }
        let a = textRuler.lineIndex(of: r.location), b = textRuler.lineIndex(of: NSMaxRange(r))
        // A cue's timing line can be just above its selected text: take a little margin.
        return Set(max(0, a - 2)...b)
    }

    @objc func shiftTimings(_ sender: Any?) {
        guard let syn = subtitleSyntax else { NSSound.beep(); return }
        let only = selectedCueLines
        guard let v = ask("Shift Timings", info: (only == nil ? "Every cue" : "The selected cues") + " move by this much: seconds (2.5, -0.75) or a timestamp (-00:00:01.200). Times stop at zero.",
                          value: "", placeholder: "+1.5") else { return }
        let neg = v.hasPrefix("-")
        let body = v.trimmingCharacters(in: CharacterSet(charactersIn: "+-"))
        guard let amount = Double(body) ?? StreamKit.timestamp(body) else { NSSound.beep(); return }
        let d = neg ? -amount : amount
        replaceText(SubtitleAnalyzer.retime(textView.string, syntax: syn, only: only) { max(0, $0 + d) }, action: "Shift Timings")
        stream.note(String(format: "Shifted %@ by %+.3f s", only == nil ? "all cues" : "the selected cues", d))
    }

    @objc func changeFrameRate(_ sender: Any?) {
        guard let syn = subtitleSyntax else { NSSound.beep(); return }
        guard let v = ask("Change Frame Rate", info: "Retimes every cue for a different speed, e.g. 25 → 23.976 for a PAL-speedup master conformed to film rate. Enter “from → to”.",
                          value: "25 → 23.976") else { return }
        let nums = v.components(separatedBy: CharacterSet(charactersIn: "0123456789.").inverted).compactMap(Double.init)
        guard nums.count == 2, nums[0] > 0, nums[1] > 0 else { NSSound.beep(); return }
        let k = nums[0] / nums[1]
        replaceText(SubtitleAnalyzer.retime(textView.string, syntax: syn) { $0 * k }, action: "Change Frame Rate")
        stream.note(String(format: "Retimed for %g → %g fps (×%.5f)", nums[0], nums[1], k))
    }

    @objc func renumberCues(_ sender: Any?) {
        guard doc.syntax == .srt else { NSSound.beep(); return }
        replaceText(SubtitleAnalyzer.renumber(textView.string), action: "Renumber Cues")
    }

    @objc func convertSubtitles(_ sender: NSMenuItem) {
        guard let syn = subtitleSyntax else { NSSound.beep(); return }
        let to: Syntax = sender.tag == 1 ? .srt : sender.tag == 2 ? .sbv : .webvtt
        openInNewTab(SubtitleAnalyzer.convert(textView.string, from: syn, to: to), syntax: to)
    }

    // MARK: HLS

    @objc func makeURIsAbsolute(_ sender: Any?) {
        guard doc.syntax == .m3u8, let base = doc.baseURL else { NSSound.beep(); stream.note("Needs a playlist with a base (saved, or opened with Stream › Open URL…)"); return }
        replaceText(stream.absolutized(textView.string, base: base), action: "Make URIs Absolute")
    }

    @objc func insertAdBreak(_ sender: NSMenuItem) {
        guard doc.syntax == .m3u8, textLoaded else { NSSound.beep(); return }
        guard let v = ask("Insert Ad Break", info: "An ad break of this many seconds starts at the cursor's line (with a matching SCTE-35 splice_insert). Put the cursor on the line of the first ad segment's #EXTINF.",
                          value: "30") , let dur = Double(v), dur > 0 else { return }
        let id = UInt32.random(in: 1...0xFFFF)
        let b64 = SCTE35.spliceInsert(eventID: id, out: true, duration: dur)
        let lines: String
        if sender.tag == 1 {
            let hex = "0x" + (Data(base64Encoded: b64) ?? Data()).map { String(format: "%02X", $0) }.joined()
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            lines = "#EXT-X-DATERANGE:ID=\"splice-\(id)\",START-DATE=\"\(f.string(from: Date()))\",PLANNED-DURATION=\(String(format: "%.3f", dur)),SCTE35-OUT=\(hex)\n"
        } else {
            lines = "#EXT-OATCLS-SCTE35:\(b64)\n#EXT-X-CUE-OUT:DURATION=\(String(format: "%.3f", dur))\n"
        }
        let ns = textView.string as NSString
        let at = ns.lineRange(for: NSRange(location: textView.selectedRange().location, length: 0)).location
        let r = NSRange(location: at, length: 0)
        guard textView.shouldChangeText(in: r, replacementString: lines) else { return }
        textView.replaceCharacters(in: r, with: lines)
        textView.didChangeText()
        textView.undoManager?.setActionName("Insert Ad Break")
        stream.note(sender.tag == 1 ? "Inserted a DATERANGE ad break" : "Inserted CUE-OUT; add #EXT-X-CUE-IN after the last ad segment")
    }

    @objc func insertCueIn(_ sender: Any?) {
        guard doc.syntax == .m3u8, textLoaded else { NSSound.beep(); return }
        let ns = textView.string as NSString
        let at = ns.lineRange(for: NSRange(location: textView.selectedRange().location, length: 0)).location
        let s = "#EXT-X-CUE-IN\n"
        guard textView.shouldChangeText(in: NSRange(location: at, length: 0), replacementString: s) else { return }
        textView.replaceCharacters(in: NSRange(location: at, length: 0), with: s)
        textView.didChangeText()
        textView.undoManager?.setActionName("Insert Cue In")
    }

    // MARK: Ads

    @objc func fillMacros(_ sender: Any?) {
        guard textLoaded else { return }
        let filled = AdAnalyzer.fillMacros(textView.string)
        guard filled != textView.string else { NSSound.beep(); stream.note("No macros to fill"); return }
        openInNewTab(filled, syntax: doc.syntax)
    }

    @objc func followWrapper(_ sender: Any?) {
        guard let l = stream.links.first(where: { $0.kind == .ad }) else { NSSound.beep(); stream.note("No VASTAdTagURI or AdTagURI here"); return }
        stream.open(ref: l.raw, kind: .ad)
    }

    func validateStreamTool(_ item: NSMenuItem) -> Bool? {
        let syn = doc.syntax
        switch item.action {
        case #selector(decodeSelection(_:)): return textLoaded
        case #selector(base64EncodeSelection(_:)), #selector(base64DecodeSelection(_:)), #selector(urlEncodeSelection(_:)), #selector(urlDecodeSelection(_:)):
            return textLoaded && textView.selectedRange().length > 0
        case #selector(shiftTimings(_:)), #selector(changeFrameRate(_:)), #selector(convertSubtitles(_:)): return subtitleSyntax != nil
        case #selector(renumberCues(_:)): return syn == .srt
        case #selector(makeURIsAbsolute(_:)): return syn == .m3u8 && doc.baseURL != nil
        case #selector(insertAdBreak(_:)), #selector(insertCueIn(_:)): return syn == .m3u8
        case #selector(fillMacros(_:)): return syn == .vast || syn == .vmap || syn == .m3u8 || syn == .dash
        case #selector(followWrapper(_:)): return (syn == .vast || syn == .vmap) && stream.links.contains { $0.kind == .ad }
        default: return nil
        }
    }
}

private extension Character {
    var isPrintable: Bool { isLetter || isNumber || isPunctuation || isSymbol || self == " " }
}

// MARK: Templates

enum StreamTemplates {
    static let all: [(title: String, syntax: Syntax, text: String)] = [
        ("HLS Multivariant Playlist", .m3u8, """
        #EXTM3U
        #EXT-X-VERSION:6
        #EXT-X-INDEPENDENT-SEGMENTS

        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aac",NAME="English",LANGUAGE="en",DEFAULT=YES,AUTOSELECT=YES,CHANNELS="2",URI="audio/en/index.m3u8"
        #EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",NAME="English",LANGUAGE="en",DEFAULT=NO,AUTOSELECT=YES,FORCED=NO,URI="subs/en/index.m3u8"

        #EXT-X-STREAM-INF:BANDWIDTH=7800000,AVERAGE-BANDWIDTH=6000000,RESOLUTION=1920x1080,FRAME-RATE=29.970,CODECS="avc1.640028,mp4a.40.2",AUDIO="aac",SUBTITLES="subs"
        1080p/index.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=4500000,AVERAGE-BANDWIDTH=3500000,RESOLUTION=1280x720,FRAME-RATE=29.970,CODECS="avc1.64001f,mp4a.40.2",AUDIO="aac",SUBTITLES="subs"
        720p/index.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=1800000,AVERAGE-BANDWIDTH=1400000,RESOLUTION=640x360,FRAME-RATE=29.970,CODECS="avc1.4d401e,mp4a.40.2",AUDIO="aac",SUBTITLES="subs"
        360p/index.m3u8

        #EXT-X-I-FRAME-STREAM-INF:BANDWIDTH=300000,RESOLUTION=1280x720,CODECS="avc1.64001f",URI="720p/iframes.m3u8"

        """),
        ("HLS Media Playlist (VOD)", .m3u8, """
        #EXTM3U
        #EXT-X-VERSION:7
        #EXT-X-TARGETDURATION:6
        #EXT-X-MEDIA-SEQUENCE:0
        #EXT-X-PLAYLIST-TYPE:VOD
        #EXT-X-INDEPENDENT-SEGMENTS
        #EXT-X-MAP:URI="init.mp4"
        #EXTINF:6.006,
        segment_00000.m4s
        #EXTINF:6.006,
        segment_00001.m4s
        #EXTINF:6.006,
        segment_00002.m4s
        #EXTINF:4.171,
        segment_00003.m4s
        #EXT-X-ENDLIST

        """),
        ("HLS Live Playlist with SCTE-35 Break", .m3u8, """
        #EXTM3U
        #EXT-X-VERSION:6
        #EXT-X-TARGETDURATION:6
        #EXT-X-MEDIA-SEQUENCE:1200
        #EXT-X-PROGRAM-DATE-TIME:2026-01-01T12:00:00.000Z
        #EXTINF:6.000,
        live_1200.ts
        #EXTINF:6.000,
        live_1201.ts
        #EXT-OATCLS-SCTE35:\(SCTE35.spliceInsert(eventID: 1001, out: true, duration: 30))
        #EXT-X-CUE-OUT:DURATION=30.000
        #EXTINF:6.000,
        ad_0.ts
        #EXT-X-CUE-OUT-CONT:ElapsedTime=6.000,Duration=30.000
        #EXTINF:6.000,
        ad_1.ts
        #EXT-X-CUE-OUT-CONT:ElapsedTime=12.000,Duration=30.000
        #EXTINF:6.000,
        ad_2.ts
        #EXT-X-CUE-OUT-CONT:ElapsedTime=18.000,Duration=30.000
        #EXTINF:6.000,
        ad_3.ts
        #EXT-X-CUE-OUT-CONT:ElapsedTime=24.000,Duration=30.000
        #EXTINF:6.000,
        ad_4.ts
        #EXT-X-CUE-IN
        #EXTINF:6.000,
        live_1207.ts

        """),
        ("Low-Latency HLS Playlist", .m3u8, """
        #EXTM3U
        #EXT-X-VERSION:9
        #EXT-X-TARGETDURATION:4
        #EXT-X-SERVER-CONTROL:CAN-BLOCK-RELOAD=YES,PART-HOLD-BACK=1.002,CAN-SKIP-UNTIL=24.0
        #EXT-X-PART-INF:PART-TARGET=0.334
        #EXT-X-MEDIA-SEQUENCE:497
        #EXT-X-MAP:URI="init.mp4"
        #EXT-X-PROGRAM-DATE-TIME:2026-01-01T12:00:00.000Z
        #EXTINF:4.000,
        seg497.m4s
        #EXTINF:4.000,
        seg498.m4s
        #EXTINF:4.000,
        seg499.m4s
        #EXTINF:4.000,
        seg500.m4s
        #EXT-X-PART:DURATION=0.334,URI="seg501.part0.m4s",INDEPENDENT=YES
        #EXT-X-PART:DURATION=0.334,URI="seg501.part1.m4s"
        #EXT-X-PART:DURATION=0.334,URI="seg501.part2.m4s"
        #EXT-X-PRELOAD-HINT:TYPE=PART,URI="seg501.part3.m4s"
        #EXT-X-RENDITION-REPORT:URI="../720p/index.m3u8",LAST-MSN=501,LAST-PART=2

        """),
        ("DASH Manifest (VOD)", .dash, """
        <?xml version="1.0" encoding="UTF-8"?>
        <MPD xmlns="urn:mpeg:dash:schema:mpd:2011" profiles="urn:mpeg:dash:profile:isoff-live:2011" type="static"
             mediaPresentationDuration="PT10M0S" minBufferTime="PT2S">
          <Period id="p0" start="PT0S">
            <AdaptationSet id="1" contentType="video" mimeType="video/mp4" segmentAlignment="true" startWithSAP="1">
              <SegmentTemplate timescale="90000" duration="540000" startNumber="1"
                               initialization="video/$RepresentationID$/init.mp4" media="video/$RepresentationID$/seg_$Number%05d$.m4s"/>
              <Representation id="1080p" bandwidth="6000000" width="1920" height="1080" codecs="avc1.640028" frameRate="30"/>
              <Representation id="720p" bandwidth="3500000" width="1280" height="720" codecs="avc1.64001f" frameRate="30"/>
              <Representation id="360p" bandwidth="900000" width="640" height="360" codecs="avc1.4d401e" frameRate="30"/>
            </AdaptationSet>
            <AdaptationSet id="2" contentType="audio" mimeType="audio/mp4" lang="en" segmentAlignment="true">
              <SegmentTemplate timescale="48000" duration="288000" startNumber="1"
                               initialization="audio/$RepresentationID$/init.mp4" media="audio/$RepresentationID$/seg_$Number%05d$.m4s"/>
              <Representation id="aac-en" bandwidth="128000" codecs="mp4a.40.2" audioSamplingRate="48000">
                <AudioChannelConfiguration schemeIdUri="urn:mpeg:dash:23003:3:audio_channel_configuration:2011" value="2"/>
              </Representation>
            </AdaptationSet>
            <AdaptationSet id="3" contentType="text" mimeType="text/vtt" lang="en">
              <Role schemeIdUri="urn:mpeg:dash:role:2011" value="subtitle"/>
              <Representation id="subs-en" bandwidth="1000" codecs="wvtt">
                <BaseURL>subs/en.vtt</BaseURL>
              </Representation>
            </AdaptationSet>
          </Period>
        </MPD>

        """),
        ("DASH Manifest (Live)", .dash, """
        <?xml version="1.0" encoding="UTF-8"?>
        <MPD xmlns="urn:mpeg:dash:schema:mpd:2011" profiles="urn:mpeg:dash:profile:isoff-live:2011" type="dynamic"
             availabilityStartTime="2026-01-01T00:00:00Z" publishTime="2026-01-01T12:00:00Z"
             minimumUpdatePeriod="PT6S" timeShiftBufferDepth="PT1M" suggestedPresentationDelay="PT12S" minBufferTime="PT4S">
          <Period id="live" start="PT0S">
            <EventStream schemeIdUri="urn:scte:scte35:2014:xml+bin" timescale="90000">
              <Event presentationTime="3888000000" duration="2700000" id="1001">
                <Signal xmlns="http://www.scte.org/schemas/35/2016"><Binary>\(SCTE35.spliceInsert(eventID: 1001, out: true, duration: 30))</Binary></Signal>
              </Event>
            </EventStream>
            <AdaptationSet id="1" contentType="video" mimeType="video/mp4" segmentAlignment="true" startWithSAP="1">
              <SegmentTemplate timescale="90000" initialization="$RepresentationID$/init.mp4" media="$RepresentationID$/$Time$.m4s">
                <SegmentTimeline>
                  <S t="3887460000" d="540000" r="9"/>
                </SegmentTimeline>
              </SegmentTemplate>
              <Representation id="720p" bandwidth="3500000" width="1280" height="720" codecs="avc1.64001f"/>
            </AdaptationSet>
          </Period>
        </MPD>

        """),
        ("VAST 4 Inline Ad", .vast, """
        <?xml version="1.0" encoding="UTF-8"?>
        <VAST version="4.2" xmlns="http://www.iab.com/VAST">
          <Ad id="ad-001" sequence="1">
            <InLine>
              <AdSystem version="1.0">Example Ad Server</AdSystem>
              <AdServingId>a1b2c3d4-serving</AdServingId>
              <AdTitle>Example 15s spot</AdTitle>
              <Impression id="imp"><![CDATA[https://ads.example.com/impression?cb=[CACHEBUSTING]&ts=[TIMESTAMP]]]></Impression>
              <Error><![CDATA[https://ads.example.com/error?code=[ERRORCODE]]]></Error>
              <Creatives>
                <Creative id="cr-001" sequence="1">
                  <UniversalAdId idRegistry="ad-id.org">EXAM0001000H</UniversalAdId>
                  <Linear skipoffset="00:00:05">
                    <Duration>00:00:15.000</Duration>
                    <TrackingEvents>
                      <Tracking event="start"><![CDATA[https://ads.example.com/t?e=start]]></Tracking>
                      <Tracking event="firstQuartile"><![CDATA[https://ads.example.com/t?e=q1]]></Tracking>
                      <Tracking event="midpoint"><![CDATA[https://ads.example.com/t?e=mid]]></Tracking>
                      <Tracking event="thirdQuartile"><![CDATA[https://ads.example.com/t?e=q3]]></Tracking>
                      <Tracking event="complete"><![CDATA[https://ads.example.com/t?e=complete]]></Tracking>
                      <Tracking event="skip"><![CDATA[https://ads.example.com/t?e=skip]]></Tracking>
                    </TrackingEvents>
                    <VideoClicks>
                      <ClickThrough><![CDATA[https://www.example.com/landing]]></ClickThrough>
                    </VideoClicks>
                    <MediaFiles>
                      <MediaFile delivery="progressive" type="video/mp4" width="1280" height="720" bitrate="2500" codec="avc1.64001f"><![CDATA[https://cdn.example.com/ads/spot_720p.mp4]]></MediaFile>
                      <MediaFile delivery="streaming" type="application/x-mpegURL" width="1920" height="1080"><![CDATA[https://cdn.example.com/ads/spot/master.m3u8]]></MediaFile>
                    </MediaFiles>
                  </Linear>
                </Creative>
              </Creatives>
            </InLine>
          </Ad>
        </VAST>

        """),
        ("VAST Wrapper", .vast, """
        <?xml version="1.0" encoding="UTF-8"?>
        <VAST version="4.2" xmlns="http://www.iab.com/VAST">
          <Ad id="wrapper-001">
            <Wrapper followAdditionalWrappers="true" allowMultipleAds="false" fallbackOnNoAd="true">
              <AdSystem>Example SSP</AdSystem>
              <Impression><![CDATA[https://ssp.example.com/imp?cb=[CACHEBUSTING]]]></Impression>
              <VASTAdTagURI><![CDATA[https://ads.example.com/vast?pod=1&cb=[CACHEBUSTING]&url=[PAGEURL]]]></VASTAdTagURI>
              <Creatives>
                <Creative>
                  <Linear>
                    <TrackingEvents>
                      <Tracking event="complete"><![CDATA[https://ssp.example.com/t?e=complete]]></Tracking>
                    </TrackingEvents>
                  </Linear>
                </Creative>
              </Creatives>
            </Wrapper>
          </Ad>
        </VAST>

        """),
        ("VMAP Ad Schedule", .vmap, """
        <?xml version="1.0" encoding="UTF-8"?>
        <vmap:VMAP xmlns:vmap="http://www.iab.net/videosuite/vmap" version="1.0">
          <vmap:AdBreak timeOffset="start" breakType="linear" breakId="preroll">
            <vmap:AdSource id="pre" allowMultipleAds="false" followRedirects="true">
              <vmap:AdTagURI templateType="vast4"><![CDATA[https://ads.example.com/vast?pos=pre&cb=[CACHEBUSTING]]]></vmap:AdTagURI>
            </vmap:AdSource>
          </vmap:AdBreak>
          <vmap:AdBreak timeOffset="00:10:00.000" breakType="linear" breakId="midroll-1">
            <vmap:AdSource id="mid1" allowMultipleAds="true" followRedirects="true">
              <vmap:AdTagURI templateType="vast4"><![CDATA[https://ads.example.com/vast?pos=mid&cb=[CACHEBUSTING]]]></vmap:AdTagURI>
            </vmap:AdSource>
          </vmap:AdBreak>
          <vmap:AdBreak timeOffset="end" breakType="linear" breakId="postroll">
            <vmap:AdSource id="post" allowMultipleAds="false" followRedirects="true">
              <vmap:AdTagURI templateType="vast4"><![CDATA[https://ads.example.com/vast?pos=post&cb=[CACHEBUSTING]]]></vmap:AdTagURI>
            </vmap:AdSource>
          </vmap:AdBreak>
        </vmap:VMAP>

        """),
        ("WebVTT Subtitles", .webvtt, """
        WEBVTT
        Kind: captions
        Language: en

        STYLE
        ::cue(.yellow) { color: yellow; }

        intro
        00:00:01.000 --> 00:00:03.500
        <v Narrator>Welcome to the stream.

        00:00:04.000 --> 00:00:06.800 line:10% align:center
        <i>[upbeat music]</i>

        00:00:07.200 --> 00:00:10.000
        <c.yellow>Captions can carry styling</c>
        and two lines of text.

        """),
        ("SRT Subtitles", .srt, """
        1
        00:00:01,000 --> 00:00:03,500
        Welcome to the stream.

        2
        00:00:04,000 --> 00:00:06,800
        <i>[upbeat music]</i>

        3
        00:00:07,200 --> 00:00:10,000
        Two lines of text
        at most per cue.

        """),
        ("TTML / IMSC Subtitles", .ttml, """
        <?xml version="1.0" encoding="UTF-8"?>
        <tt xmlns="http://www.w3.org/ns/ttml" xmlns:tts="http://www.w3.org/ns/ttml#styling" xmlns:ttp="http://www.w3.org/ns/ttml#parameter"
            ttp:timeBase="media" ttp:frameRate="25" xml:lang="en">
          <head>
            <styling>
              <style xml:id="s1" tts:color="white" tts:backgroundColor="rgba(0,0,0,0.8)" tts:fontSize="100%" tts:textAlign="center"/>
            </styling>
            <layout>
              <region xml:id="bottom" tts:origin="10% 80%" tts:extent="80% 15%" tts:displayAlign="after"/>
              <region xml:id="top" tts:origin="10% 5%" tts:extent="80% 15%" tts:displayAlign="before"/>
            </layout>
          </head>
          <body style="s1">
            <div>
              <p begin="00:00:01.000" end="00:00:03.500" region="bottom">Welcome to the stream.</p>
              <p begin="00:00:04:00" end="00:00:06:20" region="top"><span tts:fontStyle="italic">[upbeat music]</span></p>
              <p begin="7.2s" end="10s" region="bottom">Two lines of text<br/>at most per cue.</p>
            </div>
          </body>
        </tt>

        """),
    ]
}
