import AppKit

/// How a fetched document came back: status, headers, timing. The inspector shows it, because
/// half of streaming debugging is the CDN's answer rather than the file itself.
struct RemoteInfo {
    var requestURL: URL
    var finalURL: URL
    var status: Int
    var headers: [(String, String)]
    var milliseconds: Double
    var bytes: Int
    var fetchedAt: Date

    func header(_ name: String) -> String? { headers.first { $0.0.caseInsensitiveCompare(name) == .orderedSame }?.1 }
    var redirected: Bool { requestURL != finalURL }
    var statusText: String { "\(status) " + HTTPURLResponse.localizedString(forStatusCode: status).capitalized }
}

/// Fetching manifests, playlists, subtitles and ad tags. Only ever on the user's request (Open
/// URL, ⌘-click on a link, Reload, Follow Live, Follow Wrapper Chain).
enum Remote {
    static let maxBytes = 64 << 20
    static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 20
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.httpAdditionalHeaders = ["User-Agent": "BraceBox/\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev") (macOS; streaming inspector)"]
        return URLSession(configuration: c)
    }()

    struct Failure: LocalizedError {
        var message: String
        var info: RemoteInfo?
        var errorDescription: String? { message }
    }

    static func fetch(_ url: URL, range: Range<Int>? = nil) async throws -> (Data, RemoteInfo) {
        if url.isFileURL {
            var d: Data
            if let range {
                let h = try FileHandle(forReadingFrom: url)
                defer { try? h.close() }
                try h.seek(toOffset: UInt64(range.lowerBound))
                d = try h.read(upToCount: range.count) ?? Data()
            } else {
                d = try Data(contentsOf: url)
            }
            return (d, RemoteInfo(requestURL: url, finalURL: url, status: 200, headers: [], milliseconds: 0, bytes: d.count, fetchedAt: Date()))
        }
        let t0 = CFAbsoluteTimeGetCurrent()
        var req = URLRequest(url: url)
        req.setValue("*/*", forHTTPHeaderField: "Accept")
        if let range { req.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range") }
        let (data, resp) = try await session.data(for: req)
        let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        let http = resp as? HTTPURLResponse
        let headers = (http?.allHeaderFields ?? [:]).map { ("\($0.key)", "\($0.value)") }.sorted { $0.0.lowercased() < $1.0.lowercased() }
        let info = RemoteInfo(requestURL: url, finalURL: resp.url ?? url, status: http?.statusCode ?? 200, headers: headers,
                              milliseconds: ms, bytes: data.count, fetchedAt: Date())
        if data.count > maxBytes { throw Failure(message: "The response is \(ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file)), too big to open.", info: info) }
        if let http, http.statusCode >= 400 {
            let body = String(decoding: data.prefix(400), as: UTF8.self)
            throw Failure(message: "\(info.statusText) from \(url.host ?? url.absoluteString)" + (body.isEmpty ? "" : "\n\n" + body), info: info)
        }
        return (data, info)
    }

    /// Whether bytes look like text (no NULs in the first few KB, mostly valid UTF-8).
    static func isText(_ d: Data) -> Bool {
        let head = d.prefix(4096)
        if head.contains(0) { return false }
        return String(data: head, encoding: .utf8) != nil || String(decoding: head, as: UTF8.self).unicodeScalars.filter { $0 == "\u{FFFD}" }.count < 4
    }

    /// A short hex dump, for binary responses (keys, init segments).
    static func hexDump(_ d: Data, limit: Int = 256) -> String {
        var out = ""
        let b = [UInt8](d.prefix(limit))
        for row in stride(from: 0, to: b.count, by: 16) {
            let chunk = b[row..<min(row + 16, b.count)]
            out += String(format: "%06x  ", row) + chunk.map { String(format: "%02x", $0) }.joined(separator: " ")
            out += String(repeating: "   ", count: 16 - chunk.count) + "  " + String(chunk.map { $0 >= 0x20 && $0 < 0x7F ? Character(UnicodeScalar($0)) : "." }) + "\n"
        }
        if d.count > limit { out += "… \(d.count - limit) more bytes\n" }
        return out
    }
}
