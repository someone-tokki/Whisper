import Foundation

@MainActor
final class PlaylistStore: ObservableObject {
    @Published private(set) var playlists: [Playlist] = []
    @Published var errorMessage: String?
    @Published var statusMessage: String?

    weak var player: PlayerViewModel?
    private typealias Archive = LibraryArchive<[Playlist]>
    private let storageURL: URL
    private let paths: LibraryPaths
    private var readFailure: String?
    private let write: (Data, URL) throws -> Void

    init(directory: URL = AppStorageLocation.applicationSupportDirectory,
         root: URL = .documentsDirectory,
         write: @escaping (Data, URL) throws -> Void = { try $0.write(to: $1, options: .atomic) }) {
        paths = LibraryPaths(root: root)
        storageURL = directory.appendingPathComponent("playlists.json")
        self.write = write
        refresh()
    }

    func refresh() {
        do {
            let data = try Data(contentsOf: storageURL)
            let decoder = JSONDecoder()
            if let header = try? decoder.decode(Archive.Header.self, from: data) {
                try header.check()
                playlists = try decoder.decode(Archive.self, from: data).value.map { list in
                    var restored = list
                    restored.itemPaths = try list.itemPaths.map(paths.expanded)
                    return restored
                }
            } else {
                let old = try decoder.decode([Playlist].self, from: data)
                let mapping = paths.legacyMapping(old.flatMap(\.itemPaths), support: storageURL.deletingLastPathComponent())
                playlists = old.map { list in
                    var restored = list
                    restored.itemPaths = list.itemPaths.map { mapping[$0] ?? $0 }
                    return restored
                }
                try LibraryPaths.backup(storageURL, reason: "legacy")
                try persist(playlists)
            }
            readFailure = nil
            errorMessage = nil
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile && playlists.isEmpty {
            readFailure = nil
        } catch {
            readFailure = L10n.format("无法读取播放列表：%@", error.localizedDescription)
            errorMessage = readFailure
        }
    }

    func playlist(id: UUID) -> Playlist? {
        playlists.first { $0.id == id }
    }

    func createPlaylist(name rawName: String, note: String) -> Playlist? {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        let list = Playlist(name: uniqueName(name), note: note.trimmingCharacters(in: .whitespacesAndNewlines), itemPaths: [])
        return commit([list] + playlists, message: L10n.string("已创建播放列表")) ? list : nil
    }

    @discardableResult
    func updatePlaylist(id: UUID, name rawName: String, note: String) -> Bool {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return false }
        return edit(id) { list in
            list.name = uniqueName(name, excluding: id)
            list.note = note.trimmingCharacters(in: .whitespacesAndNewlines)
            return nil
        }
    }

    @discardableResult
    func deletePlaylist(id: UUID) -> Bool {
        deletePlaylists(ids: [id])
    }

    @discardableResult
    func deletePlaylists(ids: [UUID]) -> Bool {
        let removed = Set(ids)
        let next = playlists.filter { !removed.contains($0.id) }
        return commit(next, message: L10n.count("deleted_playlist_count", playlists.count - next.count))
    }

    @discardableResult
    func addMedia(to id: UUID, urls: [URL]) -> Bool {
        edit(id) { list in
            let count = list.itemPaths.count
            list.itemPaths = unique(list.itemPaths + urls.map(\.standardizedFileURL.path))
            return L10n.count("added_media_count", list.itemPaths.count - count)
        }
    }

    @discardableResult
    func removeMedia(from id: UUID, paths: Set<String>) -> Bool {
        edit(id) { list in
            let count = list.itemPaths.count
            list.itemPaths.removeAll { paths.contains($0) }
            return L10n.count("removed_media_count", count - list.itemPaths.count)
        }
    }

    @discardableResult
    func replaceMedia(in id: UUID, with urls: [URL]) -> Bool {
        edit(id) { list in
            list.itemPaths = unique(urls.map(\.standardizedFileURL.path))
            return nil
        }
    }

    func playbackQueue(for playlistID: UUID, currentURL: URL? = nil) -> PlaybackQueue? {
        guard let playlist = playlist(id: playlistID) else { return nil }
        let urls = playlist.itemPaths.map(URL.init(fileURLWithPath:))
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        guard let first = urls.first else {
            errorMessage = L10n.string("列表中没有可播放的文件。")
            return nil
        }
        let current = currentURL ?? first
        guard urls.contains(where: { $0.standardizedFileURL.path == current.standardizedFileURL.path }) else {
            errorMessage = L10n.string("文件已失效，请重新选择。")
            return nil
        }
        return PlaybackQueue(source: .playlist(playlistID.uuidString),
                             items: urls, currentURL: current)
    }

    func apply(_ change: LibraryChange) throws {
        var next = playlists
        for index in next.indices {
            let old = next[index].itemPaths
            let paths = unique(old.compactMap(change.mapped))
            if paths != old {
                next[index].itemPaths = paths
                next[index].updatedAt = .now
            }
        }
        guard commit(next, syncQueue: false) else { throw CocoaError(.fileWriteUnknown) }
    }

    private func uniqueName(_ name: String, excluding id: UUID? = nil) -> String {
        let existing = Set(playlists.filter { $0.id != id }.map(\.name))
        var candidate = name
        var suffix = 1
        while existing.contains(candidate) {
            candidate = "\(name)-\(suffix)"
            suffix += 1
        }
        return candidate
    }

    private func unique(_ paths: [String]) -> [String] {
        var seen = Set<String>()
        return paths.filter { seen.insert($0).inserted }
    }

    private func edit(_ id: UUID, mutate: (inout Playlist) -> String?) -> Bool {
        guard let index = playlists.firstIndex(where: { $0.id == id }) else { return false }
        var candidate = playlists
        let message = mutate(&candidate[index])
        if candidate[index] != playlists[index] { candidate[index].updatedAt = .now }
        return commit(candidate, message: message)
    }

    private func persist(_ lists: [Playlist]) throws {
        let portable = lists.map { list in
            var stored = list
            stored.itemPaths = list.itemPaths.map(paths.stored)
            return stored
        }
        let data = try JSONEncoder().encode(Archive(portable))
        try AppStorageLocation.ensureDirectory(for: storageURL)
        try write(data, storageURL)
    }

    private func commit(_ candidate: [Playlist], message: String? = nil, syncQueue: Bool = true) -> Bool {
        statusMessage = nil
        if let readFailure {
            errorMessage = readFailure
            return false
        }
        do {
            if playlists != candidate {
                try persist(candidate)
                let previous = playlists
                playlists = candidate
                if syncQueue, let player, case .playlist(let id) = player.state.playbackQueue.source,
                   let old = previous.first(where: { $0.id.uuidString == id }) {
                    let updated = candidate.first { $0.id == old.id }
                    if old.itemPaths != updated?.itemPaths {
                        player.synchronizePlaylist(updated?.itemPaths ?? [])
                    }
                }
            }
            errorMessage = nil
            statusMessage = message
            return true
        } catch {
            errorMessage = L10n.format("无法保存播放列表：%@", error.localizedDescription)
            return false
        }
    }
}
