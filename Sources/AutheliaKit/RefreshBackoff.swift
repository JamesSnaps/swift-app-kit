// What AuthSession does after a refresh fails for a reason other than
// invalid_grant.
//
// From 30 Nov 2026 a phone got "server_error: error revoking oauth2 access
// token session" every time it refreshed. The app took that as a blip, kept
// the token and asked again on every request, every couple of seconds, until
// Authelia rate-limited the phone's address for 45 minutes. So after any
// failed refresh the session waits before asking again (15 s, doubling, at
// most 10 min), and requests fail straight away meanwhile. A good refresh
// clears all of this.
//
// Until 1.3.2 it also signed out after three failures that weren't being
// offline, a 429 or a 502 to 504. That signed people out whenever Authelia's
// database had a bad moment and answered 500 server_error, even though their
// sign-in was still good (17 Dec 2026). Now it signs out in only two cases.
//
// The first is three clear refusals: a 400 or 401 whose body is JSON naming
// one of the OAuth codes in `refusalCodes`, meaning the server looked at the
// sign-in and won't accept it. The code is read from the JSON's `error` field
// (OIDCClient hands it over in TokenEndpointFailure), never from the wording of
// the message, so a plain-text or HTML page can't count.
//
// The second is a day of the server answering with errors: no good refresh
// for 24 hours since the first failure the server answered (any HTTP status),
// at least 10 answered failures in that time, and the latest one answered
// too. That covers a sign-in the server has stopped accepting but answers with
// server_error, as on 30 Nov, so the app doesn't wait forever. Being offline
// never counts towards it: a day offline followed by one 502 on reconnecting
// doesn't sign out, and nor do a few failures spread over a day.
//
// Everything else only waits: any 5xx, server_error or temporarily_unavailable,
// a 429, being offline, or an answer that isn't Authelia's JSON at all (a
// hotel or plane Wi-Fi sign-in page, whatever its status). Signing in again
// wouldn't help with those.

import Foundation

struct RefreshBackoff: Sendable {
    static let refusalsBeforeSignOut = 3
    static let firstWait: TimeInterval = 15
    static let longestWait: TimeInterval = 600
    /// Failing this long, with the server answering, signs out...
    static let longestFailingSpell: TimeInterval = 24 * 60 * 60
    /// ...once it has answered with an error at least this many times.
    static let answeredFailuresBeforeSignOut = 10

    /// OAuth error codes (RFC 6749 5.2) that mean the sign-in or the client
    /// isn't accepted any more, so retrying won't help. invalid_grant isn't
    /// here: OIDCClient throws it as OIDCError.invalidGrant, which signs out
    /// straight away (AuthSession).
    static let refusalCodes: Set<String> = [
        "invalid_request", "invalid_client", "unauthorized_client", "unsupported_grant_type", "invalid_scope",
    ]

    private(set) var failures = 0
    private(set) var refusals = 0
    private(set) var answeredFailures = 0
    /// When the server first answered with an error since the last good refresh.
    private var firstAnsweredFailure: Date?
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
        let answered = Self.serverAnswered(error)
        if answered {
            answeredFailures += 1
            if firstAnsweredFailure == nil { firstAnsweredFailure = now }
        }
        lastError = TokenEndpointFailure.publicError(error)
        until = now.addingTimeInterval(min(Self.firstWait * pow(2, Double(failures - 1)), Self.longestWait))
        if refusals >= Self.refusalsBeforeSignOut { return true }
        guard answered, let firstAnsweredFailure, answeredFailures >= Self.answeredFailuresBeforeSignOut
        else { return false }
        return now.timeIntervalSince(firstAnsweredFailure) >= Self.longestFailingSpell
    }

    mutating func reset() { self = RefreshBackoff() }

    /// The status and OAuth code of a token-endpoint answer, or nil when
    /// there was no answer (offline, timed out).
    private static func answer(_ error: any Error) -> (status: Int, code: String?)? {
        if let failure = error as? TokenEndpointFailure { return (failure.status, failure.code) }
        if let error = error as? OIDCError, case .tokenEndpoint(let status, _) = error { return (status, nil) }
        return nil
    }

    /// The token endpoint itself turned the refresh down: a 400 or 401 whose
    /// JSON `error` is one of `refusalCodes`.
    static func isRefusal(_ error: any Error) -> Bool {
        guard let answer = answer(error), answer.status == 400 || answer.status == 401, let code = answer.code
        else { return false }
        return refusalCodes.contains(code)
    }

    /// Something answered the refresh with an HTTP status.
    static func serverAnswered(_ error: any Error) -> Bool {
        (answer(error)?.status ?? 0) != 0
    }
}
