// Background downloads that carry on while the app is suspended or closed, resume where they
// stopped, and land where the app asked even when it was relaunched in between.
//
//   let downloads = DownloadManager(
//       configuration: .init(identifier: "com.example.app.downloads"),
//       filesDirectory: support.appendingPathComponent("Downloads"),
//       stateDirectory: support.appendingPathComponent("DownloadState"),
//       refreshURL: { item in try? await api.freshLink(for: item.request.userInfo) })
//   await downloads.restore()                                     // at launch: reconnect to iOS's tasks
//   Task { for await event in downloads.events { … } }            // progress, finished, failed
//   downloads.start(DownloadRequest(id: "book-12/1", url: signedURL, destination: "book-12/1.mp3"))
//
// In the app delegate (before anything else touches the session):
//
//   func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
//                    completionHandler: @escaping () -> Void) {
//       _ = downloads.handleEvents(forBackgroundURLSession: identifier, completionHandler: completionHandler)
//   }
//
// How it works:
// - One URLSession per manager, a background one unless the configuration says otherwise, with
//   `sessionSendsLaunchEvents` and never `isDiscretionary` (that can hold a download back for
//   hours). One task per file; `taskDescription` is the download's id.
// - Every record is on disk (DownloadLedger). A finished task is matched to its record by
//   `taskDescription`, never by anything kept in memory, so a relaunched app (in the background,
//   before any screen) still puts the file in the right place. The file is moved before
//   `didFinishDownloadingTo` returns: iOS deletes the temporary file afterwards.
// - A response that isn't 2xx is never kept as the file. A 401, 403 or 410 asks the app for a
//   fresh URL (`refreshURL`; signed links expire) and starts that file again from the beginning,
//   as old resume data would ask with the old URL. Any other refusal (a 416, a 5xx) starts again
//   from the beginning too: once an error page has answered a resumed request, its resume data
//   points at a partial file the session no longer has.
// - A 2xx that isn't the file isn't kept either: a `text/html` page (a sign-in page after a
//   redirect) unless the request accepts HTML, or, when the answer had no Content-Length, a body
//   whose size isn't the request's `expectedBytes`. With a Content-Length, URLSession has already
//   checked the body against it, and the bytes that came are trusted over `expectedBytes`.
// - A finished file is moved aside first, then put in place and its record marked finished in
//   one step, so a pause or cancel racing the finish can't leave a file with no record (the app
//   may have deleted that file already) or a finished file marked paused.
// - A dropped connection keeps the resume data iOS gives (the server must send `ETag` or
//   `Last-Modified` and accept ranges) and carries on from there, `retryLimit` times in a row.
//   Pausing keeps resume data too.
// - `restore()` at launch: tasks iOS still has are reconnected, records whose task is gone (the
//   app was force-quit, or the session was new) are started again from their resume data, and
//   tasks with no record are cancelled, unless the records file was damaged (then nothing is
//   cancelled; the damaged file is kept aside).
// - The records are written in the order they changed: a write that's overtaken by a newer one
//   is skipped, so an older snapshot never lands last.

import Foundation
import Synchronization

public final class DownloadManager: NSObject, @unchecked Sendable {
    public struct Configuration: Sendable {
        /// The background session's identifier; also names the manager's records on disk.
        public var identifier: String
        /// A background session (the default). False: an ordinary session, for previews, a
        /// simulator's demo or tests, whose downloads stop with the app.
        public var background: Bool
        /// For a background session used from an app extension (the App Group's id).
        public var sharedContainerIdentifier: String?
        /// The session's own network rules. A request's are applied on top; the stricter wins.
        public var allowsExpensiveNetworkAccess: Bool
        public var allowsConstrainedNetworkAccess: Bool
        public var allowsCellularAccess: Bool
        /// Failures in a row (dropped connections, server errors) before a download stops.
        public var retryLimit: Int
        /// Fresh URLs in a row (401, 403, 410) before a download stops.
        public var refreshLimit: Int
        /// The wait before the first retry; it doubles each time, up to 30 seconds.
        public var retryDelay: TimeInterval
        /// The least time between two progress events for one download.
        public var progressInterval: TimeInterval
        /// Replaces the session configuration altogether (tests: one with `protocolClasses`, or
        /// a plain `.ephemeral`). Ignores `background` and the network rules above.
        public var sessionConfiguration: URLSessionConfiguration?

