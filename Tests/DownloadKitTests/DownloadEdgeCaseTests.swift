// DownloadManager's edge cases, against TestServer misbehaving on purpose: a server that ignores
// Range (honestly or not), a file that changes mid-download, every refused-link status, error
// pages before and in the middle of a resumed download, bodies shorter than the file, the same
// download started many times at once, pause and cancel racing a download's completion, a full
// disk, an app killed while a retry waits, damaged records and resume data, and the events
// stream and the manager's lifetime.
//
// Short bodies: with no Content-Length, the body must come to the request's `expectedBytes`;
// with one, URLSession has checked it and the bytes that came are trusted.

import Foundation
import Testing
@testable import DownloadKit

@Suite(.serialized) struct DownloadEdgeCaseTests {
    typealias Events = DownloadManagerTests.Events
    let base = DownloadManagerTests()

    func fixture() async throws -> DownloadManagerTests.Fixture { try await base.fixture() }
    func wait(_ what: String, seconds: Double = 15, _ condition: () -> Bool) async throws {
        try await base.wait(what, seconds: seconds, condition)
    }
    static func bytes(_ count: Int, seed: UInt8 = 7) -> Data { DownloadManagerTests.bytes(count, seed: seed) }

    func manager(_ f: DownloadManagerTests.Fixture, retryLimit: Int = 3, retryDelay: TimeInterval = 0.05,
                 refreshURL: (@Sendable (DownloadItem) async -> URL?)? = nil) -> DownloadManager {
        DownloadManager(configuration: .init(identifier: "test.downloads", background: false, retryLimit: retryLimit,
                                             retryDelay: retryDelay, progressInterval: 0, sessionConfiguration: .ephemeral),
                        filesDirectory: f.files, stateDirectory: f.state, refreshURL: refreshURL)
    }

    /// Every file under a folder, relative paths.
    static func files(under folder: URL) -> [String] {
        let paths = (try? FileManager.default.subpathsOfDirectory(atPath: folder.path)) ?? []
        return paths.filter { path in
            var isFolder: ObjCBool = false
            return FileManager.default.fileExists(atPath: folder.appendingPathComponent(path).path, isDirectory: &isFolder) && !isFolder.boolValue
        }.sorted()
    }

    static func rangeStart(_ seen: TestServer.Seen) -> Int? {
        guard let range = seen.range else { return nil }
        return Int(range.replacingOccurrences(of: "bytes=", with: "").split(separator: "-").first ?? "")
    }

    // MARK: Servers that can't resume

    /// A dropped connection to a server that ignores Range: the resumed request gets 200 and the
    /// whole file, and that must replace what came before, not be added to it.
    @Test(arguments: [true, false])
    func aServerThatIgnoresRangeStartsTheFileAgainCleanly(honest: Bool) async throws {
        let f = try await fixture()
        defer { f.cleanUp() }
        let data = Self.bytes(600_000, seed: 11)
        f.server.serve("/norange", data)
        f.server.ignoreRanges("/norange", honest: honest)
        f.server.dropNext("/norange", after: 200_000)
        let downloads = manager(f)
        let events = Events(downloads)
        await downloads.restore()
        downloads.start(DownloadRequest(id: "nr", url: f.server.url("/norange"), destination: "nr.bin", expectedBytes: 600_000))
        try await wait("the file") { events.finished("nr") || events.failed("nr") != nil }
        let landed = try Data(contentsOf: f.files.appendingPathComponent("nr.bin"))
        #expect(landed.count == data.count, "ranges asked: \(f.server.requests(for: "/norange").map { $0.range ?? "whole" })")
        #expect(landed == data)
        #expect(downloads.item("nr")?.bytesWritten == 600_000)
        #expect(Self.files(under: f.files) == ["nr.bin"])
        downloads.invalidate()
    }

