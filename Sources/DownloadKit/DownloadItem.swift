// What DownloadKit keeps about each download: what was asked for (DownloadRequest), how it's
// getting on (DownloadItem), and what it tells the app (DownloadEvent).

import Foundation

/// One file to fetch. The app chooses the id (unique within a manager) and where the finished
/// file goes, relative to the manager's files folder, so the record still points at the right
/// place after an app update moves the app's container.
public struct DownloadRequest: Codable, Sendable, Hashable {
    public var id: String
    public var url: URL
    /// Relative to the manager's `filesDirectory` ("person/book-12/track-1.mp3"). Folders are made as needed.
    public var destination: String
    /// The size the app expects, when it knows it: shown before the first byte, and passed to
    /// iOS (`countOfBytesClientExpectsToReceive`) to schedule background work.
    public var expectedBytes: Int64?
    /// Downloads that belong together (a book's tracks), for counting and cancelling them as one.
    public var group: String?
    /// False: waits for a network that isn't expensive (cellular, a personal hotspot). A
    /// background session's own configuration can't change once it's made, so this is per request.
    public var allowsExpensiveNetworkAccess: Bool
    /// False: waits while Low Data Mode is on.
    public var allowsConstrainedNetworkAccess: Bool
    /// False: never uses a cellular interface at all, hotspot or not (stricter than
    /// `allowsExpensiveNetworkAccess`, which a phone may not apply to every cellular network).
    public var allowsCellularAccess: Bool
    /// False (the default): a 2xx answer whose type is `text/html` isn't kept as the file. A
    /// sign-in page after a redirect is the usual cause.
    public var acceptsHTML: Bool
    /// Extra request headers. Background tasks keep the headers they were made with, even when
    /// they're retried or resumed days later, so don't put an expiring token here: sign the URL.
    public var headers: [String: String]
    /// The app's own notes, kept with the record (who it's for, what kind of file).
    public var userInfo: [String: String]

    public init(id: String, url: URL, destination: String, expectedBytes: Int64? = nil, group: String? = nil,
                allowsExpensiveNetworkAccess: Bool = true, allowsConstrainedNetworkAccess: Bool = true,
                allowsCellularAccess: Bool = true, acceptsHTML: Bool = false,
                headers: [String: String] = [:], userInfo: [String: String] = [:]) {
        self.id = id
        self.url = url
        self.destination = destination
        self.expectedBytes = expectedBytes
        self.group = group
        self.allowsExpensiveNetworkAccess = allowsExpensiveNetworkAccess
        self.allowsConstrainedNetworkAccess = allowsConstrainedNetworkAccess
        self.allowsCellularAccess = allowsCellularAccess
        self.acceptsHTML = acceptsHTML
        self.headers = headers
        self.userInfo = userInfo
    }

    enum CodingKeys: String, CodingKey {
        case id, url, destination, expectedBytes, group, allowsExpensiveNetworkAccess, allowsConstrainedNetworkAccess,
             allowsCellularAccess, acceptsHTML, headers, userInfo
    }

    /// Records written by an older or newer version still read: anything but the id, URL and
    /// destination has a default.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        url = try c.decode(URL.self, forKey: .url)
        destination = try c.decode(String.self, forKey: .destination)
        expectedBytes = try? c.decodeIfPresent(Int64.self, forKey: .expectedBytes)
        group = try? c.decodeIfPresent(String.self, forKey: .group)
        allowsExpensiveNetworkAccess = (try? c.decodeIfPresent(Bool.self, forKey: .allowsExpensiveNetworkAccess)) ?? true
        allowsConstrainedNetworkAccess = (try? c.decodeIfPresent(Bool.self, forKey: .allowsConstrainedNetworkAccess)) ?? true
        allowsCellularAccess = (try? c.decodeIfPresent(Bool.self, forKey: .allowsCellularAccess)) ?? true
        acceptsHTML = (try? c.decodeIfPresent(Bool.self, forKey: .acceptsHTML)) ?? false
        headers = (try? c.decodeIfPresent([String: String].self, forKey: .headers)) ?? [:]
        userInfo = (try? c.decodeIfPresent([String: String].self, forKey: .userInfo)) ?? [:]
    }
}

public enum DownloadState: String, Codable, Sendable, Hashable {
    /// A task is running (or waiting for a network it's allowed to use).
    case running
    /// Paused by the app; resumes from where it stopped.
    case paused
    /// Stopped after an error that retrying didn't fix. `resume(_:)` tries again.
    case failed
    /// The file is in place.
    case finished
}

