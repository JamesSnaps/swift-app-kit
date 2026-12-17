// A failed refresh mustn't be tried again on every request (Authelia's
// "server_error" every time from 30 Nov 2026): the session waits between tries.
// It signs out when the server clearly says the sign-in isn't valid, or after
// a day of failures with the server answering. A server error otherwise only
// waits (people were signed out by a database fault on 17 Dec 2026), and so
// does anything that isn't Authelia's JSON. Being offline never signs out.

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

    @Test func aServerErrorOnlyWaits() async throws {
        let store = InMemoryTokenStore(expired)
        let clock = Clock(start)
        let auth = session(answering: 500, #"{"error":"server_error","error_description":"error revoking oauth2 access token session"}"#,
                           clock: clock, store: store)

        await #expect(throws: OIDCError.self) { try await auth.accessToken() }
        #expect(RefusingAuthelia.tokenRequests == 1)
        // Asking again straight away fails without reaching Authelia.
        for _ in 0..<5 { await #expect(throws: OIDCError.self) { try await auth.accessToken() } }
        #expect(RefusingAuthelia.tokenRequests == 1)

        clock.now = start.addingTimeInterval(16)
        await #expect(throws: OIDCError.self) { try await auth.accessToken() }
        #expect(RefusingAuthelia.tokenRequests == 2)
        // The wait doubles: 30 s now.
        clock.now = start.addingTimeInterval(40)
        await #expect(throws: OIDCError.self) { try await auth.accessToken() }
        #expect(RefusingAuthelia.tokenRequests == 2)

        // A third server error still doesn't sign out, and the wait doubles again (60 s).
        clock.now = start.addingTimeInterval(47)
        await #expect(throws: OIDCError.self) { try await auth.accessToken() }
        #expect(RefusingAuthelia.tokenRequests == 3)
        clock.now = start.addingTimeInterval(100)
        await #expect(throws: OIDCError.self) { try await auth.accessToken() }
        #expect(RefusingAuthelia.tokenRequests == 3)

        for n in 4...6 {
            clock.now = clock.now.addingTimeInterval(RefreshBackoff.longestWait + 1)
            await #expect(throws: OIDCError.self) { try await auth.accessToken() }
            #expect(RefusingAuthelia.tokenRequests == n)
        }
        #expect(try store.load()?.refreshToken == "r0")
        #expect(try await auth.isSignedIn)
    }

    @Test func aClearRefusalWaitsThenSignsOutAfterThree() async throws {
        let store = InMemoryTokenStore(expired)
        let clock = Clock(start)
        let auth = session(answering: 401, #"{"error":"invalid_client","error_description":"Client authentication failed."}"#,
                           clock: clock, store: store)

        await #expect(throws: OIDCError.self) { try await auth.accessToken() }
        #expect(RefusingAuthelia.tokenRequests == 1)
        for _ in 0..<3 { await #expect(throws: OIDCError.self) { try await auth.accessToken() } }
        #expect(RefusingAuthelia.tokenRequests == 1)
        #expect(try store.load() != nil)

        clock.now = start.addingTimeInterval(16)
        await #expect(throws: OIDCError.self) { try await auth.accessToken() }
        #expect(RefusingAuthelia.tokenRequests == 2)

        // The third refusal signs out, so the app asks to sign in again.
        clock.now = start.addingTimeInterval(47)
        #expect(try await auth.accessToken() == nil)
        #expect(RefusingAuthelia.tokenRequests == 3)
        #expect(try store.load() == nil)
        #expect(try await auth.isSignedIn == false)
    }

    @Test func invalidGrantSignsOutAtOnce() async throws {
        let store = InMemoryTokenStore(expired)
        let clock = Clock(start)
        let auth = session(answering: 400, #"{"error":"invalid_grant","error_description":"Token revoked"}"#,
                           clock: clock, store: store)
        #expect(try await auth.accessToken() == nil)
        #expect(RefusingAuthelia.tokenRequests == 1)
        #expect(try store.load() == nil)
        #expect(try await auth.isSignedIn == false)
    }

    /// Answers that aren't Authelia's: a Wi-Fi sign-in page (on a plane, in a
    /// hotel), a proxy's error page, or JSON with no tokens and no error.
    static let notAutheliasAnswers: [(Int, String)] = [
        (200, "<html><title>Welcome aboard</title><form action=\"/login\"></form></html>"),
        (302, "<html><a href=\"http://portal.example/login\">Moved</a></html>"),
        (511, "<html><title>Network Authentication Required</title></html>"),
        (400, "<html><title>400 Bad Request</title></html>"),
        (401, "<html>Please sign in to the Wi-Fi</html>"),
        (200, "{}"),
    ]

    @Test(arguments: notAutheliasAnswers)
    func anAnswerThatIsntAutheliasOnlyWaits(status: Int, body: String) async throws {
        let store = InMemoryTokenStore(expired)
        let clock = Clock(start)
        let auth = session(answering: status, body, clock: clock, store: store)
        for n in 1...5 {
            await #expect(throws: OIDCError.self) { try await auth.accessToken() }
            #expect(RefusingAuthelia.tokenRequests == n)
            // Straight away again: no request.
            await #expect(throws: OIDCError.self) { try await auth.accessToken() }
            #expect(RefusingAuthelia.tokenRequests == n)
            clock.now = clock.now.addingTimeInterval(RefreshBackoff.longestWait + 1)
        }
        #expect(try store.load()?.refreshToken == "r0")
        #expect(try await auth.isSignedIn)
    }

    @Test func whatCountsAsARefusal() {
        func refusal(_ status: Int, _ code: String?) -> Bool {
            RefreshBackoff.isRefusal(TokenEndpointFailure(error: .tokenEndpoint(status: status, error: "x"),
                                                          status: status, code: code))
        }
        for code in ["invalid_client", "unauthorized_client", "invalid_request", "unsupported_grant_type", "invalid_scope"] {
            #expect(refusal(400, code))
            #expect(refusal(401, code))
        }
        #expect(!refusal(500, "server_error"))
        #expect(!refusal(400, "server_error"))
        #expect(!refusal(503, "temporarily_unavailable"))
        #expect(!refusal(400, "temporarily_unavailable"))
        #expect(!refusal(500, "invalid_client"))
        #expect(!refusal(403, "invalid_client"))
        #expect(!refusal(400, nil))
        #expect(!refusal(401, nil))
        #expect(!refusal(200, nil))
        #expect(!refusal(511, nil))
        // The public error alone carries no code, so it never counts, whatever its words.
        #expect(!RefreshBackoff.isRefusal(OIDCError.tokenEndpoint(status: 400, error: "invalid_client")))
        #expect(!RefreshBackoff.isRefusal(OIDCError.invalidGrant("Token revoked")))
        #expect(!RefreshBackoff.isRefusal(URLError(.notConnectedToInternet)))
    }

    @Test func plainTextNamingACodeIsNotARefusal() async throws {
        let store = InMemoryTokenStore(expired)
        let clock = Clock(start)
        let auth = session(answering: 400, "invalid_request: header too large", clock: clock, store: store)
        for n in 1...5 {
            await #expect(throws: OIDCError.self) { try await auth.accessToken() }
            #expect(RefusingAuthelia.tokenRequests == n)
            clock.now = clock.now.addingTimeInterval(RefreshBackoff.longestWait + 1)
        }
        #expect(try await auth.isSignedIn)
    }

    @Test func callersStillSeeOIDCError() async throws {
        let clock = Clock(start)
        let store = InMemoryTokenStore(expired)
        let auth = session(answering: 500, #"{"error":"server_error","error_description":"boom"}"#, clock: clock, store: store)
        await #expect(throws: OIDCError.tokenEndpoint(status: 500, error: "boom")) { try await auth.accessToken() }
        // And while waiting, without asking the server.
        await #expect(throws: OIDCError.tokenEndpoint(status: 500, error: "boom")) { try await auth.accessToken() }
        #expect(RefusingAuthelia.tokenRequests == 1)
    }

    @Test func aGoodRefreshClearsTheBackoff() async throws {
        let store = InMemoryTokenStore(expired)
        let clock = Clock(start)
        let refusal = #"{"error":"invalid_client","error_description":"Client authentication failed."}"#
        let auth = session(answering: 401, refusal, clock: clock, store: store)

        await #expect(throws: OIDCError.self) { try await auth.accessToken() }
        clock.now = start.addingTimeInterval(16)
        await #expect(throws: OIDCError.self) { try await auth.accessToken() }
        #expect(RefusingAuthelia.tokenRequests == 2)

        // Tokens at last. They have already expired by the test's clock, so the next request refreshes again.
        RefusingAuthelia.then(200, #"{"access_token":"a1","refresh_token":"r1","expires_in":-1000000000}"#)
        clock.now = start.addingTimeInterval(47)
        #expect(try await auth.accessToken() == "a1")
        #expect(RefusingAuthelia.tokenRequests == 3)

        // Two more refusals: counted afresh, so still signed in.
        RefusingAuthelia.then(401, refusal)
        clock.now = start.addingTimeInterval(48)
        await #expect(throws: OIDCError.self) { try await auth.accessToken() }
        #expect(RefusingAuthelia.tokenRequests == 4)
        // The wait starts again at 15 s, not 60 s.
        clock.now = start.addingTimeInterval(48 + 16)
        await #expect(throws: OIDCError.self) { try await auth.accessToken() }
        #expect(RefusingAuthelia.tokenRequests == 5)
        #expect(try store.load()?.refreshToken == "r1")
        #expect(try await auth.isSignedIn)
    }

    @Test func invalidGrantAtAServerErrorStatusStillSignsOut() async throws {
        let store = InMemoryTokenStore(expired)
        let auth = session(answering: 500, #"{"error":"invalid_grant","error_description":"Token revoked"}"#,
                           clock: Clock(start), store: store)
        #expect(try await auth.accessToken() == nil)
        #expect(RefusingAuthelia.tokenRequests == 1)
        #expect(try store.load() == nil)
    }

    @Test func refusalsAmongServerErrorsStillSignOut() async throws {
        let store = InMemoryTokenStore(expired)
        let clock = Clock(start)
        let refusal = #"{"error":"invalid_client"}"#
        let serverError = #"{"error":"server_error"}"#
        let auth = session(answering: 401, refusal, clock: clock, store: store)
        let answers = [(401, refusal), (500, serverError), (401, refusal), (500, serverError)]
        for (n, answer) in answers.enumerated() {
            RefusingAuthelia.then(answer.0, answer.1)
            await #expect(throws: OIDCError.self) { try await auth.accessToken() }
            #expect(RefusingAuthelia.tokenRequests == n + 1)
            clock.now = clock.now.addingTimeInterval(RefreshBackoff.longestWait + 1)
        }
        #expect(try await auth.isSignedIn)
        // The third refusal.
        RefusingAuthelia.then(401, refusal)
        #expect(try await auth.accessToken() == nil)
        #expect(try store.load() == nil)
    }

    @Test func aDayOfServerErrorsSignsOut() async throws {
        let store = InMemoryTokenStore(expired)
        let clock = Clock(start)
        let auth = session(answering: 500, #"{"error":"server_error"}"#, clock: clock, store: store)
        await #expect(throws: OIDCError.self) { try await auth.accessToken() }
        // Every 10 minutes or so, for just under a day: still signed in.
        while clock.now < start.addingTimeInterval(RefreshBackoff.longestFailingSpell - RefreshBackoff.longestWait - 2) {
            clock.now = clock.now.addingTimeInterval(RefreshBackoff.longestWait + 1)
            await #expect(throws: OIDCError.self) { try await auth.accessToken() }
        }
        #expect(try await auth.isSignedIn)
        let asked = RefusingAuthelia.tokenRequests
        #expect(asked > 100)
        // The first failure a day after the first one signs out.
        clock.now = max(clock.now.addingTimeInterval(RefreshBackoff.longestWait + 1),
                        start.addingTimeInterval(RefreshBackoff.longestFailingSpell))
        #expect(try await auth.accessToken() == nil)
        #expect(RefusingAuthelia.tokenRequests == asked + 1)
        #expect(try store.load() == nil)
    }

    @Test func aDayOfflineNeverSignsOut() async throws {
        let store = InMemoryTokenStore(expired)
        let clock = Clock(start)
        let auth = session(answering: RefusingAuthelia.offline, "", clock: clock, store: store)
        await #expect(throws: (any Error).self) { try await auth.accessToken() }
        clock.now = start.addingTimeInterval(2 * RefreshBackoff.longestFailingSpell)
        await #expect(throws: (any Error).self) { try await auth.accessToken() }
        clock.now = clock.now.addingTimeInterval(RefreshBackoff.longestWait + 1)
        await #expect(throws: (any Error).self) { try await auth.accessToken() }
        #expect(RefusingAuthelia.tokenRequests == 3)
        #expect(try store.load()?.refreshToken == "r0")
        #expect(try await auth.isSignedIn)
    }

    @Test func aDayOfflineThenOneServerErrorStaysSignedIn() async throws {
        let store = InMemoryTokenStore(expired)
        let clock = Clock(start)
        let auth = session(answering: RefusingAuthelia.offline, "", clock: clock, store: store)
        // Offline for 25 hours, trying every 10 minutes or so.
        while clock.now < start.addingTimeInterval(25 * 60 * 60) {
            await #expect(throws: (any Error).self) { try await auth.accessToken() }
            clock.now = clock.now.addingTimeInterval(RefreshBackoff.longestWait + 1)
        }
        // Back online, and Authelia is restarting.
        RefusingAuthelia.then(502, "bad gateway")
        await #expect(throws: OIDCError.self) { try await auth.accessToken() }
        #expect(try await auth.isSignedIn)
        #expect(try store.load()?.refreshToken == "r0")
    }

    @Test func aFewServerErrorsSpreadOverADayStaySignedIn() async throws {
        let store = InMemoryTokenStore(expired)
        let clock = Clock(start)
        let auth = session(answering: 500, #"{"error":"server_error"}"#, clock: clock, store: store)
        // Nine answered failures over 30 hours (the phone was mostly asleep).
        for n in 0..<(RefreshBackoff.answeredFailuresBeforeSignOut - 1) {
            clock.now = start.addingTimeInterval(Double(n) * 30 * 60 * 60 / 8)
            await #expect(throws: OIDCError.self) { try await auth.accessToken() }
            #expect(RefusingAuthelia.tokenRequests == n + 1)
        }
        #expect(clock.now.timeIntervalSince(start) > RefreshBackoff.longestFailingSpell)
        #expect(try await auth.isSignedIn)
        // The tenth, still more than a day on, signs out.
        clock.now = clock.now.addingTimeInterval(RefreshBackoff.longestWait + 1)
        #expect(try await auth.accessToken() == nil)
        #expect(try store.load() == nil)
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

    /// Status for "no answer": the request fails as if offline.
    static let offline = -1

    static func answer(_ status: Int, _ body: String) {
        lock.withLock { Self.status = status; Self.body = body; Self.count = 0 }
    }
    /// Changes the answer, keeping the count.
    static func then(_ status: Int, _ body: String) {
        lock.withLock { Self.status = status; Self.body = body }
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
        if reply.0 == Self.offline {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: reply.0, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.1.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
