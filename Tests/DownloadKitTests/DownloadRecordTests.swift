// The records on disk and the decisions around them: writes racing each other, records from
// older and newer versions, a damaged records file, what `restore()` does with the tasks a
// session still has, and the failure count an app can back off on.

import Foundation
import Testing
@testable import DownloadKit

@Suite(.serialized) struct DownloadRecordTests {
    typealias Events = DownloadManagerTests.Events
    let base = DownloadManagerTests()

    func manager(_ f: DownloadManagerTests.Fixture, retryLimit: Int = 3) -> DownloadManager {
        DownloadManager(configuration: .init(identifier: "test.downloads", background: false, retryLimit: retryLimit,
                                             retryDelay: 0.05, progressInterval: 0, sessionConfiguration: .ephemeral),
                        filesDirectory: f.files, stateDirectory: f.state)
    }

    // MARK: Writes in order

    /// Thirty downloads finishing at once, with pauses, cancels and progress writing the records
    /// from several threads: the file on disk ends up saying what the manager says.
    @Test func theRecordsOnDiskEndUpAsTheManagerHasThem() async throws {
        let f = try await base.fixture()
        defer { f.cleanUp() }
        let downloads = manager(f)
        let events = Events(downloads)
        await downloads.restore()
        for n in 0..<30 {
            f.server.serve("/many/\(n)", DownloadManagerTests.bytes(40_000 + n * 1000, seed: UInt8(n)))
        }
        await withTaskGroup(of: Void.self) { group in
            for n in 0..<30 {
                group.addTask {
                    downloads.start(DownloadRequest(id: "m\(n)", url: f.server.url("/many/\(n)"), destination: "many/\(n).bin"))
                }
            }
        }
        downloads.cancel("m3")
        try await base.wait("every file") { (0..<30).filter { $0 != 3 }.allSatisfy { events.finished("m\($0)") } }
        try await Task.sleep(for: .milliseconds(200))
        let live = Dictionary(downloads.items().map { ($0.id, $0.state) }, uniquingKeysWith: { a, _ in a })
        downloads.invalidate()
        let reread = DownloadLedger(directory: f.state, name: "test.downloads").load()
        #expect(!reread.damaged)
        #expect(reread.items.mapValues(\.state) == live)
        #expect(reread.items["m3"] == nil)
        #expect(live.values.allSatisfy { $0 == .finished })
    }

    // MARK: Records from other versions

