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
    let kind: Kind
    let title: String
    let fileExtension: String
    let fileSize: Int64
    let modifiedAt: Date
    let childCount: Int?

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
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
