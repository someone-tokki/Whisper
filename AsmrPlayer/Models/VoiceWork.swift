import Foundation

struct WorkInfo: Codable, Equatable, Sendable {
    var title = ""
    var cv = ""
    var circle = ""
    var tags = ""
    var series = ""
    var cover: String?
    var edition: String?

    static func read(_ url: URL) -> WorkInfo? {
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        func field(_ key: String) -> String {
            object[key] as? String ?? (object[key] as? [String])?.joined(separator: " · ") ?? ""
        }
        return WorkInfo(title: field("title"), cv: field("cv"), circle: field("circle"),
                        tags: field("tags"), series: field("series"))
    }
}

struct VoiceEdition: Identifiable, Sendable {
    let id: String
    let tracks: [URL]
}

struct VoiceWork: Identifiable, Sendable {
    let id: String
    let info: WorkInfo
    let code: String?
    let editions: [VoiceEdition]
    let extra: [URL]
    let images: [URL]

    var cover: URL? { images.first(where: { $0.path == info.cover }) ?? images.first }
    var primary: VoiceEdition? { editions.first(where: { $0.id == info.edition }) ?? editions.first }
    var allAudio: [URL] { editions.flatMap(\.tracks) + extra }
    var fields: [String] {
        [info.title, code ?? "", info.cv, info.circle, info.series, info.tags].filter { !$0.isEmpty }
    }

    func match(_ query: String) -> String? {
        let text = LibrarySnapshot.normalize(fields.joined(separator: " "))
        let parts = LibrarySnapshot.normalize(query).split(separator: " ")
        guard !parts.isEmpty, parts.allSatisfy({ text.contains($0) }) else { return nil }
        return fields.dropFirst().filter { field in
            let term = LibrarySnapshot.normalize(field)
            return parts.contains(where: { term.contains($0) })
        }.joined(separator: " · ")
    }

    static func trackKeywords(_ works: [VoiceWork]) -> [URL: String] {
        var result = [URL: String]()
        for work in works {
            guard !Task.isCancelled else { return [:] }
            let text = LibrarySnapshot.normalize(work.fields.joined(separator: " "))
            for file in work.allAudio { result[file] = text }
        }
        return result
    }

    static func ordered(_ a: URL, _ b: URL) -> Bool {
        a.path.localizedStandardCompare(b.path) == .orderedAscending
    }

    static func build(index: LibrarySnapshot, notes: ListeningNotes) -> [VoiceWork] {
        var groups = [String: [URL]]()
        var assets = [String: [URL]]()
        var metadata = [String: WorkInfo]()
        var titles = [String: String]()
        var codes = [String: String]()
        for item in index.items {
            guard !Task.isCancelled else { return [] }
            let url = item.url
            let audio = item.kind == .media && !MediaLibrary.isVideo(url)
            let info = ["work.json","metadata.json"].contains(url.lastPathComponent.lowercased())
            guard audio || info || item.kind == .image else { continue }
            let relative = String(url.path.dropFirst(index.root.path.count + 1))
            let code = WorkIdentity.code(relative)
            let base = WorkIdentity.base(url)
            let basePath = base.path.hasPrefix(index.root.path + "/") ? base.path : index.root.path
            let id = notes.members[url.path] ?? code ?? basePath
            if let code { codes[id] = code }
            if info && item.fileSize < 1_000_000 {
                metadata[id] = WorkInfo.read(url)
            } else if audio {
                if titles[id] == nil {
                    let directory = relative.split(separator: "/").first { part in
                        guard let code else { return false }
                        return part.uppercased().contains(code)
                    }
                    titles[id] = directory.map(String.init) ?? URL(fileURLWithPath: basePath).lastPathComponent
                }
                groups[id, default: []].append(url)
            } else if item.kind == .image { assets[id, default: []].append(url) }
        }
        return groups.compactMap { id, files -> VoiceWork? in
            if Task.isCancelled { return nil }
            var info = notes.metadata[id] ?? metadata[id] ?? WorkInfo()
            if info.title.isEmpty { info.title = titles[id] ?? id }
            var tracks = [String: [URL]]()
            var extra = [URL]()
            for url in files {
                // A title such as "RJ...【特典付き】" describes the whole release.
                // Classify bonus tracks from the path *inside* that release.
                let relative = String(url.path.dropFirst(index.root.path.count + 1))
                let parts = relative.split(separator: "/")
                let core: String
                if let i = parts.dropLast().firstIndex(where: { WorkIdentity.code(String($0)) != nil }) {
                    core = parts.dropFirst(i + 1).joined(separator: "/")
                } else {
                    let base = WorkIdentity.base(url)
                    core = base.path.hasPrefix(index.root.path + "/")
                        ? String(url.path.dropFirst(base.path.count + 1)) : relative
                }
                let lower = core.lowercased()
                if ["特典","おまけ","フリートーク","free talk","freetalk","bonus","试听","試聴","体験版"].contains(where: lower.contains) {
                    extra.append(url)
                    continue
                }
                let variant = WorkIdentity.variant(core)
                var labels = ["se","bgm"].compactMap { key in
                    variant[key].map { key.uppercased() + ($0 == "on" ? "あり" : "なし") }
                }
                let components = core.split(separator: "/").dropLast()
                for part in components where !MediaLibrary.audioExtensions.contains(part.lowercased()) &&
                    WorkIdentity.variant(String(part)).isEmpty && WorkIdentity.code(String(part)) == nil &&
                    !["media","audio","音声",info.title.lowercased()].contains(part.lowercased()) {
                    labels.append(String(part))
                }
                labels.append(url.pathExtension.uppercased())
                tracks[labels.joined(separator: " · "), default: []].append(url)
            }
            let editions = tracks.keys.sorted { lhs, rhs in
                if lhs.hasSuffix("WAV") != rhs.hasSuffix("WAV") { return lhs.hasSuffix("WAV") }
                return lhs.localizedStandardCompare(rhs) == .orderedAscending
            }.map { VoiceEdition(id: $0, tracks: (tracks[$0] ?? []).sorted(by: ordered)) }
            var images = (assets[id] ?? []).sorted(by: ordered)
            if let i = images.firstIndex(where: { ["cover","folder","封面","ジャケット"].contains(MediaLibrary.displayName(for: $0).lowercased()) }) {
                images.insert(images.remove(at: i), at: 0)
            }
            return VoiceWork(id: id, info: info, code: codes[id], editions: editions, extra: extra.sorted(by: ordered), images: images)
        }.sorted { $0.info.title.localizedStandardCompare($1.info.title) == .orderedAscending }
    }
}
