import Foundation
import NaturalLanguage

enum CaptionLanguage: String, Codable, CaseIterable, Identifiable, Sendable {
    case simplified = "zh-Hans", traditional = "zh-Hant", chinese = "zh", japanese = "ja", english = "en"
    case mixed = "mul", unknown = "und"
    var id: Self { self }
    var title: String {
        switch self {
        case .simplified: L10n.string("简体中文")
        case .traditional: L10n.string("繁體中文")
        case .chinese: L10n.string("中文")
        case .japanese: L10n.string("日文")
        case .english: L10n.string("英文")
        case .mixed: L10n.string("混合语言")
        case .unknown: L10n.string("未标明语言")
        }
    }

    static func tag(_ token: String) -> Self? {
        switch token.lowercased().replacingOccurrences(of: "_", with: "-") {
        case "zh-hans","zh-cn","zhcn","chs","sc","hans","简中","简体","简体中文","簡體中文","簡中": .simplified
        case "zh-hant","zh-tw","zhtw","cht","tc","hant","繁中","繁体","繁體","繁体中文","繁體中文": .traditional
        case "zh","cn","中文","汉化","漢化","中国語": .chinese
        case "ja","jp","jpn","ja-jp","japanese","日文","日语","日語","日本語": .japanese
        case "en","eng","en-us","en-gb","english","英文","英语","英語": .english
        case "mul","双语","雙語","中日双语","bilingual": .mixed
        default: nil
        }
    }

    var isChinese: Bool { rawValue.hasPrefix("zh") }

    func matches(_ preference: SubtitleLanguage) -> Bool {
        switch preference {
        case .auto: false
        case .chinese: isChinese
        case .english: self == .english
        case .japanese: self == .japanese
        }
    }

    static func resolve(_ hints: Set<Self>) -> Self? {
        var values = hints
        if values.contains(.simplified) || values.contains(.traditional) { values.remove(.chinese) }
        return values.count > 1 ? .unknown : values.first
    }

    // Hints are displayed on demand, never used to override explicit tags or bind a file.
    static func suggestion(_ cues: [SubtitleCue]) -> Self? {
        let text = cues.prefix(32).map(\.text).joined(separator: "\n").prefix(1024)
        guard text.count >= 24 else { return nil }
        let classifier = NLLanguageRecognizer()
        classifier.processString(String(text))
        guard let first = classifier.languageHypotheses(withMaximum: 1).first, first.value > 0.95 else { return nil }
        return tag(first.key.rawValue)
    }
}

struct CaptionSource: Identifiable, Sendable, Equatable {
    let url: URL
    var id: URL { url }
    var language: CaptionLanguage
    let conflict: Bool
    let translator: String?
    var origin: Origin
    enum Origin: Sendable { case filename, directory, unlabelled, document }

    init(_ url: URL) {
        self.url = url
        let stem = url.deletingPathExtension().lastPathComponent
        let parts = LibrarySnapshot.normalize(stem).split(separator: " ").map(String.init)
        var labels = Set(parts.compactMap(CaptionLanguage.tag))
        let directory = url.deletingLastPathComponent().lastPathComponent
        let folder = CaptionLanguage.tag(directory)
        origin = !labels.isEmpty ? .filename : folder == nil ? .unlabelled : .directory
        if let folder { labels.insert(folder) }
        language = CaptionLanguage.resolve(labels) ?? .unknown
        conflict = !labels.isEmpty && language == .unknown
        let fields = stem.components(separatedBy: ".").dropFirst().filter { CaptionLanguage.tag($0) == nil && Int($0) == nil }
        translator = fields.last ?? parts.first(where: { $0.hasSuffix("组") || $0.hasSuffix("組") })
    }

    // Inspect only a small prefix of unlabelled WebVTT. Spans with no <lang> tag
    // are deliberately inconclusive. Keep this inference separate from user labels.
    static func indexed(_ url: URL) -> CaptionSource {
        var source = CaptionSource(url)
        guard source.origin == .unlabelled, url.pathExtension.lowercased() == "vtt",
              let handle = try? FileHandle(forReadingFrom: url) else { return source }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 8192) else { return source }
        let hints = SubtitleParser.languageHints(inPrefix: data)
        if !hints.isEmpty {
            source.language = hints.count == 1 ? (hints.first ?? .unknown) : .mixed
            source.origin = .document
        }
        return source
    }
}

// The two directions are generated together. A file with multiple incompatible edits
// must never be resolved by whichever URL happened to be enumerated first.
struct CaptionCatalog: Sendable {
    private(set) var forward: [URL: [CaptionSource]] = [:]
    private(set) var reverse: [URL: [URL]] = [:]
    private(set) var workIDs: [URL: String] = [:]
    private(set) var sources: [URL: CaptionSource] = [:]
    private(set) var scripts: [URL: LibraryItem] = [:]
    private var groups: [String: [LibraryItem]] = [:]
    private var locations: [URL: WorkIdentity.Location] = [:]
    private var root: URL?

