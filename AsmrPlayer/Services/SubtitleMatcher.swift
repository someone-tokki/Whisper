import Foundation

enum SubtitleMatcher {
    struct Match {
        let url: URL
        let score: Int
    }

    static func rankedMatches(for mediaURL: URL, subtitles: [URL],
                              preferredLanguage: SubtitleLanguage = .auto) -> [Match] {
        let media = Fingerprint(mediaURL)
        let directory = mediaURL.deletingLastPathComponent().standardizedFileURL
        let hints = Set(preferredLanguage.filenameHints)
        var matches: [Match] = []
        for url in subtitles {
            if Task.isCancelled { return [] }
            guard !WorkIdentity.conflict(mediaURL, url) else { continue }
            let text = Fingerprint(url)
            let sameFolder = directory == url.deletingLastPathComponent().standardizedFileURL
            if !sameFolder, WorkIdentity.base(mediaURL) != WorkIdentity.base(url) {
                guard let work = WorkIdentity.code(mediaURL.path), work == WorkIdentity.code(url.path) else { continue }
            }
            guard let base = media.relationship(to: text, sameFolder: sameFolder) else { continue }
            let language = hints.isDisjoint(with: text.words) ? 0 : 18
            matches.append(Match(url: url, score: base + (sameFolder ? 28 : 0) + language))
        }
        return matches.sorted {
            if $0.score != $1.score { return $0.score > $1.score }
            return $0.url.path.localizedStandardCompare($1.url.path) == .orderedAscending
        }
    }

    private struct Fingerprint {
        private static let work = try! NSRegularExpression(pattern: #"[a-z]{0,2}j\d{5,8}"#)
        private static let track = try! NSRegularExpression(pattern: #"(?<!\d)(?:track|tr|part|pt|第)?0?(\d{1,3})(?:轨|話|话|章)?(?!\d)"#)
        private static let noise: Set<String> = [
            "chs", "cht", "cn", "sc", "tc", "zh", "zhcn", "zhtw", "hans", "hant",
            "jp", "jpn", "ja", "en", "eng", "english", "japanese", "日本語", "日文",
            "subtitle", "subtitles", "caption", "captions", "sub",
            "字幕", "中文", "简体", "繁体", "汉化", "翻译", "外挂"
        ]
        let normalized: String
        let words: Set<String>
        let titleWords: Set<String>
        let works: Set<String>
        let tracks: Set<Int>

        init(_ url: URL) {
            let name = MediaLibrary.displayName(for: url).lowercased()
            let parts = name.split { !$0.isLetter && !$0.isNumber }.map(String.init)
            words = Set(parts)
            let title = parts.filter { !Self.noise.contains($0) }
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
            if sameFolder && sharedTrack && (sharedTitle || titleWords.allSatisfy({ Int($0) != nil })) {
                return 55
            }
            return nil
        }
    }
}