        public init(identifier: String, background: Bool = true, sharedContainerIdentifier: String? = nil,
                    allowsExpensiveNetworkAccess: Bool = true, allowsConstrainedNetworkAccess: Bool = true,
                    allowsCellularAccess: Bool = true, retryLimit: Int = 3, refreshLimit: Int = 2,
                    retryDelay: TimeInterval = 0.5, progressInterval: TimeInterval = 0.25, sessionConfiguration: URLSessionConfiguration? = nil) {
            self.identifier = identifier
            self.background = background
            self.sharedContainerIdentifier = sharedContainerIdentifier
            self.allowsExpensiveNetworkAccess = allowsExpensiveNetworkAccess
            self.allowsConstrainedNetworkAccess = allowsConstrainedNetworkAccess
            self.allowsCellularAccess = allowsCellularAccess
            self.retryLimit = retryLimit
            self.refreshLimit = refreshLimit
            self.retryDelay = retryDelay
            self.progressInterval = progressInterval
            self.sessionConfiguration = sessionConfiguration
        }
    }

    public let configuration: Configuration
    /// Where finished files go: each request's `destination` is relative to it.
    public let filesDirectory: URL
    /// Progress, completions and failures. One listener. Events wait for it until it comes, up
    /// to 2000; past that the oldest go, whatever they are, so a listener that fell behind (or
    /// came late) reads `items()` again: every change is there. Finishes when the manager is
    /// invalidated.
    public let events: AsyncStream<DownloadEvent>

    private let ledger: DownloadLedger
    private let refreshURL: (@Sendable (DownloadItem) async -> URL?)?
    private let continuation: AsyncStream<DownloadEvent>.Continuation
    private let state: Mutex<State>
    /// The newest snapshot of the records written so far (State.generation).
    private let written = Mutex<Int>(0)
    private var session: URLSession!
    private var restoring: Task<Void, Never>!

    private struct State {
        var items: [String: DownloadItem] = [:]
        /// Running tasks by download id.
        var tasks: [String: URLSessionDownloadTask] = [:]
        /// Started, its task not made yet: another start of it in the meantime does nothing.
        var launching: Set<String> = []
        /// Tasks the manager is stopping itself (pause, cancel, replace): their completion is
        /// expected and isn't a failure.
        var stopping: Set<Int> = []
        /// The HTTP status of a task whose body wasn't kept, for its completion to act on.
        var refused: [Int: Int] = [:]
        var lastProgress: [String: Date] = [:]
        /// The most bytes a download had reached when it last failed. Only bytes past it reset the
        /// failure count, so a server that keeps dropping a download it can't resume (no
        /// validators) is given up on after `retryLimit`, not retried for ever.
        var floors: [String: Int64] = [:]
        /// A 2xx task whose body wasn't the file, and why, for its completion to act on.
        var unexpected: [Int: String] = [:]
        /// Tasks made from resume data: if one fails at once with nothing to carry on from, the
        /// resume data was stale, and starting again from the beginning isn't counted as a retry.
        var fromResumeData: Set<Int> = []
        /// Counts changes to `items`, so the records on disk are never an older snapshot.
        var generation = 0
        /// The records file was there but couldn't be read: tasks with no record are left alone.
        var ledgerDamaged = false
        var backgroundCompletion: (@Sendable () -> Void)?
        /// The session said it had delivered everything before the app handed over its handler
        /// (`handleEvents` came late): the handler is called as soon as it comes.
        var eventsDrained = false
        /// `restore()` has reconnected to the session's tasks: until then, `start` only records,
        /// so a task iOS kept isn't started a second time.
        var restored = false
        /// Tests: stopped as if the app had been killed; nothing more is recorded.
        var dead = false
    }

