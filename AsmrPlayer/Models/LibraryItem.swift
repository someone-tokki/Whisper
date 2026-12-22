import Foundation

struct LibraryItem: Identifiable, Equatable, Sendable {
    enum Kind: Sendable {
        case folder
        case media
        case subtitle
        case image
        case document
        case other
    }

    let id: URL
    let url: URL
    var kind: Kind
    let title: String
    let fileExtension: String
    let fileSize: Int64
    let modifiedAt: Date
    let childCount: Int?
    var textFileNumber: UInt64?

    static func fileNumber(_ url: URL) -> UInt64? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.systemFileNumber] as? NSNumber)?.uint64Value
    }

    var isPlayable: Bool {
        kind == .media
    }

    var isLoadableSubtitle: Bool {
        kind == .subtitle
    }
}

@MainActor
enum MediaMetadataFormatter {
    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()

    static func time(_ interval: TimeInterval) -> String {
        guard interval.isFinite, interval > 0, interval.rounded() < Double(Int.max) else { return "00:00" }
        let total = Int(interval.rounded())
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        if hours > 0 { return String(format: "%d:%02d:%02d", hours, minutes, seconds) }
        return String(format: "%02d:%02d", minutes, seconds)
    }

    static func fileSize(_ bytes: Int64) -> String {
        byteFormatter.string(fromByteCount: bytes)
    }

    static func date(_ date: Date, locale: Locale = .autoupdatingCurrent) -> String {
        date.formatted(
            Date.FormatStyle(date: .numeric, time: .omitted)
                .locale(locale)
        )
    }
}

enum L10n {
    private static var selectedBundle: Bundle {
        let savedLanguage = UserDefaults.standard.string(forKey: "settings.appLanguage")
        let resourceName: String?
        switch savedLanguage {
        case "simplifiedChinese": resourceName = "zh-Hans"
        case "english": resourceName = "en"
        case "japanese": resourceName = "ja"
        default: resourceName = nil
        }
        guard let resourceName,
              let path = Bundle.main.path(forResource: resourceName, ofType: "lproj"),
              let bundle = Bundle(path: path) else { return .main }
        return bundle
    }

    static func string(_ key: String) -> String {
        selectedBundle.localizedString(forKey: key, value: key, table: nil)
    }

    static func format(_ key: String, _ arguments: CVarArg...) -> String {
        String(
            format: string(key),
            locale: .autoupdatingCurrent,
            arguments: arguments
        )
    }

    static func count(_ key: String, _ count: Int) -> String {
        String.localizedStringWithFormat(string(key), count)
    }

    static func itemCount(_ count: Int) -> String { Self.count("item_count", count) }
    static func mediaCount(_ count: Int) -> String { Self.count("media_count", count) }
    static func minuteCount(_ count: Int) -> String { Self.count("minute_count", count) }
}

enum FolderNameValidator {
    static func isValid(_ name: String) -> Bool {
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return !value.isEmpty && !value.hasPrefix(".") && !value.contains("/")
            && value.rangeOfCharacter(from: .controlCharacters) == nil
    }
}

// The operation journal contains paths only. Each store is atomically written
// and can replay the same component-boundary mapping after an interruption.
struct LibraryChange: Codable {
    let source: String
    let destination: String?

    init(_ url: URL, movingTo target: URL? = nil) {
        source = url.standardizedFileURL.path
        destination = target?.standardizedFileURL.path
    }

    func includes(_ path: String) -> Bool {
        path == source || path.hasPrefix(source + "/")
    }

    func mapped(_ path: String) -> String? {
        guard includes(path) else { return path }
        return destination.map { $0 + path.dropFirst(source.count) }
    }

    func mappedURL(_ url: URL) -> URL? {
        let path = url.standardizedFileURL.path
        guard includes(path) else { return url }
        return mapped(path).map { URL(fileURLWithPath: $0, isDirectory: url.hasDirectoryPath) }
    }
}
