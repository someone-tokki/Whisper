import Foundation

enum SubtitleEncoding: String, CaseIterable, Codable, Sendable {
    case automatic, gb18030, big5, shiftJIS, utf8, windowsCP1252, isoLatin1

    var title: String {
        switch self {
        case .automatic: L10n.string("自动识别")
        case .gb18030: "GBK / GB18030"
        case .big5: "Big5"
        case .shiftJIS: "Shift-JIS"
        case .utf8: "UTF-8"
        case .windowsCP1252: "Windows-1252"
        case .isoLatin1: "ISO-8859-1"
        }
    }

    var stringEncoding: String.Encoding? {
        switch self {
        case .automatic: nil
        case .gb18030: Self.encoding(.GB_18030_2000)
        case .big5: Self.encoding(.big5)
        case .shiftJIS: .shiftJIS
        case .utf8: .utf8
        case .windowsCP1252: .windowsCP1252
        case .isoLatin1: .isoLatin1
        }
    }

    private static func encoding(_ value: CFStringEncodings) -> String.Encoding {
        String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(value.rawValue)))
    }
}

enum SubtitleParser {
    enum ParserError: Error, LocalizedError {
        case unsupportedEncoding
        case empty

        var errorDescription: String? {
            switch self {
            case .unsupportedEncoding:
                L10n.string("字幕文件编码无法识别")
            case .empty:
                L10n.string("字幕文件没有可用内容")
            }
        }
    }

    static func parse(url: URL, encoding: String.Encoding? = nil) throws -> [SubtitleCue] {
        let data = try MediaLibrary.secureRead(from: url) { try Data(contentsOf: url) }
        guard var text = decode(data, encoding: encoding) else {
            throw ParserError.unsupportedEncoding
        }
        if text.first == "\u{feff}" { text.removeFirst() }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ParserError.empty }

        let ext = url.pathExtension.lowercased()
        let cues: [SubtitleCue]
        switch ext {
        case "srt":
            cues = parseSRT(text)
        case "vtt":
            cues = parseWebVTT(text)
        case "lrc":
            cues = parseLRC(text)
        case "ass", "ssa":
            cues = parseASS(text)
        default:
            // VTT already parses SRT timing blocks. Stop at the first usable format.
            let parsers = [parseWebVTT, parseLRC, parseASS]
            cues = parsers.lazy.map { $0(text) }.first { !$0.isEmpty } ?? []
        }

