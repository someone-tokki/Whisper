import Foundation

struct SearchResultSection: Identifiable, Sendable {
    let filter: SearchFilter
    var items: [LibraryItem]
    var id: SearchFilter { filter }
}

// Immutable and shared by the file search, work browser and subtitle lookup.
struct LibrarySnapshot: Sendable {
    let id = UUID()
    let root: URL
    let items: [LibraryItem]
    let failed: Bool
    private let keys: [String]
    private let categories: [SearchFilter]
    private let directories: [LibraryItem]
    private let textFiles: [URL: LibraryItem]

    init(items: [LibraryItem] = [], root: URL, failed: Bool = false) {
        self.root = root
        self.items = items
        self.failed = failed
        self.directories = items.filter { $0.kind == .folder }
        self.textFiles = items.reduce(into: [:]) { result, file in
            if file.fileExtension == "TXT" { result[file.url] = file }
        }
        self.keys = items.map { Self.normalize(String($0.url.path.dropFirst(root.path.count))) }
        categories = items.map { SearchFilter(kind: $0.kind, fileExtension: $0.fileExtension) }
    }

    func cachedTextFile(_ item: LibraryItem) -> LibraryItem? {
        guard item.fileExtension == "TXT", item.kind != .folder, item.modifiedAt != .distantPast,
              let known = textFiles[item.url], let number = known.textFileNumber,
              number == item.textFileNumber, known.modifiedAt == item.modifiedAt,
              known.fileSize == item.fileSize else { return nil }
        return known
    }

    func classified(_ item: LibraryItem) -> LibraryItem {
        cachedTextFile(item) ?? item
    }

    static func normalize(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "ja_JP"))
            .split(whereSeparator: { $0.isWhitespace || "._-/／[]【】()（）".contains($0) }).joined(separator: " ")
    }

    func matches(_ query: String, filters: Set<SearchFilter>, trackKeywords: [URL: String] = [:]) -> [SearchResultSection] {
        let raw = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let words = Self.normalize(raw).split(separator: " ").map(String.init)
        let ext = raw.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
        let formatOnly = !ext.isEmpty && (raw.hasPrefix(".") || MediaLibrary.mediaExtensions.contains(ext)
            || MediaLibrary.subtitleExtensions.contains(ext) || MediaLibrary.imageExtensions.contains(ext))
        var exact = [SearchFilter: [LibraryItem]]()
        var rest = [SearchFilter: [LibraryItem]]()
        for i in items.indices {
            if Task.isCancelled { return [] }
            let type = categories[i]
            guard filters.contains(type) else { continue }
            let item = items[i]
            if !raw.isEmpty {
                if formatOnly && item.kind != .folder {
                    guard item.fileExtension.lowercased() == ext else { continue }
                } else {
                    guard !words.isEmpty, words.allSatisfy({ word in
                        keys[i].contains(word) || (type == .audio && trackKeywords[item.url]?.contains(word) == true)
                    }) else { continue }
                }
                if item.url.lastPathComponent.localizedCaseInsensitiveCompare(raw) == .orderedSame ||
                    item.title.localizedCaseInsensitiveCompare(raw) == .orderedSame {
                    exact[type, default: []].append(item)
                    continue
                }
            }
            rest[type, default: []].append(item)
        }
        let order = SearchFilter.allCases.filter { exact[$0] != nil } + SearchFilter.allCases.filter { exact[$0] == nil }
        return order.compactMap {
            let rows = (exact[$0] ?? []) + (rest[$0] ?? [])
            return rows.isEmpty ? nil : SearchResultSection(filter: $0, items: rows)
        }
    }

    // Bound each foreground poll. Also check file versions for in-place edits.
    func hasChanges(start: Int, limit: Int) -> Bool {
        for list in [directories, items] where !list.isEmpty {
            for offset in 0..<min(limit, list.count) {
                if Task.isCancelled { return false }
                let item = list[(start + offset) % list.count]
                let fresh = URL(fileURLWithPath: item.url.path, isDirectory: item.kind == .folder)
                guard let values = try? fresh.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
                      values.contentModificationDate == item.modifiedAt,
                      Int64(values.fileSize ?? 0) == item.fileSize else { return true }
                if let number = item.textFileNumber, LibraryItem.fileNumber(fresh) != number { return true }
            }
        }
        return false
    }
}

enum WorkIdentity {
    struct Location: Sendable {
        let directory: URL
        let directoryCode: String?
        let code: String?

        func containing(_ file: URL) -> Self {
            Self(directory: directory, directoryCode: directoryCode,
                 code: WorkIdentity.uniqueCode(file.lastPathComponent) ?? directoryCode)
        }

        func pathInsideWork(_ file: URL) -> String {
            file.standardizedFileURL.pathComponents.dropFirst(directory.pathComponents.count).joined(separator: "/")
        }

        func workID(inferredCode: String?) -> String {
            guard let code = code ?? inferredCode, code != directoryCode else { return directory.path }
            return directory.appendingPathComponent(".work-\(code)").path
        }
    }

