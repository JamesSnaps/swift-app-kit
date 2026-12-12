// ImageCache: fetched once, then from disk; one request for many asks at once;
// nothing kept when a fetch fails; trimmed least recently used first.

import Foundation
import Testing
@testable import CacheKit

@Suite struct ImageCacheTests {
    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func next() -> Int { lock.withLock { value += 1; return value } }
        var count: Int { lock.withLock { value } }
    }

    struct Refused: Error {}

    func folder() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("images-\(UUID().uuidString)")
    }

    @Test func fetchesOnceThenFromDisk() async throws {
        let fetches = Counter()
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = ImageCache(directory: dir) { path in
            _ = fetches.next()
            return Data(path.utf8)
        }
        let a = try await cache.data(for: "/covers/1?size=thumb")
        let b = try await cache.data(for: "/covers/1?size=thumb")
        #expect(a == b)
        #expect(a == Data("/covers/1?size=thumb".utf8))
        #expect(fetches.count == 1)
        #expect(await cache.cachedData(for: "/covers/2") == nil)
    }

    @Test func manyAsksAtOnceMakeOneRequest() async throws {
        let fetches = Counter()
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = ImageCache(directory: dir) { path in
            _ = fetches.next()
            try await Task.sleep(for: .milliseconds(100))
            return Data(path.utf8)
        }
        try await withThrowingTaskGroup(of: Data.self) { group in
            for _ in 0..<10 { group.addTask { try await cache.data(for: "/covers/7") } }
            for try await data in group { #expect(data == Data("/covers/7".utf8)) }
        }
        #expect(fetches.count == 1)
    }

    @Test func aFailedFetchKeepsNothing() async throws {
        let fetches = Counter()
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = ImageCache(directory: dir) { path in
            if fetches.next() == 1 { throw Refused() }
            return Data(path.utf8)
        }
        await #expect(throws: Refused.self) { try await cache.data(for: "/covers/3") }
        #expect(await cache.contains("/covers/3") == false)
        #expect(try await cache.data(for: "/covers/3") == Data("/covers/3".utf8))
        #expect(fetches.count == 2)
    }

    @Test func anyPathIsASafeFileName() {
        let dir = folder()
        let cache = ImageCache(directory: dir) { _ in Data() }
        let url = cache.fileURL(for: "/covers/hardcover?u=https%3A%2F%2Fexample.com%2F..%2Fx.jpg")
        #expect(url.deletingLastPathComponent().standardizedFileURL.path(percentEncoded: false).trimmingCharacters(in: ["/"])
                == dir.standardizedFileURL.path(percentEncoded: false).trimmingCharacters(in: ["/"]))
        #expect(url.lastPathComponent.count == 64)
    }

    @Test func trimsTheLeastRecentlyUsed() async throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = ImageCache(directory: dir, budgetBytes: 250) { _ in Data(count: 100) }
        _ = try await cache.data(for: "a")
        try? FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -60)],
                                               ofItemAtPath: cache.fileURL(for: "a").path)
        _ = try await cache.data(for: "b")
        _ = try await cache.data(for: "c")
        await cache.trim()
        #expect(await cache.contains("a") == false)
        #expect(await cache.contains("b"))
        #expect(await cache.contains("c"))
        #expect(await cache.totalBytes() == 200)
    }

    @Test func removesAllButTheKeptOnes() async throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = ImageCache(directory: dir) { _ in Data(count: 100) }
        for path in ["kept-thumb", "kept-full", "old"] { _ = try await cache.data(for: path) }
        let freed = await cache.removeAll(keeping: ["kept-thumb", "kept-full"])
        #expect(freed == 100)
        #expect(await cache.contains("kept-thumb"))
        #expect(await cache.contains("kept-full"))
        #expect(await cache.contains("old") == false)
    }

    @Test func removeAllEmptiesTheFolder() async throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = ImageCache(directory: dir) { _ in Data(count: 10) }
        _ = try await cache.data(for: "x")
        await cache.removeAll()
        #expect(await cache.contains("x") == false)
        #expect(await cache.totalBytes() == 0)
        // And it fills again afterwards.
        _ = try await cache.data(for: "y")
        #expect(await cache.contains("y"))
    }
}
