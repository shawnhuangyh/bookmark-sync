import Foundation
import SyncCore

/// Past sync runs, newest first: one JSON file each in `Paths.history`, private like the backups.
@MainActor
final class HistoryStore: ObservableObject {
    nonisolated static let limit = 100

    @Published private(set) var records: [SyncRecord] = []

    /// File work happens here, in order, so a write never lands after a later clear.
    private let disk = DispatchQueue(label: "BookmarkSync.history")
    /// Set once the user clears history, so records still being loaded from before aren't put back.
    private var cleared = false

    init() {
        disk.async { [weak self] in
            let loaded = Self.readAll()
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, !self.cleared else { return }
                    let have = Set(self.records.map(\.id))
                    self.records = Array((self.records + loaded.filter { !have.contains($0.id) }).sorted { $0.date > $1.date }.prefix(Self.limit))
                }
            }
        }
    }

    func add(_ record: SyncRecord) {
        records.insert(record, at: 0)
        if records.count > Self.limit { records.removeLast(records.count - Self.limit) }
        disk.async { Self.write(record) }
    }

    func clear() {
        cleared = true
        records = []
        disk.async {
            for f in Self.files() { try? FileManager.default.removeItem(at: Paths.history.appending(path: f)) }
        }
    }

    // MARK: - Files

    /// Names start with the time in milliseconds, so sorting them sorts by date.
    private nonisolated static func files() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: Paths.history.path)) ?? []).filter { $0.hasSuffix(".json") }.sorted()
    }

    private nonisolated static func readAll() -> [SyncRecord] {
        files().reversed().prefix(limit).compactMap { f in
            (try? Data(contentsOf: Paths.history.appending(path: f))).flatMap { try? JSONDecoder().decode(SyncRecord.self, from: $0) }
        }
    }

    private nonisolated static func write(_ record: SyncRecord) {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: Paths.history, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let url = Paths.history.appending(path: String(format: "%013.0f ", record.date.timeIntervalSince1970 * 1000) + record.id.uuidString + ".json")
            try JSONEncoder().encode(record).write(to: url, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            for f in files().dropLast(limit) { try? fm.removeItem(at: Paths.history.appending(path: f)) }
        } catch {
            NSLog("Bookmark Sync: couldn't save history: \(error.localizedDescription)")
        }
    }
}
