import Foundation

struct PlaybackProgressRecord: Codable, Sendable {
    var position: TimeInterval
    var duration: TimeInterval
    var updatedAt: Date
    var completed: Bool

    var progress: Double {
        guard duration > 0 else { return 0 }
        return min(max(position / duration, 0), 1)
    }
}

@MainActor
final class PlaybackProgressStore: ObservableObject {
    static let shared = PlaybackProgressStore()
    @Published private(set) var records: [String: PlaybackProgressRecord]
    private let fileURL: URL
    private let writer = DispatchQueue(label: "Whisper.playbackProgress", qos: .utility)
    private var persistTask: Task<Void, Never>?
    private let readError: Error?
    private var dirty = false

    init(directory: URL = AppStorageLocation.applicationSupportDirectory) {
        fileURL = directory.appendingPathComponent("playback-progress.plist")
        do {
            let data = try Data(contentsOf: fileURL)
            records = try PropertyListDecoder().decode([String: PlaybackProgressRecord].self, from: data)
            readError = nil
        } catch {
            records = [:]
            readError = (error as? CocoaError)?.code == .fileReadNoSuchFile ? nil : error
        }
    }

    func record(for url: URL) -> PlaybackProgressRecord? {
        records[url.standardizedFileURL.path]
    }

    func save(position: TimeInterval, duration: TimeInterval, for url: URL, completed: Bool = false) {
        guard duration.isFinite, duration > 0, position.isFinite else { return }
        let position = min(max(position, 0), duration)
        dirty = true
        records[url.standardizedFileURL.path] = PlaybackProgressRecord(
            position: position, duration: duration, updatedAt: Date(), completed: completed
        )
        persistTask?.cancel()
        persistTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.2))
            guard !Task.isCancelled, let self, self.readError == nil else { return }
            self.writer.async { [records = self.records, fileURL = self.fileURL] in
                try? Self.persist(records, to: fileURL)
            }
        }
    }

    func apply(_ change: LibraryChange) throws {
        if let readError { throw readError }
        guard records.keys.contains(where: change.includes) else {
            try persistNow()
            return
        }
        var next = records
        for (path, value) in records where change.includes(path) {
            next.removeValue(forKey: path)
            if let newPath = change.mapped(path) { next[newPath] = value }
        }
        records = next
        dirty = true
        try persistNow()
    }

    // A forced save waits for any older snapshot already handed to the writer.
    func persistNow() throws {
        persistTask?.cancel()
        persistTask = nil
        if let readError { throw readError }
        guard dirty else { return }
        try writer.sync { try Self.persist(records, to: fileURL) }
        dirty = false
    }

    private nonisolated static func persist(_ snapshot: [String: PlaybackProgressRecord], to fileURL: URL) throws {
        let data = try PropertyListEncoder().encode(snapshot)
        try AppStorageLocation.ensureDirectory(for: fileURL)
        try data.write(to: fileURL, options: .atomic)
    }
}
