// A small HTTP/1.1 file server on 127.0.0.1 for DownloadKit's tests, answering as a static file
// server does: `Range` (one range) and `If-Range` with 206 and `Content-Range`, a strong `ETag`,
// `Last-Modified`, `Accept-Ranges: bytes`, and 416 past the end. It can also misbehave on
// purpose: cut the connection part-way through a body, send slowly, refuse a URL without the
// right ticket, or answer an error first. URLSession talks to it for real, so resume data is
// URLSession's own.

import Foundation
import Network

final class TestServer: @unchecked Sendable {
    struct Seen: Sendable {
        var path: String
        var query: [String: String]
        var range: String?
        var ifRange: String?
    }

    private let lock = NSLock()
    private var files: [String: Data] = [:]
    private var seen: [Seen] = []
    /// Per path, for the next requests in turn: cut the connection after this many body bytes.
    private var drops: [String: [Int]] = [:]
    /// Per path: cut every request that doesn't ask for a range after this many body bytes, so
    /// only a resumed download (a Range request from resume data) gets the whole file. Some OS
    /// versions retry a dropped GET from the start by themselves before reporting the error.
    private var dropsUnranged: [String: Int] = [:]
    /// Per path, for the next requests in turn: answer this status with a small JSON body.
    private var errors: [String: [Int]] = [:]
    /// Per path: the `ticket` query value the path needs (403 otherwise).
    private var tickets: [String: String] = [:]
    /// Paths answered without ETag or Last-Modified, so URLSession can't resume them.
    private var unvalidated: Set<String> = []
    /// Send bodies in pieces of this size, with this pause between them.
    private var pacing: (bytes: Int, pause: TimeInterval)?
    /// Paths that ignore `Range` and always answer 200 with the whole file. `honest`: they also
    /// leave out `Accept-Ranges` (as a server that can't do ranges should); otherwise they claim
    /// `Accept-Ranges: bytes` and still ignore it.
    private var rangeless: [String: Bool] = [:]
    /// Paths answered without `Content-Length`, the body ending when the connection closes.
    private var unsized: Set<String> = []
    /// Per path: claim this Content-Length (and send only that many bytes), whatever the file's size.
    private var claimedLength: [String: Int] = [:]
    /// Content-Type by path (default application/octet-stream).
    private var types: [String: String] = [:]
    private var currentETag = "\"v1-5f3a\""

    var etag: String { lock.withLock { currentETag } }
    let lastModified = "Sun, 13 Dec 2026 12:29:15 GMT"

    private let listener: NWListener
    private let queue = DispatchQueue(label: "DownloadKit TestServer")

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    var port: UInt16 { listener.port?.rawValue ?? 0 }

    func url(_ path: String) -> URL { URL(string: "http://127.0.0.1:\(port)\(path)")! }

