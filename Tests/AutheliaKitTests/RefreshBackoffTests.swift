// A refresh the server keeps turning down without saying invalid_grant (like
// Authelia's "server_error" for a dead token on 30 Nov 2026) mustn't be tried
// again on every request: the session waits between tries and signs out after
// three refusals. Not reaching Authelia only waits.

import Foundation
import Testing
@testable import AutheliaKit

@Suite(.serialized) struct RefreshBackoffTests {
    let start = Date(timeIntervalSince1970: 1_800_000_000)

    final class Clock: @unchecked Sendable {
        var now: Date
        init(_ now: Date) { self.now = now }
    }

    func session(answering status: Int, _ body: String, clock: Clock, store: InMemoryTokenStore) -> AuthSession {
        RefusingAuthelia.answer(status, body)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RefusingAuthelia.self]
        let oidc = OIDCClient(config: OIDCConfig(issuer: URL(string: "https://auth.test")!, clientId: "test",
                                                 redirectURI: "test://auth/callback"),
                              session: URLSession(configuration: configuration))
        return AuthSession(oidc: oidc, store: store, now: { clock.now })
    }

    var expired: TokenSet { TokenSet(accessToken: "old", refreshToken: "r0", expiresAt: 0) }

    @Test func aServerErrorWaitsThenSignsOutAfterThree() async throws {
        let store = InMemoryTokenStore(expired)
        let clock = Clock(start)
        let auth = session(answering: 500, #"{"error":"server_error","error_description":"error revoking oauth2 access token session"}"#,
                           clock: clock, store: store)

        await #expect(throws: OIDCError.self) { try await auth.accessToken() }
        #expect(RefusingAuthelia.tokenRequests == 1)
        // Asking again straight away fails without reaching Authelia.
        for _ in 0..<5 { await #expect(throws: OIDCError.self) { try await auth.accessToken() } }
        #expect(RefusingAuthelia.tokenRequests == 1)
        #expect(try store.load() != nil)

        clock.now = start.addingTimeInterval(16)
        await #expect(throws: OIDCError.self) { try await auth.accessToken() }
        #expect(RefusingAuthelia.tokenRequests == 2)
        // The wait doubles: 30 s now.
        clock.now = start.addingTimeInterval(40)
        await #expect(throws: OIDCError.self) { try await auth.accessToken() }
        #expect(RefusingAuthelia.tokenRequests == 2)

        // The third refusal signs out, so the app asks to sign in again.
        clock.now = start.addingTimeInterval(47)
        #expect(try await auth.accessToken() == nil)
        #expect(RefusingAuthelia.tokenRequests == 3)
        #expect(try store.load() == nil)
        #expect(try await auth.isSignedIn == false)
    }

    @Test func notReachingAutheliaOnlyWaits() async throws {
        let store = InMemoryTokenStore(expired)
        let clock = Clock(start)
        let auth = session(answering: 502, "bad gateway", clock: clock, store: store)
        for n in 1...5 {
            await #expect(throws: OIDCError.self) { try await auth.accessToken() }
            #expect(RefusingAuthelia.tokenRequests == n)
            clock.now = clock.now.addingTimeInterval(RefreshBackoff.longestWait + 1)
        }
        #expect(try store.load()?.refreshToken == "r0")
    }

    @Test func rateLimitingOnlyWaits() async throws {
        let store = InMemoryTokenStore(expired)
        let clock = Clock(start)
        let auth = session(answering: 429, "", clock: clock, store: store)
        for _ in 1...4 {
            await #expect(throws: OIDCError.self) { try await auth.accessToken() }
            clock.now = clock.now.addingTimeInterval(RefreshBackoff.longestWait + 1)
        }
        #expect(RefusingAuthelia.tokenRequests == 4)
        #expect(try store.load()?.refreshToken == "r0")
    }

    @Test func theWaitIsCapped() {
        var backoff = RefreshBackoff()
        let error = OIDCError.tokenEndpoint(status: 503, error: "")
        for _ in 0..<12 { _ = backoff.failed(error, at: start) }
        #expect(backoff.waiting(at: start.addingTimeInterval(RefreshBackoff.longestWait - 1)) != nil)
        #expect(backoff.waiting(at: start.addingTimeInterval(RefreshBackoff.longestWait + 1)) == nil)
    }
}

/// Discovery works; every token request gets the same answer.
final class RefusingAuthelia: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var status = 500
    nonisolated(unsafe) private static var body = ""
    nonisolated(unsafe) private static var count = 0

    static func answer(_ status: Int, _ body: String) {
        lock.withLock { Self.status = status; Self.body = body; Self.count = 0 }
    }
    static var tokenRequests: Int { lock.withLock { count } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        let reply: (Int, String)
        if url.path.hasSuffix("openid-configuration") {
            reply = (200, #"{"issuer":"https://auth.test","authorization_endpoint":"https://auth.test/api/oidc/authorization","token_endpoint":"https://auth.test/api/oidc/token"}"#)
        } else {
            reply = Self.lock.withLock { Self.count += 1; return (Self.status, Self.body) }
        }
        let response = HTTPURLResponse(url: url, statusCode: reply.0, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.1.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
