// Pictures from the app's server, kept on disk, so screens (and widgets reading
// the same folder) draw them with no signal. Keyed by the picture's path as the
// server's JSON gives it ("/covers/12", "/img/7?size=thumb"); fetched once through
// the app's API client, so the request carries its token, then read from disk.
// When the folder grows past its budget, the least recently used files go first.
//
//   let images = ImageCache(directory: appGroup.appendingPathComponent("Images"),
//                           budgetBytes: 300_000_000) { path in
//       try await api.raw("GET", path)
//   }
//   let data = try await images.data(for: path)
//   if let data = await images.cachedData(for: path) { … }   // disk only (widgets, offline)
//
// Several asks for the same picture at once make one request. A failed fetch
// keeps nothing, so the next ask tries again.

import CryptoKit
import Foundation

public actor ImageCache {
    public let directory: URL
    public let budgetBytes: Int
    let fetch: @Sendable (String) async throws -> Data
    private var inFlight: [String: Task<Data, Error>] = [:]
    private var writesSinceTrim = 0

    public init(directory: URL, budgetBytes: Int = 300_000_000, fetch: @escaping @Sendable (String) async throws -> Data) {
        self.directory = directory
        self.budgetBytes = budgetBytes
        self.fetch = fetch
    }

    /// Where a path's picture is kept: its SHA-256, so any path is a safe file name.
    public nonisolated func fileURL(for path: String) -> URL {
        let hash = SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(hash)
    }

    /// From disk if it's there, else from the server (and kept).
    public func data(for path: String) async throws -> Data {
        if let data = cachedData(for: path) { return data }
        if let running = inFlight[path] { return try await running.value }
        let fetch = fetch
        let task = Task { try await fetch(path) }
        inFlight[path] = task
        defer { inFlight[path] = nil }
        let data = try await task.value
        store(data, for: path)
        return data
    }

    /// From disk only (and marks it as just used), or nil.
    public func cachedData(for path: String) -> Data? {
        let url = fileURL(for: path)
        guard let data = try? Data(contentsOf: url) else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return data
    }

    public func contains(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: fileURL(for: path).path)
    }

    /// Keeps a picture that came another way (a notification's attachment, a prefetch).
    public func store(_ data: Data, for path: String) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: fileURL(for: path), options: .atomic)
        writesSinceTrim += 1
        if writesSinceTrim >= 20 {
            writesSinceTrim = 0
            trim()
        }
    }

    public func remove(_ path: String) {
        try? FileManager.default.removeItem(at: fileURL(for: path))
    }

    /// Bytes on disk now.
    public func totalBytes() -> Int {
        files().reduce(0) { $0 + $1.bytes }
    }

    /// Removes the least recently used pictures until the folder is within its budget.
    public func trim() {
        var all = files().sorted { $0.used < $1.used }
        var total = all.reduce(0) { $0 + $1.bytes }
        while total > budgetBytes, !all.isEmpty {
            let oldest = all.removeFirst()
            try? FileManager.default.removeItem(at: oldest.url)
            total -= oldest.bytes
        }
    }

    /// Removes every picture (signing out, resetting the cache).
    public func removeAll() {
        try? FileManager.default.removeItem(at: directory)
    }

    /// Removes every picture but these paths' (say, the ones a saved item still needs).
    /// Answers the bytes freed.
    @discardableResult
    public func removeAll(keeping paths: Set<String>) -> Int {
        let keep = Set(paths.map { fileURL(for: $0).lastPathComponent })
        var freed = 0
        for file in files() where !keep.contains(file.url.lastPathComponent) {
            try? FileManager.default.removeItem(at: file.url)
            freed += file.bytes
        }
        return freed
    }

    private func files() -> [(url: URL, bytes: Int, used: Date)] {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys)) ?? []
        return urls.compactMap { url in
            guard let v = try? url.resourceValues(forKeys: Set(keys)) else { return nil }
            return (url, v.fileSize ?? 0, v.contentModificationDate ?? .distantPast)
        }
    }
}