    private static let release = try! NSRegularExpression(pattern: #"(?i)RJ[0-9]{5,10}(?![0-9])"#)

    static func code(_ path: String) -> String? {
        guard path.localizedCaseInsensitiveContains("RJ"),
              let match = release.firstMatch(in: path, range: NSRange(path.startIndex..., in: path)) else { return nil }
        return (path as NSString).substring(with: match.range).uppercased()
    }

    private static func uniqueCode(_ name: String) -> String? {
        guard name.localizedCaseInsensitiveContains("RJ") else { return nil }
        let codes = Set(release.matches(in: name, range: NSRange(name.startIndex..., in: name)).map {
            (name as NSString).substring(with: $0.range).uppercased()
        })
        return codes.count == 1 ? codes.first : nil
    }

    static func directory(of file: URL, within root: URL? = nil) -> Location {
        let parents = file.standardizedFileURL.deletingLastPathComponent().pathComponents
        let rootParts = root?.standardizedFileURL.pathComponents
        let boundary = rootParts.flatMap { parents.starts(with: $0) ? $0.count : nil } ?? 1
        for i in parents.indices.dropFirst(max(1, boundary - 1)).reversed() {
            if let code = uniqueCode(parents[i]) {
                let directory = URL(fileURLWithPath: NSString.path(withComponents: Array(parents.prefix(i + 1))), isDirectory: true)
                return Location(directory: directory, directoryCode: code, code: code)
            }
        }
        let folder = base(file.standardizedFileURL)
        let directory = folder.pathComponents.count < boundary ? (root?.standardizedFileURL ?? folder) : folder
        return Location(directory: directory, directoryCode: nil, code: nil)
    }

    static func location(of file: URL, within root: URL? = nil) -> Location {
        directory(of: file, within: root).containing(file)
    }

    static func variant(_ path: String) -> [String: String] {
        let name = path.lowercased().replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "_", with: "").replacingOccurrences(of: "-", with: "")
        var result: [String: String] = [:]
        for key in ["se", "bgm"] {
            if ["なし","無し","無","off","无"].contains(where: { name.contains(key + $0) }) ||
               name.range(of: "(?<![a-z])no" + key + "(?![a-z])", options: .regularExpression) != nil {
                result[key] = "off"
            } else if ["あり","有り","有","on"].contains(where: { name.contains(key + $0) }) {
                result[key] = "on"
            }
        }
        return result
    }

    static func base(_ url: URL) -> URL {
        var folder = url.deletingLastPathComponent()
        let possible = MediaLibrary.mediaExtensions.union(MediaLibrary.subtitleExtensions)
            .union(["media","audio","subtitles","subtitle","subs","sub","音声","字幕","翻译","音频","中文","日本語","zh","ja","en","tracks","images","イラスト","插画","cover","特典","おまけ","bonus","free talk","フリートーク"])
        while folder.pathComponents.count > 1 {
            let name = folder.lastPathComponent.lowercased()
            if !possible.contains(name) && variant(name).isEmpty && CaptionLanguage.tag(name) == nil { break }
            folder.deleteLastPathComponent()
        }
        return folder
    }
}

struct WorkAttribution: Sendable {
    let locations: [URL: WorkIdentity.Location]
    let workIDs: [URL: String]
    let legacyAliases: [String: String]

    init(index: LibrarySnapshot, notes: ListeningNotes) {
        var directories: [URL: WorkIdentity.Location] = [:]
        var locations: [URL: WorkIdentity.Location] = [:]
        var codes: [URL: Set<String>] = [:]
        let items = index.items.filter {
            $0.isPlayable || $0.isLoadableSubtitle || $0.kind == .image ||
            ["work.json", "metadata.json"].contains($0.url.lastPathComponent.lowercased())
        }
        for item in items {
            if Task.isCancelled { break }
            let folder = item.url.deletingLastPathComponent()
            let directory = directories[folder] ?? WorkIdentity.directory(of: item.url, within: index.root)
            directories[folder] = directory
            let location = directory.containing(item.url)
            locations[item.url] = location
            if item.isPlayable, let code = location.code { codes[location.directory, default: []].insert(code) }
        }

        var inferred: [URL: String] = [:]
        var legacy: [String: Set<String>] = [:]
        for item in items {
            if Task.isCancelled { break }
            guard let location = locations[item.url] else { continue }
            let candidates = codes[location.directory] ?? []
            if location.code == nil, candidates.count > 1, !item.isPlayable { continue }
            let id = location.workID(inferredCode: candidates.count == 1 ? candidates.first : nil)
            inferred[item.url] = id
            if item.isPlayable {
                let relative = item.url.pathComponents.dropFirst(index.root.pathComponents.count).joined(separator: "/")
                let base = WorkIdentity.base(item.url).path
                let fallback = base.hasPrefix(index.root.path + "/") ? base : index.root.path
                // Both historical indexes could use an RJ found above the actual release.
                for old in Set([WorkIdentity.code(relative) ?? fallback, WorkIdentity.code(item.url.path) ?? fallback]) {
                    legacy[old, default: []].insert(id)
                }
            }
        }
        let currentIDs = Set(inferred.values)
        let aliases = legacy.reduce(into: [String: String]()) { result, entry in
            if !currentIDs.contains(entry.key), entry.value.count == 1, let id = entry.value.first {
                result[entry.key] = id
            }
        }
        self.locations = locations
        self.legacyAliases = aliases
        self.workIDs = items.reduce(into: inferred) { result, item in
            if let override = notes.members[item.url.path] { result[item.url] = aliases[override] ?? override }
        }
    }

    static func migrating<Value: Equatable>(_ values: [String: Value], aliases: [String: String]) -> [String: Value] {
        var updated = values
        for (target, entries) in Dictionary(grouping: aliases, by: \.value) {
            let originalKeys = entries.map(\.key).filter { values[$0] != nil }
            guard let key = originalKeys.first, let value = values[key],
                  originalKeys.allSatisfy({ values[$0] == value }),
                  values[target] == nil || values[target] == value else { continue }
            updated[target] = value
            for key in originalKeys { updated[key] = nil }
        }
        return updated
    }
}
