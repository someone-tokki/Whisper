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
    private typealias Records = [String: PlaybackProgressRecord]
    private typealias Archive = LibraryArchive<Records>
    @Published private(set) var records: [String: PlaybackProgressRecord] = [:]
    @Published private(set) var warning: String?
    private let fileURL: URL
    private let paths: LibraryPaths
    private let writer = DispatchQueue(label: "Whisper.playbackProgress", qos: .utility)
    private var persistTask: Task<Void, Never>?
    private var readError: Error?
    private var dirty = false
    private var revision = 0
    private var submission = 0
    private var reportedFailure = false

    init(directory: URL = AppStorageLocation.applicationSupportDirectory, root: URL = .documentsDirectory) {
        fileURL = directory.appendingPathComponent("playback-progress.plist")
        paths = LibraryPaths(root: root)
        do {
            let data = try Data(contentsOf: fileURL)
            let decoder = PropertyListDecoder()
            let legacy: Bool
            do {
                if let header = try? decoder.decode(Archive.Header.self, from: data) {
                    try header.check()
                    let saved = try decoder.decode(Archive.self, from: data)
                    records = try Self.remap(saved.value, using: paths.expanded)
                    legacy = false
                } else {
                    let saved = try decoder.decode(Records.self, from: data)
                    let mapping = paths.legacyMapping(Array(saved.keys), support: directory)
                    records = try Self.remap(saved) { mapping[$0] ?? $0 }
                    legacy = true
                }
            } catch is DecodingError {
                // Only a decoding failure is recoverable this way. A locked file,
                // unknown version or failed backup must never be overwritten.
                try LibraryPaths.backup(fileURL, reason: "corrupt")
                try Self.persist([:], to: fileURL, paths: paths)
                warning = L10n.string("播放进度文件已损坏。已备份原文件，新进度将重新记录。")
                return
            }
            if legacy {
                try LibraryPaths.backup(fileURL, reason: "legacy")
                try Self.persist(records, to: fileURL, paths: paths)
            }
        } catch {
            if (error as? CocoaError)?.code != .fileReadNoSuchFile {
                readError = error
                warning = L10n.format("无法读取播放进度：%@", error.localizedDescription)
            }
        }
    }

    private nonisolated static func remap(_ records: Records, using transform: (String) throws -> String) throws -> Records {
        var result = Records(minimumCapacity: records.count)
        for (key, record) in records {
            let path = try transform(key)
            guard result.updateValue(record, forKey: path) == nil else { throw CocoaError(.fileReadCorruptFile) }
        }
        return result
    }

    func record(for url: URL) -> PlaybackProgressRecord? {
        records[url.standardizedFileURL.path]
    }

    func save(position: TimeInterval, duration: TimeInterval, for url: URL, completed: Bool = false) {
        guard duration.isFinite, duration > 0, position.isFinite else { return }
        let position = min(max(position, 0), duration)
        dirty = true
        revision &+= 1
        records[url.standardizedFileURL.path] = PlaybackProgressRecord(
            position: position, duration: duration, updatedAt: Date(), completed: completed
        )
        persistTask?.cancel()
        persistTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.2))
            guard !Task.isCancelled, let self, self.readError == nil else { return }
            self.submitSnapshot()
        }
    }

    private func submitSnapshot() {
        submission &+= 1
        let ticket = submission, savedRevision = revision
        writer.async { [weak self, records, fileURL, paths] in
            let result = Result { try Self.persist(records, to: fileURL, paths: paths) }
            Task { @MainActor [weak self] in
                guard let self, ticket == self.submission else { return }
                switch result {
                case .success:
                    if self.revision == savedRevision { self.dirty = false }
                    self.clearWriteFailure()
                case .failure(let error):
                    if !self.reportedFailure {
                        self.reportedFailure = true
                        self.warning = L10n.format("无法保存播放进度：%@", error.localizedDescription)
                    }
                }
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
        submission &+= 1
        try writer.sync { try Self.persist(records, to: fileURL, paths: paths) }
        dirty = false
        clearWriteFailure()
    }

    private func clearWriteFailure() {
        guard reportedFailure else { return }
        reportedFailure = false
        warning = nil
    }

    private nonisolated static func persist(_ snapshot: Records, to fileURL: URL, paths: LibraryPaths) throws {
        let portable = try remap(snapshot, using: paths.stored)
        let data = try PropertyListEncoder().encode(Archive(portable))
        try AppStorageLocation.ensureDirectory(for: fileURL)
        try data.write(to: fileURL, options: .atomic)
    }
}
