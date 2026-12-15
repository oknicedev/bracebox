import Foundation

/// Decodes SCTE-35 splice_info_section messages (base64 as in HLS/DASH, or hex as `0xFC30…`):
/// splice_insert, time_signal and friends, with segmentation, avail, DTMF, time and audio
/// descriptors, and the CRC checked.
struct SCTE35 {
    /// One decoded field: a name, its value, and how deep it sits.
    struct Field { var depth: Int; var name: String; var value: String }

    var fields: [Field] = []
    var commandType = -1
    var commandName = ""
    var outOfNetwork: Bool?
    var duration: Double?
    var ptsTime: Double?
    var eventID: UInt64?
    var segmentationTypes: [Int] = []
    var crcOK = false
    var error: String?

    /// A one-line summary: "splice_insert · OUT · 30.000 s · event 1207959695".
    var summary: String {
        if let error { return "SCTE-35: \(error)" }
        var s = commandName
        if let o = outOfNetwork { s += o ? " · OUT" : " · IN" }
        for t in segmentationTypes { s += " · " + (Self.segmentationTypeNames[t] ?? String(format: "type 0x%02X", t)) }
        if let d = duration { s += String(format: " · %.3f s", d) }
        if let p = ptsTime { s += " · at PTS " + String(format: "%.3f s", p) }
        if let e = eventID { s += " · event \(e)" }
        if !crcOK { s += " · CRC mismatch" }
        return s
    }

    /// Whether it starts an ad break (splice out, or a segmentation "start" of a break/ad/opportunity).
    var isBreakStart: Bool {
        if outOfNetwork == true { return true }
        return segmentationTypes.contains { [0x22, 0x30, 0x32, 0x34, 0x36, 0x38, 0x3A, 0x44, 0x46].contains($0) }
    }
    var isBreakEnd: Bool {
        if outOfNetwork == false { return true }
        return segmentationTypes.contains { [0x23, 0x31, 0x33, 0x35, 0x37, 0x39, 0x3B, 0x45, 0x47].contains($0) }
    }

    /// Bytes from base64, URL-safe base64 or hex (with or without `0x`, spaces allowed).
    static func bytes(from text: String) -> [UInt8]? {
        var t = text.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'")))
        if t.hasPrefix("0x") || t.hasPrefix("0X") { t.removeFirst(2) }
        let compact = t.filter { !$0.isWhitespace }
        if compact.count >= 8, compact.count % 2 == 0, compact.allSatisfy(\.isHexDigit), compact.lowercased().hasPrefix("fc") {
            var out: [UInt8] = []
            var i = compact.startIndex
            while i < compact.endIndex {
                let j = compact.index(i, offsetBy: 2)
                guard let b = UInt8(compact[i..<j], radix: 16) else { return nil }
                out.append(b); i = j
            }
            return out
        }
        var b64 = compact.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let d = Data(base64Encoded: b64) else { return nil }
        return [UInt8](d)
    }

