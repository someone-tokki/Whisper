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

    func classified(_ item: LibraryItem) -> LibraryItem {
        guard item.fileExtension == "TXT", let known = textFiles[item.url],
              known.modifiedAt == item.modifiedAt, known.fileSize == item.fileSize else { return item }
        return known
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
            }
        }
        return false
    }
}

enum WorkIdentity {
    static func code(_ path: String) -> String? {
        guard let match = path.range(of: #"(?i)RJ[0-9]{5,10}(?![0-9])"#, options: .regularExpression, range: nil, locale: nil) else { return nil }
        return String(path[match]).uppercased()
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

    static func conflict(_ a: URL, _ b: URL) -> Bool {
        if let left = code(a.path), let right = code(b.path), left != right { return true }
        let other = variant(b.path)
        return variant(a.path).contains { key, value in other[key].map { $0 != value } ?? false }
    }

    static func base(_ url: URL) -> URL {
        var folder = url.deletingLastPathComponent()
        let possible = MediaLibrary.mediaExtensions.union(MediaLibrary.subtitleExtensions)
            .union(["media","audio","subtitles","subtitle","subs","sub","音声","字幕","翻译","音频","中文","日本語","zh","ja","en","tracks","images","イラスト","插画","cover","特典","おまけ","bonus","free talk","フリートーク"])
        while folder.pathComponents.count > 1 {
            let name = folder.lastPathComponent.lowercased()
            if !possible.contains(name) && variant(name).isEmpty { break }
            folder.deleteLastPathComponent()
        }
        return folder
    }
}
