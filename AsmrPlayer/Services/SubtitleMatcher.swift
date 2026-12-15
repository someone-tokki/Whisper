import Foundation

enum SubtitleMatcher {
    struct Match {
        let url: URL
        let score: Int
    }

    // Compare the recording within a release, ignoring language and container directories.
    struct Version: Hashable {
        let extra: String?
        let recording: String?
        let folders: [String]
        let effects: [String: String]
    }

    static func version(_ url: URL, location: WorkIdentity.Location? = nil) -> Version {
        let core = (location ?? WorkIdentity.location(of: url)).pathInsideWork(url)
        let tail = core.lowercased().split(separator: "/").dropLast().map(String.init)
        let skip = ["audio","media","音声","音频","tracks","字幕","翻译","subtitles","subtitle","sub","subs"]
        let folders = tail.filter { !skip.contains($0) && !MediaLibrary.mediaExtensions.contains($0)
            && !MediaLibrary.subtitleExtensions.contains($0) && CaptionLanguage.tag($0) == nil
            && WorkIdentity.variant($0).isEmpty }
        let name = (tail + [url.deletingPathExtension().lastPathComponent.lowercased()]).joined(separator: "/")
        let extra = ["特典","bonus","おまけ","フリートーク","free talk","freetalk","体験版","試聴","试听"].first(where: name.contains)
        let marker = ["通常版","囁き版","ささやき版","囁き声版","耳元版"].first(where: name.contains)
        let variants = WorkIdentity.variant(name)
        return Version(extra: extra, recording: marker, folders: folders, effects: variants)
    }

    static func conflict(_ a: URL, _ b: URL, locations: [URL: WorkIdentity.Location] = [:], root: URL? = nil) -> Bool {
        let left = locations[a] ?? WorkIdentity.location(of: a, within: root)
        let right = locations[b] ?? WorkIdentity.location(of: b, within: root)
        if left.directory.path != right.directory.path { return true }
        if let lhs = left.code, let rhs = right.code, lhs != rhs { return true }
        let x = version(a, location: left), y = version(b, location: right)
        if x.extra != y.extra { return true }
        if let lhs = x.recording, let rhs = y.recording, lhs != rhs { return true }
        if x.effects.contains(where: { key, value in y.effects[key].map { $0 != value } ?? false }) { return true }
        return !x.folders.isEmpty && !y.folders.isEmpty && x.folders != y.folders
    }

    static func rankedMatches(for mediaURL: URL, subtitles: [URL], preferredLanguage: SubtitleLanguage = .auto,
                              locations: [URL: WorkIdentity.Location] = [:], root: URL? = nil) -> [Match] {
        let media = Fingerprint(mediaURL)
        let directory = mediaURL.deletingLastPathComponent().standardizedFileURL
        var matches: [Match] = []
        for url in subtitles {
            if Task.isCancelled { return [] }
            let text = Fingerprint(url)
            let sameFolder = directory == url.deletingLastPathComponent().standardizedFileURL
            guard let base = media.relationship(to: text, sameFolder: sameFolder) else { continue }
            guard !conflict(mediaURL, url, locations: locations, root: root) else { continue }
            let language = preferredLanguage != .auto && CaptionSource(url).language.matches(preferredLanguage) ? 60 : 0
            matches.append(Match(url: url, score: base + (sameFolder ? 28 : 0) + language))
        }
        return matches.sorted {
            if $0.score != $1.score { return $0.score > $1.score }
            return $0.url.path.localizedStandardCompare($1.url.path) == .orderedAscending
        }
    }

    struct Fingerprint {
        private static let work = try! NSRegularExpression(pattern: #"[a-z]{0,2}j\d{5,8}"#)
        private static let track = try! NSRegularExpression(pattern: #"(?<!\d)(?:track|tr|part|pt|第)?0?(\d{1,3})(?:轨|話|话|章)?(?!\d)"#)
        private static let noise: Set<String> = [
            "chs", "cht", "cn", "sc", "tc", "zh", "zhcn", "zhtw", "hans", "hant",
            "jp", "jpn", "ja", "en", "eng", "english", "japanese", "日本語", "日文",
            "subtitle", "subtitles", "caption", "captions", "sub",
            "字幕", "中文", "简体", "繁体", "汉化", "翻译", "外挂"
        ]
        let normalized: String
        let titleWords: Set<String>
        let works: Set<String>
        let tracks: Set<Int>
        let ordinalPrefix: Bool

        init(_ url: URL) {
            let name = MediaLibrary.displayName(for: url).lowercased()
            let parts = name.split { !$0.isLetter && !$0.isNumber }.map(String.init)
            let hasGroup = name.filter { $0 == "." }.count > 1 || name.contains("组") || name.contains("組")
            let translator = hasGroup && MediaLibrary.subtitleExtensions.contains(url.pathExtension.lowercased())
                ? CaptionSource(url).translator?.lowercased() : nil
            let title = parts.filter {
                !Self.noise.contains($0) && CaptionLanguage.tag($0) == nil && $0 != translator &&
                WorkIdentity.code($0) == nil
            }
            let first = title.first ?? ""
            ordinalPrefix = Int(first) != nil || first.hasPrefix("track") || first.hasPrefix("tr") || first.hasPrefix("第")
            normalized = title.joined()
            titleWords = Set(title)
            let range = NSRange(name.startIndex..., in: name)
            let raw = name as NSString
            works = Set(Self.work.matches(in: name, range: range).map { raw.substring(with: $0.range) })
            tracks = Set(Self.track.matches(in: name, range: range).compactMap { Int(raw.substring(with: $0.range(at: 1))) })
        }

        func relationship(to other: Self, sameFolder: Bool) -> Int? {
            if !tracks.isEmpty, !other.tracks.isEmpty, tracks.isDisjoint(with: other.tracks) { return nil }
            if !works.isEmpty, !other.works.isEmpty, works.isDisjoint(with: other.works) { return nil }
            guard !normalized.isEmpty, !other.normalized.isEmpty else { return nil }
            if normalized == other.normalized { return 100 }
            let sharedTrack = !tracks.isDisjoint(with: other.tracks)
            if !works.isDisjoint(with: other.works), sharedTrack || (tracks.isEmpty && other.tracks.isEmpty) {
                return 85
            }
            let sharedTitle = titleWords.intersection(other.titleWords).contains {
                $0.count >= 3 && !$0.allSatisfy(\.isNumber) && !["track", "part", "disc"].contains($0)
            }
            if sharedTitle && (titleWords.isSubset(of: other.titleWords) || other.titleWords.isSubset(of: titleWords)) {
                return 70
            }
            // Numeric sidecars are common when the audio title was translated.
            // The catalog discards them if more than one edition or title is possible.
            if sharedTrack && ordinalPrefix && other.ordinalPrefix && tracks.count == 1 && other.tracks.count == 1 &&
                (titleWords.allSatisfy { Int($0) != nil } || other.titleWords.allSatisfy { Int($0) != nil }) {
                return 60
            }
            if sameFolder && sharedTrack && sharedTitle {
                return 55
            }
            return nil
        }
    }
}
