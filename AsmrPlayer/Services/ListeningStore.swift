import Foundation

struct ListeningNotes: Codable, Sendable {
    var metadata = [String: WorkInfo]()
    var members = [String: String]()
    var locations = [UUID: String]()
    var unavailable = Set<UUID>()
    var root: String?
    var sleep: [SleepPosition]?
    var clips: [AudioClip]?
    var captions: [String: [String: CaptionPreference]]?

    mutating func reference(to url: URL) -> UUID {
        let path = url.standardizedFileURL.path
        if let found = locations.first(where: { $0.value == path && !unavailable.contains($0.key) }) { return found.key }
        let id = UUID()
        locations[id] = path
        return id
    }

    func url(_ id: UUID) -> URL? {
        guard !unavailable.contains(id), let path = locations[id], FileManager.default.fileExists(atPath: path) else { return nil }
        return URL(fileURLWithPath: path)
    }

    mutating func apply(_ change: LibraryChange) {
        for (key, path) in locations where change.includes(path) {
            if let mapped = change.mapped(path) { locations[key] = mapped }
            else { unavailable.insert(key) }
        }
        if let captions {
            var remapped = [String: [String: CaptionPreference]]()
            for (file, records) in captions {
                guard let target = change.mapped(file) else { continue }
                for (source, var option) in records {
                    option.second = option.second.flatMap(change.mapped)
                    if let key = change.mapped(source) { remapped[target, default: [:]][key] = option }
                }
            }
            self.captions = remapped
        }
        var updated = [String: WorkInfo]()
        for (key, var info) in metadata {
            info.cover = info.cover.flatMap(change.mapped)
            if let target = change.mapped(key) { updated[target] = info }
        }
        metadata = updated
        var assignments = [String: String]()
        for (path, work) in members {
            if let mapped = change.mapped(path), let target = change.mapped(work) { assignments[mapped] = target }
        }
        members = assignments
    }
}

@MainActor
final class ListeningStore {
    private let file: URL
    private var failure: Error?
    private(set) var value = ListeningNotes()

    init(directory: URL, root: URL? = nil) {
        file = directory.appendingPathComponent("voice-library-v1.plist")
        do {
            value = try PropertyListDecoder().decode(ListeningNotes.self, from: Data(contentsOf: file))
            if let root, let old = value.root, old != root.path {
                value.apply(LibraryChange(URL(fileURLWithPath: old), movingTo: root))
            }
        } catch {
            if (error as? CocoaError)?.code != .fileReadNoSuchFile { failure = error }
        }
        if let root { value.root = root.path }
    }

    func edit(_ change: (inout ListeningNotes) -> Void) throws {
        if let failure { throw failure }
        var next = value
        change(&next)
        let data = try PropertyListEncoder().encode(next)
        try AppStorageLocation.ensureDirectory(for: file)
        try data.write(to: file, options: .atomic)
        value = next
    }
}