    /// `stateDirectory` holds the records and resume data (keep it out of Caches too).
    /// `refreshURL` gives a fresh URL for a download whose URL was refused (401, 403, 410),
    /// or nil to let it fail.
    public init(configuration: Configuration, filesDirectory: URL, stateDirectory: URL,
                refreshURL: (@Sendable (DownloadItem) async -> URL?)? = nil) {
        self.configuration = configuration
        self.filesDirectory = filesDirectory
        self.refreshURL = refreshURL
        ledger = DownloadLedger(directory: stateDirectory, name: configuration.identifier)
        let loaded = ledger.load()
        state = Mutex(State(items: loaded.items, ledgerDamaged: loaded.damaged))
        (events, continuation) = AsyncStream.makeStream(of: DownloadEvent.self, bufferingPolicy: .bufferingNewest(2000))
        super.init()
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.name = "DownloadKit " + configuration.identifier
        session = URLSession(configuration: Self.sessionConfiguration(configuration), delegate: self, delegateQueue: queue)
        restoring = Task { await self.reconnect() }
    }

    static func sessionConfiguration(_ c: Configuration) -> URLSessionConfiguration {
        if let custom = c.sessionConfiguration { return custom }
        let config = c.background ? URLSessionConfiguration.background(withIdentifier: c.identifier) : .default
        if c.background {
            config.sessionSendsLaunchEvents = true
            config.isDiscretionary = false
            config.sharedContainerIdentifier = c.sharedContainerIdentifier
        }
        config.allowsExpensiveNetworkAccess = c.allowsExpensiveNetworkAccess
        config.allowsConstrainedNetworkAccess = c.allowsConstrainedNetworkAccess
        config.allowsCellularAccess = c.allowsCellularAccess
        config.waitsForConnectivity = true
        // The files are the cache: nothing in URLCache too.
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return config
    }

    // MARK: Reading