    /// Quick check for text that's probably a SCTE-35 message (base64 starting `/DA`, or hex `FC3`).
    static func looksLike(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\"'")))
        if t.hasPrefix("/DA") || t.hasPrefix("_DA") { return t.count >= 20 }
        let h = t.hasPrefix("0x") || t.hasPrefix("0X") ? String(t.dropFirst(2)) : t
        return h.count >= 30 && h.lowercased().hasPrefix("fc3") && h.allSatisfy(\.isHexDigit)
    }

    init(text: String) {
        guard let b = Self.bytes(from: text) else { self.init(bytes: []); error = "not base64 or hex"; return }
        self.init(bytes: b)
    }

    init(bytes b: [UInt8]) {
        var r = BitReader(b)
        func add(_ depth: Int, _ name: String, _ value: String) { fields.append(Field(depth: depth, name: name, value: value)) }
        let tableID = r.bits(8)
        guard tableID == 0xFC else { error = String(format: "table_id is 0x%02X, not 0xFC", tableID); return }
        add(0, "table_id", "0xFC")
        _ = r.bits(1)   // section_syntax_indicator
        _ = r.bits(1)   // private_indicator
        let sap = r.bits(2)
        let sectionLength = Int(r.bits(12))
        add(0, "sap_type", ["Type 1", "Type 2", "Type 3", "not specified"][Int(sap)])
        add(0, "section_length", "\(sectionLength)")
        guard b.count >= sectionLength + 3 else { error = "truncated (\(b.count) of \(sectionLength + 3) bytes)"; return }
        add(0, "protocol_version", "\(r.bits(8))")
        let encrypted = r.bits(1) == 1
        let algo = r.bits(6)
        let ptsAdj = r.bits(33)
        add(0, "encrypted_packet", encrypted ? "yes (algorithm \(algo))" : "no")
        add(0, "pts_adjustment", Self.pts(ptsAdj))
        add(0, "cw_index", "\(r.bits(8))")
        add(0, "tier", String(format: "0x%03X", r.bits(12)))
        let cmdLength = Int(r.bits(12))
        commandType = Int(r.bits(8))
        commandName = Self.commandNames[commandType] ?? String(format: "command 0x%02X", commandType)
        add(0, "splice_command_type", "\(commandName) (0x\(String(format: "%02X", commandType)))")
        let cmdStart = r.byte
        if !encrypted {
            switch commandType {
            case 0x05: spliceInsert(&r)
            case 0x06:
                if let t = spliceTime(&r, depth: 1) { ptsTime = t }
            case 0x04: schedule(&r)
            case 0xFF:
                add(1, "identifier", Self.fourCC(r.bits(32)))
            default: break
            }
        }
        if cmdLength != 0xFFF { r.seek(byte: cmdStart + cmdLength) }
        guard r.byte + 2 <= b.count else { error = "truncated before descriptors"; return }
        let loopLength = Int(r.bits(16))
        let loopEnd = r.byte + loopLength
        if !encrypted {
            while r.byte + 2 <= loopEnd, r.byte + 2 <= b.count {
                let tag = Int(r.bits(8)), len = Int(r.bits(8))
                let start = r.byte
                descriptor(tag: tag, length: len, &r)
                r.seek(byte: start + len)
            }
        }
        // CRC_32 over everything before it.
        let end = sectionLength + 3
        if end >= 4, end <= b.count {
            let want = UInt32(b[end - 4]) << 24 | UInt32(b[end - 3]) << 16 | UInt32(b[end - 2]) << 8 | UInt32(b[end - 1])
            let got = Self.crc32(b[0..<(end - 4)])
            crcOK = want == got
            add(0, "CRC_32", String(format: "0x%08X", want) + (crcOK ? " ✓" : String(format: " ✗ (computed 0x%08X)", got)))
        }
    }

    private mutating func spliceInsert(_ r: inout BitReader) {
        func add(_ name: String, _ value: String) { fields.append(Field(depth: 1, name: name, value: value)) }
        let id = r.bits(32)
        eventID = id
        add("splice_event_id", "\(id) (0x\(String(format: "%08X", id)))")
        let cancel = r.bits(1) == 1
        _ = r.bits(7)
        add("splice_event_cancel_indicator", cancel ? "1 (cancelled)" : "0")
        guard !cancel else { return }
        let out = r.bits(1) == 1, program = r.bits(1) == 1, hasDuration = r.bits(1) == 1, immediate = r.bits(1) == 1
        _ = r.bits(4)
        outOfNetwork = out
        add("out_of_network_indicator", out ? "1 (OUT — leave the network feed)" : "0 (IN — back to the network)")
        add("program_splice_flag", program ? "1" : "0")
        add("splice_immediate_flag", immediate ? "1" : "0")
        if program && !immediate { ptsTime = spliceTime(&r, depth: 1) }
        if !program {
            let n = Int(r.bits(8))
            add("component_count", "\(n)")
            for _ in 0..<n {
                add("component_tag", "\(r.bits(8))")
                if !immediate { _ = spliceTime(&r, depth: 2) }
            }
        }
        if hasDuration { breakDuration(&r, depth: 1) }
        add("unique_program_id", "\(r.bits(16))")
        add("avail_num", "\(r.bits(8))")
        add("avails_expected", "\(r.bits(8))")
    }

    private mutating func schedule(_ r: inout BitReader) {
        let n = Int(r.bits(8))
        fields.append(Field(depth: 1, name: "splice_count", value: "\(n)"))
        for _ in 0..<n {
            fields.append(Field(depth: 1, name: "splice_event_id", value: "\(r.bits(32))"))
            let cancel = r.bits(1) == 1; _ = r.bits(7)
            if cancel { continue }
            let out = r.bits(1) == 1, program = r.bits(1) == 1, hasDuration = r.bits(1) == 1
            _ = r.bits(5)
            fields.append(Field(depth: 2, name: "out_of_network_indicator", value: out ? "1" : "0"))
            if program {
                let utc = r.bits(32)
                fields.append(Field(depth: 2, name: "utc_splice_time", value: Self.gps(utc)))
            } else {
                let c = Int(r.bits(8))
                for _ in 0..<c { _ = r.bits(8); _ = r.bits(32) }
            }
            if hasDuration { breakDuration(&r, depth: 2) }
            _ = r.bits(16); _ = r.bits(8); _ = r.bits(8)
        }
    }

    private mutating func spliceTime(_ r: inout BitReader, depth: Int) -> Double? {
        let specified = r.bits(1) == 1
        if specified {
            _ = r.bits(6)
            let pts = r.bits(33)
            fields.append(Field(depth: depth, name: "pts_time", value: Self.pts(pts)))
            return Double(pts) / 90000
        }
        _ = r.bits(7)
        fields.append(Field(depth: depth, name: "time_specified_flag", value: "0 (immediate)"))
        return nil
    }

    private mutating func breakDuration(_ r: inout BitReader, depth: Int) {
        let auto = r.bits(1) == 1
        _ = r.bits(6)
        let d = r.bits(33)
        duration = Double(d) / 90000
        fields.append(Field(depth: depth, name: "break_duration", value: Self.pts(d) + (auto ? " · auto_return" : "")))
    }

    private mutating func descriptor(tag: Int, length: Int, _ r: inout BitReader) {
        func add(_ depth: Int, _ name: String, _ value: String) { fields.append(Field(depth: depth, name: name, value: value)) }
        let names = [0: "avail_descriptor", 1: "DTMF_descriptor", 2: "segmentation_descriptor", 3: "time_descriptor", 4: "audio_descriptor"]
        add(0, names[tag] ?? "descriptor 0x\(String(format: "%02X", tag))", "\(length) bytes")
        guard length >= 4 else { return }
        let ident = r.bits(32)
        add(1, "identifier", Self.fourCC(ident))
        switch tag {
        case 0: add(1, "provider_avail_id", "\(r.bits(32))")
        case 1:
            add(1, "preroll", "\(Double(r.bits(8)) / 10) s")
            let n = Int(r.bits(3)); _ = r.bits(5)
            var chars = ""
            for _ in 0..<n { chars.append(Character(UnicodeScalar(UInt8(r.bits(8))))) }
            add(1, "DTMF", chars)
        case 2:
            let id = r.bits(32)
            add(1, "segmentation_event_id", "\(id) (0x\(String(format: "%08X", id)))")
            if eventID == nil { eventID = id }
            let cancel = r.bits(1) == 1
            _ = r.bits(1); _ = r.bits(6)
            if cancel { add(1, "segmentation_event_cancel_indicator", "1 (cancelled)"); return }
            let program = r.bits(1) == 1, hasDuration = r.bits(1) == 1, notRestricted = r.bits(1) == 1
            if notRestricted { _ = r.bits(5) } else {
                let web = r.bits(1), blackout = r.bits(1), archive = r.bits(1), device = r.bits(2)
                add(1, "delivery restrictions", "web \(web == 1 ? "allowed" : "not allowed") · regional blackout \(blackout == 1 ? "no" : "yes") · archive \(archive == 1 ? "allowed" : "not allowed") · device group \(device)")
            }
            if !program {
                let n = Int(r.bits(8))
                for _ in 0..<n { _ = r.bits(8); _ = r.bits(7); _ = r.bits(33) }
            }
            if hasDuration {
                let d = r.bits(40)
                duration = Double(d) / 90000
                add(1, "segmentation_duration", Self.pts(d))
            }
            let upidType = Int(r.bits(8)), upidLen = Int(r.bits(8))
            var upid: [UInt8] = []
            for _ in 0..<upidLen { upid.append(UInt8(r.bits(8))) }
            add(1, "segmentation_upid", "\(Self.upidNames[upidType] ?? "type \(upidType)"): \(Self.upidText(upidType, upid))")
            let type = Int(r.bits(8))
            segmentationTypes.append(type)
            add(1, "segmentation_type_id", String(format: "0x%02X ", type) + (Self.segmentationTypeNames[type] ?? "unknown"))
            add(1, "segment_num", "\(r.bits(8)) of \(r.bits(8))")
        case 3:
            let tai = r.bits(48), ns = r.bits(32), off = r.bits(16)
            let date = Date(timeIntervalSince1970: Double(tai) - Double(off) + Double(ns) / 1e9)
            add(1, "TAI time", ISO8601DateFormatter().string(from: date) + " (UTC offset \(off) s)")
        case 4:
            let n = Int(r.bits(4)); _ = r.bits(4)
            for _ in 0..<n {
                _ = r.bits(8)
                let lang = Self.fourCC(r.bits(24) << 8).trimmingCharacters(in: .controlCharacters.union(.whitespaces))
                _ = r.bits(3)
                let ch = r.bits(4); _ = r.bits(1)
                add(1, "audio", "\(lang) · \(ch) channels code")
            }
        default: break
        }
    }

    // MARK: Tables and helpers

    static let commandNames: [Int: String] = [
        0x00: "splice_null", 0x04: "splice_schedule", 0x05: "splice_insert", 0x06: "time_signal",
        0x07: "bandwidth_reservation", 0xFF: "private_command",
    ]

    static let segmentationTypeNames: [Int: String] = [
        0x00: "Not Indicated", 0x01: "Content Identification", 0x02: "Call Ad Server",
        0x10: "Program Start", 0x11: "Program End", 0x12: "Program Early Termination", 0x13: "Program Breakaway",
        0x14: "Program Resumption", 0x15: "Program Runover Planned", 0x16: "Program Runover Unplanned",
        0x17: "Program Overlap Start", 0x18: "Program Blackout Override", 0x19: "Program Join",
        0x20: "Chapter Start", 0x21: "Chapter End", 0x22: "Break Start", 0x23: "Break End",
        0x24: "Opening Credit Start", 0x25: "Opening Credit End", 0x26: "Closing Credit Start", 0x27: "Closing Credit End",
        0x30: "Provider Ad Start", 0x31: "Provider Ad End", 0x32: "Distributor Ad Start", 0x33: "Distributor Ad End",
        0x34: "Provider Placement Opportunity Start", 0x35: "Provider Placement Opportunity End",
        0x36: "Distributor Placement Opportunity Start", 0x37: "Distributor Placement Opportunity End",
        0x38: "Provider Overlay Placement Opportunity Start", 0x39: "Provider Overlay Placement Opportunity End",
        0x3A: "Distributor Overlay Placement Opportunity Start", 0x3B: "Distributor Overlay Placement Opportunity End",
        0x3C: "Provider Promo Start", 0x3D: "Provider Promo End", 0x3E: "Distributor Promo Start", 0x3F: "Distributor Promo End",
        0x40: "Unscheduled Event Start", 0x41: "Unscheduled Event End",
        0x42: "Alternate Content Opportunity Start", 0x43: "Alternate Content Opportunity End",
        0x44: "Provider Ad Block Start", 0x45: "Provider Ad Block End", 0x46: "Distributor Ad Block Start", 0x47: "Distributor Ad Block End",
        0x50: "Network Start", 0x51: "Network End",
    ]

    static let upidNames: [Int: String] = [
        0x00: "none", 0x01: "User Defined", 0x02: "ISCI", 0x03: "Ad-ID", 0x04: "UMID", 0x05: "ISAN (deprecated)",
        0x06: "ISAN", 0x07: "TID", 0x08: "AiringID", 0x09: "ADI", 0x0A: "EIDR", 0x0B: "ATSC Content ID",
        0x0C: "MPU", 0x0D: "MID", 0x0E: "ADS Information", 0x0F: "URI", 0x10: "UUID", 0x11: "SCR",
    ]

    static func upidText(_ type: Int, _ b: [UInt8]) -> String {
        if b.isEmpty { return "—" }
        switch type {
        case 0x03, 0x07, 0x09, 0x0E, 0x0F, 0x01, 0x02, 0x11:
            let s = String(decoding: b, as: UTF8.self)
            if s.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value < 0x7F }) { return s }
        case 0x08 where b.count == 8:
            return "0x" + b.map { String(format: "%02X", $0) }.joined()
        case 0x0A where b.count == 12:
            // EIDR: 2-byte sub-prefix then 10 bytes → 10.5240/XXXX-XXXX-XXXX-XXXX-XXXX-C
            let prefix = Int(b[0]) << 8 | Int(b[1])
            let hex = b[2...].map { String(format: "%02X", $0) }.joined()
            let a = Array(hex)
            return "10.\(prefix)/" + stride(from: 0, to: 20, by: 4).map { String(a[$0..<$0 + 4]) }.joined(separator: "-")
        case 0x10 where b.count == 16:
            return StreamKit.hexUUID(b)
        default: break
        }
        return "0x" + b.map { String(format: "%02X", $0) }.joined()
    }

    static func pts(_ ticks: UInt64) -> String {
        String(format: "%llu (%.6f s)", ticks, Double(ticks) / 90000)
    }

    static func gps(_ secs: UInt64) -> String {
        // GPS epoch 1980-01-06, ignoring leap seconds.
        let d = Date(timeIntervalSince1970: 315_964_800 + Double(secs))
        return ISO8601DateFormatter().string(from: d)
    }

    static func fourCC(_ v: UInt64) -> String {
        let bytes = [UInt8((v >> 24) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
        let s = String(decoding: bytes, as: UTF8.self)
        return bytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }) ? "\"\(s)\"" : String(format: "0x%08llX", v)
    }

    /// CRC-32/MPEG-2.
    static func crc32<C: Collection>(_ data: C) -> UInt32 where C.Element == UInt8 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte) << 24
            for _ in 0..<8 { crc = crc & 0x8000_0000 != 0 ? (crc << 1) ^ 0x04C1_1DB7 : crc << 1 }
        }
        return crc
    }

    /// The decoded message as indented text, for a sheet or the terminal.
    var report: String {
        var s = summary + "\n\n"
        for f in fields { s += String(repeating: "    ", count: f.depth) + f.name + ": " + f.value + "\n" }
        return s
    }

    // MARK: Building

    /// A splice_insert (out with a duration, or in) as base64, for templates and "Insert Ad Break".
    static func spliceInsert(eventID: UInt32, out: Bool, duration: Double?, pts: Double? = nil) -> String {
        var w = BitWriter()
        w.put(0xFC, 8); w.put(0, 1); w.put(0, 1); w.put(3, 2)
        let lengthPos = w.bitCount; w.put(0, 12)
        w.put(0, 8); w.put(0, 1); w.put(0, 6); w.put(0, 33); w.put(0, 8); w.put(0xFFF, 12)
        let cmdLenPos = w.bitCount; w.put(0, 12)
        w.put(0x05, 8)
        let cmdStart = w.bitCount
        w.put(UInt64(eventID), 32); w.put(0, 1); w.put(0x7F, 7)
        w.put(out ? 1 : 0, 1); w.put(1, 1); w.put(duration != nil ? 1 : 0, 1); w.put(pts == nil ? 1 : 0, 1); w.put(1, 1); w.put(0x7, 3)
        if let pts { w.put(1, 1); w.put(0x3F, 6); w.put(UInt64(pts * 90000) & 0x1_FFFF_FFFF, 33) }
        if let duration { w.put(1, 1); w.put(0x3F, 6); w.put(UInt64(duration * 90000), 33) }
        w.put(0, 16); w.put(0, 8); w.put(0, 8)
        let cmdLen = (w.bitCount - cmdStart) / 8
        w.put(0, 16)   // no descriptors
        w.set(at: cmdLenPos, UInt64(cmdLen), 12)
        let sectionLength = w.bitCount / 8 - 3 + 4
        w.set(at: lengthPos, UInt64(sectionLength), 12)
        var bytes = w.bytes
        let crc = crc32(bytes)
        bytes += [UInt8(crc >> 24), UInt8((crc >> 16) & 0xFF), UInt8((crc >> 8) & 0xFF), UInt8(crc & 0xFF)]
        return Data(bytes).base64EncodedString()
    }
}

