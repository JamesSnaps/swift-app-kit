// What AuthSession does after a refresh fails for a reason other than
// invalid_grant.
//
// Authelia can answer a refresh with another error even though the refresh
// token is dead. From 30 Nov 2026 a phone got "server_error: error revoking
// oauth2 access token session" every time. The app took that as a blip, kept
// the token and asked again on every request, every couple of seconds, until
// Authelia rate-limited the phone's address for 45 minutes.
//
// So after a failed refresh the session waits before asking again (15 s,
// doubling, at most 10 min), and requests fail straight away meanwhile. After
// three refusals in a row (the server answered, but not with tokens) it signs
// out, so the app asks the person to sign in again. Being offline, a 429 or a
// 502–504 (Authelia restarting) only backs off: signing in again wouldn't help.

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

    /// The token endpoint answered and turned the refresh down, rather than
    /// being unreachable, rate limiting or restarting.
    static func isRefusal(_ error: any Error) -> Bool {
        guard let error = error as? OIDCError, case .tokenEndpoint(let status, _) = error else { return false }
        return !(status == 0 || status == 429 || (502...504).contains(status))
    }
}
