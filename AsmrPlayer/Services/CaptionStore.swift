import Foundation

struct CaptionChoice: Codable, Equatable, Sendable {
    var language: CaptionLanguage
    var translator: String?

    func matches(language tag: CaptionLanguage, translator name: String?) -> Bool {
        (language == tag || (language == .chinese && tag.isChinese)) && (translator == nil || translator == name)
    }
}

struct CaptionPreferences: Codable, Sendable {
    struct FileRevision: Codable, Equatable, Sendable {
        let modifiedAt: Date
        let size: Int64
        let inode: UInt64

        init?(_ url: URL) {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let date = attributes[.modificationDate] as? Date,
                  let size = attributes[.size] as? NSNumber else { return nil }
            modifiedAt = date
            self.size = size.int64Value
            inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        }
    }

    struct OffsetRevision: Codable, Sendable {
        let media: FileRevision
        let subtitle: FileRevision
    }

    private struct EncodingOverride: Codable, Sendable {
        let choice: SubtitleEncoding
        let revision: FileRevision?
    }

    var version = 2
    var root = ""
    // No entry follows the work. An empty entry explicitly turns subtitles off.
    var bindings: [String: [String]] = [:]
    var works: [String: [CaptionChoice]] = [:]
    var languages: [String: CaptionLanguage] = [:]
    var offsets: [String: [String: Double]] = [:]
    var offsetRevisions: [String: [String: OffsetRevision]]?
    var legacyPairs: [String: [String: CaptionPreference]] = [:]
    var resetTrackSelections: Set<String>?
    var ignoreLead: [String: Set<String>] = [:]
    var shiftJIS: Set<String> = [] // v2 files saved before the encoding picker
    private var encodings: [String: EncodingOverride]?
    // Only explicit file selections are persisted. Keep a note of deleted selections
    // so replacing a file with the same name cannot silently adopt a stale offset.
    var disconnected: [String: [String]] = [:]

    init(root: String = "") { self.root = root }

    func language(_ source: CaptionSource) -> CaptionLanguage { languages[source.url.path] ?? source.language }

    func encoding(for file: URL) -> SubtitleEncoding {
        guard let saved = encodings?[file.path] else {
            return shiftJIS.contains(file.path) ? .shiftJIS : .automatic
        }
        if let revision = saved.revision, revision != FileRevision(file) { return .automatic }
        return saved.choice
    }

    mutating func setEncoding(_ choice: SubtitleEncoding, for file: URL) {
        shiftJIS.remove(file.path)
        if choice == .automatic {
            encodings?[file.path] = nil
        } else {
            if encodings == nil { encodings = [:] }
            encodings?[file.path] = EncodingOverride(choice: choice, revision: FileRevision(file))
        }
    }

    func offset(_ media: URL, _ file: URL, primary: URL? = nil) -> Double {
        guard offsetIsCurrent(media, file) else { return 0 }
        if let value = offsets[media.path]?[file.path] { return value }
        if let primary, let option = legacyPairs[media.path]?[primary.path], option.second == file.path {
            return option.offset + option.secondOffset
        }
        return legacyPairs[media.path]?[file.path]?.offset ?? 0
    }

    mutating func setOffset(_ value: Double, media: URL, file: URL) {
        if !offsetIsCurrent(media, file) { ignoreLead[media.path]?.remove(file.path) }
        offsets[media.path, default: [:]][file.path] = value
        if let mediaRevision = FileRevision(media), let fileRevision = FileRevision(file) {
            if offsetRevisions == nil { offsetRevisions = [:] }
            offsetRevisions?[media.path, default: [:]][file.path] =
                OffsetRevision(media: mediaRevision, subtitle: fileRevision)
        } else {
            offsetRevisions?[media.path]?[file.path] = nil
        }
    }

    private func offsetIsCurrent(_ media: URL, _ file: URL) -> Bool {
        guard let revision = offsetRevisions?[media.path]?[file.path] else { return true }
        return FileRevision(media) == revision.media && FileRevision(file) == revision.subtitle
    }