    init() {}

    // Prioritize the playing track before the result limit is applied. Keep the
    // original ordering within each group, including when no track is playing.
    func transcriptFiles(in items: [LibraryItem], current: URL?, selected: [URL],
                         global: Bool) -> [LibraryItem] {
        let work = current.flatMap { workIDs[$0] }
        var playing = [LibraryItem]()
        var related = [LibraryItem]()
        var rest = [LibraryItem]()
        for item in items where item.isLoadableSubtitle {
            if Task.isCancelled { return [] }
            let tracks = reverse[item.url] ?? []
            if selected.contains(item.url) || current.map(tracks.contains) == true {
                playing.append(item)
            } else if let work, tracks.contains(where: { workIDs[$0] == work }) {
                related.append(item)
            } else if global {
                rest.append(item)
            }
        }
        return playing + related + rest
    }

    // Extend the lookup only for search. A manually paired, differently named file
    // must not accidentally become an automatic match for the rest of the work.
    func includingBindings(_ prefs: CaptionPreferences) -> CaptionCatalog {
        var result = self
        for (path, files) in prefs.bindings {
            if Task.isCancelled { return self }
            let media = URL(fileURLWithPath: path)
            guard workIDs[media] != nil, !MediaLibrary.isVideo(media) else { continue }
            for file in files {
                let url = URL(fileURLWithPath: file)
                guard let source = sources[url], !conflicts(media, url),
                      reverse[url]?.contains(media) != true else { continue }
                result.forward[media, default: []].append(source)
                result.reverse[url, default: []].append(media)
            }
        }
        return result
    }

    func conflicts(_ media: URL, _ subtitle: URL) -> Bool {
        SubtitleMatcher.conflict(media, subtitle, locations: locations, root: root)
    }

    init(index: LibrarySnapshot, notes: ListeningNotes, previous: CaptionCatalog, attribution: WorkAttribution? = nil) {
        let attribution = attribution ?? WorkAttribution(index: index, notes: notes)
        locations = attribution.locations
        root = index.root
        for item in index.items where item.isPlayable || item.isLoadableSubtitle {
            if Task.isCancelled { return }
            let url = item.url
            guard let location = locations[url] else { continue }
            groups[location.directory.path, default: []].append(item)
            if item.isPlayable {
                workIDs[url] = attribution.workIDs[url]
            } else {
                scripts[url] = item
                sources[url] = previous.scripts[url] == item ? previous.sources[url] : CaptionSource.indexed(url)
            }
        }
        for (key, files) in groups {
            if Task.isCancelled { return }
            let media = files.filter(\.isPlayable).map(\.url)
            let scripts = files.filter(\.isLoadableSubtitle).map(\.url)
            if files == previous.groups[key] && media.allSatisfy({ workIDs[$0] == previous.workIDs[$0] }) {
                for url in media { forward[url] = previous.forward[url] }
                for url in scripts { reverse[url] = previous.reverse[url] }
                continue
            }
            guard !scripts.isEmpty else { continue }
            var byNumber = [Int: [URL]]()
            var unnumbered = [URL]()
            if media.count > 1 {
                for file in scripts {
                    let numbers = SubtitleMatcher.Fingerprint(file).tracks
                    if numbers.isEmpty { unnumbered.append(file) }
                    for number in numbers { byNumber[number, default: []].append(file) }
                }
            }
            for url in media {
                if Task.isCancelled { return }
                let numbers = SubtitleMatcher.Fingerprint(url).tracks
                let candidates = media.count <= 1 || numbers.isEmpty ? scripts :
                    unnumbered + Array(Set(numbers.flatMap { byNumber[$0] ?? [] }))
                let matches = SubtitleMatcher.rankedMatches(for: url, subtitles: candidates, locations: locations, root: root)
                forward[url] = matches.compactMap { sources[$0.url] }
                if !MediaLibrary.isVideo(url) {
                    for candidate in matches { reverse[candidate.url, default: []].append(url) }
                }
            }
            for script in scripts {
                guard let matches = reverse[script], matches.count > 1 else { continue }
                let versions = Set(matches.map { SubtitleMatcher.version($0, location: locations[$0]) })
                let works = Set(matches.compactMap { workIDs[$0] })
                let titles = Set(matches.map { LibrarySnapshot.normalize($0.deletingPathExtension().lastPathComponent) })
                guard versions.count > 1 || works.count > 1 || titles.count > 1 else { continue }
                let local = matches.filter { $0.deletingLastPathComponent() == script.deletingLastPathComponent() }
                let allowed = local.count == 1 ? local : []
                reverse[script] = allowed
                for url in matches where !allowed.contains(url) {
                    forward[url]?.removeAll { $0.url == script }
                }
            }
        }
    }
}

struct LoadedCaptions: Sendable {
    var first: URL?
    var second: URL?
    var primary: [SubtitleCue] = []
    var secondary: [SubtitleCue] = []
    var conflict: URL?
    var secondaryConflict = false
}
