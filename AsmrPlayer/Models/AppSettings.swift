import Foundation
import SwiftUI

@MainActor
final class AppSettings: ObservableObject {
    static let shared = AppSettings()

    @Published var noHistory: Bool {
        didSet {
            save(noHistory, for: "audio.noHistory")
            if oldValue && !noHistory {
                primarySize = defaults.object(forKey: "audio.primarySize") as? Double ?? 1
                secondarySize = defaults.object(forKey: "audio.secondarySize") as? Double ?? 0.9
            }
        }
    }
    @Published var primarySize: Double { didSet { if !noHistory { save(primarySize, for: "audio.primarySize") } } }
    @Published var secondarySize: Double { didSet { if !noHistory { save(secondarySize, for: "audio.secondarySize") } } }
    @Published var privateDisplay: Bool { didSet { save(privateDisplay, for: "audio.privateDisplay") } }
    @Published var libraryLock: Bool { didSet { save(libraryLock, for: "audio.libraryLock") } }
    @Published var fadeSeconds: Double { didSet { save(fadeSeconds, for: "audio.fadeSeconds") } }
    @Published var theme: AppTheme { didSet { save(theme.rawValue, for: Keys.theme) } }
    @Published var appLanguage: AppLanguage { didSet { save(appLanguage.rawValue, for: Keys.appLanguage) } }
    @Published var searchFilters: Set<SearchFilter> { didSet { save(searchFilters.map(\.rawValue), for: Keys.searchFilters) } }
    @Published var autoHideVideoControls: Bool { didSet { save(autoHideVideoControls, for: Keys.autoHideVideoControls) } }
    @Published var skipForwardSeconds: Double { didSet { save(skipForwardSeconds, for: Keys.skipForwardSeconds) } }
    @Published var skipBackwardSeconds: Double { didSet { save(skipBackwardSeconds, for: Keys.skipBackwardSeconds) } }
    @Published var backgroundPlaybackEnabled: Bool { didSet { save(backgroundPlaybackEnabled, for: Keys.backgroundPlaybackEnabled) } }
    @Published var subtitlesEnabled: Bool { didSet { save(subtitlesEnabled, for: Keys.subtitlesEnabled) } }
    @Published var preferredSubtitleLanguage: SubtitleLanguage { didSet { save(preferredSubtitleLanguage.rawValue, for: Keys.preferredSubtitleLanguage) } }
    @Published var subtitleSpeechEnabled: Bool { didSet { save(subtitleSpeechEnabled, for: Keys.subtitleSpeechEnabled) } }
    @Published var subtitleSpeechRate: Double { didSet { save(subtitleSpeechRate, for: Keys.subtitleSpeechRate) } }
    @Published var subtitleSpeechVolume: Double { didSet { save(subtitleSpeechVolume, for: Keys.subtitleSpeechVolume) } }
    @Published var subtitleSpeechLanguage: SubtitleSpeechLanguage { didSet { save(subtitleSpeechLanguage.rawValue, for: Keys.subtitleSpeechLanguage) } }
    @Published var subtitleFont: SubtitleFontFamily { didSet { save(subtitleFont.rawValue, for: Keys.subtitleFont) } }
    @Published var subtitleFontStyle: SubtitleFontStyle { didSet { save(subtitleFontStyle.rawValue, for: Keys.subtitleFontStyle) } }
    @Published var subtitleOutlineEnabled: Bool { didSet { save(subtitleOutlineEnabled, for: Keys.subtitleOutlineEnabled) } }
    @Published var subtitleShadowEnabled: Bool { didSet { save(subtitleShadowEnabled, for: Keys.subtitleShadowEnabled) } }
    @Published var remotePreviousAction: RemoteCommandAction { didSet { save(remotePreviousAction.rawValue, for: Keys.remotePreviousAction) } }
    @Published var remoteNextAction: RemoteCommandAction { didSet { save(remoteNextAction.rawValue, for: Keys.remoteNextAction) } }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        noHistory = defaults.bool(forKey: "audio.noHistory")
        primarySize = defaults.object(forKey: "audio.primarySize") as? Double ?? 1
        secondarySize = defaults.object(forKey: "audio.secondarySize") as? Double ?? 0.9
        privateDisplay = defaults.bool(forKey: "audio.privateDisplay")
        libraryLock = defaults.bool(forKey: "audio.libraryLock")
        fadeSeconds = defaults.double(forKey: "audio.fadeSeconds")
        theme = AppTheme(rawValue: defaults.string(forKey: Keys.theme) ?? "") ?? .system
        appLanguage = AppLanguage(rawValue: defaults.string(forKey: Keys.appLanguage) ?? "") ?? .system
        let filterValues = defaults.stringArray(forKey: Keys.searchFilters) ?? SearchFilter.defaultSet.map(\.rawValue)
        let filters = Set(filterValues.compactMap(SearchFilter.init(rawValue:)))
        searchFilters = filters.isEmpty && !filterValues.isEmpty ? SearchFilter.defaultSet : filters
        autoHideVideoControls = defaults.object(forKey: Keys.autoHideVideoControls) as? Bool ?? true
        skipForwardSeconds = defaults.object(forKey: Keys.skipForwardSeconds) as? Double ?? 15
        skipBackwardSeconds = defaults.object(forKey: Keys.skipBackwardSeconds) as? Double ?? 5
        backgroundPlaybackEnabled = defaults.object(forKey: Keys.backgroundPlaybackEnabled) as? Bool ?? true
        subtitlesEnabled = defaults.object(forKey: Keys.subtitlesEnabled) as? Bool ?? true
        preferredSubtitleLanguage = SubtitleLanguage(rawValue: defaults.string(forKey: Keys.preferredSubtitleLanguage) ?? "") ?? .chinese
        subtitleSpeechEnabled = defaults.object(forKey: Keys.subtitleSpeechEnabled) as? Bool ?? false
        let savedSubtitleSpeechRate = defaults.object(forKey: Keys.subtitleSpeechRate) as? Double ?? 1.0
        subtitleSpeechRate = min(max(savedSubtitleSpeechRate, 0.3), 2.0)
        let savedSubtitleSpeechVolume = defaults.object(forKey: Keys.subtitleSpeechVolume) as? Double ?? 0.15
        subtitleSpeechVolume = min(max(savedSubtitleSpeechVolume, 0), 1)
        subtitleSpeechLanguage = SubtitleSpeechLanguage(rawValue: defaults.string(forKey: Keys.subtitleSpeechLanguage) ?? "") ?? .chinese
        subtitleFont = SubtitleFontFamily(rawValue: defaults.string(forKey: Keys.subtitleFont) ?? "") ?? .system
        subtitleFontStyle = SubtitleFontStyle(rawValue: defaults.string(forKey: Keys.subtitleFontStyle) ?? "") ?? .regular
        subtitleOutlineEnabled = defaults.object(forKey: Keys.subtitleOutlineEnabled) as? Bool ?? true
        subtitleShadowEnabled = defaults.object(forKey: Keys.subtitleShadowEnabled) as? Bool ?? true
        remotePreviousAction = RemoteCommandAction(rawValue: defaults.string(forKey: Keys.remotePreviousAction) ?? "") ?? .previousTrack
        remoteNextAction = RemoteCommandAction(rawValue: defaults.string(forKey: Keys.remoteNextAction) ?? "") ?? .nextTrack
    }

    func readingFont(size: CGFloat, secondary: Bool, active: Bool) -> Font {
        let points = size * (secondary ? secondarySize : primarySize)
        let weight: Font.Weight = subtitleFontStyle == .bold ? .bold : active && !secondary ? .semibold : .regular
        if let family = subtitleFont.fontName { return .custom(family, fixedSize: points).weight(weight) }
        return .system(size: points, weight: weight, design: subtitleFont == .rounded ? .rounded : .default)
    }

    func binding(for filter: SearchFilter) -> Binding<Bool> {
        Binding(
            get: { self.searchFilters.contains(filter) },
            set: { isEnabled in
                if isEnabled {
                    self.searchFilters.insert(filter)
                } else {
                    self.searchFilters.remove(filter)
                }
            }
        )
    }

    func allowsSearchResult(kind: LibraryItem.Kind, fileExtension: String) -> Bool {
        let filter = SearchFilter(kind: kind, fileExtension: fileExtension)
        return searchFilters.contains(filter)
    }

    private func save(_ value: Any, for key: String) {
        defaults.set(value, forKey: key)
    }
}