    /// Every download the manager has a record of, oldest first.
    public func items() -> [DownloadItem] {
        state.withLock { $0.items.values.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) } }
    }

    public func item(_ id: String) -> DownloadItem? {
        state.withLock { $0.items[id] }
    }

    /// Where a request's finished file goes.
    public func fileURL(for request: DownloadRequest) -> URL {
        filesDirectory.appendingPathComponent(request.destination)
    }

    /// The finished file, if it's there.
    public func finishedFile(_ id: String) -> URL? {
        guard let item = item(id), item.state == .finished else { return nil }
        let url = fileURL(for: item.request)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// What the downloads add up to: finished bytes, bytes still to come (when sizes are known),
    /// and both by group.
    public func accounting() -> DownloadAccounting {
        var out = DownloadAccounting()
        for item in items() {
            let group = item.request.group ?? ""
            var entry = out.groups[group] ?? .init()
            if item.state == .finished {
                let bytes = max(item.bytesWritten, item.bytesExpected ?? 0)
                out.finishedBytes += bytes
                entry.finishedBytes += bytes
            } else {
                let left = item.bytesLeft ?? 0
                out.pendingBytes += left
                entry.pendingBytes += left
                entry.active += 1
            }
            out.groups[group] = entry
        }
        return out
    }

    // MARK: Starting and stopping

    /// Starts a download, or carries on with it: one already running is left alone, a paused
    /// or failed one resumes (with this request's URL and network rules), and a finished one
    /// whose file is still there does nothing. A finished one whose file has gone starts again.
    public func start(_ request: DownloadRequest) {
        let now = Date()
        let action: Action = state.withLock { s in
            guard !s.dead else { return .none }
            let launchNow = s.restored
            if var existing = s.items[request.id] {
                switch existing.state {
                case .running where s.tasks[request.id] != nil || s.launching.contains(request.id):
                    return .none
                case .finished where FileManager.default.fileExists(atPath: fileURL(for: existing.request).path):
                    return .none
                case .finished:
                    existing = DownloadItem(request: request, now: now)
                default:
                    // Resume data carries the request it was made with, network rules included.
                    let changedURL = existing.request.url != request.url
                        || existing.request.allowsExpensiveNetworkAccess != request.allowsExpensiveNetworkAccess
                        || existing.request.allowsConstrainedNetworkAccess != request.allowsConstrainedNetworkAccess
                        || existing.request.allowsCellularAccess != request.allowsCellularAccess
                    existing.request = request
                    if existing.bytesExpected == nil { existing.bytesExpected = request.expectedBytes }
                    existing.state = .running
                    existing.failure = nil
                    existing.attempts = 0
                    existing.refreshes = 0
                    existing.updatedAt = now
                    // Resume data asks again with the URL and rules it was made with: an expired link
                    // stays expired, and a download let onto mobile data would still wait for Wi‑Fi.
                    if changedURL, existing.resumable {
                        existing.resumable = false
                        existing.bytesWritten = 0
                        ledger.removeResumeData(request.id)
                    }
                }
                s.items[request.id] = existing
            } else {
                s.items[request.id] = DownloadItem(request: request, now: now)
            }
            if launchNow { s.launching.insert(request.id) }
            return launchNow ? .launch : .record
        }
        guard action != .none else { return }
        persist()
        if action == .launch { launch(request.id, resumed: false) }
    }

    /// Pauses a running download, keeping what's come so far.
    public func pause(_ id: String) async {
        guard let task = state.withLock({ s -> URLSessionDownloadTask? in
            guard s.items[id]?.state == .running, let task = s.tasks[id] else { return nil }
            s.stopping.insert(task.taskIdentifier)
            return task
        }) else { return }
        let data = await task.cancelByProducingResumeData()
        // Meanwhile it may have finished (the finish wins), been cancelled, or been started
        // again with another task: then there's nothing to pause, and no resume data to keep.
        let paused: DownloadItem? = state.withLock { s in
            guard s.tasks[id] === task else { return nil }
            s.tasks[id] = nil
            guard var item = s.items[id], item.state == .running else { return nil }
            item.state = .paused
            item.resumable = data != nil
            item.updatedAt = Date()
            s.items[id] = item
            return item
        }
        guard let paused else { return }
        if let data { ledger.saveResumeData(data, for: id) } else { ledger.removeResumeData(id) }
        persist()
        continuation.yield(.paused(paused))
    }

    /// Carries on with a paused or failed download.
    public func resume(_ id: String) {
        guard let request = state.withLock({ s -> DownloadRequest? in
            guard let item = s.items[id], item.state == .paused || item.state == .failed else { return nil }
            return item.request
        }) else { return }
        start(request)
    }

    /// Stops a download and forgets it: its task, resume data and record. A finished file is
    /// left alone (it's the app's now); delete it yourself.
    public func cancel(_ id: String) {
        let task: URLSessionDownloadTask? = state.withLock { s in
            let task = s.tasks.removeValue(forKey: id)
            if let task { s.stopping.insert(task.taskIdentifier) }
            s.items[id] = nil
            s.lastProgress[id] = nil
            return task
        }
        task?.cancel()
        ledger.removeResumeData(id)
        persist()
        continuation.yield(.removed(id: id))
    }

    /// Cancels every download in a group (a book's tracks).
    public func cancel(group: String) {
        for item in items() where item.request.group == group { cancel(item.id) }
    }

    /// Cancels everything (signing out, someone else signing in).
    public func cancelAll() {
        for item in items() { cancel(item.id) }
    }

    /// Drops a finished download's record once the app has taken the file over. Its file stays.
    public func forget(_ id: String) {
        let removed = state.withLock { s -> Bool in
            guard s.items[id]?.state == .finished else { return false }
            s.items[id] = nil
            return true
        }
        if removed {
            persist()
            continuation.yield(.removed(id: id))
        }
    }

    // MARK: Launching

    /// Waits until the manager has reconnected to the tasks iOS kept (it starts doing that when
    /// it's made): what lost its task has been started again, and tasks nobody has a record of
    /// are cancelled. Downloads started before then begin once it's done.
    public func restore() async {
        await restoring.value
    }

    private func reconnect() async {
        let tasks = await session.allTasks
        let byIdentifier = Dictionary(tasks.map { ($0.taskIdentifier, $0) }, uniquingKeysWith: { a, _ in a })
        let snapshots = tasks.map { ReconnectPlan.Snapshot(identifier: $0.taskIdentifier, id: $0.taskDescription, state: $0.state,
                                                        download: $0 is URLSessionDownloadTask) }
        let plan: ReconnectPlan = state.withLock { s in
            let running = Set(s.items.values.filter { $0.state == .running }.map(\.id))
            let plan = ReconnectPlan.make(tasks: snapshots, running: running, attached: Set(s.tasks.keys), keepOrphans: s.ledgerDamaged)
            for (id, identifier) in plan.attach {
                guard let download = byIdentifier[identifier] as? URLSessionDownloadTask else { continue }
                s.tasks[id] = download
                if download.state == .suspended { download.resume() }
            }
            for identifier in plan.orphans { s.stopping.insert(identifier) }
            s.restored = true
            return plan
        }
        for identifier in plan.orphans { byIdentifier[identifier]?.cancel() }
        for id in plan.restart { launch(id, resumed: true) }
        let finishing = plan.finishing
        if !finishing.isEmpty {
            // If those events never come, start the records again.
            Task {
                try? await Task.sleep(for: .seconds(10))
                for id in finishing where self.state.withLock({ $0.items[id]?.state == .running && $0.tasks[id] == nil }) {
                    self.launch(id, resumed: true)
                }
            }
        }
    }

    /// From the app delegate's `application(_:handleEventsForBackgroundURLSession:completionHandler:)`.
    /// False when the identifier isn't this manager's. The handler is called once the session
    /// has delivered every event (`urlSessionDidFinishEvents`), on the main queue.
    public func handleEvents(forBackgroundURLSession identifier: String, completionHandler: @escaping @Sendable () -> Void) -> Bool {
        guard identifier == configuration.identifier else { return false }
        let drained = state.withLock { s -> Bool in
            guard !s.eventsDrained else {
                s.eventsDrained = false
                return true
            }
            s.backgroundCompletion = completionHandler
            return false
        }
        if drained { DispatchQueue.main.async { completionHandler() } }
        return true
    }

    /// Stops listening to the session for good (tests: as if the app had been killed, leaving
    /// the records as they were).
    public func invalidate() {
        state.withLock { s in
            s.dead = true
            s.tasks = [:]
        }
        session.invalidateAndCancel()
        continuation.finish()
    }

    private enum Action { case none, record, launch }

    /// Makes and starts the task for a record: from its resume data if there is some.
    private func launch(_ id: String, resumed: Bool) {
        defer { _ = state.withLock { $0.launching.remove(id) } }
        guard let item = item(id) else { return }
        let task: URLSessionDownloadTask
        var fromResumeData = false
        if item.resumable, let data = ledger.resumeData(id) {
            task = session.downloadTask(withResumeData: data)
            fromResumeData = true
        } else {
            if item.resumable { mark(id) { $0.resumable = false; $0.bytesWritten = 0 } }
            var request = URLRequest(url: item.request.url)
            request.allowsExpensiveNetworkAccess = item.request.allowsExpensiveNetworkAccess
            request.allowsConstrainedNetworkAccess = item.request.allowsConstrainedNetworkAccess
            request.allowsCellularAccess = item.request.allowsCellularAccess
            for (name, value) in item.request.headers { request.setValue(value, forHTTPHeaderField: name) }
            task = session.downloadTask(with: request)
        }
        task.taskDescription = id
        if let expected = item.bytesExpected ?? item.request.expectedBytes, expected > 0 {
            task.countOfBytesClientExpectsToReceive = max(0, expected - item.bytesWritten)
        }
        let started: DownloadItem? = state.withLock { s in
            guard !s.dead, var current = s.items[id], current.state == .running else { return nil }
            if let old = s.tasks[id] {
                s.stopping.insert(old.taskIdentifier)
                old.cancel()
            }
            s.tasks[id] = task
            if fromResumeData { s.fromResumeData.insert(task.taskIdentifier) }
            current.updatedAt = Date()
            s.items[id] = current
            s.generation += 1
            return current
        }
        guard let started else { return }
        task.resume()
        if resumed { continuation.yield(.resumed(started)) }
    }

    @discardableResult
    private func mark(_ id: String, _ change: (inout DownloadItem) -> Void) -> DownloadItem? {
        let changed: DownloadItem? = state.withLock { s in
            guard var item = s.items[id] else { return nil }
            change(&item)
            item.updatedAt = Date()
            s.items[id] = item
            s.generation += 1
            return item
        }
        if changed != nil { persist() }
        return changed
    }

    /// Writes the records as they are now. Two writes racing each other can't leave the older
    /// snapshot on disk: each takes a generation with its snapshot, and one that's been
    /// overtaken by a newer write is skipped.
    private func persist() {
        guard let (snapshot, generation) = state.withLock({ s -> ([String: DownloadItem], Int)? in
            guard !s.dead else { return nil }
            s.generation += 1
            return (s.items, s.generation)
        }) else { return }
        written.withLock { newest in
            guard generation > newest else { return }
            ledger.save(snapshot)
            newest = generation
        }
    }

    /// The record a task belongs to, by its description, while the manager is alive.
    private func record(for task: URLSessionTask) -> DownloadItem? {
        guard let id = task.taskDescription else { return nil }
        return state.withLock { s in s.dead ? nil : s.items[id] }
    }

    private static func validator(_ response: HTTPURLResponse) -> String? {
        response.value(forHTTPHeaderField: "ETag") ?? response.value(forHTTPHeaderField: "Last-Modified")
    }

    /// A task finished with an error, or with a refused status: try again, ask for a fresh URL,
    /// or stop.
    private func settle(_ task: URLSessionTask, error: Error?) {
        guard let id = task.taskDescription else { return }
        let (expected, refused, unexpected, fromResumeData): (Bool, Int?, String?, Bool) = state.withLock { s in
            let expected = s.stopping.remove(task.taskIdentifier) != nil
            let refused = s.refused.removeValue(forKey: task.taskIdentifier)
            let unexpected = s.unexpected.removeValue(forKey: task.taskIdentifier)
            let fromResumeData = s.fromResumeData.remove(task.taskIdentifier) != nil
            if !expected, s.tasks[id] === task { s.tasks[id] = nil }
            return (expected, refused, unexpected, fromResumeData)
        }
        guard !expected, let item = record(for: task), item.state == .running else { return }
        if let reason = unexpected {
            // Not the file: whatever came is no use to carry on from.
            ledger.removeResumeData(id)
            return retry(id, failure: .unexpectedBody(reason), fresh: true)
        }
        if let status = refused {
            switch status {
            case 401, 403, 410:
                guard let refreshURL, item.refreshes < configuration.refreshLimit else {
                    return fail(id, .http(status))
                }
                mark(id) { $0.refreshes += 1 }
                Task {
                    guard let url = await refreshURL(item) else { return self.fail(id, .http(status)) }
                    // A fresh URL starts the file again: resume data would ask with the old one.
                    self.ledger.removeResumeData(id)
                    self.mark(id) { $0.request.url = url; $0.resumable = false; $0.bytesWritten = 0 }
                    self.launch(id, resumed: true)
                }
            default:
                // 416: the ranges no longer fit the file (it changed). Anything else (a 5xx):
                // the error page took the place of the partial file the resume data points at.
                // Either way, from the beginning, rather than spend a retry on stale resume data.
                ledger.removeResumeData(id)
                retry(id, failure: .http(status), fresh: true)
            }
            return
        }
        guard let error else { return }
        let nsError = error as NSError
        if fromResumeData, task.response == nil, nsError.userInfo[NSURLSessionDownloadTaskResumeData] == nil,
           (error as? URLError)?.code != .cancelled {
            // The resume data couldn't be used (its partial file has gone): start again from the
            // beginning now, without counting it as a failed attempt.
            ledger.removeResumeData(id)
            mark(id) { $0.resumable = false; $0.bytesWritten = 0 }
            return launch(id, resumed: true)
        }
        state.withLock { s in
            if let reached = s.items[id]?.bytesWritten { s.floors[id] = max(s.floors[id] ?? 0, reached) }
        }
        if let data = nsError.userInfo[NSURLSessionDownloadTaskResumeData] as? Data {
            ledger.saveResumeData(data, for: id)
            mark(id) { $0.resumable = true }
        } else {
            // Nothing to carry on from (older resume data may point at a file that's gone).
            ledger.removeResumeData(id)
            mark(id) { $0.resumable = false; $0.bytesWritten = 0 }
        }
        retry(id, failure: .network((error as? URLError)?.code.rawValue ?? nsError.code), fresh: false)
    }

    private func retry(_ id: String, failure: DownloadFailure, fresh: Bool) {
        state.withLock { s in
            if let reached = s.items[id]?.bytesWritten { s.floors[id] = max(s.floors[id] ?? 0, reached) }
        }
        if fresh { ledger.removeResumeData(id) }
        guard let item = mark(id, { $0.attempts += 1; if fresh { $0.resumable = false; $0.bytesWritten = 0 } }) else { return }
        guard item.attempts <= configuration.retryLimit else { return fail(id, failure) }
        // A short wait, longer each time: an outage shouldn't be hammered.
        let delay = min(30, configuration.retryDelay * pow(2, Double(item.attempts - 1)))
        Task {
            try? await Task.sleep(for: .seconds(delay))
            guard self.item(id)?.state == .running else { return }
            self.launch(id, resumed: true)
        }
    }

    private func fail(_ id: String, _ failure: DownloadFailure) {
        if let failed = mark(id, { $0.state = .failed; $0.failure = failure; $0.failures += 1 }) {
            continuation.yield(.failed(failed))
        }
    }
}

