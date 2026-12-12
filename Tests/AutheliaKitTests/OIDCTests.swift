// Sign-in: the PKCE pair, the authorisation URL Authelia gets, swapping the
// code for tokens, and refreshing — once, however many requests find the token
// expired, and signing out when the refresh token is turned down.

import Foundation
import Testing
@testable import AutheliaKit

func exampleConfig(issuer: URL) -> OIDCConfig {
    OIDCConfig(issuer: issuer, clientId: "example-client", redirectURI: "example://auth/callback")
}

@Suite struct PKCETests {
    @Test func challengeMatchesRFC7636() {
        // RFC 7636 appendix B.
        #expect(OIDCClient.challenge(for: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")
            == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
    }

    @Test func verifierIsURLSafeAndLongEnough() {
        let verifier = OIDCClient.randomURLSafe()
        // 32 random bytes → 43 characters, inside RFC 7636's 43…128.
        #expect(verifier.count == 43)
        #expect(verifier.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" })
        #expect(OIDCClient.randomURLSafe() != verifier)
    }

    @Test func authorisationRequestCarriesTheChallenge() async throws {
        let server = StubServer.authelia()
        let oidc = OIDCClient(config: exampleConfig(issuer: server.issuer), session: server.session)
        let request = try await oidc.authorisationRequest()
        let items = Dictionary(uniqueKeysWithValues: (URLComponents(url: request.url, resolvingAgainstBaseURL: false)?
            .queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(request.url.path == "/api/oidc/authorization")
        #expect(items["client_id"] == "example-client")
        #expect(items["redirect_uri"] == "example://auth/callback")
        #expect(items["scope"] == "openid profile email groups offline_access")
        #expect(items["response_type"] == "code")
        #expect(items["code_challenge_method"] == "S256")
        #expect(items["code_challenge"] == OIDCClient.challenge(for: request.verifier))
        #expect(items["state"] == request.state)
    }

    @Test func exchangeSendsTheVerifier() async throws {
        let server = StubServer.authelia()
        let oidc = OIDCClient(config: exampleConfig(issuer: server.issuer), session: server.session)
        let request = try await oidc.authorisationRequest()
        let callback = URL(string: "example://auth/callback?code=abc&state=\(request.state)")!
        let tokens = try await oidc.exchange(callback: callback, for: request)
        #expect(tokens.accessToken == "access-1")
        #expect(tokens.refreshToken == "refresh-1")
        let form = try #require(server.requests(to: "/api/oidc/token").first).form
        #expect(form["grant_type"] == "authorization_code")
        #expect(form["code"] == "abc")
        #expect(form["code_verifier"] == request.verifier)
        #expect(form["client_id"] == "example-client")
    }

    @Test func exchangeRefusesAnotherState() async throws {
        let server = StubServer.authelia()
        let oidc = OIDCClient(config: exampleConfig(issuer: server.issuer), session: server.session)
        let request = try await oidc.authorisationRequest()
        await #expect(throws: OIDCError.stateMismatch) {
            try await oidc.exchange(callback: URL(string: "example://auth/callback?code=abc&state=other")!, for: request)
        }
    }

    @Test func exchangeReportsADeniedSignIn() async throws {
        let server = StubServer.authelia()
        let oidc = OIDCClient(config: exampleConfig(issuer: server.issuer), session: server.session)
        let request = try await oidc.authorisationRequest()
        let callback = URL(string: "example://auth/callback?error=access_denied&error_description=No&state=\(request.state)")!
        await #expect(throws: OIDCError.denied("No")) { try await oidc.exchange(callback: callback, for: request) }
    }
}

@Suite struct TokenRefreshTests {
    // Real time: the token endpoint's expiry is worked out from the clock.
    let now = Date()

    func tokens(_ access: String, refresh: String?, expiresIn seconds: TimeInterval) -> TokenSet {
        TokenSet(accessToken: access, refreshToken: refresh, expiresAt: Int((now.timeIntervalSince1970 + seconds) * 1000))
    }

    struct Me: Decodable { var name: String }
    struct OK: Decodable { var ok: Bool }

    func session(_ server: StubServer, _ store: InMemoryTokenStore) -> AuthSession {
        let fixed = now
        return AuthSession(oidc: OIDCClient(config: exampleConfig(issuer: server.issuer), session: server.session),
                           store: store, now: { fixed })
    }

    @Test func a401RefreshesAndRetriesOnce() async throws {
        let server = StubServer.authelia { request in
            guard request.url?.path == "/api/v1/me" else { return nil }
            return request.bearer == "access-1" ? .json(["name": "me"]) : .status(401, error: "Expired")
        }
        let store = InMemoryTokenStore(tokens("stale", refresh: "refresh-0", expiresIn: 3600))
        let api = TestAPI(base: server.base, tokens: session(server, store), session: server.session)

        #expect(try await api.get("/me", as: Me.self).name == "me")
        #expect(server.requests(to: "/api/v1/me").map(\.bearer) == ["stale", "access-1"])
        let refresh = try #require(server.requests(to: "/api/oidc/token").first).form
        #expect(refresh["grant_type"] == "refresh_token")
        #expect(refresh["refresh_token"] == "refresh-0")
        // Authelia rotated the refresh token: the new one is kept.
        #expect(try store.load()?.refreshToken == "refresh-1")
    }

