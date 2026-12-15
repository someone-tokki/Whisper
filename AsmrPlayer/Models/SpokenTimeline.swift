import Foundation

struct AudioClip: Identifiable, Codable, Equatable, Sendable {
    var id = UUID()
    let media: UUID
    var start: Double
    var end: Double
    var title: String
    var note = ""
    var list = ""
    var excerpt = ""
}

struct CaptionPreference: Codable, Sendable {
    var offset = 0.0
    var second: String?
    var secondOffset = 0.0
}

struct ListeningPoint {
    let file: URL
    let position: TimeInterval
    let queue: PlaybackQueue
    var playing: Bool
    var captions: LoadedCaptions
    let options: CaptionPreference
    let hidden: URL?
}

struct ClipRange {
    let start: Double
    let end: Double
    var repeating: Bool
}

enum SpokenTimeline {
    // Source cues always retain file time. Downstream controls take media time only.
    static func aligned(_ raw: [SubtitleCue], lead: Double, secondary: Bool = false,
                        ignoreFileLead: Bool = false, duration: Double = .infinity) -> [SubtitleCue] {
        raw.compactMap { cue in
            let delta = lead + (ignoreFileLead ? 0 : cue.fileLead)
            var row = cue
            row.start = max(0, cue.start - delta)
            row.end = min(duration, cue.end - delta)
            row.secondary = secondary
            guard row.end > row.start else { return nil }
            return row
        }
    }

    static func together(_ first: [SubtitleCue], _ second: [SubtitleCue]) -> [SubtitleCue] {
        guard !second.isEmpty else { return first }
        return (first + second).sorted { $0.start < $1.start }
    }

    static func destination(_ cues: [SubtitleCue], now: Double, forward: Bool) -> SubtitleCue? {
        forward ? cues.first { $0.start > now + 0.08 } : cues.last { $0.start < now - 0.08 }
    }
}

struct TranscriptHit: Identifiable, Sendable {
    let file: URL
    let cue: SubtitleCue
    let context: String
    var id: UUID { cue.id }
}

struct TranscriptPartner: Identifiable, Sendable {
    let url: URL
    let cue: SubtitleCue
    let start: Double
    var id: UUID { cue.id }
    var text: String { cue.text }
}

actor TranscriptIndex {
    private struct Document {
        let date: Date
        let size: Int64
        let encoding: SubtitleEncoding
        let rows: [SubtitleCue]
        let cursor: SubtitleCursor
    }
    private var entries: [URL: Document] = [:]
    private var generation = 0

    private func document(_ file: LibraryItem, prefs: CaptionPreferences) -> Document {
        let encoding = prefs.encoding(for: file.url)
        if let cached = entries[file.url], cached.date == file.modifiedAt,
           cached.size == file.fileSize, cached.encoding == encoding { return cached }
        let rows = (try? SubtitleParser.parse(url: file.url, encoding: encoding.stringEncoding)) ?? []
        let result = Document(date: file.modifiedAt, size: file.fileSize, encoding: encoding,
                              rows: rows, cursor: SubtitleCursor(rows))
        if rows.count < 10_000 && !Task.isCancelled {
            if entries.count >= 64, let first = entries.keys.first { entries.removeValue(forKey: first) }
            entries[file.url] = result
        }
        return result
    }

    // Lazy result enrichment. Seek by the maximum end prefix, then visit overlapping intervals only.
    func partners(_ hit: TranscriptHit, media: URL, catalog: CaptionCatalog,
                  prefs: CaptionPreferences, selected: [URL] = [], limit: Int = 6) async -> [TranscriptPartner] {
        let version = generation
        let target = prefs.mediaCue(hit, media: media, primary: selected.first)
        guard let target else { return [] }
        let language = prefs.language(catalog.sources[hit.file] ?? CaptionSource(hit.file))
        let choices = prefs.candidates(media, catalog: catalog)
        let peers = choices.filter { $0.url != hit.file && prefs.language($0) != language }
        let pinned = selected.filter { file in file != hit.file && choices.contains { $0.url == file } }
        let sources = pinned.isEmpty ? peers.map(\.url) : pinned
        var output = [TranscriptPartner]()
        for url in sources {
            await Task.yield()
            guard version == generation, !Task.isCancelled else { return [] }
            guard let file = catalog.scripts[url] else { continue }
            let doc = document(file, prefs: prefs)
            let delta = prefs.offset(media, url, primary: selected.first) +
                (prefs.ignoresLead(media, url) ? 0 : doc.rows.first?.fileLead ?? 0)
            var cursor = doc.cursor
            let overlap = cursor.overlaps(start: target.start + delta, end: target.end + delta,
                                          in: doc.rows, limit: limit - output.count)
            for row in overlap {
                output.append(TranscriptPartner(url: url, cue: row, start: max(0, row.start - delta)))
            }
            if output.count >= limit { break }
        }
        return output
    }

    func clear() { entries.removeAll(); generation += 1 }

    func query(_ text: String, files: [LibraryItem], limit: Int = 100, language: CaptionLanguage? = nil,
               catalog: CaptionCatalog = CaptionCatalog(), prefs: CaptionPreferences = CaptionPreferences()) async -> [TranscriptHit] {
        let terms = LibrarySnapshot.normalize(text).split(separator: " ")
        guard !terms.isEmpty else { return [] }
        let version = generation
        var hits: [TranscriptHit] = []
        for file in files where file.kind == .subtitle {
            await Task.yield()
            guard !Task.isCancelled, version == generation else { return [] }
            if let language {
                let tag = prefs.language(catalog.sources[file.url] ?? CaptionSource(file.url))
                if tag != language && !(language == .chinese && tag.isChinese) { continue }
            }
            let rows = document(file, prefs: prefs).rows
            for (i, cue) in rows.enumerated() {
                if Task.isCancelled { return [] }
                let line = LibrarySnapshot.normalize(cue.text)
                if terms.allSatisfy({ line.contains($0) }) {
                    let nearby = [i-1, i+1].compactMap { rows.indices.contains($0) ? rows[$0].text : nil }
                    hits.append(TranscriptHit(file: file.url, cue: cue, context: nearby.joined(separator: " … ")))
                    if hits.count >= limit { return hits }
                }
            }
        }
        return hits
    }
}

enum SleepBoundary { case track, work }
struct SleepPosition: Codable, Identifiable, Sendable {
    enum Kind: String, Codable, Sendable { case start, action, stop }
    var id: Kind { kind }
    let kind: Kind
    let media: UUID
    let position: Double
    let date: Date
    let title: String
    let edition: String?
}