    mutating func followWork(_ media: URL) {
        bindings[media.path] = nil
        disconnected[media.path] = nil
        if resetTrackSelections == nil { resetTrackSelections = [] }
        resetTrackSelections?.insert(media.path)
    }

    func legacySecondary(for media: URL, primary: URL) -> URL? {
        guard resetTrackSelections?.contains(media.path) != true,
              let path = legacyPairs[media.path]?[primary.path]?.second else { return nil }
        return URL(fileURLWithPath: path)
    }

    func mediaCue(_ hit: TranscriptHit, media: URL, primary: URL?, duration: Double = .infinity) -> SubtitleCue? {
        SpokenTimeline.aligned([hit.cue], lead: offset(media, hit.file, primary: primary),
                               ignoreFileLead: ignoresLead(media, hit.file), duration: duration).first
    }

    func ignoresLead(_ media: URL, _ file: URL) -> Bool {
        ignoreLead[media.path]?.contains(file.path) == true && offsetIsCurrent(media, file)
    }

    func candidates(_ media: URL, catalog: CaptionCatalog) -> [CaptionSource] {
        (catalog.forward[media] ?? []).filter { !$0.conflict || languages[$0.url.path] != nil }
    }

    // Resolve each requested language independently. Missing files cannot rewrite the
    // request for the next track, and equally plausible translators require a choice.
    func selection(media: URL, catalog: CaptionCatalog, global: SubtitleLanguage,
                   loadCues: (URL) -> [SubtitleCue]? = { _ in nil }) -> [URL] {
        if let files = bindings[media.path] {
            return files.prefix(2).map { URL(fileURLWithPath: $0) }
        }
        // A single translation can be exported in both formats. Only background
        // playback loading supplies a reader, so UI lookups never parse files.
        func unique(_ options: [CaptionSource]) -> URL? {
            if options.count == 1 { return options[0].url }
            guard options.count == 2, language(options[0]) == language(options[1]),
                  let vtt = options.first(where: { $0.url.pathExtension.lowercased() == "vtt" })?.url,
                  let srt = options.first(where: { $0.url.pathExtension.lowercased() == "srt" })?.url,
                  vtt.deletingPathExtension() == srt.deletingPathExtension(),
                  let a = loadCues(vtt), let b = loadCues(srt), a.count == b.count,
                  zip(a, b).allSatisfy({ $0.start == $1.start && $0.end == $1.end &&
                      $0.text == $1.text && $0.languages == $1.languages }) else { return nil }
            return vtt
        }
        let choices = candidates(media, catalog: catalog)
        if !MediaLibrary.isVideo(media), let work = catalog.workIDs[media], let wishes = works[work] {
            var selected: [URL] = []
            for wish in wishes.prefix(2) {
                let possible = choices.filter { source in
                    !selected.contains(source.url) &&
                    wish.matches(language: language(source), translator: source.translator)
                }
                if let file = unique(possible) { selected.append(file) }
            }
            return selected
        }
        let preferred = choices.filter { language($0).matches(global) }
        let pool = preferred.isEmpty ? choices : preferred
        guard let first = pool.first else { return [] }
        let equivalent = pool.filter { language($0) == language(first) }
        guard let primary = language(first) == .unknown ? first.url : unique(equivalent) else { return [] }
        let second = legacySecondary(for: media, primary: primary)
        return [primary, second == primary ? nil : second].compactMap { $0 }
    }

    mutating func rebase(_ directory: URL) {
        if !root.isEmpty && root != directory.path {
            apply(LibraryChange(URL(fileURLWithPath: root), movingTo: directory))
        }
        root = directory.path
    }

