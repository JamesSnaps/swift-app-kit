// Storage accounting: folder sizes, usage by folder, free space, kept folders, and the budget sum.

import Foundation
import Testing
@testable import DownloadKit

@Suite struct DownloadStorageTests {
    func folder() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("storage-\(UUID().uuidString)")
    }

    @Test func sizesAddUpEveryFileUnderAFolder() throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        try DownloadStorage.prepare(folder: root.appendingPathComponent("book-1/parts"))
        try DownloadStorage.prepare(folder: root.appendingPathComponent("book-2"))
        try Data(count: 1000).write(to: root.appendingPathComponent("book-1/1.mp3"))
        try Data(count: 500).write(to: root.appendingPathComponent("book-1/parts/2.mp3"))
        try Data(count: 42).write(to: root.appendingPathComponent("book-2/book.epub"))
        #expect(DownloadStorage.size(of: root) == 1542)
        #expect(DownloadStorage.size(of: root.appendingPathComponent("book-1/1.mp3")) == 1000)
        #expect(DownloadStorage.size(of: root.appendingPathComponent("missing")) == 0)
        #expect(DownloadStorage.usage(in: root) == ["book-1": 1500, "book-2": 42])
        #expect(DownloadStorage.usage(in: root.appendingPathComponent("missing")) == [:])
    }

    @Test func preparedFoldersAreLeftOutOfBackups() throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let kept = root.appendingPathComponent("Downloads")
        try DownloadStorage.prepare(folder: kept)
        #expect(try kept.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        // Again is fine.
        try DownloadStorage.prepare(folder: kept)
    }

    @Test func freeSpaceIsKnownEvenForAFolderNotMadeYet() {
        let capacity = DownloadStorage.availableCapacity(for: folder().appendingPathComponent("not/there/yet"))
        #expect((capacity ?? 0) > 0)
    }

    @Test func theBudgetKeepsUnderTheLimitAndAboveTheReserve() {
        let gb: Int64 = 1_000_000_000
        let budget = StorageBudget(limit: 5 * gb, reserve: 1 * gb)
        // Plenty of free space: the limit decides.
        #expect(budget.room(used: 2 * gb, available: 100 * gb) == 3 * gb)
        #expect(budget.fits(used: 2 * gb, adding: 3 * gb, available: 100 * gb))
        #expect(budget.bytesToFree(used: 4 * gb, adding: 2 * gb, available: 100 * gb) == 1 * gb)
        // A nearly full phone: the reserve decides.
        #expect(budget.room(used: 1 * gb, available: 3 * gb / 2) == gb / 2)
        #expect(budget.bytesToFree(used: 1 * gb, adding: gb, available: 3 * gb / 2) == gb / 2)
        // Over both: nothing fits, and nothing is negative.
        #expect(budget.room(used: 6 * gb, available: gb / 2) == 0)
        // Free space unknown: the limit alone.
        #expect(budget.room(used: 0, available: nil) == 5 * gb)
    }

    @Test func recordsRoundTripThroughTheLedger() throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = DownloadLedger(directory: root, name: "com.example/downloads")
        #expect(ledger.file.lastPathComponent == "com.example_downloads.json")
        var item = DownloadItem(request: DownloadRequest(id: "x/1", url: URL(string: "https://example.com/f?ticket=a")!,
                                                         destination: "x/1.mp3", expectedBytes: 10, group: "x",
                                                         allowsExpensiveNetworkAccess: false, userInfo: ["kind": "audio"]))
        item.state = .paused
        item.bytesWritten = 4
        item.resumable = true
        ledger.save([item.id: item])
        ledger.saveResumeData(Data("resume".utf8), for: item.id)
        let loaded = try #require(ledger.load().items[item.id])
        #expect(loaded.request == item.request)
        #expect(loaded.state == .paused)
        #expect(loaded.bytesWritten == 4)
        #expect(loaded.fraction == 0.4)
        #expect(loaded.bytesLeft == 6)
        #expect(ledger.resumeData(item.id) == Data("resume".utf8))
        ledger.removeResumeData(item.id)
        #expect(ledger.resumeData(item.id) == nil)
    }
}