struct BitReader {
    let b: [UInt8]
    var pos = 0   // in bits
    init(_ b: [UInt8]) { self.b = b }
    var byte: Int { (pos + 7) / 8 }
    mutating func seek(byte: Int) { pos = byte * 8 }
    mutating func bits(_ n: Int) -> UInt64 {
        var v: UInt64 = 0
        for _ in 0..<n {
            let i = pos >> 3
            let bit: UInt64 = i < b.count ? UInt64((b[i] >> (7 - UInt8(pos & 7))) & 1) : 0
            v = (v << 1) | bit
            pos += 1
        }
        return v
    }
}

struct BitWriter {
    private(set) var bytes: [UInt8] = []
    private(set) var bitCount = 0
    mutating func put(_ v: UInt64, _ n: Int) {
        for k in stride(from: n - 1, through: 0, by: -1) {
            if bitCount % 8 == 0 { bytes.append(0) }
            if (v >> UInt64(k)) & 1 == 1 { bytes[bitCount / 8] |= 1 << (7 - UInt8(bitCount % 8)) }
            bitCount += 1
        }
    }
    mutating func set(at bit: Int, _ v: UInt64, _ n: Int) {
        for k in 0..<n {
            let p = bit + k
            let on = (v >> UInt64(n - 1 - k)) & 1 == 1
            let mask: UInt8 = 1 << (7 - UInt8(p % 8))
            if on { bytes[p / 8] |= mask } else { bytes[p / 8] &= ~mask }
        }
    }
}