    /// A record written by a newer version (extra fields, a failure this version doesn't know)
    /// and one from an older version (fields missing) both read; a record that can't be read at
    /// all is skipped without losing the others.
    @Test func recordsFromOtherVersionsStillRead() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("dk-records-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let json = """
        [
          {"request": {"id": "new", "url": "https://example.com/a", "destination": "a.bin", "priority": 9},
           "state": "failed", "bytesWritten": 10, "failure": {"quota": {}}, "failures": 2, "somethingNew": true,
           "createdAt": "2026-12-13T10:00:00Z", "updatedAt": "2026-12-13T10:00:01Z"},
          {"request": {"id": "old", "url": "https://example.com/b", "destination": "b.bin"}, "state": "paused"},
          {"request": {"id": "bad"}, "state": "running"},
          {"request": {"id": "odd", "url": "https://example.com/c", "destination": "c.bin"}, "state": "somewhere"}
        ]
        """
        try Data(json.utf8).write(to: folder.appendingPathComponent("test.downloads.json"))
        let loaded = DownloadLedger(directory: folder, name: "test.downloads").load()
        #expect(!loaded.damaged)
        #expect(loaded.items.keys.sorted() == ["new", "old"])
        let new = try #require(loaded.items["new"])
        #expect(new.state == .failed && new.failure == nil && new.failures == 2 && new.bytesWritten == 10)
        let old = try #require(loaded.items["old"])
        #expect(old.state == .paused && old.attempts == 0 && old.failures == 0)
        #expect(old.request.allowsCellularAccess && !old.request.acceptsHTML && old.request.headers.isEmpty)
    }

    /// A records file that isn't JSON at all is moved aside (not overwritten), and the manager
    /// then leaves the session's tasks it has no record of alone rather than cancelling them.
    @Test func aDamagedRecordsFileIsKeptAsideAndNothingIsCancelledForIt() async throws {
        let f = try await base.fixture()
        defer { f.cleanUp() }
        try FileManager.default.createDirectory(at: f.state, withIntermediateDirectories: true)
        try Data("{ not json".utf8).write(to: f.state.appendingPathComponent("test.downloads.json"))
        let loaded = DownloadLedger(directory: f.state, name: "test.downloads").load()
        #expect(loaded.damaged && loaded.items.isEmpty)
        #expect(try Data(contentsOf: f.state.appendingPathComponent("test.downloads.damaged.json")) == Data("{ not json".utf8))
        // What restore() does with a task nobody has a record of, with and without a damaged file.
        let stray = ReconnectPlan.Snapshot(identifier: 7, id: "stray", state: .running, download: true)
        #expect(ReconnectPlan.make(tasks: [stray], running: [], attached: [], keepOrphans: true).orphans.isEmpty)
        #expect(ReconnectPlan.make(tasks: [stray], running: [], attached: [], keepOrphans: false).orphans == [7])
    }

    // MARK: Relaunching with tasks the session kept

    /// A relaunch: a running task is taken back, a suspended one too, a completed one (its events
    /// on their way) isn't started again, a record with no task is restarted, a second task for
    /// one download and a task with no record are cancelled, and cancelling ones are left alone.
    @Test func restoreTakesBackRestartsAndCancelsTheRightTasks() {
        typealias T = ReconnectPlan.Snapshot
        let tasks = [
            T(identifier: 1, id: "running", state: .running, download: true),
            T(identifier: 2, id: "suspended", state: .suspended, download: true),
            T(identifier: 3, id: "done", state: .completed, download: true),
            T(identifier: 4, id: "running", state: .running, download: true),
            T(identifier: 5, id: "unknown", state: .running, download: true),
            T(identifier: 6, id: "going", state: .canceling, download: true),
            T(identifier: 7, id: nil, state: .running, download: false),
            T(identifier: 8, id: "finishedRecord", state: .completed, download: true),
        ]
        let plan = ReconnectPlan.make(tasks: tasks, running: ["running", "suspended", "done", "lost", "already"],
                                      attached: ["already"], keepOrphans: false)
        #expect(plan.attach == ["running": 1, "suspended": 2])
        #expect(plan.finishing == ["done"])
        #expect(plan.restart == ["lost"])
        #expect(plan.orphans == [4, 5, 7])
    }

    // MARK: Failing, for an app's own back-off

    /// Each time a download stops as failed its `failures` goes up, resuming keeps the count,
    /// and finishing clears it.
    @Test func failuresCountUpUntilItFinishes() async throws {
        let f = try await base.fixture()
        defer { f.cleanUp() }
        let data = DownloadManagerTests.bytes(20_000, seed: 3)
        f.server.serve("/flaky", data)
        for _ in 0..<4 { f.server.failNext("/flaky", status: 503) }
        let downloads = manager(f, retryLimit: 1)
        let events = Events(downloads)
        await downloads.restore()
        downloads.start(DownloadRequest(id: "fl", url: f.server.url("/flaky"), destination: "fl.bin"))
        try await base.wait("the first failure") { downloads.item("fl")?.state == .failed }
        #expect(downloads.item("fl")?.failures == 1)
        downloads.resume("fl")
        try await base.wait("the second failure") { downloads.item("fl")?.state == .failed && downloads.item("fl")?.failures == 2 }
        downloads.resume("fl")
        try await base.wait("the file") { events.finished("fl") }
        #expect(downloads.item("fl")?.failures == 0)
        downloads.invalidate()
    }

    /// Pausing a download that has already finished leaves it finished, with its file.
    @Test func pausingAFinishedDownloadLeavesItFinished() async throws {
        let f = try await base.fixture()
        defer { f.cleanUp() }
        f.server.serve("/done", DownloadManagerTests.bytes(10_000))
        let downloads = manager(f)
        let events = Events(downloads)
        await downloads.restore()
        downloads.start(DownloadRequest(id: "dn", url: f.server.url("/done"), destination: "dn.bin"))
        try await base.wait("the file") { events.finished("dn") }
        await downloads.pause("dn")
        #expect(downloads.item("dn")?.state == .finished)
        #expect(downloads.finishedFile("dn") != nil)
        downloads.invalidate()
    }

    /// The session finished delivering its events before the app delegate handed over its
    /// completion handler: the handler is called as soon as it comes, not never.
    @Test func aLateBackgroundHandlerIsCalledAtOnce() async throws {
        let f = try await base.fixture()
        defer { f.cleanUp() }
        let downloads = manager(f)
        await downloads.restore()
        downloads.urlSessionDidFinishEvents(forBackgroundURLSession: URLSession.shared)
        let called = Counter()
        #expect(downloads.handleEvents(forBackgroundURLSession: "test.downloads") { called.add() })
        try await base.wait("the handler") { called.value == 1 }
        // The next one waits for its own events again.
        #expect(downloads.handleEvents(forBackgroundURLSession: "test.downloads") { called.add() })
        try await Task.sleep(for: .milliseconds(200))
        #expect(called.value == 1)
        downloads.invalidate()
    }

    /// The per-request network rules survive the records' round trip.
    @Test func aRequestsNetworkRulesAreKept() throws {
        let request = DownloadRequest(id: "r", url: URL(string: "https://example.com/r")!, destination: "r.bin",
                                      allowsExpensiveNetworkAccess: false, allowsConstrainedNetworkAccess: false,
                                      allowsCellularAccess: false, acceptsHTML: true)
        let data = try JSONEncoder().encode(DownloadItem(request: request))
        let back = try JSONDecoder().decode(DownloadItem.self, from: data)
        #expect(back.request == request)
    }
}
