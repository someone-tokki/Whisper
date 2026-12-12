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
    let playing: Bool
    let subtitle: URL?
}

struct ClipRange {
    let start: Double
    let end: Double
    var repeating: Bool
}

enum SpokenTimeline {
    static func combine(_ first: [SubtitleCue], _ second: [SubtitleCue], offset: Double) -> [SubtitleCue] {
        guard !second.isEmpty else { return first }
        var rows = first
        var lower = 0
        for extra in second {
            let start = max(0, extra.start - offset), end = extra.end - offset
            guard end > start else { continue }
            while lower < first.count && first[lower].end <= start { lower += 1 }
            var best = 0.0, match: Int?
            var i = lower
            while i < first.count, first[i].start < end {
                let overlap = min(end, first[i].end) - max(start, first[i].start)
                if overlap > best { best = overlap; match = i }
                i += 1
            }
            if let match {
                let base = rows[match]
                if base.text != extra.text {
                    rows[match] = SubtitleCue(index: base.index, start: base.start, end: base.end,
                                              text: base.text + "\n" + extra.text)
                }
            } else {
                rows.append(.init(index: rows.count + 1, start: start, end: end, text: extra.text))
            }
        }
        return rows.sorted { $0.start < $1.start }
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

actor TranscriptIndex {
    private var entries: [URL: (Date, Int64, [SubtitleCue])] = [:]
    private var generation = 0

    func clear() { entries.removeAll(); generation += 1 }

    func query(_ text: String, files: [LibraryItem], limit: Int = 100) async -> [TranscriptHit] {
        let terms = LibrarySnapshot.normalize(text).split(separator: " ")
        guard !terms.isEmpty else { return [] }
        let version = generation
        var hits: [TranscriptHit] = []
        for file in files where file.kind == .subtitle {
            await Task.yield()
            guard !Task.isCancelled, version == generation else { return [] }
            let rows: [SubtitleCue]
            if let cached = entries[file.url], cached.0 == file.modifiedAt, cached.1 == file.fileSize {
                rows = cached.2
            } else {
                rows = (try? SubtitleParser.parse(url: file.url)) ?? []
                if entries.count >= 64, let first = entries.keys.first { entries.removeValue(forKey: first) }
                if rows.count < 10_000 { entries[file.url] = (file.modifiedAt, file.fileSize, rows) }
            }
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