enum AppTheme: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: Self { self }

    var title: String {
        switch self {
        case .system: L10n.string("跟随系统")
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

enum AppLanguage: String, CaseIterable, Identifiable {
    case system
    case simplifiedChinese
    case english
    case japanese

    var id: Self { self }

    var title: String {
        switch self {
        case .system: L10n.string("跟随系统")
        case .simplifiedChinese: L10n.string("简体中文")
        case .english: "English"
        case .japanese: L10n.string("日本語")
        }
    }

    var localeIdentifier: String? {
        switch self {
        case .system: nil
        case .simplifiedChinese: "zh-Hans"
        case .english: "en"
        case .japanese: "ja"
        }
    }
}

enum SearchFilter: String, CaseIterable, Identifiable {
    case video
    case audio
    case image
    case subtitle
    case document
    case folder
    case other

    var id: Self { self }

    static let defaultSet: Set<SearchFilter> = [.video, .audio, .subtitle, .folder]

    init(kind: LibraryItem.Kind, fileExtension: String) {
        switch kind {
        case .folder:
            self = .folder
        case .subtitle:
            self = .subtitle
        case .media:
            self = MediaLibrary.isVideoExtension(fileExtension) ? .video : .audio
        case .image:
            self = .image
        case .document:
            self = .document
        case .other:
            self = .other
        }
    }

    var title: String {
        switch self {
        case .video: L10n.string("视频")
        case .audio: L10n.string("音频")
        case .image: L10n.string("图像")
        case .subtitle: L10n.string("字幕")
        case .document: L10n.string("文档")
        case .folder: L10n.string("文件夹")
        case .other: L10n.string("其他")
        }
    }

    var systemImage: String {
        switch self {
        case .video: "film"
        case .audio: "waveform"
        case .image: "photo"
        case .subtitle: "captions.bubble"
        case .document: "doc.text"
        case .folder: "folder"
        case .other: "shippingbox"
        }
    }
}

enum SubtitleLanguage: String, CaseIterable, Identifiable {
    case chinese
    case english
    case japanese
    case auto

    var id: Self { self }

    var title: String {
        switch self {
        case .chinese: L10n.string("中文")
        case .english: L10n.string("英文")
        case .japanese: L10n.string("日文")
        case .auto: L10n.string("更多/自动")
        }
    }

}

enum SubtitleSpeechLanguage: String, CaseIterable, Identifiable {
    case chinese
    case english
    case japanese

    var id: Self { self }

    var title: String {
        switch self {
        case .chinese: L10n.string("中文")
        case .english: L10n.string("英文")
        case .japanese: L10n.string("日文")
        }
    }

    var voiceLanguageCode: String {
        switch self {
        case .chinese: "zh-CN"
        case .english: "en-US"
        case .japanese: "ja-JP"
        }
    }
}

enum SubtitleFontFamily: String, CaseIterable, Identifiable {
    case system
    case rounded
    case pingFang
    case helveticaNeue
    case avenirNext
    case notoSans

    var id: Self { self }

    var title: String {
        switch self {
        case .system: L10n.string("系统字体")
        case .rounded: L10n.string("系统圆体")
        case .pingFang: "PingFang SC"
        case .helveticaNeue: "Helvetica Neue"
        case .avenirNext: "Avenir Next"
        case .notoSans: "Noto Sans"
        }
    }

    var fontName: String? {
        switch self {
        case .system, .rounded: nil
        case .pingFang: "PingFangSC-Regular"
        case .helveticaNeue: "HelveticaNeue"
        case .avenirNext: "AvenirNext-Regular"
        case .notoSans: "NotoSans-Regular"
        }
    }
}

enum SubtitleFontStyle: String, CaseIterable, Identifiable {
    case regular
    case bold

    var id: Self { self }

    var title: String {
        switch self {
        case .regular: L10n.string("普通")
        case .bold: L10n.string("加粗")
        }
    }
}

enum RemoteCommandAction: String, CaseIterable, Identifiable {
    case previousTrack
    case nextTrack
    case skipForward
    case skipBackward

    var id: Self { self }

    var title: String {
        switch self {
        case .previousTrack: L10n.string("上一首曲目")
        case .nextTrack: L10n.string("下一首曲目")
        case .skipForward: L10n.string("快进")
        case .skipBackward: L10n.string("快退")
        }
    }
}

private enum Keys {
    static let theme = "settings.theme"
    static let appLanguage = "settings.appLanguage"
    static let searchFilters = "settings.searchFilters"
    static let autoHideVideoControls = "settings.autoHideVideoControls"
    static let skipForwardSeconds = "settings.skipForwardSeconds"
    static let skipBackwardSeconds = "settings.skipBackwardSeconds"
    static let backgroundPlaybackEnabled = "settings.backgroundPlaybackEnabled"
    static let subtitlesEnabled = "settings.subtitlesEnabled"
    static let preferredSubtitleLanguage = "settings.preferredSubtitleLanguage"
    static let subtitleSpeechEnabled = "settings.subtitleSpeechEnabled"
    static let subtitleSpeechRate = "settings.subtitleSpeechRate"
    static let subtitleSpeechVolume = "settings.subtitleSpeechVolume"
    static let subtitleSpeechLanguage = "settings.subtitleSpeechLanguage"
    static let subtitleFont = "settings.subtitleFont"
    static let subtitleFontStyle = "settings.subtitleFontStyle"
    static let subtitleOutlineEnabled = "settings.subtitleOutlineEnabled"
    static let subtitleShadowEnabled = "settings.subtitleShadowEnabled"
    static let remotePreviousAction = "settings.remotePreviousAction"
    static let remoteNextAction = "settings.remoteNextAction"
}