    mutating func apply(_ change: LibraryChange) {
        func remap<T>(_ input: [String: T]) -> [String: T] {
            var result = [String: T]()
            for (key, value) in input {
                if let target = change.mapped(key) { result[target] = value }
            }
            return result
        }
        disconnected = remap(disconnected)
        if change.destination == nil {
            for (media, files) in bindings where !change.includes(media) {
                let lost = files.filter(change.includes)
                if !lost.isEmpty { disconnected[media, default: []].append(contentsOf: lost) }
            }
        }
        bindings = remap(bindings).mapValues { $0.compactMap(change.mapped) }
        works = remap(works)
        languages = remap(languages)
        offsets = remap(offsets).mapValues { remap($0) }
        offsetRevisions = offsetRevisions.map { remap($0).mapValues { remap($0) } }
        resetTrackSelections = resetTrackSelections.map { Set($0.compactMap(change.mapped)) }
        shiftJIS = Set(shiftJIS.compactMap(change.mapped))
        encodings = encodings.map(remap)
        ignoreLead = remap(ignoreLead).mapValues { Set($0.compactMap(change.mapped)) }
        legacyPairs = remap(legacyPairs).mapValues { values in
            remap(values).mapValues { old in
                var updated = old
                updated.second = old.second.flatMap(change.mapped)
                return updated
            }
        }
    }
}

@MainActor
final class CaptionStore {
    private let file: URL
    private(set) var value = CaptionPreferences()
    private(set) var failure: Error?

    init(directory: URL, root: URL) {
        file = directory.appendingPathComponent("subtitle-tracks-v2.plist")
        let decoder = PropertyListDecoder()
        let fm = FileManager.default
        let hasV2 = fm.fileExists(atPath: file.path)
        do {
            if hasV2 {
                let stored = try decoder.decode(CaptionPreferences.self, from: Data(contentsOf: file))
                guard stored.version == 2 else { throw CocoaError(.fileReadCorruptFile) }
                value = stored
            } else {
                value = try Self.legacy(directory: directory, root: root)
            }
            let moved = value.root != root.path
            value.rebase(root)
            if moved || (!hasV2 && (!value.bindings.isEmpty || !value.legacyPairs.isEmpty)) {
                try save(value)
            }
        } catch {
            // Neither an unreadable newer version nor a failed migration is overwritten.
            failure = error
            if hasV2, let old = try? Self.legacy(directory: directory, root: root) {
                value = old
                value.rebase(root)
            }
        }
    }

    private static func legacy(directory: URL, root: URL) throws -> CaptionPreferences {
        var prefs = CaptionPreferences(root: root.path)
        let decoder = PropertyListDecoder()
        let fm = FileManager.default
        let oldNotes = directory.appendingPathComponent("voice-library-v1.plist")
        if fm.fileExists(atPath: oldNotes.path) {
            let notes = try decoder.decode(ListeningNotes.self, from: Data(contentsOf: oldNotes))
            prefs.root = notes.root ?? root.path
            prefs.legacyPairs = notes.captions ?? [:]
            for (media, pairs) in prefs.legacyPairs {
                prefs.ignoreLead[media] = Set(pairs.keys).union(pairs.values.compactMap(\.second))
            }
        }
        let oldFiles = [directory, root].map { $0.appendingPathComponent("subtitle-matches.plist") }
        if let old = oldFiles.first(where: { fm.fileExists(atPath: $0.path) }) {
            let media = try decoder.decode([String: String].self, from: Data(contentsOf: old))
            for (key, primary) in media {
                let second = prefs.legacyPairs[key]?[primary]?.second
                prefs.bindings[key] = [primary, second].compactMap { $0 }
                prefs.ignoreLead[key, default: []].insert(primary)
            }
        }
        return prefs
    }

    func save(_ next: CaptionPreferences) throws {
        if let failure { throw failure }
        let data = try PropertyListEncoder().encode(next)
        // Validate before atomically replacing the old version.
        guard next.version == 2, next.offsets.values.allSatisfy({ $0.values.allSatisfy(\.isFinite) }),
              next.bindings.values.allSatisfy({ $0.count <= 2 && Set($0).count == $0.count }) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try AppStorageLocation.ensureDirectory(for: file)
        try data.write(to: file, options: .atomic)
        let verified = try PropertyListDecoder().decode(CaptionPreferences.self, from: Data(contentsOf: file))
        guard verified.version == 2 else { throw CocoaError(.fileReadCorruptFile) }
        value = verified
    }
}
