// A fake server for tests: a URLSession whose requests are answered by a closure
// instead of the network. Each server has its own host names (`base` for the
// API, `issuer` for sign-in), so tests running in parallel don't see each other's.
//
//   let server = StubServer { request in
//       if request.url?.path == "/api/v1/me" { return .json(["ok": true]) }
//       return .status(404)
//   }
//   server.requests          // every request it saw, in order
//
// TestAPI is the smallest API client: what each app's own client does with a
// TokenProvider (send the token, refresh once on a 401, then give up).

import Foundation
@testable import AutheliaKit

struct StubResponse: Sendable {
    var status: Int
    var headers: [String: String] = [:]
    var body: Data = Data()

    static func json(_ value: Any, status: Int = 200) -> StubResponse {
        StubResponse(status: status, headers: ["Content-Type": "application/json"],
                     body: try! JSONSerialization.data(withJSONObject: value))
    }

    static func status(_ status: Int, error: String? = nil) -> StubResponse {
        error.map { json(["error": $0], status: status) } ?? StubResponse(status: status)
    }
}

final class StubServer: @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var servers: [String: StubServer] = [:]

    let id = UUID().uuidString.lowercased()
    var base: URL { URL(string: "https://api-\(id).test")! }
    var issuer: URL { URL(string: "https://auth-\(id).test")! }
    private let lock = NSLock()
    private var handler: @Sendable (URLRequest) -> StubResponse
    private var seen: [URLRequest] = []
    let session: URLSession

    init(_ handler: @escaping @Sendable (URLRequest) -> StubResponse) {
        self.handler = handler
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        session = URLSession(configuration: config)
        Self.lock.withLock { Self.servers[id] = self }
    }

    var requests: [URLRequest] { lock.withLock { seen } }

    /// Requests to one path (e.g. "/api/v1/me"), in order.
    func requests(to path: String) -> [URLRequest] { requests.filter { $0.url?.path == path } }

    static func find(_ request: URLRequest) -> StubServer? {
        guard let host = request.url?.host, let dash = host.firstIndex(of: "-"), host.hasSuffix(".test") else { return nil }
        let id = String(host[host.index(after: dash)...].dropLast(".test".count))
        return lock.withLock { servers[id] }
    }

    func answer(_ request: URLRequest) -> StubResponse {
        lock.withLock { seen.append(request) }
        return handler(request)
    }

    /// Authelia's discovery and token endpoints (tokens access-1/refresh-1, then -2, …), and
    /// `api` for anything else (404 when it answers nil). `refusing`: every grant is invalid_grant.
    static func authelia(refusing: Bool = false,
                         api: @escaping @Sendable (URLRequest) -> StubResponse? = { _ in nil }) -> StubServer {
        let counter = Counter()
        return StubServer { request in
            let path = request.url?.path ?? ""
            if path == "/.well-known/openid-configuration" {
                let issuer = "https://\(request.url!.host!)"
                return .json(["issuer": issuer, "authorization_endpoint": "\(issuer)/api/oidc/authorization",
                              "token_endpoint": "\(issuer)/api/oidc/token"])
            }
            if path == "/api/oidc/token" {
                if refusing { return .json(["error": "invalid_grant", "error_description": "Token revoked"], status: 400) }
                let n = counter.next()
                return .json(["access_token": "access-\(n)", "refresh_token": "refresh-\(n)", "expires_in": 3600,
                              "token_type": "Bearer"])
            }
            return api(request) ?? .status(404)
        }
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func next() -> Int { lock.withLock { n += 1; return n } }
}

final class StubProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var request = request
        // URLProtocol sees the body as a stream; tests want it as data.
        if request.httpBody == nil, let stream = request.httpBodyStream {
            stream.open()
            var data = Data()
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 4096)
            while stream.hasBytesAvailable {
                let n = stream.read(buffer, maxLength: 4096)
                if n <= 0 { break }
                data.append(buffer, count: n)
            }
            buffer.deallocate()
            stream.close()
            request.httpBody = data
        }
        guard let server = StubServer.find(request) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let stub = server.answer(request)
        let response = HTTPURLResponse(url: request.url!, statusCode: stub.status, httpVersion: "HTTP/1.1",
                                       headerFields: stub.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !stub.body.isEmpty { client?.urlProtocol(self, didLoad: stub.body) }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

extension URLRequest {
    var bearer: String? {
        value(forHTTPHeaderField: "Authorization").map { String($0.dropFirst("Bearer ".count)) }
    }

    /// The form fields of an x-www-form-urlencoded body (the token endpoint).
    var form: [String: String] {
        guard let body = httpBody, let text = String(data: body, encoding: .utf8) else { return [:] }
        var out: [String: String] = [:]
        for pair in text.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1).map { String($0).removingPercentEncoding ?? String($0) }
            if kv.count == 2 { out[kv[0]] = kv[1] }
        }
        return out
    }
}

/// An API client cut down to how the apps use TokenProvider. `tokens: nil` sends no token.
struct TestAPI {
    enum Failure: Error, Equatable { case signedOut, status(Int) }

    let base: URL
    let tokens: (any TokenProvider)?
    let session: URLSession

    func get<T: Decodable>(_ path: String, as type: T.Type) async throws -> T {
        let token = try await tokens?.accessToken()
        if tokens != nil && token == nil { throw Failure.signedOut }
        do {
            return try await send(path, token: token)
        } catch Failure.status(401) where tokens != nil && token != nil {
            guard let fresh = try await tokens?.refresh(after: token!) else { throw Failure.signedOut }
            do {
                return try await send(path, token: fresh)
            } catch Failure.status(401) {
                throw Failure.signedOut
            }
        }
    }

    private func send<T: Decodable>(_ path: String, token: String?) async throws -> T {
        var r = URLRequest(url: base.appendingPathComponent("api/v1" + path))
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token { r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let (data, response) = try await session.data(for: r)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw Failure.status(status) }
        return try JSONDecoder().decode(T.self, from: data)
    }
}
