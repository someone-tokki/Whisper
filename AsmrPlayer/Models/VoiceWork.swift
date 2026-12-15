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

    var cover: URL? {
        images.first(where: { $0.path == info.cover }) ?? images.first { file in
            let name = MediaLibrary.displayName(for: file).lowercased()
            return ["cover", "folder", "封面", "ジャケット"].contains(name) || name == code?.lowercased()
        }
    }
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

    static func build(index: LibrarySnapshot, notes: ListeningNotes, attribution: WorkAttribution? = nil) -> [VoiceWork] {
        let attribution = attribution ?? WorkAttribution(index: index, notes: notes)
        let saved = WorkAttribution.migrating(notes.metadata, aliases: attribution.legacyAliases)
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
            guard audio || info || item.kind == .image, let id = attribution.workIDs[url],
                  let location = attribution.locations[url] else { continue }
            if info && item.fileSize < 1_000_000 {
                metadata[id] = WorkInfo.read(url)
            } else if audio {
                if codes[id] == nil { codes[id] = location.code }
                if titles[id] == nil { titles[id] = location.directory.lastPathComponent }
                groups[id, default: []].append(url)
            } else if item.kind == .image { assets[id, default: []].append(url) }
        }
        return groups.compactMap { id, files -> VoiceWork? in
            if Task.isCancelled { return nil }
            var info = saved[id] ?? metadata[id] ?? WorkInfo()
            if info.title.isEmpty { info.title = titles[id] ?? id }
            var tracks = [String: [URL]]()
            var extra = [URL]()
            for url in files {
                // A title such as "RJ...【特典付き】" describes the whole release.
                // Classify bonus tracks from the path *inside* that release.
                guard let location = attribution.locations[url] else { continue }
                let core = location.pathInsideWork(url)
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
            let images = (assets[id] ?? []).sorted(by: ordered)
            return VoiceWork(id: id, info: info, code: codes[id], editions: editions, extra: extra.sorted(by: ordered), images: images)
        }.sorted { $0.info.title.localizedStandardCompare($1.info.title) == .orderedAscending }
    }
}
