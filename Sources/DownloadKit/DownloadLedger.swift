// The manager's records on disk: one JSON file of DownloadItems, and a folder of resume data,
// one file per download. A relaunched app reads them back, so a task that finishes while the
// app was gone still lands in the right place, and an interrupted one carries on from where it
// stopped.

import CryptoKit
import Foundation

struct DownloadLedger: Sendable {
    let file: URL
    let resumeFolder: URL

    /// `name` is the manager's identifier, made safe for a file name.
    init(directory: URL, name: String) {
        let safe = String(name.map { $0.isLetter || $0.isNumber || "._-".contains($0) ? $0 : "_" })
        file = directory.appendingPathComponent(safe + ".json")
        resumeFolder = directory.appendingPathComponent(safe + "-resume", isDirectory: true)
    }

    func load() -> [String: DownloadItem] {
        guard let data = try? Data(contentsOf: file),
              let items = try? Self.decoder.decode([DownloadItem].self, from: data) else { return [:] }
        return Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
    }

    func save(_ items: [String: DownloadItem]) {
        let list = items.values.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
        guard let data = try? Self.encoder.encode(list) else { return }
        try? DownloadStorage.prepare(folder: file.deletingLastPathComponent())
        try? data.write(to: file, options: DownloadStorage.writeOptions)
    }

    // MARK: Resume data

    func resumeFile(_ id: String) -> URL {
        let hash = SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
        return resumeFolder.appendingPathComponent(hash + ".resume")
    }

    func resumeData(_ id: String) -> Data? {
        try? Data(contentsOf: resumeFile(id))
    }

    func saveResumeData(_ data: Data, for id: String) {
        try? DownloadStorage.prepare(folder: resumeFolder)
        try? data.write(to: resumeFile(id), options: DownloadStorage.writeOptions)
    }

    func removeResumeData(_ id: String) {
        try? FileManager.default.removeItem(at: resumeFile(id))
    }

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys]
        return e
    }()

    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()
}