/// What a manager's downloads add up to.
public struct DownloadAccounting: Sendable, Hashable {
    public struct Group: Sendable, Hashable {
        public var finishedBytes: Int64 = 0
        public var pendingBytes: Int64 = 0
        /// Downloads not finished yet (running, paused or failed).
        public var active = 0
    }

    /// Bytes of finished files, by their records.
    public var finishedBytes: Int64 = 0
    /// Bytes still to come for downloads not finished (where their sizes are known).
    public var pendingBytes: Int64 = 0
    /// By request group ("" for none).
    public var groups: [String: Group] = [:]
}

// MARK: URLSessionDownloadDelegate

extension DownloadManager: URLSessionDownloadDelegate {
    public func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                           totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let id = downloadTask.taskDescription else { return }
        let now = Date()
        let update: DownloadItem? = state.withLock { s in
            guard !s.dead, var item = s.items[id], item.state == .running else { return nil }
            // A resumed task counts from where it carried on: its totals include the earlier bytes.
            item.bytesWritten = totalBytesWritten
            if totalBytesExpectedToWrite > 0 { item.bytesExpected = totalBytesExpectedToWrite }
            // Bytes of the file past where it last failed (not an error page, not the same
            // bytes again from the start) mean it's getting somewhere again.
            if let status = (downloadTask.response as? HTTPURLResponse)?.statusCode, (200..<300).contains(status),
               totalBytesWritten > (s.floors[id] ?? -1) {
                item.attempts = 0
            }
            s.items[id] = item
            if let last = s.lastProgress[id], now.timeIntervalSince(last) < configuration.progressInterval { return nil }
            s.lastProgress[id] = now
            return item
        }
        if let update { continuation.yield(.progress(update)) }
    }

    public func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didResumeAtOffset fileOffset: Int64,
                           expectedTotalBytes: Int64) {
        guard let id = downloadTask.taskDescription else { return }
        state.withLock { s in
            guard var item = s.items[id] else { return }
            item.bytesWritten = fileOffset
            if expectedTotalBytes > 0 { item.bytesExpected = expectedTotalBytes }
            s.items[id] = item
        }
    }

    public func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let item = record(for: downloadTask), item.state == .running else { return }
        let id = item.id
        let response = downloadTask.response as? HTTPURLResponse
        let status = response?.statusCode ?? 200
        guard (200..<300).contains(status) else {
            // An error page, not the file: never kept. `didCompleteWithError` decides what next.
            state.withLock { $0.refused[downloadTask.taskIdentifier] = status }
            return
        }
        if let reason = Self.notTheFile(response: response, file: location, request: item.request) {
            state.withLock { $0.unexpected[downloadTask.taskIdentifier] = reason }
            return
        }
        // The temporary file goes when this returns: move it beside its place now. It's put in
        // place, and the record marked finished, only if the record still wants this task's file.
        let destination = fileURL(for: item.request)
        let staged = destination.deletingLastPathComponent()
            .appendingPathComponent("." + destination.lastPathComponent + "." + UUID().uuidString + ".incoming")
        do {
            try DownloadStorage.prepare(folder: destination.deletingLastPathComponent())
            try FileManager.default.moveItem(at: location, to: staged)
        } catch {
            _ = state.withLock { $0.stopping.insert(downloadTask.taskIdentifier) }
            fail(id, .file(error.localizedDescription))
            return
        }
        DownloadStorage.protectUntilFirstUnlock(staged)
        DownloadStorage.excludeFromBackup(staged)
        let size = DownloadStorage.size(of: staged)
        let validator = response.flatMap(Self.validator)
        let outcome: FinishOutcome = state.withLock { s in
            // Cancelled, paused into a new task, or replaced since: this file isn't wanted.
            guard !s.dead, var current = s.items[id], current.state == .running,
                  s.tasks[id] == nil || s.tasks[id] === downloadTask else { return .discard }
            do {
                if FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.removeItem(at: destination) }
                try FileManager.default.moveItem(at: staged, to: destination)
            } catch {
                return .failed(error.localizedDescription)
            }
            current.state = .finished
            current.bytesWritten = size
            current.bytesExpected = size
            current.failure = nil
            current.attempts = 0
            current.refreshes = 0
            current.failures = 0
            current.resumable = false
            current.finishedAt = Date()
            current.updatedAt = Date()
            current.validator = validator
            s.items[id] = current
            s.generation += 1
            s.stopping.insert(downloadTask.taskIdentifier)
            if s.tasks[id] === downloadTask { s.tasks[id] = nil }
            s.lastProgress[id] = nil
            s.floors[id] = nil
            return .finished(current)
        }
        switch outcome {
        case .discard:
            try? FileManager.default.removeItem(at: staged)
        case .failed(let message):
            try? FileManager.default.removeItem(at: staged)
            _ = state.withLock { $0.stopping.insert(downloadTask.taskIdentifier) }
            fail(id, .file(message))
        case .finished(let finished):
            ledger.removeResumeData(id)
            persist()
            continuation.yield(.finished(finished, file: destination))
        }
    }

    private enum FinishOutcome {
        case finished(DownloadItem)
        case discard
        case failed(String)
    }

    /// Why a 2xx body isn't the file, or nil when it is (see the notes at the top).
    static func notTheFile(response: HTTPURLResponse?, file: URL, request: DownloadRequest) -> String? {
        if !request.acceptsHTML, response?.mimeType?.lowercased() == "text/html" {
            return "A web page came instead of the file"
        }
        if (response?.expectedContentLength ?? -1) < 0, let expected = request.expectedBytes, expected > 0 {
            let size = DownloadStorage.size(of: file)
            // A little leeway for a size recorded slightly differently; a cut-off body or a page
            // is far outside it.
            if abs(size - expected) > max(4096, expected / 200) {
                return "\(size) bytes came of the \(expected) expected, with no length to say that was all"
            }
        }
        return nil
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        state.withLock { $0.eventsDrained = false }
        settle(task, error: error)
    }

    public func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        let completion = state.withLock { s -> (@Sendable () -> Void)? in
            defer { s.backgroundCompletion = nil }
            s.eventsDrained = s.backgroundCompletion == nil
            return s.backgroundCompletion
        }
        guard let completion else { return }
        DispatchQueue.main.async { completion() }
    }
}

