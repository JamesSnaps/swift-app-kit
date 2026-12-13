// DownloadManager against a real HTTP server on 127.0.0.1 (TestServer), with an ordinary
// URLSession in place of the background one (a test process can't be relaunched by iOS): files
// land where they were asked to, a dropped connection carries on from where it stopped with a
// Range request, pause keeps what came, an expired link gets a fresh one and an error page is
// never kept as the file, and a second manager over the same records (the app relaunched)
// finishes what the first started.

import Foundation
import Testing
@testable import DownloadKit

@Suite(.serialized) struct DownloadManagerTests {
    /// Collects a manager's events.
    final class Events: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [DownloadEvent] = []
        private var task: Task<Void, Never>?

        init(_ manager: DownloadManager) {
            task = Task { [weak self] in
                for await event in manager.events { self?.lock.withLock { self?.list.append(event) } }
            }
        }

        var all: [DownloadEvent] { lock.withLock { list } }

        func finished(_ id: String) -> Bool {
            all.contains { if case .finished(let item, _) = $0 { item.id == id } else { false } }
        }

        func failed(_ id: String) -> DownloadItem? {
            for event in all { if case .failed(let item) = event, item.id == id { return item } }
            return nil
        }

        func progressed(_ id: String) -> Int64 {
            all.reduce(0) { most, event in
                if case .progress(let item) = event, item.id == id { max(most, item.bytesWritten) } else { most }
            }
        }

        func removed(_ id: String) -> Bool {
            all.contains { if case .removed(let gone) = $0 { gone == id } else { false } }
        }

