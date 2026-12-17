// An app and its extensions share one set of tokens; a refresh must pick up
// tokens the other process stored instead of reusing a spent refresh token.

import Foundation
import Testing
@testable import AutheliaKit

@Suite struct AuthSessionTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    func tokens(_ access: String, refresh: String, expiresIn seconds: TimeInterval) -> TokenSet {
        TokenSet(accessToken: access, refreshToken: refresh,
                 expiresAt: Int((now.timeIntervalSince1970 + seconds) * 1000))
    }

    /// An OIDC client that fails any network call: these tests must never refresh.
    var oidc: OIDCClient {
        OIDCClient(config: OIDCConfig(issuer: URL(string: "https://auth.invalid")!, clientId: "test",
                                      redirectURI: "example://auth/callback"))
    }

    final class Clock: @unchecked Sendable {
        var now: Date
        init(_ now: Date) { self.now = now }
    }

    @Test func usesTokensAnotherProcessRefreshed() async throws {
        let store = InMemoryTokenStore(tokens("old", refresh: "r1", expiresIn: 3600))
        let clock = Clock(now)
        let auth = AuthSession(oidc: oidc, store: store, now: { clock.now })
        #expect(try await auth.accessToken() == "old")

        // The extension refreshed while this session still held "old"…
        try store.save(tokens("fresh", refresh: "r2", expiresIn: 7200))
        // …and now "old" is expiring: the stored pair is used, with no refresh
        // (which would have spent r1 a second time).
        clock.now = now.addingTimeInterval(3590)
        #expect(try await auth.accessToken() == "fresh")
    }

    @Test func refreshAfterRejectionPrefersStoredTokens() async throws {
        let store = InMemoryTokenStore(tokens("old", refresh: "r1", expiresIn: 3600))
        let fixedNow = now
        let auth = AuthSession(oidc: oidc, store: store, now: { fixedNow })
        #expect(try await auth.accessToken() == "old")

        // The server turned "old" down; the other process has a newer pair.
        try store.save(tokens("fresh", refresh: "r2", expiresIn: 3600))
        #expect(try await auth.refresh(after: "old") == "fresh")
    }
}

/// Authelia, stubbed: discovery, then a token endpoint that refuses every
/// refresh as already spent — after `onRefusal` has run (the other process
/// winning the race and saving its new pair).
final class StubAuthelia: URLProtocol {
    nonisolated(unsafe) static var onRefusal: (@Sendable () -> Void)?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        let discovery = url.path.hasSuffix("openid-configuration")
        if !discovery { Self.onRefusal?() }
        let body = discovery
            ? #"{"authorization_endpoint":"https://auth.test/authorize","token_endpoint":"https://auth.test/token"}"#
            : #"{"error":"invalid_grant","error_description":"refresh token already used"}"#
        let response = HTTPURLResponse(url: url, statusCode: discovery ? 200 : 400, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@Suite(.serialized) struct AuthSessionRaceTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    func tokens(_ access: String, refresh: String, expiresIn seconds: TimeInterval) -> TokenSet {
        TokenSet(accessToken: access, refreshToken: refresh,
                 expiresAt: Int((now.timeIntervalSince1970 + seconds) * 1000))
    }

    func session(store: InMemoryTokenStore) -> AuthSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubAuthelia.self]
        let oidc = OIDCClient(config: OIDCConfig(issuer: URL(string: "https://auth.test")!, clientId: "test",
                                                 redirectURI: "example://auth/callback"),
                              session: URLSession(configuration: config))
        let fixedNow = now
        return AuthSession(oidc: oidc, store: store, now: { fixedNow })
    }

    @Test func losingARefreshRaceKeepsTheWinnersTokens() async throws {
        let store = InMemoryTokenStore(tokens("old", refresh: "r1", expiresIn: 30))
        let winner = tokens("winner", refresh: "r2", expiresIn: 3600)
        StubAuthelia.onRefusal = { try? store.save(winner) }
        defer { StubAuthelia.onRefusal = nil }

        #expect(try await session(store: store).accessToken() == "winner")
        #expect(try store.load() == winner, "the winner's pair is not wiped")
    }

    @Test func requestsWaitingOnTheRefreshGetTheWinnersTokensToo() async throws {
        let store = InMemoryTokenStore(tokens("old", refresh: "r1", expiresIn: 30))
        let winner = tokens("winner", refresh: "r2", expiresIn: 3600)
        StubAuthelia.onRefusal = { try? store.save(winner) }
        defer { StubAuthelia.onRefusal = nil }

        // Several requests find the token expiring at once: one refreshes, the rest join it.
        let auth = session(store: store)
        async let a = auth.accessToken()
        async let b = auth.accessToken()
        async let c = auth.accessToken()
        let all = try await [a, b, c]
        #expect(all == ["winner", "winner", "winner"])
    }

    @Test func aRefusedRefreshWithNothingNewerSignsOut() async throws {
        let store = InMemoryTokenStore(tokens("old", refresh: "r1", expiresIn: 30))
        StubAuthelia.onRefusal = nil

        #expect(try await session(store: store).accessToken() == nil)
        #expect(try store.load() == nil)
    }
}