    @Test func aRefreshWithoutANewRefreshTokenKeepsTheOldOne() async throws {
        let server = StubServer { request in
            let path = request.url?.path ?? ""
            if path == "/.well-known/openid-configuration" {
                let issuer = "https://\(request.url!.host!)"
                return .json(["authorization_endpoint": "\(issuer)/authorize", "token_endpoint": "\(issuer)/token"])
            }
            return .json(["access_token": "access-new", "expires_in": 3600])
        }
        let store = InMemoryTokenStore(tokens("old", refresh: "keep-me", expiresIn: 30))
        #expect(try await session(server, store).accessToken() == "access-new")
        #expect(try store.load()?.refreshToken == "keep-me")
    }

    @Test func anExpiringTokenIsRefreshedBeforeTheRequest() async throws {
        let server = StubServer.authelia { request in
            request.url?.path == "/api/v1/me" ? .json(["name": request.bearer ?? "-"]) : nil
        }
        let store = InMemoryTokenStore(tokens("old", refresh: "refresh-0", expiresIn: 30))
        let api = TestAPI(base: server.base, tokens: session(server, store), session: server.session)
        #expect(try await api.get("/me", as: Me.self).name == "access-1")
        #expect(server.requests(to: "/api/v1/me").count == 1)
    }

    @Test func manyRequestsShareOneRefresh() async throws {
        let server = StubServer.authelia { request in
            guard request.url?.path == "/api/v1/me" else { return nil }
            return request.bearer == "access-1" ? .json(["name": "me"]) : .status(401)
        }
        let store = InMemoryTokenStore(tokens("stale", refresh: "refresh-0", expiresIn: 3600))
        let api = TestAPI(base: server.base, tokens: session(server, store), session: server.session)
        try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<8 { group.addTask { try await api.get("/me", as: Me.self).name } }
            for try await name in group { #expect(name == "me") }
        }
        // Authelia rotates refresh tokens: a second refresh with refresh-0 would sign the phone out.
        #expect(server.requests(to: "/api/oidc/token").count == 1)
    }

    @Test func manyRequestsForAnExpiredTokenShareOneRefresh() async throws {
        let server = StubServer.authelia()
        let store = InMemoryTokenStore(tokens("old", refresh: "refresh-0", expiresIn: -10))
        let auth = session(server, store)
        let answers = try await withThrowingTaskGroup(of: String?.self) { group in
            for _ in 0..<20 { group.addTask { try await auth.accessToken() } }
            return try await group.reduce(into: Set<String?>()) { $0.insert($1) }
        }
        #expect(answers == ["access-1"])
        #expect(server.requests(to: "/api/oidc/token").count == 1)
        #expect(try store.load()?.refreshToken == "refresh-1")
    }

    @Test func aRefusedRefreshSignsOut() async throws {
        let server = StubServer.authelia(refusing: true) { request in
            request.url?.path == "/api/v1/me" ? .status(401) : nil
        }
        let store = InMemoryTokenStore(tokens("stale", refresh: "revoked", expiresIn: 3600))
        let auth = session(server, store)
        let api = TestAPI(base: server.base, tokens: auth, session: server.session)
        await #expect(throws: TestAPI.Failure.signedOut) { try await api.get("/me", as: OK.self) }
        #expect(try store.load() == nil)
        #expect(try await auth.isSignedIn == false)
    }

    @Test func noTokensMeansSignedOutWithoutAsking() async throws {
        let server = StubServer.authelia { _ in .json(["ok": true]) }
        let api = TestAPI(base: server.base, tokens: session(server, InMemoryTokenStore()), session: server.session)
        await #expect(throws: TestAPI.Failure.signedOut) { try await api.get("/me", as: OK.self) }
        #expect(server.requests(to: "/api/v1/me").isEmpty)
    }

    @Test func signingInSavesTheTokens() async throws {
        let server = StubServer.authelia()
        let store = InMemoryTokenStore()
        let auth = session(server, store)
        try await auth.signIn { url in
            let state = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                .first { $0.name == "state" }?.value ?? ""
            return URL(string: "example://auth/callback?code=abc&state=\(state)")!
        }
        #expect(try await auth.isSignedIn)
        #expect(try store.load()?.accessToken == "access-1")
        try await auth.signOut()
        #expect(try store.load() == nil)
        #expect(try await auth.accessToken() == nil)
    }
}