/// What `restore()` does with the tasks a session still has (pure, for tests).
struct ReconnectPlan: Equatable {
    struct Snapshot: Equatable {
        var identifier: Int
        var id: String?
        var state: URLSessionTask.State
        var download: Bool
    }

    /// Running tasks taken back, by download id.
    var attach: [String: Int] = [:]
    /// Finished while the app was gone: their events are on their way, so they aren't started again yet.
    var finishing: [String] = []
    /// Running records with no task: started again.
    var restart: [String] = []
    /// Tasks with no running record (or a second task for one): cancelled.
    var orphans: [Int] = []

    /// `running`: the ids of running records; `attached`: ids that already have a task;
    /// `keepOrphans`: the records couldn't be read, so tasks without one are left alone.
    static func make(tasks: [Snapshot], running: Set<String>, attached: Set<String>, keepOrphans: Bool) -> ReconnectPlan {
        var plan = ReconnectPlan()
        var live = Set<String>()
        for task in tasks {
            if task.state == .completed, let id = task.id, running.contains(id), !live.contains(id) {
                live.insert(id)
                plan.finishing.append(id)
                continue
            }
            guard task.download, let id = task.id, running.contains(id), !live.contains(id),
                  task.state == .running || task.state == .suspended else {
                if task.state != .completed && task.state != .canceling && !keepOrphans { plan.orphans.append(task.identifier) }
                continue
            }
            live.insert(id)
            plan.attach[id] = task.identifier
        }
        plan.restart = running.filter { !live.contains($0) && !attached.contains($0) }.sorted()
        return plan
    }
}
