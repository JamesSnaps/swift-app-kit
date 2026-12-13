// Storage accounting for downloads: how much a folder holds, how much the phone has free for
// things the person asked for, and folders made the way kept files should be (never backed up,
// readable after the first unlock so background work can use them). StorageBudget is the sum an
// app does before starting a download against its own limit.
//
//   let used = DownloadStorage.size(of: downloads)                      // bytes, every file under it
//   let byBook = DownloadStorage.usage(in: downloads)                   // ["book-12": 41_000_000, …]
//   let budget = StorageBudget(limit: 5_000_000_000, reserve: 1_000_000_000)
//   let free = budget.bytesToFree(used: used, adding: 400_000_000,
//                                 available: DownloadStorage.availableCapacity(for: downloads))
//
// Keep downloads in Application Support, not Caches or tmp: iOS empties those when space runs low.

import Foundation

public enum DownloadStorage {
    /// The bytes of a file, or of every file under a folder (their sizes, not blocks on disk). 0
    /// when there's nothing there.
    public static func size(of url: URL) -> Int64 {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey]
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey]) else { return 0 }
        if values.isDirectory != true {
            return Int64((try? url.resourceValues(forKeys: keys))?.fileSize ?? 0)
        }
        guard let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys)) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in walker {
            guard let v = try? file.resourceValues(forKeys: keys), v.isRegularFile == true else { continue }
            total += Int64(v.fileSize ?? 0)
        }
        return total
    }

    /// The bytes under each folder (and file) directly inside `folder`, by name.
    public static func usage(in folder: URL) -> [String: Int64] {
        let children = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        var out: [String: Int64] = [:]
        for child in children { out[child.lastPathComponent] = size(of: child) }
        return out
    }

    /// Free space for things the person asked for (`volumeAvailableCapacityForImportantUsage`),
    /// which counts what iOS would clear from caches to make room. Nil when the system won't say.
    public static func availableCapacity(for url: URL) -> Int64? {
        var probe = url
        // The folder may not exist yet: ask about the nearest one that does.
        while !FileManager.default.fileExists(atPath: probe.path), probe.pathComponents.count > 1 {
            probe = probe.deletingLastPathComponent()
        }
        #if os(iOS) || os(macOS) || os(visionOS)
        if let important = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage {
            return important
        }
        #endif
        return (try? probe.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity).map(Int64.init)
    }

    /// Makes a folder (and its parents) if it isn't there, left out of backups. On iOS, files
    /// written into it with `writeOptions` can be read after the first unlock.
    public static func prepare(folder: URL) throws {
        guard !FileManager.default.fileExists(atPath: folder.path) else { return }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        excludeFromBackup(folder)
    }

    /// Left out of iCloud and computer backups: a download can be fetched again.
    public static func excludeFromBackup(_ url: URL) {
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    /// Readable after the first unlock (until the phone restarts), so background audio and
    /// background downloads can use it with the phone locked. A file moved into place keeps the
    /// protection it was made with, so set it after moving.
    public static func protectUntilFirstUnlock(_ url: URL) {
        #if os(iOS) || os(visionOS)
        try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                                               ofItemAtPath: url.path)
        #endif
    }

    /// For small files written beside downloads (records, manifests): atomic, and readable after
    /// the first unlock on iOS.
    public static var writeOptions: Data.WritingOptions {
        #if os(iOS) || os(visionOS)
        [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        #else
        [.atomic]
        #endif
    }
}

/// A storage limit for downloads, and the free space always left on the phone.
public struct StorageBudget: Sendable, Hashable, Codable {
    /// The most the downloads may use, in bytes.
    public var limit: Int64
    /// Free space to leave on the device whatever the limit says.
    public var reserve: Int64

    public init(limit: Int64, reserve: Int64 = 1_000_000_000) {
        self.limit = limit
        self.reserve = reserve
    }

    /// How many more bytes fit: under the limit and above the reserve. `available` is the
    /// device's free space (nil: unknown, so only the limit counts).
    public func room(used: Int64, available: Int64?) -> Int64 {
        var room = limit - used
        if let available { room = min(room, available - reserve) }
        return max(0, room)
    }

    /// How many bytes have to go before `adding` more fits (0 when it fits already).
    public func bytesToFree(used: Int64, adding: Int64, available: Int64?) -> Int64 {
        max(0, adding - room(used: used, available: available))
    }

    public func fits(used: Int64, adding: Int64, available: Int64?) -> Bool {
        bytesToFree(used: used, adding: adding, available: available) == 0
    }
}
