import Foundation
import CoreGraphics
import CoreMedia
import ImageIO
import VideoToolbox

/// One thumbnail: a time on the presentation timeline and where its picture is (a keyframe in an
/// I-frame playlist's byte range, the first keyframe of a segment, or a tile of an image sprite).
struct ThumbItem {
    var time: Double
    var duration: Double
    var url: URL
    var range: Range<Int>?
    var initURL: URL?
    var initRange: Range<Int>?
    var tile: (col: Int, row: Int, cols: Int, rows: Int)?
    var line: Int?                  // in the document, when the item is one of its own segments
}

struct ThumbSource {
    enum Kind: String { case iframes = "I-frame playlist", tiles = "Image tiles", segments = "Segment keyframes" }
    var kind: Kind
    var label: String
    var items: [ThumbItem]
    var declared: (width: Int, height: Int)?      // RESOLUTION / width×height the manifest gives
    var bandwidth: Double?
    var note: String?
}

/// Where a document's thumbnails come from, worked out from its text.
enum ThumbnailSources {

    /// An HLS master's I-frame playlist (the lowest), else its image playlist; a media playlist's
    /// own segments (or I-frames, if it's an I-frame playlist).
    static func hls(_ text: String, base: URL?) async throws -> ThumbSource? {
        let L = text.components(separatedBy: .newlines)
        var iframes: [(uri: String, bw: Double, res: String?)] = []
        var images: [(uri: String, bw: Double, res: String?)] = []
        for l in L {
            let s = l.trimmingCharacters(in: .whitespaces)
            for (tag, list) in [("#EXT-X-I-FRAME-STREAM-INF:", 0), ("#EXT-X-IMAGE-STREAM-INF:", 1)] where s.hasPrefix(tag) {
                let d = Dictionary(HLSAnalyzer.attributes(String(s.dropFirst(tag.count)), base: 0).map { ($0.name, $0.value) }, uniquingKeysWith: { a, _ in a })
                guard let u = d["URI"] else { continue }
                let e = (u, Double(d["BANDWIDTH"] ?? "") ?? 0, d["RESOLUTION"])
                if list == 0 { iframes.append(e) } else { images.append(e) }
            }
        }
        if let pick = iframes.min(by: { $0.bw < $1.bw }) ?? nil, let u = StreamKit.resolve(pick.uri, base: base) {
            let (d, _) = try await Remote.fetch(u)
            var src = media(String(decoding: d, as: UTF8.self), base: u, own: false)
            src.kind = .iframes
            src.label = "I-frame playlist · " + u.lastPathComponent
            src.declared = pick.res.flatMap(size)
            src.bandwidth = pick.bw
            return src
        }
        if let pick = images.min(by: { $0.bw < $1.bw }), let u = StreamKit.resolve(pick.uri, base: base) {
            let (d, _) = try await Remote.fetch(u)
            var src = media(String(decoding: d, as: UTF8.self), base: u, own: false)
            src.label = "Image playlist · " + u.lastPathComponent
            src.bandwidth = pick.bw
            return src
        }
        if text.contains("#EXT-X-STREAM-INF") {
            // No I-frames or images: the lowest video variant's segments.
            var variants: [(uri: String, bw: Double)] = []
            for (i, l) in L.enumerated() where l.hasPrefix("#EXT-X-STREAM-INF:") {
                let d = Dictionary(HLSAnalyzer.attributes(String(l.dropFirst(18)), base: 0).map { ($0.name, $0.value) }, uniquingKeysWith: { a, _ in a })
                let codecs = d["CODECS"] ?? ""
                guard d["RESOLUTION"] != nil || codecs.contains("avc") || codecs.contains("hvc") || codecs.contains("hev") else { continue }
                if let uri = L.dropFirst(i + 1).first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty && !$0.hasPrefix("#") }) {
                    variants.append((uri.trimmingCharacters(in: .whitespaces), Double(d["BANDWIDTH"] ?? "") ?? 0))
                }
            }
            guard let v = variants.min(by: { $0.bw < $1.bw }), let u = StreamKit.resolve(v.uri, base: base) else { return nil }
            let (d, _) = try await Remote.fetch(u)
            var src = media(String(decoding: d, as: UTF8.self), base: u, own: false)
            src.label = "Segment keyframes · " + u.lastPathComponent
            src.note = "No I-frame playlist (#EXT-X-I-FRAME-STREAM-INF): players have no thumbnails to scrub with or fast-forward on. These are the first keyframe of each segment of the lowest variant."
            return src
        }
        return media(text, base: base, own: true)
    }

    /// The segments of a media playlist (I-frame, image or ordinary) as thumbnail items.
    static func media(_ text: String, base: URL?, own: Bool) -> ThumbSource {
        var items: [ThumbItem] = []
        var t = 0.0
        var dur: Double?
        var range: (Int, Int?)?
        var nextOffset: [String: Int] = [:]
        var mapURL: URL?, mapRange: Range<Int>?
        var tiles: (w: Int, h: Int, cols: Int, rows: Int, d: Double)?
        var iframesOnly = false, imagesOnly = false
        for (i, raw) in text.components(separatedBy: .newlines).enumerated() {
            let s = raw.trimmingCharacters(in: .whitespaces)
            if s.hasPrefix("#EXTINF:") { dur = Double(s.dropFirst(8).prefix { $0 != "," }) }
            else if s.hasPrefix("#EXT-X-BYTERANGE:") {
                let p = s.dropFirst(17).split(separator: "@")
                if let n = Int(p.first ?? "") { range = (n, p.count > 1 ? Int(p[1]) : nil) }
            } else if s.hasPrefix("#EXT-X-MAP:") {
                let d = Dictionary(HLSAnalyzer.attributes(String(s.dropFirst(11)), base: 0).map { ($0.name, $0.value) }, uniquingKeysWith: { a, _ in a })
                mapURL = d["URI"].flatMap { StreamKit.resolve($0, base: base) }
                mapRange = d["BYTERANGE"].flatMap { r -> Range<Int>? in
                    let p = r.split(separator: "@"); guard let n = Int(p.first ?? "") else { return nil }
                    let o = p.count > 1 ? Int(p[1]) ?? 0 : 0
                    return o..<(o + n)
                }
            } else if s.hasPrefix("#EXT-X-TILES:") {
                let d = Dictionary(HLSAnalyzer.attributes(String(s.dropFirst(13)), base: 0).map { ($0.name, $0.value) }, uniquingKeysWith: { a, _ in a })
                let res = d["RESOLUTION"].flatMap(size), lay = d["LAYOUT"].flatMap(size)
                if let lay { tiles = (res?.width ?? 0, res?.height ?? 0, lay.width, lay.height, Double(d["DURATION"] ?? "") ?? 0) }
            } else if s == "#EXT-X-I-FRAMES-ONLY" { iframesOnly = true }
            else if s == "#EXT-X-IMAGES-ONLY" { imagesOnly = true }
            else if !s.isEmpty, !s.hasPrefix("#"), let u = StreamKit.resolve(s, base: base) {
                let d = dur ?? 0
                var r: Range<Int>?
                if let (n, o) = range { let off = o ?? nextOffset[s] ?? 0; r = off..<(off + n); nextOffset[s] = off + n }
                if let tl = tiles, imagesOnly {
                    let per = tl.d > 0 ? tl.d : d / Double(max(1, tl.cols * tl.rows))
                    for k in 0..<(tl.cols * tl.rows) where Double(k) * per < d - 0.001 {
                        items.append(ThumbItem(time: t + Double(k) * per, duration: per, url: u, range: r, tile: (k % tl.cols, k / tl.cols, tl.cols, tl.rows), line: own ? i : nil))
                    }
                } else {
                    items.append(ThumbItem(time: t, duration: d, url: u, range: r, initURL: mapURL, initRange: mapRange, line: own ? i : nil))
                }
                t += d
                dur = nil; range = nil
            }
        }
        let kind: ThumbSource.Kind = imagesOnly ? .tiles : iframesOnly ? .iframes : .segments
        var src = ThumbSource(kind: kind, label: kind.rawValue, items: items)
        if let tl = tiles, tl.w > 0 { src.declared = (tl.w, tl.h) }
        if kind == .segments { src.note = "No I-frame playlist here: each thumbnail is the first keyframe of a segment (a whole segment is fetched for each)." }
        return src
    }

    /// A DASH plan's thumbnail AdaptationSet (image tiles), else the lowest video Representation.
    static func dash(_ plan: DASHPlan) -> ThumbSource? {
        var items: [ThumbItem] = []
        var label = ""
        var declared: (Int, Int)?
        var bw: Double?
        for p in plan.periods {
            if let a = p.adaptations.first(where: { $0.contentType == "image" }), let r = a.reps.first(where: { !$0.segments.isEmpty }) {
                let grid = a.tiles ?? (1, 1)
                for s in r.segments {
                    let n = grid.cols * grid.rows
                    let per = s.duration / Double(n)
                    for k in 0..<n { items.append(ThumbItem(time: p.start + s.start + Double(k) * per, duration: per, url: s.url, range: s.range, tile: (k % grid.cols, k / grid.cols, grid.cols, grid.rows))) }
                }
                label = "Image tiles · \(r.id) (\(grid.cols)×\(grid.rows))"
                if r.width > 0 { declared = (r.width / grid.cols, r.height / grid.rows) }
                bw = Double(r.bandwidth)
            } else if let r = p.adaptations.filter({ $0.kind == .video && !$0.protected }).flatMap(\.reps).filter({ !$0.segments.isEmpty && $0.error == nil }).min(by: { $0.bandwidth < $1.bandwidth }) {
                for s in r.segments { items.append(ThumbItem(time: p.start + s.start, duration: s.duration, url: s.url, range: s.range, initURL: r.initURL, initRange: r.initRange)) }
                if label.isEmpty { label = "Segment keyframes · \(r.id)" }
            }
        }
        guard !items.isEmpty else { return nil }
        let tiles = label.hasPrefix("Image")
        var src = ThumbSource(kind: tiles ? .tiles : .segments, label: label, items: items, declared: declared, bandwidth: bw)
        if !tiles { src.note = "No thumbnail AdaptationSet (image/jpeg with thumbnail_tile): each thumbnail is the first keyframe of a segment of the lowest Representation." }
        return src
    }

    static func size(_ s: String) -> (width: Int, height: Int)? {
        let p = s.lowercased().split(separator: "x").compactMap { Int($0) }
        return p.count == 2 ? (p[0], p[1]) : nil
    }
}

