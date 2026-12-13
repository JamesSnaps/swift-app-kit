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
    /// Extra request headers. Background tasks keep the headers they were made with, even when
    /// they're retried or resumed days later, so don't put an expiring token here: sign the URL.
    public var headers: [String: String]
    /// The app's own notes, kept with the record (who it's for, what kind of file).
    public var userInfo: [String: String]

    public init(id: String, url: URL, destination: String, expectedBytes: Int64? = nil, group: String? = nil,
                allowsExpensiveNetworkAccess: Bool = true, allowsConstrainedNetworkAccess: Bool = true,
                headers: [String: String] = [:], userInfo: [String: String] = [:]) {
        self.id = id
        self.url = url
        self.destination = destination
        self.expectedBytes = expectedBytes
        self.group = group
        self.allowsExpensiveNetworkAccess = allowsExpensiveNetworkAccess
        self.allowsConstrainedNetworkAccess = allowsConstrainedNetworkAccess
        self.headers = headers
        self.userInfo = userInfo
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
        resumable = false
        createdAt = now
        updatedAt = now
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
/// that wasn't listening (relaunched in the background) loses nothing.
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
