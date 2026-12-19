import SwiftUI

@main
struct WhisperApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var settings: AppSettings
    @StateObject private var player: PlayerViewModel

    @StateObject private var playlists: PlaylistStore
    @StateObject private var library: LibraryViewModel

    init() {
        let settings = AppSettings.shared
        _settings = StateObject(wrappedValue: settings)
        let player = PlayerViewModel(settings: settings)
        let playlists = PlaylistStore()
        _player = StateObject(wrappedValue: player)
        _playlists = StateObject(wrappedValue: playlists)
        _library = StateObject(wrappedValue: LibraryViewModel(playlists: playlists, player: player))
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .background(LibraryShield(enabled: settings.libraryLock, phase: scenePhase))
                .accessibilityHidden(settings.libraryLock && scenePhase != .active)
                .environmentObject(library)
                .environmentObject(playlists)
                .environmentObject(player)
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active {
                        player.applicationDidBecomeActive()
                        library.refresh()
                    }
                    if phase == .background {
                        player.stopPreview(resume: true)
                        player.savePlaybackProgress(force: true)
                    }
                }
                .environmentObject(settings)
                .preferredColorScheme(settings.theme.colorScheme)
                .environment(\.locale, Locale(identifier: settings.appLanguage.localeIdentifier ?? Locale.autoupdatingCurrent.identifier))
        }
    }
}