    func start() async throws {
        let once = Once()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: if once.take() { continuation.resume() }
                case .failed(let error): if once.take() { continuation.resume(throwing: error) }
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
            listener.start(queue: queue)
        }
    }

    func stop() { listener.cancel() }

    // MARK: Setting it up

    func serve(_ path: String, _ data: Data) { lock.withLock { files[path] = data } }
    func dropNext(_ path: String, after bytes: Int) { lock.withLock { drops[path, default: []].append(bytes) } }
    func dropUnranged(_ path: String, after bytes: Int) { lock.withLock { dropsUnranged[path] = bytes } }
    func withoutValidators(_ path: String) { lock.withLock { _ = unvalidated.insert(path) } }
    func failNext(_ path: String, status: Int) { lock.withLock { errors[path, default: []].append(status) } }
    func requireTicket(_ path: String, _ ticket: String) { lock.withLock { tickets[path] = ticket } }
    func pace(bytes: Int, pause: TimeInterval) { lock.withLock { pacing = (bytes, pause) } }
    func noPacing() { lock.withLock { pacing = nil } }
    func ignoreRanges(_ path: String, honest: Bool) { lock.withLock { rangeless[path] = honest } }
    func withoutLength(_ path: String) { lock.withLock { _ = unsized.insert(path) } }
    func claimLength(_ path: String, _ bytes: Int) { lock.withLock { claimedLength[path] = bytes } }
    func contentType(_ path: String, _ type: String) { lock.withLock { types[path] = type } }
    /// Replaces a file with a new version: a new ETag, as a static server gives a changed file.
    func replace(_ path: String, _ data: Data, etag: String) { lock.withLock { files[path] = data; currentETag = etag } }

    var requests: [Seen] { lock.withLock { seen } }
    func requests(for path: String) -> [Seen] { requests.filter { $0.path == path } }

    // MARK: Answering

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(connection, buffer: Data())
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, complete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: buffer[..<end.lowerBound], as: UTF8.self)
                self.answer(head, on: connection)
            } else if complete || error != nil {
                connection.cancel()
            } else {
                self.receive(connection, buffer: buffer)
            }
        }
    }

    private func answer(_ head: String, on connection: NWConnection) {
        let lines = head.components(separatedBy: "\r\n")
        let parts = lines.first?.split(separator: " ") ?? []
        guard parts.count >= 2 else { return connection.cancel() }
        let target = URLComponents(string: String(parts[1]))
        let path = target?.path ?? "/"
        var query: [String: String] = [:]
        for item in target?.queryItems ?? [] { query[item.name] = item.value ?? "" }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let seenNow = Seen(path: path, query: query, range: headers["range"], ifRange: headers["if-range"])
        let (file, drop, error, ticket, pacing, validated) = lock.withLock {
            () -> (Data?, Int?, Int?, String?, (bytes: Int, pause: TimeInterval)?, Bool) in
            seen.append(seenNow)
            let drop = drops[path]?.isEmpty == false ? drops[path]!.removeFirst() : headers["range"] == nil ? dropsUnranged[path] : nil
            let error = errors[path]?.isEmpty == false ? errors[path]!.removeFirst() : nil
            return (files[path], drop, error, tickets[path], self.pacing, !unvalidated.contains(path))
        }
        let (etag, honestRangeless, unsizedBody, claimed) = lock.withLock { (currentETag, rangeless[path], unsized.contains(path), claimedLength[path]) }
        let type = lock.withLock { types[path] ?? "application/octet-stream" }
        if let ticket, query["ticket"] != ticket { return send(status: 403, json: #"{"error":"This link has expired."}"#, on: connection) }
        if let error { return send(status: error, json: #"{"error":"Something went wrong."}"#, on: connection) }
        guard let file else { return send(status: 404, json: #"{"error":"Not found"}"#, on: connection) }

        var status = 200
        var start = 0
        var end = file.count - 1
        let ifRange = headers["if-range"]
        let fresh = ifRange == nil || ifRange == etag || ifRange == lastModified
        if fresh, honestRangeless == nil, let range = headers["range"], let match = range.firstMatch(of: /^bytes=(\d*)-(\d*)$/) {
            if let first = Int(match.1) {
                start = first
                if let last = Int(match.2) { end = min(last, file.count - 1) }
            } else if let suffix = Int(match.2) {
                start = max(0, file.count - suffix)
            }
            if start >= file.count {
                return send(raw: "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(file.count)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                            body: Data(), on: connection)
            }
            status = 206
        }
        var response = "HTTP/1.1 \(status) \(status == 206 ? "Partial Content" : "OK")\r\n"
        response += "Content-Type: \(type)\r\n"
        response += honestRangeless == true ? "Accept-Ranges: none\r\n" : "Accept-Ranges: bytes\r\n"
        if validated { response += "ETag: \(etag)\r\nLast-Modified: \(lastModified)\r\n" }
        if let claimed {
            response += "Content-Length: \(claimed)\r\n"
        } else if !unsizedBody {
            response += "Content-Length: \(end - start + 1)\r\n"
        }
        if status == 206 { response += "Content-Range: bytes \(start)-\(end)/\(file.count)\r\n" }
        response += "Connection: close\r\n\r\n"
        var body = file.subdata(in: start..<(end + 1))
        if let drop { body = body.prefix(drop) }
        if let claimed { body = body.prefix(claimed) }
        send(raw: response, body: body, on: connection, pacing: pacing, cut: drop != nil)
    }

    private func send(status: Int, json: String, on connection: NWConnection) {
        let body = Data(json.utf8)
        send(raw: "HTTP/1.1 \(status) Error\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n",
             body: body, on: connection)
    }

    /// Sends the head and body (in paced pieces if asked), then closes. `cut`: the body is short
    /// of its Content-Length, so the client sees the connection drop.
    private func send(raw head: String, body: Data, on connection: NWConnection,
                      pacing: (bytes: Int, pause: TimeInterval)? = nil, cut: Bool = false) {
        connection.send(content: Data(head.utf8), completion: .contentProcessed { _ in })
        sendBody(body, from: 0, on: connection, pacing: pacing, cut: cut)
    }

    private func sendBody(_ body: Data, from offset: Int, on connection: NWConnection,
                          pacing: (bytes: Int, pause: TimeInterval)?, cut: Bool) {
        guard offset < body.count else {
            // Give the client a moment to take in what came before the connection goes.
            queue.asyncAfter(deadline: .now() + (cut ? 0.3 : 0.05)) { connection.cancel() }
            return
        }
        let size = pacing?.bytes ?? body.count
        let piece = body.subdata(in: offset..<min(body.count, offset + size))
        connection.send(content: piece, completion: .contentProcessed { [weak self] error in
            guard let self, error == nil else { return connection.cancel() }
            if let pacing {
                self.queue.asyncAfter(deadline: .now() + pacing.pause) {
                    self.sendBody(body, from: offset + piece.count, on: connection, pacing: pacing, cut: cut)
                }
            } else {
                self.sendBody(body, from: offset + piece.count, on: connection, pacing: nil, cut: cut)
            }
        })
    }
}

/// True the first time only.
final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func take() -> Bool { lock.withLock { defer { done = true }; return !done } }
}