/// Decodes the picture of a thumbnail item: a keyframe (H.264 or HEVC, in fMP4 or MPEG-TS) with
/// VideoToolbox, or a tile of a JPEG/PNG sprite.
enum KeyframeDecoder {
    struct Picture { var image: CGImage; var bytes: Int; var keyframe: Bool; var codec: String }

    static func picture(_ item: ThumbItem, initCache: inout [String: [UInt8]]) async -> Result<Picture, ThumbError> {
        let data: [UInt8]
        do {
            let (d, info) = try await Remote.fetch(item.url, range: item.range)
            var b = [UInt8](d)
            if let r = item.range, info.status == 200 || item.url.isFileURL, b.count > r.count, r.upperBound <= b.count { b = Array(b[r]) }
            data = b
        } catch { return .failure(.init("Couldn't fetch \(item.url.lastPathComponent): \(error.localizedDescription)")) }
        if let tile = item.tile { return self.tile(data, tile) }
        var initBytes: [UInt8]?
        if let iu = item.initURL {
            let key = iu.absoluteString + (item.initRange.map { "#\($0)" } ?? "")
            if let c = initCache[key] { initBytes = c }
            else if let (d, _) = try? await Remote.fetch(iu, range: item.initRange) {
                var b = [UInt8](d)
                if let r = item.initRange, b.count > r.count, r.upperBound <= b.count { b = Array(b[r]) }
                initBytes = b; initCache[key] = b
            }
        }
        let bytes = data, ib = initBytes
        return await Task.detached { () -> Result<Picture, ThumbError> in
            if MP4Info.looksLike(bytes) { return fmp4(bytes, initBytes: ib) }
            if TSInfo.looksLike(bytes) || bytes.first == 0x47 { return ts(bytes) }
            return .failure(.init("Not fMP4 or MPEG-TS"))
        }.value
    }