        let sorted = cues.sorted { $0.start < $1.start }
        guard !sorted.isEmpty else { throw ParserError.empty }
        return sorted.enumerated().map { offset, cue in
            var row = cue
            row.index = offset + 1
            return row
        }
    }

    private static func decode(_ data: Data, encoding: String.Encoding?) -> String? {
        if let encoding = encoding ?? unicodeEncoding(data) {
            return String(data: data, encoding: encoding)
        }
        if let utf8 = String(data: data, encoding: .utf8) { return utf8 }

        // GBK bytes can be entirely valid Shift-JIS half-width kana. A successful
        // conversion alone doesn't distinguish those from Chinese or Latin text.
        let candidates: [SubtitleEncoding] = [.gb18030, .big5, .shiftJIS, .windowsCP1252, .isoLatin1]
        var text: NSString?
        var lossy: ObjCBool = false
        let detected = NSString.stringEncoding(for: data, encodingOptions: [
            .suggestedEncodingsKey: candidates.compactMap(\.stringEncoding).map { NSNumber(value: $0.rawValue) },
            .useOnlySuggestedEncodingsKey: true,
            .allowLossyKey: false
        ], convertedString: &text, usedLossyConversion: &lossy)
        guard detected != 0, !lossy.boolValue else { return nil }
        return text as String?
    }

    private static func unicodeEncoding(_ data: Data) -> String.Encoding? {
        if data.starts(with: [0xff, 0xfe, 0, 0]) || data.starts(with: [0, 0, 0xfe, 0xff]) { return .utf32 }
        if data.starts(with: [0xff, 0xfe]) || data.starts(with: [0xfe, 0xff]) { return .utf16 }
        if data.starts(with: [0xef, 0xbb, 0xbf]) { return .utf8 }

        // Even BOM-less UTF-16 with ASCII timestamps may pass UTF-8 validation.
        // Count the zero high bytes of ASCII code units before trying UTF-8.
        let prefix = data.prefix(512)
        guard prefix.contains(0) else { return nil }
        var little = 0, big = 0
        var bytes = prefix.makeIterator()
        while let a = bytes.next(), let b = bytes.next() {
            if b == 0, (1...127).contains(a) { little += 1 }
            if a == 0, (1...127).contains(b) { big += 1 }
        }
        if little >= 4, little > big { return .utf16LittleEndian }
        if big >= 4, big > little { return .utf16BigEndian }
        return nil
    }

    private static let lang = try! NSRegularExpression(pattern: #"(?i)<lang\s+([a-z-]+)>"#)
    private static let offset = try! NSRegularExpression(pattern: #"(?i)\[offset:\s*([+-]?\d+)\s*\]"#)

    static func languageHints(_ text: String) -> Set<CaptionLanguage> {
        let matches = lang.matches(in: text, range: NSRange(text.startIndex..., in: text))
        return Set(matches.compactMap { CaptionLanguage.tag((text as NSString).substring(with: $0.range(at: 1))) })
    }

    static func languageHints(inPrefix data: Data) -> Set<CaptionLanguage> {
        // ASCII tags survive a truncated UTF-8 or legacy sequence at the end of
        // the sample. Wide Unicode files also need the correct byte order.
        if let encoding = unicodeEncoding(data), encoding != .utf8,
           let text = String(data: data, encoding: encoding) { return languageHints(text) }
        return languageHints(String(decoding: data, as: UTF8.self))
    }

    private static func parseSRT(_ source: String) -> [SubtitleCue] {
        parseTimedText(source, webVTT: false)
    }

    private static func parseWebVTT(_ source: String) -> [SubtitleCue] {
        parseTimedText(source, webVTT: true)
    }

    private static func parseTimedText(_ source: String, webVTT: Bool) -> [SubtitleCue] {
        var result: [SubtitleCue] = []
        var times: (start: Double, end: Double)?
        var content: [String] = []
        var notes = false

        func finishCue() {
            if let times {
                let text = content.map(cleanSubtitleMarkup).joined(separator: "\n")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    let languages = content.reduce(into: Set<CaptionLanguage>()) { hints, line in
                        if line.contains("<") { hints.formUnion(languageHints(line)) }
                    }
                    result.append(SubtitleCue(index: 0, start: times.start, end: times.end, text: text, languages: languages))
                }
            }
            times = nil
            content.removeAll(keepingCapacity: true)
        }

        for line in source.lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                finishCue()
                notes = false
            } else if notes {
                continue
            } else if webVTT, times == nil,
                      ["NOTE", "STYLE", "REGION"].contains(String(trimmed.prefix(while: { !$0.isWhitespace }))) {
                notes = true
            } else if trimmed.contains("-->"), trimmed.contains(":"),
                      trimmed.utf8.contains(where: { (48...57).contains($0) }) {
                // Some SRT files omit the blank line before the next numbered cue.
                if !webVTT, content.count > 1, let last = content.last,
                   Int(last.trimmingCharacters(in: .whitespaces)) != nil {
                    content.removeLast()
                }
                // Keep malformed timing blocks out of the previous subtitle.
                finishCue()
                times = timing(trimmed)
            } else if times != nil {
                content.append(line)
            }
        }
        finishCue()
        return result
    }

    private static func timing(_ line: String) -> (start: Double, end: Double)? {
        let pieces = line.components(separatedBy: "-->")
        guard pieces.count == 2,
              let endToken = pieces[1].split(whereSeparator: \.isWhitespace).first,
              let start = parseTimestamp(pieces[0]), let end = parseTimestamp(String(endToken)),
              end > start else { return nil }
        return (start, end)
    }

    private static func parseLRC(_ source: String) -> [SubtitleCue] {
        let match = offset.firstMatch(in: source, range: NSRange(source.startIndex..., in: source))
        let milliseconds = match.flatMap { Int((source as NSString).substring(with: $0.range(at: 1))) } ?? 0
        let timestampPattern = #"\[(\d{1,5}):(\d{2})(?:[.:](\d{1,3}))?\]"#
        guard let regex = try? NSRegularExpression(pattern: timestampPattern) else { return [] }
        var timedLines: [(TimeInterval, String)] = []

        for line in source.lines {
            let nsLine = line as NSString
            let range = NSRange(location: 0, length: nsLine.length)
            let matches = regex.matches(in: line, range: range)
            guard !matches.isEmpty else { continue }
            let textRangeStart = matches.last.map { $0.range.location + $0.range.length } ?? 0
            let text = nsLine.substring(from: textRangeStart)
                .trimmingCharacters(in: .whitespacesAndNewlines)

            for match in matches {
                guard let minute = number(in: nsLine, range: match.range(at: 1)),
                      let second = number(in: nsLine, range: match.range(at: 2)), second < 60 else {
                    continue
                }
                let fractionText = string(in: nsLine, range: match.range(at: 3)) ?? "0"
                let scale = pow(10, Double(fractionText.count))
                let fraction = (Double(fractionText) ?? 0) / scale
                timedLines.append((Double(minute * 60 + second) + fraction, text))
            }
        }

        let byStart = Dictionary(grouping: timedLines, by: { $0.0 })
        let times = byStart.keys.sorted()
        return times.enumerated().compactMap { index, start in
            let text = byStart[start, default: []].map { $0.1 }.filter { !$0.isEmpty }.joined(separator: "\n")
            guard !text.isEmpty else { return nil }
            let next = index + 1 < times.count ? times[index + 1] : nil
            let explicit = next.map { t in byStart[t, default: []].allSatisfy { $0.1.isEmpty } } ?? false
            let end = explicit ? (next ?? start + 4) : min(next ?? start + 4, start + 12)
            return SubtitleCue(index: 0, start: start, end: end, text: text,
                               fileLead: Double(milliseconds) / 1000, inferredEnd: !explicit)
        }
    }

    private static func parseASS(_ source: String) -> [SubtitleCue] {
        let standard = ["layer", "start", "end", "style", "name", "marginl", "marginr", "marginv", "effect", "text"]
        var fields = standard
        var inEvents = true // Some standalone exports omit the section header.
        var cues = [SubtitleCue]()
        for line in source.lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("[") {
                inEvents = trimmed.lowercased() == "[events]"
                fields = standard
                continue
            }
            guard inEvents, let colon = trimmed.firstIndex(of: ":") else { continue }
            let key = trimmed[..<colon].lowercased()
            let payload = trimmed[trimmed.index(after: colon)...]
            if key == "format" {
                fields = payload.split(separator: ",", omittingEmptySubsequences: false)
                    .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                continue
            }
            guard key == "dialogue", let startIndex = fields.firstIndex(of: "start"),
                  let endIndex = fields.firstIndex(of: "end"), let textIndex = fields.firstIndex(of: "text") else { continue }
            // Text may contain literal commas. Count columns after Text from the right.
            let parts = payload.split(separator: ",", omittingEmptySubsequences: false)
            let extra = parts.count - fields.count
            guard extra >= 0 else { continue }
            func column(_ i: Int) -> String { String(parts[i > textIndex ? i + extra : i]) }
            guard let start = parseTimestamp(column(startIndex)), let end = parseTimestamp(column(endIndex)),
                  end > start else { continue }
            let text = cleanSubtitleMarkup(parts[textIndex...(textIndex + extra)].joined(separator: ","))
                .replacingOccurrences(of: "\\N", with: "\n")
                .replacingOccurrences(of: "\\n", with: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { cues.append(SubtitleCue(index: 0, start: start, end: end, text: text)) }
        }
        return cues
    }

    private static func parseTimestamp(_ raw: String) -> TimeInterval? {
        let timestamp = raw.trimmingCharacters(in: .whitespaces)
        let parts = timestamp.split(separator: ":", omittingEmptySubsequences: false)
        func integer(_ part: Substring) -> Int? {
            guard part.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
            return Int(part)
        }
        guard (2...3).contains(parts.count),
              let minutes = integer(parts[parts.count - 2]), parts.count == 2 || minutes < 60,
              let hours = parts.count == 3 ? integer(parts[0]) : 0 else { return nil }
        let seconds = parts[parts.count - 1].split(omittingEmptySubsequences: false) { $0 == "." || $0 == "," }
        guard (1...2).contains(seconds.count), let whole = integer(seconds[0]), whole < 60 else { return nil }
        var fraction = 0.0
        if seconds.count == 2 {
            guard let digits = integer(seconds[1]) else { return nil }
            fraction = Double(digits) / pow(10, Double(seconds[1].count))
        }
        return Double(hours) * 3600 + Double(minutes) * 60 + Double(whole) + fraction
    }

    private static func cleanSubtitleMarkup(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\{[^}]+\}"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func number(in string: NSString, range: NSRange) -> Int? {
        guard let text = self.string(in: string, range: range) else { return nil }
        return Int(text)
    }

    private static func string(in string: NSString, range: NSRange) -> String? {
        guard range.location != NSNotFound else { return nil }
        return string.substring(with: range)
    }
}

private extension String {
    var lines: [String] {
        replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
    }
}