/// Why a download stopped.
public enum DownloadFailure: Codable, Sendable, Hashable {
    /// The server answered with this status and no file (after asking the app for a fresh URL,
    /// for 401, 403 and 410).
    case http(Int)
    /// The connection failed more times in a row than the retry limit (URLError code).
    case network(Int)
    /// The file couldn't be put in place (no space, a bad destination).
    case file(String)
    /// A 2xx answer that wasn't the file: a web page (see `acceptsHTML`), or, with no
    /// Content-Length, a body whose size isn't the request's `expectedBytes`.
    case unexpectedBody(String)
}

/// One download as the manager knows it.
public struct DownloadItem: Codable, Sendable, Hashable, Identifiable {
    public var request: DownloadRequest
    public var state: DownloadState
    public var bytesWritten: Int64
    /// From the response once it's started, else the request's `expectedBytes`.
    public var bytesExpected: Int64?
    public var failure: DownloadFailure?
    /// Failed attempts in a row (reset when bytes arrive).
    public var attempts: Int
    /// Fresh URLs asked of the app in a row (401, 403, 410).
    public var refreshes: Int
    /// Times in a row it has stopped as `.failed` (reset when it finishes), for an app that
    /// resumes failed downloads later with a back-off of its own.
    public var failures: Int
    /// Resume data is kept for it, so it carries on from `bytesWritten`.
    public var resumable: Bool
    /// The finished file's ETag or Last-Modified, as the server sent them.
    public var validator: String?
    public var createdAt: Date
    public var updatedAt: Date
    public var finishedAt: Date?

    public var id: String { request.id }

    public init(request: DownloadRequest, now: Date = Date()) {
        self.request = request
        state = .running
        bytesWritten = 0
        bytesExpected = request.expectedBytes
        attempts = 0
        refreshes = 0
        failures = 0
        resumable = false
        createdAt = now
        updatedAt = now
    }

    enum CodingKeys: String, CodingKey {
        case request, state, bytesWritten, bytesExpected, failure, attempts, refreshes, failures, resumable, validator,
             createdAt, updatedAt, finishedAt
    }

    /// Older and newer records still read: anything but the request and state has a default,
    /// and a failure this version doesn't know reads as none.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        request = try c.decode(DownloadRequest.self, forKey: .request)
        state = try c.decode(DownloadState.self, forKey: .state)
        bytesWritten = (try? c.decodeIfPresent(Int64.self, forKey: .bytesWritten)) ?? 0
        bytesExpected = try? c.decodeIfPresent(Int64.self, forKey: .bytesExpected)
        failure = try? c.decodeIfPresent(DownloadFailure.self, forKey: .failure)
        attempts = (try? c.decodeIfPresent(Int.self, forKey: .attempts)) ?? 0
        refreshes = (try? c.decodeIfPresent(Int.self, forKey: .refreshes)) ?? 0
        failures = (try? c.decodeIfPresent(Int.self, forKey: .failures)) ?? 0
        resumable = (try? c.decodeIfPresent(Bool.self, forKey: .resumable)) ?? false
        validator = try? c.decodeIfPresent(String.self, forKey: .validator)
        let now = Date()
        createdAt = (try? c.decodeIfPresent(Date.self, forKey: .createdAt)) ?? now
        updatedAt = (try? c.decodeIfPresent(Date.self, forKey: .updatedAt)) ?? createdAt
        finishedAt = try? c.decodeIfPresent(Date.self, forKey: .finishedAt)
    }

    /// 0…1, when the size is known.
    public var fraction: Double? {
        if state == .finished { return 1 }
        guard let bytesExpected, bytesExpected > 0 else { return nil }
        return min(1, max(0, Double(bytesWritten) / Double(bytesExpected)))
    }

    /// Bytes still to come, when the size is known.
    public var bytesLeft: Int64? {
        if state == .finished { return 0 }
        return bytesExpected.map { max(0, $0 - bytesWritten) }
    }
}

/// What the manager tells the app, on `events`. Every change is also in `items()`, so an app
/// that wasn't listening (relaunched in the background), or one that fell more than the
/// stream's buffer behind, loses nothing by reading `items()` again.
public enum DownloadEvent: Sendable, Equatable {
    /// Bytes arrived (at most every `progressInterval` per download).
    case progress(DownloadItem)
    /// The file is at `file`.
    case finished(DownloadItem, file: URL)
    case paused(DownloadItem)
    /// Started again after a pause, a failure, a fresh URL or a relaunch.
    case resumed(DownloadItem)
    case failed(DownloadItem)
    /// Cancelled, or forgotten after finishing.
    case removed(id: String)
}
