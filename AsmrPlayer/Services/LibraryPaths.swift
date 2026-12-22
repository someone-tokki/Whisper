import Foundation

// Version 2 stores paths inside Documents as relative paths. External URLs remain
// absolute and must never be interpreted as files in the local library.
struct LibraryArchive<Value: Codable>: Codable {
    let version: Int
    let value: Value

    init(_ value: Value) {
        version = 2
        self.value = value
    }

    struct Header: Decodable {
        let version: Int
        func check() throws {
            guard version == 2 else { throw CocoaError(.fileReadUnknown) }
        }
    }
}

struct LibraryPaths: Sendable {
    private let prefix: String

    init(root: URL) {
        prefix = root.standardizedFileURL.path + "/"
    }

    func stored(_ path: String) -> String {
        path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : path
    }

    func expanded(_ path: String) throws -> String {
        if path.hasPrefix("/") { return path }
        guard !path.isEmpty, path.split(separator: "/", omittingEmptySubsequences: false)
            .allSatisfy({ !$0.isEmpty && $0 != ".." && $0 != "." }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return prefix + path
    }

    // Pre-v2 files have no root. Prefer an explicit root saved by the two
    // companion stores. Otherwise recognize only the iOS app-container layout.
    private struct RootHint: Decodable { let root: String }
    func legacyMapping(_ paths: [String], support: URL) -> [String: String] {
        let hints = ["voice-library-v1.plist", "subtitle-tracks-v2.plist"].compactMap { name -> String? in
            guard let data = try? Data(contentsOf: support.appendingPathComponent(name)),
                  let hint = try? PropertyListDecoder().decode(RootHint.self, from: data),
                  hint.root.hasPrefix("/"), hint.root != "/" else { return nil }
            return hint.root + "/"
        }
        var targets: [String: Set<String>] = [:]
        for path in Set(paths) {
            var target = path
            if !path.hasPrefix(prefix) {
                let known = hints.filter { path.hasPrefix($0) }.max { $0.count < $1.count }
                let old = known ?? Self.containerPrefix(path)
                if let old, let candidate = try? expanded(String(path.dropFirst(old.count))),
                   candidate.hasPrefix(prefix) {
                    target = candidate
                }
            }
            targets[target, default: []].insert(path)
        }
        // If two generations contain the same name, preserve both original
        // keys and the backup. Never overwrite a newer local record.
        var mapping = [String: String]()
        for (target, sources) in targets where sources.count == 1 {
            if let source = sources.first { mapping[source] = target }
        }
        return mapping
    }

    private static func containerPrefix(_ path: String) -> String? {
        guard let range = path.range(of: "/Containers/Data/Application/", options: .caseInsensitive) else { return nil }
        let tail = path[range.upperBound...]
        let uuid = tail.prefix(while: { $0 != "/" })
        guard UUID(uuidString: String(uuid)) != nil, tail.dropFirst(uuid.count).hasPrefix("/Documents/") else { return nil }
        return String(path[..<range.upperBound]) + uuid + "/Documents/"
    }

    static func backup(_ url: URL, reason: String) throws {
        let copy = url.appendingPathExtension("\(reason)-\(UUID().uuidString)")
        try FileManager.default.copyItem(at: url, to: copy)
    }

    func journalData(_ change: LibraryChange) throws -> Data {
        let paths = [change.source, change.destination].compactMap { $0 }.map(stored)
        return try PropertyListEncoder().encode(LibraryArchive(paths))
    }

    func journalChange(_ url: URL) throws -> LibraryChange {
        let data = try Data(contentsOf: url)
        let decoder = PropertyListDecoder()
        typealias Archive = LibraryArchive<[String]>
        let paths: [String]
        if let header = try? decoder.decode(Archive.Header.self, from: data) {
            try header.check()
            paths = try decoder.decode(Archive.self, from: data).value.map(expanded)
        } else {
            let old = try decoder.decode(LibraryChange.self, from: data)
            let originals = [old.source, old.destination].compactMap { $0 }
            let mapping = legacyMapping(originals, support: url.deletingLastPathComponent())
            paths = originals.map { mapping[$0] ?? $0 }
        }
        guard (1...2).contains(paths.count), paths.allSatisfy({
            URL(fileURLWithPath: $0).standardizedFileURL.path.hasPrefix(prefix)
        }) else { throw CocoaError(.fileReadCorruptFile) }
        return LibraryChange(URL(fileURLWithPath: paths[0]), movingTo: paths.count == 2 ? URL(fileURLWithPath: paths[1]) : nil)
    }
}