    /// The file changed on the server between the drop and the resume (a new ETag): If-Range
    /// sends the whole new file, and that's what lands, not old bytes plus new ones.
    @Test func aFileThatChangedMidDownloadLandsAsTheNewVersion() async throws {
        let f = try await fixture()
        defer { f.cleanUp() }
        let old = Self.bytes(500_000, seed: 1)
        let new = Self.bytes(450_000, seed: 2)
        f.server.serve("/changing", old)
        f.server.pace(bytes: 20_000, pause: 0.02)
        f.server.dropNext("/changing", after: 200_000)
        let downloads = manager(f, retryDelay: 0.3)
        let events = Events(downloads)
        await downloads.restore()
        downloads.start(DownloadRequest(id: "ch", url: f.server.url("/changing"), destination: "ch.bin"))
        try await wait("some bytes") { events.progressed("ch") > 100_000 }
        f.server.replace("/changing", new, etag: "\"v2-77aa\"")
        f.server.noPacing()
        try await wait("the file") { events.finished("ch") || events.failed("ch") != nil }
        #expect(try Data(contentsOf: f.files.appendingPathComponent("ch.bin")) == new,
                "requests: \(f.server.requests(for: "/changing").map { "\($0.range ?? "whole") if-range \($0.ifRange ?? "-")" })")
        #expect(downloads.item("ch")?.validator == "\"v2-77aa\"")
        downloads.invalidate()
    }

    // MARK: Refused links and error pages

    /// 401, 403 and 410 each ask the app for a fresh link once, and the file comes from it.
    @Test(arguments: [401, 403, 410])
    func aRefusedLinkGetsAFreshOne(status: Int) async throws {
        let f = try await fixture()
        defer { f.cleanUp() }
        let data = Self.bytes(90_000, seed: 4)
        f.server.serve("/t", data)
        f.server.failNext("/t", status: status)
        let asked = Counter()
        let fresh = f.server.url("/t?ticket=2")
        let downloads = manager(f, refreshURL: { _ in asked.add(); return fresh })
        let events = Events(downloads)
        await downloads.restore()
        downloads.start(DownloadRequest(id: "t", url: f.server.url("/t?ticket=1"), destination: "t.bin"))
        try await wait("the file") { events.finished("t") || events.failed("t") != nil }
        #expect(try Data(contentsOf: f.files.appendingPathComponent("t.bin")) == data)
        #expect(asked.value == 1)
        #expect(f.server.requests(for: "/t").map { $0.query["ticket"] } == ["1", "2"])
        downloads.invalidate()
    }

    /// A refused link mid-download (the ticket expired after a drop): the fresh link starts the
    /// file again from the beginning, and the result is whole.
    @Test func aLinkThatExpiresAfterADropStartsAgainWithTheFreshOne() async throws {
        let f = try await fixture()
        defer { f.cleanUp() }
        let data = Self.bytes(400_000, seed: 6)
        f.server.serve("/exp", data)
        f.server.pace(bytes: 20_000, pause: 0.02)
        f.server.dropNext("/exp", after: 150_000)
        let fresh = f.server.url("/exp?ticket=new")
        let downloads = manager(f, retryDelay: 0.3, refreshURL: { _ in fresh })
        let events = Events(downloads)
        await downloads.restore()
        downloads.start(DownloadRequest(id: "exp", url: f.server.url("/exp?ticket=old"), destination: "exp.bin"))
        try await wait("some bytes") { events.progressed("exp") > 50_000 }
        // From now on only the fresh ticket works.
        f.server.requireTicket("/exp", "new")
        f.server.noPacing()
        try await wait("the file") { events.finished("exp") || events.failed("exp") != nil }
        let asked = f.server.requests(for: "/exp").map { "\($0.query["ticket"] ?? "-") \($0.range ?? "whole")" }
        #expect(try Data(contentsOf: f.files.appendingPathComponent("exp.bin")) == data, "\(asked)")
        #expect(asked.last == "new whole", "\(asked)")
        downloads.invalidate()
    }

    /// 404 and 500 bodies never become the file, nor leave anything behind in the files folder.
    @Test(arguments: [404, 500])
    func anErrorBodyIsNeverStored(status: Int) async throws {
        let f = try await fixture()
        defer { f.cleanUp() }
        f.server.serve("/e", Self.bytes(5000))
        for _ in 0..<6 { f.server.failNext("/e", status: status) }
        let downloads = manager(f, retryLimit: 2)
        let events = Events(downloads)
        await downloads.restore()
        downloads.start(DownloadRequest(id: "e", url: f.server.url("/e"), destination: "e/e.bin", expectedBytes: 5000))
        try await wait("the failure") { events.failed("e") != nil }
        #expect(events.failed("e")?.failure == .http(status))
        #expect(Self.files(under: f.files).isEmpty, "\(Self.files(under: f.files))")
        #expect(downloads.finishedFile("e") == nil)
        #expect(f.server.requests(for: "/e").count == 3)
        downloads.invalidate()
    }

    /// A 500 in the middle of a resumed download (its body after the bytes already there) isn't
    /// spliced into the file.
    @Test func aServerErrorDuringAResumeIsNotSplicedIn() async throws {
        let f = try await fixture()
        defer { f.cleanUp() }
        let data = Self.bytes(600_000, seed: 8)
        f.server.serve("/mid", data)
        f.server.pace(bytes: 20_000, pause: 0.02)
        f.server.dropNext("/mid", after: 200_000)
        let downloads = manager(f, retryDelay: 0.3)
        let events = Events(downloads)
        await downloads.restore()
        downloads.start(DownloadRequest(id: "mid", url: f.server.url("/mid"), destination: "mid.bin"))
        try await wait("some bytes") { events.progressed("mid") > 100_000 }
        f.server.failNext("/mid", status: 500)
        f.server.noPacing()
        try await wait("the file") { events.finished("mid") || events.failed("mid") != nil }
        let asked = f.server.requests(for: "/mid").map { $0.range ?? "whole" }
        #expect(try Data(contentsOf: f.files.appendingPathComponent("mid.bin")) == data, "requests: \(asked)")
        #expect(asked.count == 3, "requests: \(asked)")
        // The 500 answered a resumed request, so the partial file its resume data points at has
        // gone (URLSession replaces it with the error page; there's no keeping it). The next
        // attempt starts from the beginning straight away, rather than first spending a retry
        // failing locally on the stale resume data: two restarts in all, the drop's and the 500's.
        #expect(asked.last == "whole", "\(asked)")
        let restarts = events.all.filter { if case .resumed(let item) = $0 { item.id == "mid" } else { false } }.count
        #expect(restarts == 2, "\(restarts) restarts for requests \(asked)")
        #expect(downloads.item("mid")?.attempts == 0)
        downloads.invalidate()
    }

    // MARK: Short bodies

    /// A body with no Content-Length that ends early (the connection closes, so it looks whole to
    /// URLSession) when the app said how big the file is: not kept. It's tried again from the
    /// beginning, and with the retry limit reached it fails, leaving nothing in the files folder.
    @Test func aShortBodyWithoutALengthIsNotKept() async throws {
        let f = try await fixture()
        defer { f.cleanUp() }
        f.server.serve("/nolen", Self.bytes(300_000, seed: 5))
        f.server.withoutLength("/nolen")
        f.server.withoutValidators("/nolen")
        f.server.dropUnranged("/nolen", after: 100_000)
        let downloads = manager(f, retryLimit: 1)
        let events = Events(downloads)
        await downloads.restore()
        downloads.start(DownloadRequest(id: "nl", url: f.server.url("/nolen"), destination: "nl.bin", expectedBytes: 300_000))
        try await wait("an outcome") { events.finished("nl") || events.failed("nl") != nil }
        #expect(!events.finished("nl"))
        if case .unexpectedBody = events.failed("nl")?.failure {} else {
            Issue.record("expected unexpectedBody, got \(String(describing: events.failed("nl")?.failure))")
        }
        #expect(f.server.requests(for: "/nolen").count == 2)
        #expect(Self.files(under: f.files).isEmpty, "\(Self.files(under: f.files))")
        downloads.invalidate()
    }

    /// The same body without a Content-Length, but whole: kept.
    @Test func aWholeBodyWithoutALengthIsKept() async throws {
        let f = try await fixture()
        defer { f.cleanUp() }
        let data = Self.bytes(300_000, seed: 5)
        f.server.serve("/whole", data)
        f.server.withoutLength("/whole")
        let downloads = manager(f, retryLimit: 1)
        let events = Events(downloads)
        await downloads.restore()
        downloads.start(DownloadRequest(id: "wh", url: f.server.url("/whole"), destination: "wh.bin", expectedBytes: 300_000))
        try await wait("an outcome") { events.finished("wh") || events.failed("wh") != nil }
        #expect(try Data(contentsOf: f.files.appendingPathComponent("wh.bin")) == data)
        downloads.invalidate()
    }

    /// A Content-Length that's smaller than the file the app expected (a stale proxy header, or
    /// the app's size is wrong): URLSession got every byte the answer promised, so what came is
    /// trusted over `expectedBytes`, and kept at the shorter length.
    @Test func aBodyMatchingItsContentLengthIsTrustedOverExpectedBytes() async throws {
        let f = try await fixture()
        defer { f.cleanUp() }
        f.server.serve("/claim", Self.bytes(300_000, seed: 5))
        f.server.claimLength("/claim", 120_000)
        let downloads = manager(f, retryLimit: 1)
        let events = Events(downloads)
        await downloads.restore()
        downloads.start(DownloadRequest(id: "cl", url: f.server.url("/claim"), destination: "cl.bin", expectedBytes: 300_000))
        try await wait("an outcome") { events.finished("cl") || events.failed("cl") != nil }
        #expect(events.finished("cl"))
        #expect(downloads.item("cl")?.bytesWritten == 120_000, "kept \(downloads.item("cl")?.bytesWritten ?? -1) of 300000 bytes")
        downloads.invalidate()
    }

    /// A 200 that's a web page (a sign-in page after a redirect) isn't kept as the file; a
    /// request that accepts HTML keeps it.
    @Test func aWebPageIsNotKeptAsTheFileUnlessHTMLIsAccepted() async throws {
        let f = try await fixture()
        defer { f.cleanUp() }
        let page = Data("<!doctype html><title>Sign in</title>".utf8)
        f.server.serve("/page", page)
        f.server.contentType("/page", "text/html; charset=utf-8")
        let downloads = manager(f, retryLimit: 1)
        let events = Events(downloads)
        await downloads.restore()
        downloads.start(DownloadRequest(id: "pg", url: f.server.url("/page"), destination: "pg.bin"))
        try await wait("an outcome") { events.finished("pg") || events.failed("pg") != nil }
        if case .unexpectedBody = events.failed("pg")?.failure {} else {
            Issue.record("expected unexpectedBody, got \(String(describing: events.failed("pg")?.failure))")
        }
        #expect(Self.files(under: f.files).isEmpty)
        downloads.start(DownloadRequest(id: "pg2", url: f.server.url("/page"), destination: "pg.html", acceptsHTML: true))
        try await wait("the page") { events.finished("pg2") || events.failed("pg2") != nil }
        #expect(try Data(contentsOf: f.files.appendingPathComponent("pg.html")) == page)
        downloads.invalidate()
    }

    // MARK: The same file twice

    /// Twenty starts of one download at the same moment: one file, one request.
    @Test func manyStartsOfOneDownloadAtOnceFetchItOnce() async throws {
        let f = try await fixture()
        defer { f.cleanUp() }
        let data = Self.bytes(200_000, seed: 12)
        f.server.serve("/same", data)
        f.server.pace(bytes: 20_000, pause: 0.01)
        let downloads = manager(f)
        let events = Events(downloads)
        await downloads.restore()
        let request = DownloadRequest(id: "same", url: f.server.url("/same"), destination: "same.bin")
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<20 { group.addTask { downloads.start(request) } }
        }
        try await wait("the file") { events.finished("same") }
        try await Task.sleep(for: .milliseconds(300))
        #expect(try Data(contentsOf: f.files.appendingPathComponent("same.bin")) == data)
        #expect(f.server.requests(for: "/same").count == 1, "\(f.server.requests(for: "/same").count) requests")
        #expect(Self.files(under: f.files) == ["same.bin"])
        downloads.invalidate()
    }

    /// Two downloads (two ids) of the same file to the same place at once: the file is whole
    /// and nothing half-moved is left.
    @Test func twoDownloadsToOnePlaceLeaveOneWholeFile() async throws {
        let f = try await fixture()
        defer { f.cleanUp() }
        let data = Self.bytes(250_000, seed: 13)
        f.server.serve("/dup", data)
        let downloads = manager(f)
        let events = Events(downloads)
        await downloads.restore()
        downloads.start(DownloadRequest(id: "d1", url: f.server.url("/dup"), destination: "dup.bin"))
        downloads.start(DownloadRequest(id: "d2", url: f.server.url("/dup"), destination: "dup.bin"))
        try await wait("both") { events.finished("d1") && events.finished("d2") }
        #expect(try Data(contentsOf: f.files.appendingPathComponent("dup.bin")) == data)
        #expect(Self.files(under: f.files) == ["dup.bin"])
        downloads.invalidate()
    }

    // MARK: Racing completion

    /// Cancel or pause called just as a download finishes, many times over. Afterwards the record
    /// and the file must agree. Cancel is followed at once by deleting the file, as an app removing
    /// a book does: no file may appear after that. A paused download isn't sitting there finished.
    @Test(arguments: ["cancel", "pause"])
    func stoppingADownloadAsItFinishesLeavesRecordAndFileInStep(how: String) async throws {
        let f = try await fixture()
        defer { f.cleanUp() }
        let size = 64_000
        let downloads = manager(f)
        await downloads.restore()
        var mismatches: [String] = []
        var hits = 0
        for round in 0..<40 {
            let path = "/race/\(round)"
            f.server.serve(path, Self.bytes(size, seed: UInt8(round % 200)))
            let id = "race-\(round)"
            let destination = "race/\(round).bin"
            downloads.start(DownloadRequest(id: id, url: f.server.url(path), destination: destination, expectedBytes: Int64(size)))
            // Spin until every byte has arrived (or it's already finished), then stop it at once.
            let deadline = Date().addingTimeInterval(5)
            while Date() < deadline {
                let item = downloads.item(id)
                if item?.state == .finished || (item?.bytesWritten ?? 0) >= Int64(size) { break }
                await Task.yield()
            }
            if downloads.item(id)?.state != .finished { hits += 1 }
            if how == "cancel" {
                downloads.cancel(id)
                try? FileManager.default.removeItem(at: f.files.appendingPathComponent(destination))
            } else {
                await downloads.pause(id)
            }
            try await Task.sleep(for: .milliseconds(150))
            let exists = FileManager.default.fileExists(atPath: f.files.appendingPathComponent(destination).path)
            let item = downloads.item(id)
            switch (item?.state, exists) {
            case (nil, true): mismatches.append("\(round): no record, and the file came back after it was deleted")
            case (.finished?, false): mismatches.append("\(round): finished, no file")
            case (.paused?, true): mismatches.append("\(round): paused, but the file is in place (finishedAt \(String(describing: item?.finishedAt)))")
            case (.running?, _): mismatches.append("\(round): still running after \(how)")
            default: break
            }
        }
        // The finished file is put in place and its record marked finished in one step, under the
        // manager's lock, only if the record still wants that task's file: a cancel before it
        // discards the file, and a pause that loses the race leaves the finish alone.
        #expect(mismatches.isEmpty, "\(how) as it finished (\(hits) of 40 caught before .finished): \(mismatches)")
        downloads.invalidate()
    }

    // MARK: A full disk

    /// Set DOWNLOADKIT_SMALL_VOLUME to a folder on a small volume (`hdiutil create -size 2m …`)
    /// to run this: a file bigger than the volume fails as a file error and leaves nothing
    /// half-copied on it.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["DOWNLOADKIT_SMALL_VOLUME"] != nil))
    func aFullDiskFailsTheDownloadAndLeavesNothingHalfWritten() async throws {
        let f = try await fixture()
        defer { f.cleanUp() }
        let volume = URL(fileURLWithPath: ProcessInfo.processInfo.environment["DOWNLOADKIT_SMALL_VOLUME"]!)
            .appendingPathComponent("dk-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: volume) }
        f.server.serve("/huge", Self.bytes(6_000_000, seed: 21))
        let downloads = DownloadManager(configuration: .init(identifier: "test.full", background: false, retryLimit: 1, retryDelay: 0.05,
                                                             progressInterval: 0, sessionConfiguration: .ephemeral),
                                        filesDirectory: volume, stateDirectory: f.state)
        let events = Events(downloads)
        await downloads.restore()
        let before = DownloadStorage.availableCapacity(for: volume.deletingLastPathComponent())
        downloads.start(DownloadRequest(id: "huge", url: f.server.url("/huge"), destination: "book/huge.bin", expectedBytes: 6_000_000))
        try await wait("an outcome") { events.finished("huge") || events.failed("huge") != nil }
        let failure = events.failed("huge")?.failure
        if case .file = failure {} else { Issue.record("expected a file failure, got \(String(describing: failure))") }
        #expect(downloads.item("huge")?.state == .failed)
        let left = Self.files(under: volume)
        #expect(left.isEmpty, "left on the full volume: \(left)")
        let after = DownloadStorage.availableCapacity(for: volume.deletingLastPathComponent())
        #expect(after ?? 0 >= (before ?? 0) - 64_000, "free space before \(String(describing: before)), after \(String(describing: after))")
        downloads.invalidate()
    }

    // MARK: Relaunching

    /// The app is killed while a retry is waiting after a drop: the relaunched app carries on
    /// from the resume data it kept, not from the beginning.
    @Test func killedWhileARetryWaitsTheRelaunchCarriesOnFromResumeData() async throws {
        let f = try await fixture()
        defer { f.cleanUp() }
        let data = Self.bytes(600_000, seed: 14)
        f.server.serve("/k", data)
        f.server.dropNext("/k", after: 250_000)
        let first = manager(f, retryDelay: 20)
        await first.restore()
        first.start(DownloadRequest(id: "k", url: f.server.url("/k"), destination: "k.bin"))
        try await wait("resume data") { first.item("k")?.resumable == true }
        first.invalidate()
        let second = manager(f)
        let events = Events(second)
        await second.restore()
        try await wait("the file") { events.finished("k") || events.failed("k") != nil }
        #expect(try Data(contentsOf: f.files.appendingPathComponent("k.bin")) == data)
        let asked = f.server.requests(for: "/k")
        #expect(asked.count == 2, "\(asked.map { $0.range ?? "whole" })")
        #expect((asked.last.flatMap(Self.rangeStart) ?? 0) > 0, "\(asked.map { $0.range ?? "whole" })")
        second.invalidate()
    }

    /// Resume data that's been damaged on disk: the relaunch starts the file again cleanly.
    @Test func damagedResumeDataStartsTheFileAgain() async throws {
        let f = try await fixture()
        defer { f.cleanUp() }
        let data = Self.bytes(500_000, seed: 15)
        f.server.serve("/dmg", data)
        f.server.dropNext("/dmg", after: 200_000)
        let first = manager(f, retryDelay: 20)
        await first.restore()
        first.start(DownloadRequest(id: "dmg", url: f.server.url("/dmg"), destination: "dmg.bin"))
        try await wait("resume data") { first.item("dmg")?.resumable == true }
        first.invalidate()
        let ledger = DownloadLedger(directory: f.state, name: "test.downloads")
        try Data("not resume data".utf8).write(to: ledger.resumeFile("dmg"))
        let second = manager(f)
        let events = Events(second)
        await second.restore()
        try await wait("the file") { events.finished("dmg") || events.failed("dmg") != nil }
        #expect(try Data(contentsOf: f.files.appendingPathComponent("dmg.bin")) == data,
                "requests: \(f.server.requests(for: "/dmg").map { $0.range ?? "whole" })")
        second.invalidate()
    }

    /// A paused download stays paused across a relaunch (nothing fetched until it's resumed),
    /// then carries on with a Range request.
    @Test func aPausedDownloadStaysPausedAcrossARelaunch() async throws {
        let f = try await fixture()
        defer { f.cleanUp() }
        let data = Self.bytes(500_000, seed: 16)
        f.server.serve("/p", data)
        f.server.pace(bytes: 20_000, pause: 0.02)
        let first = manager(f)
        let firstEvents = Events(first)
        await first.restore()
        first.start(DownloadRequest(id: "p", url: f.server.url("/p"), destination: "p.bin"))
        try await wait("some bytes") { firstEvents.progressed("p") > 100_000 }
        await first.pause("p")
        first.invalidate()
        f.server.noPacing()
        let second = manager(f)
        let events = Events(second)
        await second.restore()
        try await Task.sleep(for: .milliseconds(500))
        #expect(f.server.requests(for: "/p").count == 1)
        #expect(second.item("p")?.state == .paused)
        second.resume("p")
        try await wait("the file") { events.finished("p") || events.failed("p") != nil }
        #expect(try Data(contentsOf: f.files.appendingPathComponent("p.bin")) == data)
        #expect((f.server.requests(for: "/p").last.flatMap(Self.rangeStart) ?? 0) > 0)
        second.invalidate()
    }

    /// A damaged records file: the manager starts empty instead of crashing.
    @Test func aDamagedRecordsFileStartsEmpty() async throws {
        let f = try await fixture()
        defer { f.cleanUp() }
        try FileManager.default.createDirectory(at: f.state, withIntermediateDirectories: true)
        try Data("{ not json".utf8).write(to: f.state.appendingPathComponent("test.downloads.json"))
        let downloads = manager(f)
        await downloads.restore()
        #expect(downloads.items().isEmpty)
        downloads.invalidate()
    }

    // MARK: Events and lifetime

    /// Progress only goes up within one download, never past the file's size, and nothing
    /// comes for a download after it finished.
    @Test func progressGoesUpAndStopsAtTheFinish() async throws {
        let f = try await fixture()
        defer { f.cleanUp() }
        let data = Self.bytes(400_000, seed: 17)
        f.server.serve("/prog", data)
        f.server.pace(bytes: 8_000, pause: 0.005)
        let downloads = manager(f)
        let events = Events(downloads)
        await downloads.restore()
        downloads.start(DownloadRequest(id: "prog", url: f.server.url("/prog"), destination: "prog.bin", expectedBytes: 400_000))
        try await wait("the file") { events.finished("prog") }
        try await Task.sleep(for: .milliseconds(200))
        var last: Int64 = -1
        var finishedSeen = false
        for event in events.all {
            switch event {
            case .progress(let item) where item.id == "prog":
                #expect(!finishedSeen, "progress after finished")
                #expect(item.bytesWritten >= last, "went back from \(last) to \(item.bytesWritten)")
                #expect(item.bytesWritten <= 400_000)
                #expect((item.fraction ?? 0) <= 1)
                last = item.bytesWritten
            case .finished(let item, _) where item.id == "prog":
                finishedSeen = true
            default: break
            }
        }
        #expect(finishedSeen)
        downloads.invalidate()
    }

    /// After `invalidate()` the events stream ends, so a `for await` over it doesn't wait for ever.
    @Test func theEventsStreamEndsWhenTheManagerIsInvalidated() async throws {
        let f = try await fixture()
        defer { f.cleanUp() }
        let downloads = manager(f)
        await downloads.restore()
        let listener = Task { for await _ in downloads.events {} }
        downloads.invalidate()
        let finishedByItself = await withTaskGroup(of: Bool.self) { group in
            group.addTask { await listener.value; return true }
            group.addTask { try? await Task.sleep(for: .seconds(2)); listener.cancel(); return false }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        listener.cancel()
        #expect(finishedByItself, "a for-await over events is still waiting after invalidate()")
    }

    /// The manager goes away once it's invalidated and nothing holds it.
    @Test func anInvalidatedManagerIsReleased() async throws {
        let f = try await fixture()
        defer { f.cleanUp() }
        f.server.serve("/rel", Self.bytes(10_000))
        weak var weakManager: DownloadManager?
        do {
            let downloads = manager(f)
            weakManager = downloads
            await downloads.restore()
            downloads.start(DownloadRequest(id: "rel", url: f.server.url("/rel"), destination: "rel.bin"))
            try await wait("the file") { downloads.item("rel")?.state == .finished }
            downloads.invalidate()
        }
        let deadline = Date().addingTimeInterval(3)
        while weakManager != nil, Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        #expect(weakManager == nil, "the manager is still alive 3 s after invalidate()")
    }
}

/// A count shared with a @Sendable closure.
final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func add() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}
