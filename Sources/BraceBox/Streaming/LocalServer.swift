import Foundation
import Network

/// A loopback HTTP server for previewing local HLS: AVFoundation plays HLS only over HTTP(S), so
/// a playlist on disk, its segments, keys and subtitles are served from 127.0.0.1. It serves one
/// folder (nothing outside it), answers Range requests, and can serve a playlist from memory (the
/// text as edited) in place of the file.
final class LocalServer: @unchecked Sendable {
    static let shared = LocalServer()

    private var listener: NWListener?
    private(set) var port: UInt16 = 0
    private let queue = DispatchQueue(label: "BraceBox.LocalServer")
    private let lock = NSLock()
    private var root: URL?
    private var overrides: [String: Data] = [:]      // path under root → body

    /// The http://127.0.0.1 URL that serves `file` (inside `root`), with `text` served in its place
    /// if given. Starts the server if needed; nil if it can't listen.
    func url(for file: URL, root: URL, text: String? = nil) -> URL? {
        let rootPath = root.standardizedFileURL.path
        let filePath = file.standardizedFileURL.path
        guard filePath.hasPrefix(rootPath + "/") else { return nil }
        lock.lock()
        if self.root?.standardizedFileURL.path != rootPath { overrides = [:] }
        self.root = root.standardizedFileURL
        let rel = String(filePath.dropFirst(rootPath.count + 1))
        if let text { overrides[rel] = Data(text.utf8) } else { overrides[rel] = nil }
        lock.unlock()
        guard start() else { return nil }
        let escaped = rel.split(separator: "/").map { $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0) }.joined(separator: "/")
        // A token in the path keeps AVFoundation from reusing what it cached for an earlier edit.
        return URL(string: "http://127.0.0.1:\(port)/\(escaped)" + (text != nil ? "?v=\(UUID().uuidString.prefix(8))" : ""))
    }

    /// The served URL of another file under the same root (a variant the ladder plays).
    func served(_ file: URL) -> URL? {
        lock.lock(); let r = root; lock.unlock()
        guard let r, listener != nil else { return nil }
        return url(for: file, root: r)
    }

    /// The file a served URL stands for (to match the player's access log to the document).
    func file(forServed s: String) -> URL? {
        lock.lock(); let r = root; lock.unlock()
        guard let r, port != 0, let u = URL(string: s), u.host == "127.0.0.1", u.port == Int(port) else { return nil }
        let rel = u.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return r.appendingPathComponent(rel.removingPercentEncoding ?? rel)
    }

    private func start() -> Bool {
        if listener != nil, port != 0 { return true }
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        params.allowLocalEndpointReuse = true
        guard let l = try? NWListener(using: params) else { return false }
        let ready = DispatchSemaphore(value: 0)
        l.stateUpdateHandler = { state in
            switch state {
            case .ready, .failed, .cancelled: ready.signal()
            default: break
            }
        }
        l.newConnectionHandler = { [weak self] c in self?.serve(c) }
        l.start(queue: queue)
        _ = ready.wait(timeout: .now() + 2)
        guard let p = l.port?.rawValue, p != 0 else { l.cancel(); return false }
        listener = l
        port = p
        return true
    }

    private func serve(_ c: NWConnection) {
        c.start(queue: queue)
        receive(c, buffer: Data())
    }

    private func receive(_ c: NWConnection, buffer: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, done, error in
            guard let self else { c.cancel(); return }
            var buf = buffer
            if let data { buf.append(data) }
            if let end = buf.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: buf[..<end.lowerBound], as: UTF8.self)
                let rest = Data(buf[end.upperBound...])
                self.respond(c, head) { keep in
                    if keep { self.receive(c, buffer: rest) } else { c.cancel() }
                }
            } else if done || error != nil || buf.count > 64 * 1024 {
                c.cancel()
            } else {
                self.receive(c, buffer: buf)
            }
        }
    }

    private func respond(_ c: NWConnection, _ head: String, then: @escaping (Bool) -> Void) {
        let lines = head.components(separatedBy: "\r\n")
        let parts = lines.first?.split(separator: " ") ?? []
        var headers: [String: String] = [:]
        for l in lines.dropFirst() { if let i = l.firstIndex(of: ":") { headers[l[..<i].lowercased()] = l[l.index(after: i)...].trimmingCharacters(in: .whitespaces) } }
        let keepAlive = headers["connection"]?.lowercased() != "close"
        guard parts.count >= 2, parts[0] == "GET" || parts[0] == "HEAD" else { send(c, 405, [:], Data(), head: false, keep: false, then); return }
        let isHead = parts[0] == "HEAD"
        let rawPath = String(parts[1]).split(separator: "?", maxSplits: 1).first.map(String.init) ?? "/"
        let rel = (rawPath.removingPercentEncoding ?? rawPath).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        lock.lock(); let root = self.root; let override = overrides[rel]; lock.unlock()
        guard let root else { send(c, 404, [:], Data(), head: isHead, keep: keepAlive, then); return }
        let file = root.appendingPathComponent(rel).standardizedFileURL
        guard file.path.hasPrefix(root.path + "/") || file.path == root.path else { send(c, 403, [:], Data(), head: isHead, keep: keepAlive, then); return }
        guard let body = override ?? (try? Data(contentsOf: file, options: .mappedIfSafe)) else { send(c, 404, [:], Data(), head: isHead, keep: keepAlive, then); return }
        var h = ["Content-Type": Self.type(file.pathExtension), "Accept-Ranges": "bytes", "Cache-Control": "no-cache", "Access-Control-Allow-Origin": "*"]
        if let range = headers["range"], range.hasPrefix("bytes="), let r = Self.range(String(range.dropFirst(6)), count: body.count) {
            h["Content-Range"] = "bytes \(r.lowerBound)-\(r.upperBound - 1)/\(body.count)"
            send(c, 206, h, body.subdata(in: r), head: isHead, keep: keepAlive, then)
        } else {
            send(c, 200, h, body, head: isHead, keep: keepAlive, then)
        }
    }

    private func send(_ c: NWConnection, _ status: Int, _ headers: [String: String], _ body: Data, head: Bool, keep: Bool, _ then: @escaping (Bool) -> Void) {
        let text = [200: "OK", 206: "Partial Content", 403: "Forbidden", 404: "Not Found", 405: "Method Not Allowed", 416: "Range Not Satisfiable"][status] ?? "Error"
        var h = headers
        h["Content-Length"] = "\(body.count)"
        h["Connection"] = keep ? "keep-alive" : "close"
        let headText = "HTTP/1.1 \(status) \(text)\r\n" + h.map { "\($0.key): \($0.value)\r\n" }.joined() + "\r\n"
        var out = Data(headText.utf8)
        if !head { out.append(body) }
        c.send(content: out, completion: .contentProcessed { _ in then(keep) })
    }

    static func range(_ spec: String, count: Int) -> Range<Int>? {
        let p = spec.split(separator: "-", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        guard p.count == 2, count > 0 else { return nil }
        if p[0].isEmpty, let n = Int(p[1]) { return max(0, count - n)..<count }
        guard let a = Int(p[0]), a < count else { return nil }
        let b = Int(p[1]).map { min($0, count - 1) } ?? count - 1
        return b >= a ? a..<(b + 1) : nil
    }

    static func type(_ ext: String) -> String {
        switch ext.lowercased() {
        case "m3u8", "m3u": return "application/vnd.apple.mpegurl"
        case "ts": return "video/mp2t"
        case "aac": return "audio/aac"
        case "ac3": return "audio/ac3"
        case "ec3": return "audio/eac3"
        case "mp3": return "audio/mpeg"
        case "vtt", "webvtt": return "text/vtt"
        case "mp4", "m4s", "m4v", "cmfv", "cmfa": return "video/mp4"
        case "m4a": return "audio/mp4"
        case "jpg", "jpeg": return "image/jpeg"
        case "png": return "image/png"
        case "key", "bin": return "application/octet-stream"
        default: return "application/octet-stream"
        }
    }
}