/// A one-way gate for tests: closed until `open()`. `wait` blocks a thread, so
/// it's only for synchronous code (a stub's handler, a held actor); async code
/// uses `opened()`, which doesn't block.
final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private let semaphore = DispatchSemaphore(value: 0)

    func open() {
        let first = lock.withLock { () -> Bool in
            defer { isOpen = true }
            return !isOpen
        }
        if first { semaphore.signal() }
    }

    /// Blocks until open (true), or gives up after `seconds` (false).
    func wait(seconds: Double = 10) -> Bool {
        guard semaphore.wait(timeout: .now() + seconds) == .success else { return false }
        semaphore.signal()  // let any other waiter through too
        return true
    }

    /// Waits without blocking a thread until open, or gives up after `seconds`.
    func opened(seconds: Double = 10) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !lock.withLock({ isOpen }) {
            if Date() > deadline { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }
}

extension OIDCClient {
    /// Keeps the client's actor busy until `release` opens. A reply that has
    /// already arrived can't be read meanwhile, so a test can sign out between
    /// the answer coming in and the refresh going on with it.
    func hold(until release: Gate, held: Gate) {
        held.open()
        _ = release.wait()
    }
}

@Suite struct AuthSessionSignOutTests {
    /// Signing out while a refresh's answer is already in must not bring the
    /// tokens back: not in the store (the next launch would start signed in as
    /// the person who left), and not in memory.
    @Test(.timeLimit(.minutes(1))) func signingOutAsARefreshAnswersKeepsItSignedOut() async throws {
        let tokenRequested = Gate()   // the refresh has reached the token endpoint
        let answer = Gate()           // let the token endpoint answer
        let server = StubServer { request in
            let path = request.url?.path ?? ""
            if path == "/.well-known/openid-configuration" {
                let issuer = "https://\(request.url!.host!)"
                return .json(["issuer": issuer, "authorization_endpoint": "\(issuer)/api/oidc/authorization",
                              "token_endpoint": "\(issuer)/api/oidc/token"])
            }
            if path == "/api/oidc/token" {
                tokenRequested.open()
                _ = answer.wait()
                return .json(["access_token": "access-new", "refresh_token": "refresh-new", "expires_in": 3600,
                              "token_type": "Bearer"])
            }
            return .status(404)
        }
        let oidc = OIDCClient(config: OIDCConfig(issuer: server.issuer, clientId: "test",
                                                 redirectURI: "example://auth/callback"),
                              session: server.session)
        // Expiring in 30 s, so the next request refreshes.
        let expiring = TokenSet(accessToken: "access-old", refreshToken: "refresh-old",
                                expiresAt: Int((Date().timeIntervalSince1970 + 30) * 1000))
        let store = InMemoryTokenStore(expiring)
        let auth = AuthSession(oidc: oidc, store: store)

        let request = Task { try await auth.accessToken() }
        #expect(await tokenRequested.opened(), "the refresh reached the token endpoint")

        // Hold the client's actor, then let the answer in: the reply arrives, but
        // the refresh can't go on with it until the hold ends.
        let held = Gate(), release = Gate()
        let holding = Task { await oidc.hold(until: release, held: held) }
        #expect(await held.opened())
        answer.open()
        try await Task.sleep(for: .milliseconds(300))  // the reply lands while the actor is held

        try await auth.signOut()
        release.open()
        await holding.value

        let answered = try? await request.value
        #expect(answered == nil, "the request in flight doesn't get the signed-out person's token")
        #expect(try store.load() == nil, "the store stays empty")
        #expect(try await auth.accessToken() == nil, "the session stays signed out")
        #expect(server.requests(to: "/api/oidc/token").count == 1)
    }

    /// A refresh that fails after the person signed out belongs to the session
    /// that ended: it mustn't leave the session in backoff, or the next
    /// sign-in would start out unable to refresh.
    @Test(.timeLimit(.minutes(1))) func aRefreshFailingAfterSignOutLeavesNoBackoff() async throws {
        let tokenRequested = Gate()
        let answer = Gate()
        let server = StubServer { request in
            let path = request.url?.path ?? ""
            if path == "/.well-known/openid-configuration" {
                let issuer = "https://\(request.url!.host!)"
                return .json(["issuer": issuer, "authorization_endpoint": "\(issuer)/api/oidc/authorization",
                              "token_endpoint": "\(issuer)/api/oidc/token"])
            }
            if path == "/api/oidc/token" {
                tokenRequested.open()
                _ = answer.wait()
                return .json(["error": "server_error", "error_description": "database"], status: 500)
            }
            return .status(404)
        }
        let oidc = OIDCClient(config: OIDCConfig(issuer: server.issuer, clientId: "test",
                                                 redirectURI: "example://auth/callback"),
                              session: server.session)
        let expiring = TokenSet(accessToken: "access-old", refreshToken: "refresh-old",
                                expiresAt: Int((Date().timeIntervalSince1970 + 30) * 1000))
        let auth = AuthSession(oidc: oidc, store: InMemoryTokenStore(expiring))

        let request = Task { try await auth.accessToken() }
        #expect(await tokenRequested.opened(), "the refresh reached the token endpoint")

        // Hold the client's actor so the failure can only land after the sign-out.
        let held = Gate(), release = Gate()
        let holding = Task { await oidc.hold(until: release, held: held) }
        #expect(await held.opened())
        answer.open()
        try await Task.sleep(for: .milliseconds(300))

        try await auth.signOut()
        release.open()
        await holding.value
        _ = try? await request.value

        #expect(await auth.backoffFailures == 0)
    }
}
