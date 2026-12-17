// The signed-in session: holds the tokens, hands out a fresh access token to
// every request, and refreshes in one place. It's an actor, so twenty requests
// that all find the token expired cause one refresh, not twenty (Authelia
// rotates refresh tokens, so parallel refreshes would sign the phone out).
//
//   let auth = AuthSession(oidc: OIDCClient(config: myConfig),
//                          store: KeychainTokenStore(service: "com.example.app", accessGroup: group))
//   try await auth.signIn { url in try await WebAuthenticator.present(url, callbackScheme: "myapp") }
//   let api = MyAPIClient(baseURL: base, tokens: auth)       // takes any TokenProvider
//
// If a refresh is refused, the tokens are dropped and accessToken() answers
// nil; the app's API client turns that into its own "signed out" error, keeps
// local data, and asks the person to sign in again. A refresh that fails some
// other way backs off (RefreshBackoff). It signs out only if the server keeps
// saying the sign-in isn't valid, or has answered with nothing but errors for
// a day: a passing server error never signs anyone out.
//
// An app and its extensions (share sheet, widgets, notification service) can
// use the same stored tokens through a shared Keychain group, so another
// process may have refreshed since these were loaded. A refresh therefore
// reads the store first, and if the server says the refresh token was already
// used, picks up the pair the other process saved rather than signing out:
// refreshing with a spent refresh token would get it refused and sign everyone out.

import Foundation

/// Where an API client gets its bearer token. AuthSession is the real one; tests
/// can stand in for it.
///
/// The client's side of the bargain: ask `accessToken()` before each request
/// (nil means signed out: don't send it); on a 401, call `refresh(after:)` with
/// the token that was turned down and retry once with what it answers (nil means
/// signed out); a second 401 means signed out.
public protocol TokenProvider: Sendable {
    /// A token that isn't about to expire (refreshing first if needed), or nil when signed out.
    func accessToken() async throws -> String?
    /// The server turned `rejected` down: get a new one (once, however many requests ask).
    func refresh(after rejected: String) async throws -> String?
}

public actor AuthSession: TokenProvider {
    let oidc: OIDCClient
    let store: any TokenStore
    let now: @Sendable () -> Date
    private var tokens: TokenSet?
    private var loaded = false
    private var refreshing: Task<TokenSet?, Error>?
    private var backoff = RefreshBackoff()
    /// Counts sign-outs. A refresh notes it when it starts and drops its result
    /// if it has changed: the answer to a refresh that was on its way when the
    /// person signed out must not put their tokens back.
    private var signOuts = 0

    public init(oidc: OIDCClient, store: any TokenStore, now: @escaping @Sendable () -> Date = { Date() }) {
        self.oidc = oidc
        self.store = store
        self.now = now
    }

    public var isSignedIn: Bool {
        get throws { try current() != nil }
    }

    /// Runs the browser sign-in. `present` opens the URL and returns the redirect it ends on.
    public func signIn(present: @Sendable (URL) async throws -> URL) async throws {
        let request = try await oidc.authorisationRequest()
        let callback = try await present(request.url)
        let fresh = try await oidc.exchange(callback: callback, for: request)
        try store.save(fresh)
        tokens = fresh
        loaded = true
        backoff.reset()
    }

    /// Forgets the tokens (signing out, or after a wipe).
    public func signOut() throws {
        signOuts += 1
        refreshing?.cancel()
        refreshing = nil
        backoff.reset()
        tokens = nil
        loaded = true
        try store.clear()
    }

    public func accessToken() async throws -> String? {
        guard let tokens = try current() else { return nil }
        if tokens.isExpiring(now: now()) { return try await refreshOnce()?.accessToken }
        return tokens.accessToken
    }

    public func refresh(after rejected: String) async throws -> String? {
        // Someone else already replaced the token the server turned down.
        if let tokens = try current(), tokens.accessToken != rejected, !tokens.isExpiring(now: now()) {
            return tokens.accessToken
        }
        return try await refreshOnce()?.accessToken
    }

    private func current() throws -> TokenSet? {
        if !loaded {
            tokens = try store.load()
            loaded = true
        }
        return tokens
    }

    private func refreshOnce() async throws -> TokenSet? {
        if let refreshing {
            let started = signOuts
            let result: TokenSet?
            do {
                result = try await refreshing.value
            } catch {
                throw TokenEndpointFailure.publicError(error)
            }
            return signOuts == started ? result : nil
        }
        // Another process (the app, or one of its extensions) may have refreshed already.
        if let stored = try store.load(), stored != tokens {
            tokens = stored
            loaded = true
            if !stored.isExpiring(now: now()) { return stored }
        }
        guard let refreshToken = try current()?.refreshToken else {
            try signOut()
            return nil
        }
        if let error = backoff.waiting(at: now()) { throw error }
        let oidc = oidc
        let store = store
        let started = signOuts
        // The whole outcome, recovery included, is the shared task's value, so
        // requests that joined it (refreshing) get the same tokens as this one.
        let task = Task<TokenSet?, Error> {
            do {
                let fresh = try await oidc.refreshReportingCode(refreshToken)
                return try self.save(fresh, unlessSignedOutSince: started) ? fresh : nil
            } catch OIDCError.invalidGrant {
                // Refused because the other process spent this refresh token first?
                // Then its new pair is (or is about to be) in the store: use that
                // rather than sign out, which would clear the store and sign out both.
                return try await Self.pairSavedElsewhere(in: store, replacing: refreshToken)
            }
        }
        refreshing = task
        defer { refreshing = nil }
        let result: TokenSet?
        do {
            result = try await task.value
            // Signed out while this was on its way: drop it, and leave the state
            // to the sign-out (and to any sign-in since).
            if signOuts != started { return nil }
        } catch {
            // Signed out while this was on its way: the failure belongs to the
            // session that ended, so it mustn't put the next one into backoff.
            if signOuts != started { throw TokenEndpointFailure.publicError(error) }
            // Not invalid_grant (that ends in nil): wait before asking again,
            // and sign out only on a clear refusal or a day of server errors
            // (see RefreshBackoff).
            if backoff.failed(error, at: now()) {
                try signOut()
                return nil
            }
            throw TokenEndpointFailure.publicError(error)
        }
        guard let result else {
            try signOut()
            return nil
        }
        tokens = result
        backoff.reset()
        return result
    }

    /// How many refreshes have failed since the last good one (for tests).
    var backoffFailures: Int { backoff.failures }

    /// Saves a refreshed pair, unless the person signed out after the refresh
    /// started. The check and the save run together on the actor, so a sign-out
    /// can't land between them.
    private func save(_ fresh: TokenSet, unlessSignedOutSince started: Int) throws -> Bool {
        guard signOuts == started else { return false }
        try store.save(fresh)
        return true
    }

    /// A pair another process saved in place of `spent`, allowing it a moment
    /// to finish saving after its own refresh succeeded.
    private static func pairSavedElsewhere(in store: any TokenStore, replacing spent: String) async throws -> TokenSet? {
        for attempt in 0..<2 {
            if let stored = try store.load(), stored.refreshToken != spent { return stored }
            if attempt == 0 { try? await Task.sleep(for: .seconds(1)) }
        }
        return nil
    }
}