        deinit { task?.cancel() }
    }

    struct Fixture {
        let server: TestServer
        let root: URL
        var files: URL { root.appendingPathComponent("files") }
        var state: URL { root.appendingPathComponent("state") }

        func manager(_ identifier: String = "test.downloads", retryLimit: Int = 3,
                     refreshURL: (@Sendable (DownloadItem) async -> URL?)? = nil) -> DownloadManager {
            DownloadManager(configuration: .init(identifier: identifier, background: false, retryLimit: retryLimit,
                                                 retryDelay: 0.05, progressInterval: 0, sessionConfiguration: .ephemeral),
                            filesDirectory: files, stateDirectory: state, refreshURL: refreshURL)
        }

        func cleanUp() {
            server.stop()
            try? FileManager.default.removeItem(at: root)
        }
    }

    func fixture() async throws -> Fixture {
        let server = try TestServer()
        try await server.start()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("downloadkit-\(UUID().uuidString)")
        return Fixture(server: server, root: root)
    }

    static func bytes(_ count: Int, seed: UInt8 = 7) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ Int(seed)) })
    }

    /// Polls until `condition` holds, or fails the test after `seconds`.
    func wait(_ what: String, seconds: Double = 15, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else {
                Issue.record("Timed out waiting for \(what)")
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    // MARK: Downloading

    @Test func aFileLandsWhereItWasAskedToWithProgressOnTheWay() async throws {
        let f = try await fixture()
        defer { f.cleanUp() }
        let data = Self.bytes(300_000)
        f.server.serve("/book/1.mp3", data)
        f.server.pace(bytes: 50_000, pause: 0.02)
        let downloads = f.manager()
        let events = Events(downloads)
        await downloads.restore()
        downloads.start(DownloadRequest(id: "book-1/1", url: f.server.url("/book/1.mp3"), destination: "someone/book-1/1.mp3",
                                        expectedBytes: 300_000, group: "book-1", userInfo: ["kind": "audio"]))
        try await wait("the file") { events.finished("book-1/1") }
        let file = f.files.appendingPathComponent("someone/book-1/1.mp3")
        #expect(try Data(contentsOf: file) == data)
        let item = try #require(downloads.item("book-1/1"))
        #expect(item.state == .finished)
        #expect(item.bytesWritten == 300_000)
        #expect(item.fraction == 1)
        #expect(item.validator == f.server.etag)
        #expect(item.request.userInfo["kind"] == "audio")
        #expect(events.progressed("book-1/1") > 0)
        #expect(downloads.finishedFile("book-1/1") == file)
        #expect((try file.resourceValues(forKeys: [.isExcludedFromBackupKey])).isExcludedFromBackup == true)
        // The record is on disk: a new manager over the same folder knows it's finished.
        let again = f.manager()
        await again.restore()
        #expect(again.item("book-1/1")?.state == .finished)
        // Starting it again does nothing while the file is there.
        again.start(DownloadRequest(id: "book-1/1", url: f.server.url("/book/1.mp3"), destination: "someone/book-1/1.mp3"))
        try await Task.sleep(for: .milliseconds(200))
        #expect(f.server.requests(for: "/book/1.mp3").count == 1)
        again.invalidate()
        downloads.invalidate()
    }

    @Test func aDroppedConnectionCarriesOnFromWhereItStoppedWithARangeRequest() async throws {
        let f = try await fixture()
        defer { f.cleanUp() }
        let data = Self.bytes(600_000, seed: 3)
        f.server.serve("/big.m4b", data)
        // Every request from the start is cut: only carrying on from resume data gets the file.
        f.server.dropUnranged("/big.m4b", after: 250_000)
        let downloads = f.manager()
        let events = Events(downloads)
        await downloads.restore()
        downloads.start(DownloadRequest(id: "big", url: f.server.url("/big.m4b"), destination: "big.m4b"))
        try await wait("the file") { events.finished("big") }
        #expect(try Data(contentsOf: f.files.appendingPathComponent("big.m4b")) == data)
        let asked = f.server.requests(for: "/big.m4b")
        #expect(asked.count >= 2, "\(asked.map { $0.range ?? "whole" })")
        #expect(asked[0].range == nil)
        // URLSession's own resume data asked for the rest, checked against the ETag.
        let range = try #require(asked.last?.range, "\(asked.map { $0.range ?? "whole" })")
        let from = Int(range.replacingOccurrences(of: "bytes=", with: "").split(separator: "-").first ?? "") ?? 0
        #expect(from > 0 && from <= 250_000, "resumed at \(range)")
        #expect(asked.last?.ifRange == f.server.etag || asked.last?.ifRange == f.server.lastModified)
        #expect(downloads.item("big")?.attempts == 0)
        downloads.invalidate()
    }

    @Test func pausingKeepsWhatCameAndResumingFetchesOnlyTheRest() async throws {
        let f = try await fixture()
        defer { f.cleanUp() }
        let data = Self.bytes(800_000, seed: 9)
        f.server.serve("/slow.mp3", data)
        f.server.pace(bytes: 16_000, pause: 0.03)
        let downloads = f.manager()
        let events = Events(downloads)
        await downloads.restore()
        downloads.start(DownloadRequest(id: "slow", url: f.server.url("/slow.mp3"), destination: "slow.mp3", expectedBytes: 800_000))
        try await wait("some bytes") { events.progressed("slow") > 100_000 }
        await downloads.pause("slow")
        let paused = try #require(downloads.item("slow"))
        #expect(paused.state == .paused)
        #expect(paused.resumable)
        #expect(paused.bytesWritten > 0)
        try await wait("the paused event") { events.all.contains { if case .paused(let item) = $0 { item.id == "slow" } else { false } } }
        f.server.noPacing()
        downloads.resume("slow")
        try await wait("the file") { events.finished("slow") }
        #expect(try Data(contentsOf: f.files.appendingPathComponent("slow.mp3")) == data)
        let asked = f.server.requests(for: "/slow.mp3")
        #expect(asked.count == 2)
        #expect(asked.last?.range?.hasPrefix("bytes=") == true)
        #expect(asked.last?.range != "bytes=0-")
        downloads.invalidate()
    }

    @Test func anExpiredLinkGetsAFreshOneAndTheErrorPageIsNeverKept() async throws {
        let f = try await fixture()
        defer { f.cleanUp() }
        let data = Self.bytes(120_000, seed: 1)
        f.server.serve("/files/7", data)
        f.server.requireTicket("/files/7", "fresh")
        let fresh = f.server.url("/files/7?ticket=fresh")
        let downloads = f.manager(refreshURL: { item in
            #expect(item.request.url.query == "ticket=stale")
            return fresh
        })
        let events = Events(downloads)
        await downloads.restore()
        downloads.start(DownloadRequest(id: "seven", url: f.server.url("/files/7?ticket=stale"), destination: "7.mp3"))
        try await wait("the file") { events.finished("seven") }
        #expect(try Data(contentsOf: f.files.appendingPathComponent("7.mp3")) == data)
        let item = try #require(downloads.item("seven"))
        #expect(item.request.url == fresh)
        #expect(f.server.requests(for: "/files/7").map { $0.query["ticket"] } == ["stale", "fresh"])
        downloads.invalidate()
    }

    @Test func aRefusedLinkWithNoFreshOneFailsAndLeavesNoFile() async throws {
        let f = try await fixture()
        defer { f.cleanUp() }
        f.server.serve("/files/8", Self.bytes(1000))
        f.server.requireTicket("/files/8", "good")
        let downloads = f.manager(refreshURL: { _ in nil })
        let events = Events(downloads)
        await downloads.restore()
        downloads.start(DownloadRequest(id: "eight", url: f.server.url("/files/8?ticket=bad"), destination: "8.mp3"))
        try await wait("the failure") { events.failed("eight") != nil }
        #expect(events.failed("eight")?.failure == .http(403))
        #expect(downloads.item("eight")?.state == .failed)
        #expect(!FileManager.default.fileExists(atPath: f.files.appendingPathComponent("8.mp3").path))
        // Resume tries again, with the same answer.
        downloads.resume("eight")
        try await wait("a second request") { f.server.requests(for: "/files/8").count == 2 }
        downloads.invalidate()
    }

    @Test func aServerErrorIsRetriedThenSucceeds() async throws {
        let f = try await fixture()
        defer { f.cleanUp() }
        let data = Self.bytes(50_000, seed: 2)
        f.server.serve("/flaky", data)
        f.server.failNext("/flaky", status: 503)
        f.server.failNext("/flaky", status: 502)
        let downloads = f.manager()
        let events = Events(downloads)
        await downloads.restore()
        downloads.start(DownloadRequest(id: "flaky", url: f.server.url("/flaky"), destination: "flaky.bin"))
        try await wait("the file") { events.finished("flaky") }
        #expect(try Data(contentsOf: f.files.appendingPathComponent("flaky.bin")) == data)
        #expect(f.server.requests(for: "/flaky").count == 3)
        downloads.invalidate()
    }

    @Test func tooManyFailuresInARowStop() async throws {
        let f = try await fixture()
        defer { f.cleanUp() }
        f.server.serve("/down", Self.bytes(10))
        for _ in 0..<5 { f.server.failNext("/down", status: 500) }
        let downloads = f.manager(retryLimit: 2)
        let events = Events(downloads)
        await downloads.restore()
        downloads.start(DownloadRequest(id: "down", url: f.server.url("/down"), destination: "down.bin"))
        try await wait("the failure") { events.failed("down") != nil }
        #expect(events.failed("down")?.failure == .http(500))
        #expect(f.server.requests(for: "/down").count == 3)
        downloads.invalidate()
    }

    @Test func aDownloadThatCantBeResumedAndKeepsDroppingStopsAtTheLimit() async throws {
        let f = try await fixture()
        defer { f.cleanUp() }
        f.server.serve("/plain", Self.bytes(300_000))
        f.server.withoutValidators("/plain")
        f.server.dropUnranged("/plain", after: 100_000)
        let downloads = f.manager(retryLimit: 2)
        let events = Events(downloads)
        await downloads.restore()
        downloads.start(DownloadRequest(id: "plain", url: f.server.url("/plain"), destination: "plain.bin"))
        try await wait("the failure") { events.failed("plain") != nil }
        #expect(f.server.requests(for: "/plain").count == 3, "the same bytes again from the start aren't progress")
        if case .network = events.failed("plain")?.failure {} else { Issue.record("expected a network failure") }
        downloads.invalidate()
    }

    // MARK: Relaunching

    @Test func aRelaunchedAppFinishesWhatTheLastOneStarted() async throws {
        let f = try await fixture()
        defer { f.cleanUp() }
        let data = Self.bytes(400_000, seed: 5)
        f.server.serve("/track.mp3", data)
        f.server.pace(bytes: 10_000, pause: 0.03)
        let first = f.manager()
        let firstEvents = Events(first)
        await first.restore()
        first.start(DownloadRequest(id: "book-9/2", url: f.server.url("/track.mp3"), destination: "kit/book-9/2.mp3",
                                    expectedBytes: 400_000, group: "book-9", userInfo: ["person": "kit"]))
        try await wait("some bytes") { firstEvents.progressed("book-9/2") > 20_000 }
        // The app is killed: its session goes, its records stay as they were.
        first.invalidate()
        f.server.noPacing()
        let second = f.manager()
        let events = Events(second)
        await second.restore()
        try await wait("the file after the relaunch") { events.finished("book-9/2") }
        #expect(try Data(contentsOf: f.files.appendingPathComponent("kit/book-9/2.mp3")) == data)
        #expect(second.item("book-9/2")?.request.userInfo["person"] == "kit")
        #expect(events.all.contains { if case .resumed(let item) = $0 { item.id == "book-9/2" } else { false } })
        second.invalidate()
    }

    @Test func downloadsStartedBeforeRestoreBeginOnceItsDone() async throws {
        let f = try await fixture()
        defer { f.cleanUp() }
        f.server.serve("/early", Self.bytes(2000))
        let downloads = f.manager()
        let events = Events(downloads)
        downloads.start(DownloadRequest(id: "early", url: f.server.url("/early"), destination: "early.bin"))
        await downloads.restore()
        try await wait("the file") { events.finished("early") }
        #expect(f.server.requests(for: "/early").count == 1)
        downloads.invalidate()
    }

    @Test func cancelForgetsTheDownloadAndAFinishedOneCanBeForgotten() async throws {
        let f = try await fixture()
        defer { f.cleanUp() }
        f.server.serve("/a", Self.bytes(500_000))
        f.server.serve("/b", Self.bytes(1000))
        f.server.pace(bytes: 10_000, pause: 0.05)
        let downloads = f.manager()
        let events = Events(downloads)
        await downloads.restore()
        downloads.start(DownloadRequest(id: "a", url: f.server.url("/a"), destination: "a.bin", group: "g"))
        try await wait("some bytes") { events.progressed("a") > 0 }
        downloads.cancel(group: "g")
        #expect(downloads.item("a") == nil)
        try await wait("the removal") { events.removed("a") }
        f.server.noPacing()
        downloads.start(DownloadRequest(id: "b", url: f.server.url("/b"), destination: "b.bin"))
        try await wait("the file") { events.finished("b") }
        downloads.forget("b")
        #expect(downloads.item("b") == nil)
        #expect(FileManager.default.fileExists(atPath: f.files.appendingPathComponent("b.bin").path), "the file is the app's now")
        let again = f.manager()
        await again.restore()
        #expect(again.items().isEmpty)
        try await Task.sleep(for: .milliseconds(200))
        #expect(!FileManager.default.fileExists(atPath: f.files.appendingPathComponent("a.bin").path))
        again.invalidate()
        downloads.invalidate()
    }

    @Test func accountingAddsUpFinishedAndPendingBytesByGroup() async throws {
        let f = try await fixture()
        defer { f.cleanUp() }
        f.server.serve("/done", Self.bytes(3000))
        f.server.serve("/later", Self.bytes(900_000))
        f.server.pace(bytes: 1000, pause: 0.2)
        let downloads = f.manager()
        let events = Events(downloads)
        await downloads.restore()
        f.server.noPacing()
        downloads.start(DownloadRequest(id: "done", url: f.server.url("/done"), destination: "done", group: "x"))
        try await wait("the file") { events.finished("done") }
        f.server.pace(bytes: 1000, pause: 0.2)
        downloads.start(DownloadRequest(id: "later", url: f.server.url("/later"), destination: "later", expectedBytes: 900_000, group: "y"))
        let sums = downloads.accounting()
        #expect(sums.finishedBytes == 3000)
        #expect(sums.groups["x"]?.finishedBytes == 3000)
        #expect(sums.groups["y"]?.active == 1)
        #expect((sums.groups["y"]?.pendingBytes ?? 0) > 800_000)
        downloads.invalidate()
    }

    // MARK: Background sessions

    @Test func theBackgroundCompletionHandlerIsCalledOnceEventsAreDelivered() async throws {
        let f = try await fixture()
        defer { f.cleanUp() }
        let downloads = f.manager("test.downloads.auto")
        let other = downloads.handleEvents(forBackgroundURLSession: "someone.else", completionHandler: {})
        #expect(!other)
        let called = Once()
        let done = AsyncStream<Bool>.makeStream()
        let accepted = downloads.handleEvents(forBackgroundURLSession: "test.downloads.auto") {
            let main = Thread.isMainThread
            if called.take() { done.continuation.yield(main) }
        }
        #expect(accepted)
        downloads.urlSessionDidFinishEvents(forBackgroundURLSession: URLSession.shared)
        var iterator = done.stream.makeAsyncIterator()
        let onMain = await iterator.next()
        #expect(onMain == true)
        // Once only.
        downloads.urlSessionDidFinishEvents(forBackgroundURLSession: URLSession.shared)
        downloads.invalidate()
    }

    @Test func aBackgroundConfigurationSendsLaunchEventsAndIsNeverDiscretionary() {
        let config = DownloadManager.sessionConfiguration(.init(identifier: "test.bg", sharedContainerIdentifier: "group.example",
                                                                allowsExpensiveNetworkAccess: false, allowsConstrainedNetworkAccess: false))
        #expect(config.identifier == "test.bg")
        #expect(config.sessionSendsLaunchEvents)
        #expect(!config.isDiscretionary)
        #expect(!config.allowsExpensiveNetworkAccess)
        #expect(!config.allowsConstrainedNetworkAccess)
        #expect(config.sharedContainerIdentifier == "group.example")
        #expect(config.urlCache == nil)
    }
}