    struct ThumbError: Error { var message: String; init(_ m: String) { message = m } }

    static func tile(_ d: [UInt8], _ t: (col: Int, row: Int, cols: Int, rows: Int)) -> Result<Picture, ThumbError> {
        guard let src = CGImageSourceCreateWithData(Data(d) as CFData, nil), let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return .failure(.init("Not an image")) }
        let w = img.width / max(1, t.cols), h = img.height / max(1, t.rows)
        guard let crop = img.cropping(to: CGRect(x: t.col * w, y: t.row * h, width: w, height: h)) else { return .failure(.init("Tile outside the image")) }
        return .success(Picture(image: crop, bytes: d.count, keyframe: true, codec: "JPEG tile \(img.width)×\(img.height)"))
    }

    static func fmp4(_ seg: [UInt8], initBytes: [UInt8]?) -> Result<Picture, ThumbError> {
        let initInfo = initBytes.map { MP4Info.parse($0) }
        let m = MP4Info.parse(seg, initTracks: initInfo?.tracks ?? [], initTrex: initInfo?.trex ?? [:])
        guard let t = m.tracks.first(where: { $0.kind == .video }) else { return .failure(.init(initBytes == nil ? "No init segment" : "No video track")) }
        guard t.scheme == nil, t.entry != "encv" else { return .failure(.init("Encrypted")) }
        guard let cfg = t.config else { return .failure(.init("No avcC or hvcC to decode with")) }
        let samples = m.fragments.filter { $0.track == t.id }.flatMap { m.samples(of: $0, dataCount: seg.count) }
        guard let s = samples.first(where: \.sync) ?? samples.first else { return .failure(.init("No video samples in range")) }
        var fd: CMFormatDescription?
        let ext = [kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String: [cfg.type: Data(cfg.bytes)]] as CFDictionary
        let st = CMVideoFormatDescriptionCreate(allocator: nil, codecType: cfg.type == "hvcC" ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
                                                width: Int32(max(t.width, 16)), height: Int32(max(t.height, 16)), extensions: ext, formatDescriptionOut: &fd)
        guard st == noErr, let fd else { return .failure(.init("Bad decoder configuration (\(st))")) }
        return decode(Data(seg[s.range]), fd).map { Picture(image: $0, bytes: seg.count, keyframe: s.sync, codec: t.codec ?? cfg.type) }
    }

    static func ts(_ d: [UInt8]) -> Result<Picture, ThumbError> {
        // The video PID: from the PMT if the range has one, else the first PES with a video stream id.
        let info = TSInfo.parse(d)
        var pid = info.streams.values.first(where: { $0.type == 0x1B || $0.type == 0x24 })?.pid
        var hevc = info.streams[pid ?? -1]?.type == 0x24
        if pid == nil {
            var p = 0
            while p + 188 <= d.count {
                if d[p] == 0x47, d[p + 1] & 0x40 != 0 {
                    let afc = (d[p + 3] >> 4) & 3
                    let s = p + 4 + (afc & 2 != 0 ? 1 + Int(d[p + 4]) : 0)
                    if s + 4 <= p + 188, d[s] == 0, d[s + 1] == 0, d[s + 2] == 1, (0xE0...0xEF).contains(d[s + 3]) { pid = Int(d[p + 1] & 0x1F) << 8 | Int(d[p + 2]); break }
                }
                p += 188
            }
        }
        guard let vpid = pid else { return .failure(.init("No video stream")) }
        var params: [UInt8: [UInt8]] = [:]
        for pes in TSPES.collect(d, pid: vpid, packetSize: info.packetSize) {
            let nals = CaptionExtract.annexB(pes.payload)
            if info.streams[vpid] == nil, let n = nals.first(where: { !$0.isEmpty }) {
                // Without a PMT: an HEVC NAL header has forbidden_zero_bit 0 and nuh_layer_id/tid bytes; H.264 AUD is type 9.
                let h = n.first!
                hevc = (h & 0x80) == 0 && [32, 33, 34, 35, 39].contains((h >> 1) & 0x3F) && n.count > 1 && n[n.startIndex + 1] == 1
            }
            var slices: [ArraySlice<UInt8>] = []
            var idr = false
            for n in nals {
                guard let h = n.first else { continue }
                let type = hevc ? (h >> 1) & 0x3F : h & 0x1F
                if hevc {
                    if [32, 33, 34].contains(type) { params[type] = Array(n) }
                    else if type < 32 { slices.append(n); if (16...21).contains(type) { idr = true } }
                } else {
                    if type == 7 || type == 8 { params[type] = Array(n) }
                    else if (1...5).contains(type) { slices.append(n); if type == 5 { idr = true } }
                }
            }
            guard idr, !slices.isEmpty else { continue }
            let sets = hevc ? [params[32], params[33], params[34]] : [params[7], params[8]]
            guard sets.allSatisfy({ $0 != nil }) else { return .failure(.init("Keyframe without its parameter sets (SPS/PPS)")) }
            guard let fd = formatDescription(sets.compactMap { $0 }, hevc: hevc) else { return .failure(.init("Bad SPS/PPS")) }
            var au = Data()
            for s in slices { var n = UInt32(s.count).bigEndian; au.append(Data(bytes: &n, count: 4)); au.append(contentsOf: s) }
            return decode(au, fd).map { Picture(image: $0, bytes: d.count, keyframe: true, codec: hevc ? "HEVC" : "H.264") }
        }
        return .failure(.init("No keyframe (IDR) in range"))
    }

    static func formatDescription(_ sets: [[UInt8]], hevc: Bool) -> CMFormatDescription? {
        let bufs = sets.map { s -> UnsafeMutablePointer<UInt8> in
            let p = UnsafeMutablePointer<UInt8>.allocate(capacity: s.count)
            p.initialize(from: s, count: s.count)
            return p
        }
        defer { bufs.forEach { $0.deallocate() } }
        let ptrs = bufs.map { UnsafePointer($0) }
        let sizes = sets.map(\.count)
        var fd: CMFormatDescription?
        let st = hevc
            ? CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil, parameterSetCount: sets.count, parameterSetPointers: ptrs, parameterSetSizes: sizes, nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &fd)
            : CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: sets.count, parameterSetPointers: ptrs, parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &fd)
        return st == noErr ? fd : nil
    }

    private final class Box: @unchecked Sendable { var image: CGImage?; var status: OSStatus = 0 }

    /// One length-prefixed access unit → an image.
    static func decode(_ data: Data, _ fd: CMFormatDescription) -> Result<CGImage, ThumbError> {
        var block: CMBlockBuffer?
        let n = data.count
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: n, blockAllocator: nil, customBlockSource: nil,
                                                 offsetToData: 0, dataLength: n, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr, let block else { return .failure(.init("Out of memory")) }
        _ = data.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: n) }
        var sample: CMSampleBuffer?
        var size = n
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: fd, sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil,
                                        sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr, let sample else { return .failure(.init("Bad sample")) }
        var session: VTDecompressionSession?
        let attrs = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA] as CFDictionary
        let st = VTDecompressionSessionCreate(allocator: nil, formatDescription: fd, decoderSpecification: nil, imageBufferAttributes: attrs, outputCallback: nil, decompressionSessionOut: &session)
        guard st == noErr, let session else { return .failure(.init("No decoder for this format (\(st))")) }
        defer { VTDecompressionSessionInvalidate(session) }
        let box = Box()
        let ds = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { status, _, image, _, _ in
            box.status = status
            if let image { var cg: CGImage?; VTCreateCGImageFromCVPixelBuffer(image, options: nil, imageOut: &cg); box.image = cg }
        }
        VTDecompressionSessionWaitForAsynchronousFrames(session)
        if let img = box.image { return .success(img) }
        return .failure(.init("Decoding failed (\(ds != noErr ? ds : box.status))"))
    }
}
