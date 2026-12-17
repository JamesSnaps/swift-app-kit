// What AuthSession does after a refresh fails for a reason other than
// invalid_grant.
//
// From 30 Nov 2026 a phone got "server_error: error revoking oauth2 access
// token session" every time it refreshed. The app took that as a blip, kept
// the token and asked again on every request, every couple of seconds, until
// Authelia rate-limited the phone's address for 45 minutes. So after any
// failed refresh the session waits before asking again (15 s, doubling, at
// most 10 min), and requests fail straight away meanwhile.
//
// Until 1.3.2 it also signed out after three failures that weren't being
// offline, a 429 or a 502 to 504. That signed people out whenever Authelia's
// database had a bad moment and answered 500 server_error, even though their
// sign-in was still good (17 Dec 2026). Now only a clear "this sign-in isn't
// valid" counts: a 400 or 401 whose JSON names one of the OAuth codes below.
// After three of those it signs out, so the app asks the person to sign in
// again. Everything else only waits: any 5xx, server_error or
// temporarily_unavailable, a 429, being offline, or an answer that isn't
// Authelia's JSON at all (a hotel or plane Wi-Fi sign-in page, whatever its
// status). Signing in again wouldn't help with any of those.
//
// The cost: if Authelia ever again answers server_error for a token that is
// really dead, the app keeps waiting (asking every 10 minutes) instead of
// asking the person to sign in. Signing out by hand fixes that.

import Foundation

struct RefreshBackoff: Sendable {
    static let refusalsBeforeSignOut = 3
    static let firstWait: TimeInterval = 15
    static let longestWait: TimeInterval = 600

    private(set) var failures = 0
    private(set) var refusals = 0
    private var lastError: (any Error)?
    private var until: Date?

    /// The error to fail with, without asking the server, while still waiting.
    func waiting(at now: Date) -> (any Error)? {
        guard let until, now < until else { return nil }
        return lastError
    }

    /// Records a failed refresh. True when it's time to give up and sign out.
    mutating func failed(_ error: any Error, at now: Date) -> Bool {
        failures += 1
        if Self.isRefusal(error) { refusals += 1 }
        lastError = error
        until = now.addingTimeInterval(min(Self.firstWait * pow(2, Double(failures - 1)), Self.longestWait))
        return refusals >= Self.refusalsBeforeSignOut
    }

    mutating func reset() { self = RefreshBackoff() }

    /// OAuth error codes (RFC 6749 5.2) that mean the sign-in or the client
    /// isn't accepted any more, so retrying won't help. invalid_grant isn't
    /// here: OIDCClient throws it as OIDCError.invalidGrant, which signs out
    /// straight away (AuthSession).
    static let refusalCodes: Set<String> = [
        "invalid_request", "invalid_client", "unauthorized_client", "unsupported_grant_type", "invalid_scope",
    ]

    /// The token endpoint itself turned the refresh down: a 400 or 401 whose
    /// JSON error is one of `refusalCodes`. OIDCClient words a JSON error as
    /// "code" or "code: description"; any other body arrives as its own text.
    static func isRefusal(_ error: any Error) -> Bool {
        guard let error = error as? OIDCError, case .tokenEndpoint(let status, let message) = error,
              status == 400 || status == 401 else { return false }
        let code = message.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        return refusalCodes.contains(String(code))
    }
}
