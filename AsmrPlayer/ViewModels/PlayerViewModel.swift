import AVFoundation
import Combine
import Foundation
import MediaPlayer
import SwiftUI
import UIKit

@MainActor
final class PlayerViewModel: ObservableObject {
    @Published private(set) var state = PlayerState()
    private(set) var subtitles: [SubtitleCue] = [] {
        didSet { subtitleCursor = SubtitleCursor(subtitles) }
    }
    weak var library: LibraryViewModel?
    private var primaryCues: [SubtitleCue] = []
    private var secondaryCues: [SubtitleCue] = []
    @Published private(set) var captionOptions = CaptionPreference()
    @Published private(set) var listenBack: ListeningPoint?
    @Published private(set) var clipRange: ClipRange?
    private var nextClips: [AudioClip] = []
    private var initialPosition: Double?
    private var initialPlayback = false
    private var subtitleCursor = SubtitleCursor()
    @Published private(set) var artwork: UIImage? {
        didSet { systemArtwork = artwork.map(Self.makeSystemArtwork) }
    }
    private var systemArtwork: MPMediaItemArtwork?
    @Published var errorMessage: String?
    @Published var statusMessage: String?
    @Published private(set) var videoExpansionRequest: UUID?

    let pictureInPicture = PictureInPictureService()
    var subtitleAutoloadHandler: ((URL) -> Void)?
    let settings: AppSettings

    let player = AVPlayer()
    private let sample = AVPlayer()
    private var sampleTask: Task<Void, Never>?
    private var previewID: UUID?
    private var previewResume: UUID?
    private var wasMuted = false
    @Published private(set) var previewURL: URL?
    var previewPlaying: Bool {
        previewID != nil && sample.currentItem?.status == .readyToPlay && sample.timeControlStatus == .playing
    }
    private var swapTask: Task<Void, Never>?
    private var waitingForMix = false
    private var lastLineTarget: Double?
    @Published private(set) var swapRequested = false
    @Published private(set) var swapStatus: String?
    @Published private(set) var swapActive = false

    private var timeObserver: Any?
    private var itemStatusObservation: NSKeyValueObservation?
    private var itemDurationObservation: NSKeyValueObservation?
    private var timeControlStatusObservation: NSKeyValueObservation?
    @Published private(set) var sleepBoundary: SleepBoundary?
    private var isAdvancing = false
    private var fade: Float = 1
    private var sleepIsPrivate = false
    private var sleepTimerTask: Task<Void, Never>?
    private var activeMediaSecurityURL: URL?
    private let progressStore: PlaybackProgressStore
    private var settingsObservers = Set<AnyCancellable>()
    private var endObserver: AnyCancellable?
    private var pendingSeek: UUID?
    private var remoteTargets: [(MPRemoteCommand, Any)] = []
    private var durationTracker = PlaybackDurationTracker()
    private(set) var activeDurationToken: UUID?
    private var pendingRestoreURL: URL?
    private var lastProgressSaveDate = Date.distantPast
    private var didHandleCurrentItemEnd = false
    private var playbackRequested = false
    private var interruptedItem: UUID?
    private let speechSynthesizer = AVSpeechSynthesizer()
    private var lastSpokenSubtitleID: UUID?
    private var artworkLoadTask: Task<Void, Never>?
    private var activeArtworkURL: URL?
    private var workArtworkKey: String?
    @Published private(set) var activeWork: VoiceWork?
    private let artworkCache = NSCache<NSString, UIImage>()

    init(settings: AppSettings, progressStore: PlaybackProgressStore = .shared) {
        self.progressStore = progressStore
        self.settings = settings
        pictureInPicture.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &settingsObservers)
        artworkCache.countLimit = 12
        sample.allowsExternalPlayback = false
        state.subtitlesEnabled = settings.subtitlesEnabled
        configureAudioSession(activate: false, reportsErrors: false)
        configurePictureInPicture()
        observeTimeControlStatus()
        configureRemoteCommands()
        observeAudioSession()
        settings.$privateDisplay.dropFirst().sink { [weak self] hidden in
            guard let self else { return }
            if hidden { self.pictureInPicture.stop(); self.stopSubtitleSpeech() }
            self.updateNowPlaying(hidden: hidden)
            self.objectWillChange.send()
        }.store(in: &settingsObservers)
        settings.$noHistory.dropFirst().sink { [weak self] enabled in
            guard let self else { return }
            if enabled {
                self.sleepIsPrivate = true
                if let index = self.library?.transcripts { Task { await index.clear() } }
            }
        }.store(in: &settingsObservers)
    }

    isolated deinit {
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        for (command, target) in remoteTargets { command.removeTarget(target) }
        activeMediaSecurityURL?.stopAccessingSecurityScopedResource()
        sleepTimerTask?.cancel()
        sampleTask?.cancel()
        swapTask?.cancel()
    }

    func openMedia(url: URL, queue: PlaybackQueue? = nil, autoplay: Bool = false, expandVideo: Bool = false, start: Double? = nil, keepReturn: Bool = false) {
        stopPreview(resume: false)
        errorMessage = nil
        savePlaybackProgress(force: true)
        stopSubtitleSpeech()
        if !keepReturn { listenBack = nil; nextClips = [] }
        initialPosition = start
        initialPlayback = start != nil && autoplay
        clipRange = nil
        lastLineTarget = nil
        primaryCues = []
        secondaryCues = []
        state.subtitleOffset = 0
        captionOptions = CaptionPreference()
        statusMessage = nil
        interruptedItem = nil
        let previousState = state
        if let queue { state.playbackQueue = queue }
        releaseActiveMediaSecurityScope()
        retainMediaSecurityScopeIfNeeded(for: url)
        let assetURL = url
        pictureInPicture.handleMediaWillChange(from: previousState, to: assetURL)
        let item = AVPlayerItem(url: assetURL)
        clearItemObservers()
        player.pause()
        player.replaceCurrentItem(with: item)
        state.playbackQueue.select(assetURL)
        player.volume = state.volume * fade
        state.sourceURL = assetURL
        state.title = MediaLibrary.displayName(for: assetURL)
        state.isVideo = MediaLibrary.isVideo(assetURL)
        state.currentTime = 0
        let durationToken = durationTracker.beginMedia()
        activeDurationToken = durationToken
        state.duration = durationTracker.duration
        state.isPlaying = false
        state.playbackPhase = .paused
        playbackRequested = false
        state.subtitleURL = nil
        state.activeSubtitle = nil
        subtitles = []
        pendingRestoreURL = assetURL
        lastProgressSaveDate = .distantPast
        didHandleCurrentItemEnd = false
        prepareArtwork(for: assetURL)
        observe(item: item, durationToken: durationToken)
        addPeriodicObserver(token: durationToken)
        subtitleAutoloadHandler?(assetURL)
        if expandVideo && state.isVideo { videoExpansionRequest = durationToken }
        if !isAdvancing && sleepBoundary != nil { stopSleep() }
        if swapRequested && autoplay { configureAudioSession(activate: true) }
        applySwap()
        if autoplay && start == nil {
            play()
        }
    }

    @discardableResult
    func openSubtitle(url: URL, reportsErrors: Bool = true) -> Bool {
        do {
            let cues = try MediaLibrary.secureRead(from: url) { try SubtitleParser.parse(url: url) }
            installSubtitles(cues, from: url, automatic: false)
            return true
        } catch {
            if reportsErrors {
                errorMessage = L10n.format("无法读取字幕：%@", error.localizedDescription)
            }
            return false
        }
    }

    func installSubtitles(_ cues: [SubtitleCue], from url: URL, automatic: Bool) {
        stopSubtitleSpeech()
        primaryCues = cues
        secondaryCues = []
        captionOptions = library?.notes.captions?[state.sourceURL?.path ?? ""]?[url.path] ?? CaptionPreference()
        state.subtitleOffset = captionOptions.offset
        subtitles = cues
        state.subtitleURL = url
        if let second = captionOptions.second { setSecondary(URL(fileURLWithPath: second), save: false) }
        refreshActiveSubtitle()
        let key = automatic ? "自动匹配字幕：%@" : "已加载字幕：%@"
        statusMessage = L10n.format(key, url.lastPathComponent)
    }

    func togglePlay() {
        recordSleep(.action)
        if state.playbackPhase == .failed, let url = state.sourceURL {
            openMedia(url: url, autoplay: true)
        } else {
            state.isPlaying ? pause() : play()
        }
    }

    func play() {
        stopPreview(resume: false)
        guard player.currentItem != nil else { return }
        interruptedItem = nil
        if (didHandleCurrentItemEnd || (state.hasKnownDuration && state.currentTime >= state.duration)) && pendingSeek == nil {
            playbackRequested = true
            seek(to: 0, restarting: true)
            return
        }
        playbackRequested = true
        configureAudioSession(activate: true)
        waitingForMix = swapTask != nil
        if !waitingForMix { player.playImmediately(atRate: state.playbackRate) }
        state.isPlaying = true
        state.playbackPhase = .buffering
        updateNowPlaying()
    }

    func pause() {
        stopPreview(resume: false)
        initialPlayback = false
        interruptedItem = nil
        playbackRequested = false
        waitingForMix = false
        player.pause()
        stopSubtitleSpeech()
        savePlaybackProgress(force: true)
        state.isPlaying = false
        state.playbackPhase = player.currentItem == nil ? .idle : (player.currentItem?.status == .failed ? .failed : .paused)
        updateNowPlaying()
    }

    func seek(to time: TimeInterval, restarting: Bool = false, automatic: Bool = false) {
        if previewURL != nil { stopPreview(resume: true) }
        guard let token = activeDurationToken, time.isFinite, state.hasKnownDuration else { return }
        lastLineTarget = nil
        let target = min(max(time, 0), state.duration)
        if let range = clipRange, target < range.start - 0.005 || target >= range.end { clearClip() }
        let request = UUID()
        pendingSeek = request
        pendingRestoreURL = nil
        stopSubtitleSpeech()
        state.currentTime = target
        if !automatic && !restarting { recordSleep(.action) }
        if !restarting { didHandleCurrentItemEnd = false }
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor [weak self] in
                guard let self, self.activeDurationToken == token, self.pendingSeek == request else { return }
                self.pendingSeek = nil
                self.didHandleCurrentItemEnd = false
                let position = self.player.currentTime().seconds
                if position.isFinite { self.state.currentTime = position }
                if finished {
                    if target >= self.state.duration && self.playbackRequested {
                        self.playbackDidEnd(token: token)
                        return
                    }
                    self.savePlaybackProgress(force: !self.playbackRequested, afterSeek: true)
                    if restarting && self.playbackRequested && self.previewURL == nil { self.play() }
                }
                self.refreshActiveSubtitle()
                self.updateNowPlaying()
            }
        }
        updateNowPlaying()
    }

    func skip(_ delta: TimeInterval) {
        seek(to: state.currentTime + delta)
    }

    func skipForward() {
        skip(settings.skipForwardSeconds)
    }

    func skipBackward() {
        skip(-settings.skipBackwardSeconds)
    }

    func synchronizePlaylist(_ paths: [String]) {
        state.playbackQueue.synchronize(with: paths.compactMap {
            FileManager.default.fileExists(atPath: $0) ? URL(fileURLWithPath: $0) : nil
        })
    }

    func playPreviousItem() { navigate(forward: false) }
    func playNextItem() { navigate(forward: true) }

    private func navigate(forward: Bool) {
        var queue = state.playbackQueue
        while let url = forward ? queue.nextURL(mode: state.playbackMode) : queue.previousURL(mode: state.playbackMode) {
            if FileManager.default.fileExists(atPath: url.path) {
                openMedia(url: url, queue: queue, autoplay: true)
                return
            }
            queue.synchronize(with: queue.items.filter { $0 != url })
        }
        state.playbackQueue = queue
        pause()
        errorMessage = L10n.string("列表中没有可播放的文件。")
    }

    func apply(_ change: LibraryChange) {
        if let url = previewURL, change.includes(url.path) { stopPreview(resume: true) }
        if let current = state.sourceURL, change.includes(current.path) { stopPreview(resume: false) }
        var queue = state.playbackQueue
        queue.items = queue.items.compactMap(change.mappedURL)
        queue.currentURL = queue.currentURL.flatMap(change.mappedURL)
        queue.successorAfterRemoval = queue.successorAfterRemoval.flatMap(change.mappedURL)
        if case .folder(let folder) = queue.source {
            queue.source = change.mappedURL(folder).map(PlaybackQueueSource.folder) ?? .none
        }
        state.playbackQueue = queue
        if let subtitle = state.subtitleURL {
            state.subtitleURL = change.mappedURL(subtitle)
            if state.subtitleURL == nil {
                stopSubtitleSpeech()
                state.activeSubtitle = nil
                subtitles = []
                statusMessage = nil
            }
        }
        guard let old = state.sourceURL, change.includes(old.standardizedFileURL.path) else { return }
        let resume = state.isPlaying
        // The old record was flushed before the file operation. Never save to it again.
        state.sourceURL = nil
        if let url = change.mappedURL(old) {
            openMedia(url: url, queue: queue, autoplay: resume)
        } else {
            playbackRequested = false
            stopSubtitleSpeech()
            player.pause()
            clearItemObservers()
            player.replaceCurrentItem(with: nil)
            releaseActiveMediaSecurityScope()
            pictureInPicture.stop()
            artworkLoadTask?.cancel()
            activeArtworkURL = nil
            activeWork = nil
            workArtworkKey = nil
            artwork = nil
            pendingRestoreURL = nil
            clipRange = nil
            listenBack = nil
            nextClips = []
            primaryCues = []
            secondaryCues = []
            state.title = L10n.string("未选择音频")
            state.isPlaying = false
            state.playbackPhase = .idle
            state.duration = 0
            state.currentTime = 0
            state.isVideo = false
            state.subtitleURL = nil
            state.activeSubtitle = nil
            subtitles = []
            statusMessage = nil
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        }
    }

    func cyclePlaybackMode() {
        switch state.playbackMode {
        case .repeatAll:
            state.playbackMode = .repeatOne
        case .repeatOne:
            state.playbackMode = .shuffle
        case .shuffle:
            state.playbackMode = .repeatAll
        }
    }

    func setRate(_ rate: Float) {
        state.playbackRate = rate
        recordSleep(.action)
        if state.isPlaying && previewURL == nil && !waitingForMix {
            player.rate = rate
        }
        updateNowPlaying()
    }

    func setVolume(_ volume: Float) {
        state.volume = min(max(volume, 0), 1)
        player.volume = state.volume * fade
        sample.volume = state.volume * fade
    }

    func setBackgroundPlaybackEnabled(_ isEnabled: Bool) {
        settings.backgroundPlaybackEnabled = isEnabled
        configureAudioSession(activate: state.isPlaying)
    }

    func setVideoDisplayMode(_ mode: VideoDisplayMode) {
        state.videoDisplayMode = mode
    }

    func setVideoPlayerLayer(_ layer: AVPlayerLayer) {
        pictureInPicture.setVideoPlayerLayer(layer)
    }

    func togglePictureInPicture() {
        guard !settings.privateDisplay else { return }
        pictureInPicture.toggle(for: state)
    }

    func canStartPictureInPicture() -> Bool {
        !settings.privateDisplay && pictureInPicture.canStart(for: state)
    }

    func toggleSubtitlesEnabled() {
        state.subtitlesEnabled.toggle()
        settings.subtitlesEnabled = state.subtitlesEnabled
        refreshActiveSubtitle()
    }

    func setSubtitlesEnabled(_ isEnabled: Bool) {
        state.subtitlesEnabled = isEnabled
        settings.subtitlesEnabled = isEnabled
        refreshActiveSubtitle()
    }

    func setSubtitleFontScale(_ scale: Double) {
        state.subtitleFontScale = min(max(scale, 0.75), 1.8)
    }

    func setSubtitleVerticalOffset(_ offset: Double) {
        state.subtitleVerticalOffset = min(max(offset, -120), 120)
    }

    func nudgeSubtitle(_ delta: TimeInterval) {
        state.subtitleOffset += delta
        persistCaptions()
        refreshActiveSubtitle()
    }

    func resetSubtitleOffset() {
        state.subtitleOffset = 0
        persistCaptions()
        refreshActiveSubtitle()
    }

    func setSleepTimer(duration: TimeInterval?) {
        sleepTimerTask?.cancel()
        sleepTimerTask = nil

        sleepBoundary = nil
        setFade(1)
        guard let duration, duration > 0 else {
            state.sleepTimerDuration = nil
            state.sleepTimerPausedRemaining = nil
            state.sleepTimerEnd = nil
            return
        }

        sleepIsPrivate = settings.noHistory
        recordSleep(.start)
        state.sleepTimerDuration = duration
        startSleepTimer(remaining: duration)
    }

    func pauseSleepTimer() {
        guard let remaining = state.remainingSleepTime else { return }
        sleepTimerTask?.cancel()
        sleepTimerTask = nil
        state.sleepTimerEnd = nil
        state.sleepTimerPausedRemaining = max(remaining, 1)
        setFade(1)
    }

    func resumeSleepTimer() {
        guard let remaining = state.sleepTimerPausedRemaining, remaining > 0 else { return }
        startSleepTimer(remaining: remaining)
    }

    func toggleSleepTimer(duration: TimeInterval) {
        if state.isSleepTimerRunning {
            pauseSleepTimer()
        } else if state.isSleepTimerPaused {
            resumeSleepTimer()
        } else {
            setSleepTimer(duration: duration)
        }
    }

    private func startSleepTimer(remaining: TimeInterval) {
        sleepTimerTask?.cancel()
        sleepTimerTask = nil
        state.sleepTimerPausedRemaining = nil
        state.sleepTimerEnd = Date().addingTimeInterval(remaining)
        sleepTimerTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                guard let self else { return }
                guard let remaining = self.state.remainingSleepTime else {
                    self.sleepTimerTask = nil
                    return
                }
                self.refreshFade()
                if remaining <= 0 {
                    self.recordSleep(.stop)
                    self.pause()
                    self.setFade(1)
                    self.state.sleepTimerDuration = nil
                    self.state.sleepTimerEnd = nil
                    self.sleepTimerTask = nil
                    return
                }
                self.objectWillChange.send()
            }
        }
    }

    private func observeAudioSession() {
        let center = NotificationCenter.default
        center.publisher(for: AVAudioSession.interruptionNotification)
            .sink { [weak self] note in
                guard let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt else { return }
                let options = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if type == AVAudioSession.InterruptionType.began.rawValue {
                        let token = self.playbackRequested && self.previewURL == nil ? self.activeDurationToken : nil
                        self.pause()
                        self.interruptedItem = token
                    } else if type == AVAudioSession.InterruptionType.ended.rawValue {
                        defer { self.interruptedItem = nil }
                        guard let token = self.interruptedItem, token == self.activeDurationToken,
                              AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume) else { return }
                        self.play()
                    }
                }
            }.store(in: &settingsObservers)
        center.publisher(for: AVAudioSession.routeChangeNotification)
            .sink { [weak self] note in
                guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                      let reason = AVAudioSession.RouteChangeReason(rawValue: raw) else { return }
                Task { @MainActor [weak self] in
                    if reason == .oldDeviceUnavailable { self?.pause() }
                    if self?.swapRequested == true { self?.applySwap() }
                }
            }.store(in: &settingsObservers)
    }

    private func configureAudioSession(activate: Bool, reportsErrors: Bool = true) {
        do {
            let session = AVAudioSession.sharedInstance()
            let category: AVAudioSession.Category = settings.backgroundPlaybackEnabled ? .playback : .ambient
            let preferredOptions: AVAudioSession.CategoryOptions = settings.backgroundPlaybackEnabled
                ? [.allowAirPlay, .allowBluetoothA2DP]
                : []
            do {
                try session.setCategory(category, mode: .default, options: preferredOptions)
            } catch {
                try session.setCategory(category, mode: .default, options: [])
            }
            if activate {
                try session.setActive(true)
            }
        } catch {
            if reportsErrors {
                errorMessage = L10n.format("音频会话配置失败：%@", error.localizedDescription)
            }
        }
    }

    private func configurePictureInPicture() {
        pictureInPicture.prepareHandler = { [weak self] in
            self?.configureAudioSession(activate: true)
        }
        pictureInPicture.playHandler = { [weak self] in
            self?.play()
        }
        pictureInPicture.pauseHandler = { [weak self] in
            self?.pause()
        }
        pictureInPicture.skipHandler = { [weak self] seconds in
            self?.skip(seconds)
        }
        pictureInPicture.errorHandler = { [weak self] message in
            self?.errorMessage = message
        }
        pictureInPicture.statusHandler = { [weak self] isActive in
            self?.statusMessage = isActive ? L10n.string("已开启画中画") : nil
        }
    }

    private func addPeriodicObserver(token: UUID) {
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.activeDurationToken == token, self.pendingSeek == nil, self.previewURL == nil else { return }
                let time = self.player.currentTime().seconds
                guard time.isFinite else { return }
                if self.state.currentTime != time { self.state.currentTime = time }
                self.refreshActiveSubtitle()
                self.refreshFade()
                if !self.settings.privateDisplay { self.pictureInPicture.update(with: self.state) }
                if self.state.isPlaying { self.savePlaybackProgress() }
            }
        }
    }

    private func observeTimeControlStatus() {
        timeControlStatusObservation = player.observe(\AVPlayer.timeControlStatus, options: [.initial, .new]) { [weak self] observedPlayer, _ in
            Task { @MainActor [weak self] in
                self?.syncPlaybackState(with: observedPlayer.timeControlStatus)
            }
        }
    }

    private func syncPlaybackState(with status: AVPlayer.TimeControlStatus) {
        if previewURL != nil {
            // A delayed start from the previous transport request must not overlap the sample.
            if status != .paused { player.pause() }
            return
        }
        guard !waitingForMix else { return }
        let phase = PlaybackPhase.resolve(
            hasCurrentItem: player.currentItem != nil,
            intendsToPlay: playbackRequested,
            timeControlStatus: status,
            itemFailed: player.currentItem?.status == .failed
        )
        let isPlaying = phase == .playing || phase == .buffering
        guard state.playbackPhase != phase || state.isPlaying != isPlaying else { return }
        if !isPlaying && state.isPlaying {
            stopSubtitleSpeech()
            savePlaybackProgress(force: true)
        }
        state.playbackPhase = phase
        state.isPlaying = isPlaying
        updateNowPlaying()
    }

    private func playbackDidEnd(token: UUID) {
        guard previewURL == nil, activeDurationToken == token, playbackRequested,
              pendingSeek == nil, !didHandleCurrentItemEnd else { return }
        if state.isSleepTimerRunning && (state.remainingSleepTime ?? 1) <= 0 {
            recordSleep(.stop)
            pause()
            stopSleep()
            return
        }
        if let range = clipRange {
            if range.repeating {
                didHandleCurrentItemEnd = true
                seek(to: range.start, restarting: true)
            } else if !nextClips.isEmpty {
                let next = nextClips.removeFirst()
                playClip(next, following: nextClips)
            } else {
                pause()
                clearClip()
            }
            return
        }
        didHandleCurrentItemEnd = true
        if !settings.noHistory, listenBack == nil, let url = state.sourceURL {
            progressStore.save(position: state.duration, duration: state.duration, for: url, completed: true)
            flushProgress()
        }
        if let boundary = sleepBoundary {
            let queue = state.playbackQueue
            if boundary == .work, let current = queue.currentIndex,
               let next = queue.items.dropFirst(current + 1).first(where: { FileManager.default.fileExists(atPath: $0.path) }) {
                isAdvancing = true
                openMedia(url: next, queue: queue, autoplay: true)
                isAdvancing = false
            } else {
                state.currentTime = state.duration
                recordSleep(.stop)
                pause()
                stopSleep()
            }
            return
        }
        if state.playbackQueue.currentIndex == nil {
            playNextItem()
            return
        }
        switch state.playbackMode {
        case .repeatOne:
            seek(to: 0, restarting: true)
        case .repeatAll, .shuffle:
            playNextItem()
        }
    }

    private func configureRemoteCommands() {
        let commandCenter = MPRemoteCommandCenter.shared()
        settings.$skipBackwardSeconds.sink { value in
            commandCenter.skipBackwardCommand.preferredIntervals = [NSNumber(value: value)]
        }.store(in: &settingsObservers)
        settings.$skipForwardSeconds.sink { value in
            commandCenter.skipForwardCommand.preferredIntervals = [NSNumber(value: value)]
        }.store(in: &settingsObservers)
        settings.$subtitleSpeechEnabled.sink { [weak self] enabled in
            if !enabled { self?.stopSubtitleSpeech() }
        }.store(in: &settingsObservers)
        register(commandCenter.playCommand) { $0.play() }
        register(commandCenter.pauseCommand) { $0.pause() }
        register(commandCenter.skipForwardCommand) { $0.skipForward() }
        register(commandCenter.skipBackwardCommand) { $0.skipBackward() }
        register(commandCenter.previousTrackCommand) { $0.performRemoteAction($0.settings.remotePreviousAction) }
        register(commandCenter.nextTrackCommand) { $0.performRemoteAction($0.settings.remoteNextAction) }
    }

    private func register(_ command: MPRemoteCommand, action: @escaping @MainActor (PlayerViewModel) -> Void) {
        command.isEnabled = true
        let target = command.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in
                if let self {
                    self.recordSleep(.action)
                    action(self)
                }
            }
            return .success
        }
        remoteTargets.append((command, target))
    }

    private func performRemoteAction(_ action: RemoteCommandAction) {
        switch action {
        case .previousTrack:
            playPreviousItem()
        case .nextTrack:
            playNextItem()
        case .skipForward:
            skipForward()
        case .skipBackward:
            skipBackward()
        }
    }

    private func observe(item: AVPlayerItem, durationToken: UUID) {
        endObserver = NotificationCenter.default.publisher(for: AVPlayerItem.didPlayToEndTimeNotification, object: item)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.playbackDidEnd(token: durationToken) }
            }
        itemStatusObservation = item.observe(\AVPlayerItem.status, options: [.initial, .new]) { [weak self] observedItem, _ in
            Task { @MainActor [weak self] in
                self?.handleStatusChange(for: observedItem, durationToken: durationToken)
            }
        }
        itemDurationObservation = item.observe(\AVPlayerItem.duration, options: [.initial, .new]) { [weak self] observedItem, _ in
            let duration = observedItem.duration.seconds
            Task { @MainActor [weak self] in
                self?.acceptDuration(duration, for: observedItem, durationToken: durationToken)
            }
        }
    }

    private func clearItemObservers() {
        swapTask?.cancel()
        swapTask = nil
        waitingForMix = false
        swapActive = false
        swapStatus = nil
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        endObserver = nil
        pendingSeek = nil
        itemStatusObservation?.invalidate()
        itemStatusObservation = nil
        itemDurationObservation?.invalidate()
        itemDurationObservation = nil
        activeDurationToken = nil
    }

    private func handleStatusChange(for item: AVPlayerItem, durationToken: UUID) {
        guard player.currentItem === item else { return }
        switch item.status {
        case .readyToPlay:
            acceptDuration(item.duration.seconds, for: item, durationToken: durationToken)
        case .failed:
            playbackRequested = false
            state.isPlaying = false
            state.playbackPhase = .failed
            stopSubtitleSpeech()
            updateNowPlaying()
            if let error = item.error {
                errorMessage = L10n.format("无法播放媒体：%@", error.localizedDescription)
            }
        case .unknown:
            break
        @unknown default:
            break
        }
    }

    private func acceptDuration(_ candidate: TimeInterval, for item: AVPlayerItem, durationToken: UUID) {
        guard player.currentItem === item,
              activeDurationToken == durationToken,
              durationTracker.accept(candidate, for: durationToken) else { return }
        state.duration = durationTracker.duration
        if let pending = pendingRestoreURL {
            pendingRestoreURL = nil
            if let position = initialPosition {
                initialPosition = nil
                let launch = initialPlayback
                initialPlayback = false
                seek(to: min(position, max(0, state.duration - 0.01)), restarting: launch)
                if launch { playbackRequested = true }
            } else {
                restoreProgress(for: pending)
            }
        }
        updateNowPlaying()
    }

    private func refreshActiveSubtitle() {
        guard state.subtitlesEnabled else {
            if state.activeSubtitle != nil { state.activeSubtitle = nil }
            if lastSpokenSubtitleID != nil { stopSubtitleSpeech() }
            return
        }
        let subtitleTime = state.currentTime + state.subtitleOffset
        let active = subtitleCursor.cue(at: subtitleTime, in: subtitles)
        if state.activeSubtitle?.id != active?.id { state.activeSubtitle = active }
        speakActiveSubtitleIfNeeded()
    }

    private func speakActiveSubtitleIfNeeded() {
        guard !settings.privateDisplay, settings.subtitleSpeechEnabled, state.playbackPhase == .playing, let cue = state.activeSubtitle else {
            if state.activeSubtitle == nil {
                lastSpokenSubtitleID = nil
            }
            return
        }
        guard cue.id != lastSpokenSubtitleID else { return }
        lastSpokenSubtitleID = cue.id
        speechSynthesizer.stopSpeaking(at: .immediate)
        let utterance = AVSpeechUtterance(string: cue.text)
        utterance.voice = bestSubtitleSpeechVoice(for: settings.subtitleSpeechLanguage)
        let speechRate = AVSpeechUtteranceDefaultSpeechRate * Float(settings.subtitleSpeechRate)
        utterance.rate = min(max(speechRate, AVSpeechUtteranceMinimumSpeechRate), AVSpeechUtteranceMaximumSpeechRate)
        utterance.volume = Float(settings.subtitleSpeechVolume)
        speechSynthesizer.speak(utterance)
    }

    private func bestSubtitleSpeechVoice(for language: SubtitleSpeechLanguage) -> AVSpeechSynthesisVoice? {
        let matchingVoices = AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language == language.voiceLanguageCode }
            .sorted { lhs, rhs in
                let lhsIsFemale = lhs.gender == .female
                let rhsIsFemale = rhs.gender == .female
                if lhsIsFemale != rhsIsFemale {
                    return lhsIsFemale
                }
                if lhs.quality.rawValue != rhs.quality.rawValue {
                    return lhs.quality.rawValue > rhs.quality.rawValue
                }
                return lhs.identifier < rhs.identifier
            }
        return matchingVoices.first ?? AVSpeechSynthesisVoice(language: language.voiceLanguageCode)
    }

    private func stopSubtitleSpeech() {
        lastSpokenSubtitleID = nil
        speechSynthesizer.stopSpeaking(at: .immediate)
    }

    private func restoreProgress(for url: URL) {
        guard let record = progressStore.record(for: url), !record.completed else { return }
        guard record.position > 0, record.position < state.duration else { return }
        seek(to: record.position, automatic: true)
    }

    func savePlaybackProgress(force: Bool = false, afterSeek: Bool = false) {
        guard previewURL == nil, !settings.noHistory, clipRange == nil, listenBack == nil, let url = state.sourceURL, state.hasKnownDuration, !didHandleCurrentItemEnd,
              pendingRestoreURL == nil, player.currentItem?.status != .failed else { return }
        let now = Date()
        guard force || afterSeek || now.timeIntervalSince(lastProgressSaveDate) >= 2 else { return }
        lastProgressSaveDate = now
        // A pause or source change may arrive before the pending seek callback.
        let position = pendingSeek == nil ? player.currentTime().seconds : state.currentTime
        progressStore.save(position: position, duration: state.duration, for: url)
        if force { flushProgress() }
    }

    private func flushProgress() {
        do { try progressStore.persistNow() }
        catch { errorMessage = L10n.format("无法保存播放进度：%@", error.localizedDescription) }
    }

    private var documentsDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    private func retainMediaSecurityScopeIfNeeded(for url: URL) {
        guard !url.standardizedFileURL.path.hasPrefix(documentsDirectory.standardizedFileURL.path + "/") else { return }
        if url.startAccessingSecurityScopedResource() {
            activeMediaSecurityURL = url
        }
    }

    private func releaseActiveMediaSecurityScope() {
        activeMediaSecurityURL?.stopAccessingSecurityScopedResource()
        activeMediaSecurityURL = nil
    }

    func refreshWorkArtwork() {
        guard let file = state.sourceURL, !state.isVideo else { return }
        let work = library?.workTrack(for: file)?.0
        activeWork = work
        if work?.cover.map(VideoMetadataStore.cacheKey) != workArtworkKey { prepareArtwork(for: file) }
    }

    private func prepareArtwork(for url: URL) {
        artworkLoadTask?.cancel()
        activeArtworkURL = url
        activeWork = library?.workTrack(for: url)?.0
        let cover = activeWork?.cover
        workArtworkKey = cover.map(VideoMetadataStore.cacheKey)
        artwork = nil

        guard !MediaLibrary.isVideo(url) else {
            updateNowPlaying()
            return
        }

        let cacheKey = (workArtworkKey ?? VideoMetadataStore.cacheKey(url)) as NSString
        if let cached = artworkCache.object(forKey: cacheKey) {
            artwork = cached
            updateNowPlaying()
            return
        }

        artworkLoadTask = Task { [weak self] in
            var image: UIImage?
            if let cover {
                let thumbnail = await Task.detached(priority: .utility) {
                    MediaLibrary.artwork(cover, pixels: 1000)
                }.value
                guard !Task.isCancelled else { return }
                image = thumbnail.map(UIImage.init(cgImage:))
            }
            if image == nil { image = await Self.embeddedArtworkData(for: url).flatMap(UIImage.init(data:)) }
            guard !Task.isCancelled, let self, activeArtworkURL == url else { return }
            artwork = image
            if let image {
                artworkCache.setObject(image, forKey: cacheKey)
            }
            updateNowPlaying()
        }
    }

    nonisolated private static func embeddedArtworkData(for url: URL) async -> Data? {
        let asset = AVURLAsset(url: url)
        guard let metadata = try? await asset.load(.commonMetadata) else { return nil }
        let artworkItems = AVMetadataItem.metadataItems(
            from: metadata,
            filteredByIdentifier: .commonIdentifierArtwork
        )

        for item in artworkItems {
            if let data = try? await item.load(.dataValue), !data.isEmpty {
                return data
            }
        }
        return nil
    }

    // MediaPlayer requests JPEGs on its own queue. Capturing the main actor
    // in this callback traps under Swift 6 when a cover is actually present.
    nonisolated static func makeSystemArtwork(_ image: UIImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { @Sendable _ in image }
    }

    private func updateNowPlaying(hidden: Bool? = nil) {
        let hide = hidden ?? settings.privateDisplay
        if !hide && (pictureInPicture.isActive || pictureInPicture.isStarting) {
            pictureInPicture.update(with: state)
        }
        guard state.sourceURL != nil else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: hide ? "Whisper" : state.title,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: state.currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: state.isPlaying ? state.playbackRate : 0
        ]
        if state.duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = state.duration
        }
        if !hide, let systemArtwork { info[MPMediaItemPropertyArtwork] = systemArtwork }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
}

extension PlayerViewModel {
    private func persistCaptions() {
        guard !settings.noHistory, let file = state.sourceURL, let sub = state.subtitleURL else { return }
        captionOptions.offset = state.subtitleOffset
        library?.editNotes { notes in
            if notes.captions == nil { notes.captions = [:] }
            notes.captions?[file.path, default: [:]][sub.path] = captionOptions
        }
    }

    func setSecondary(_ url: URL?, save: Bool = true) {
        if let url {
            guard url != state.subtitleURL, let rows = try? SubtitleParser.parse(url: url) else {
                if save { errorMessage = L10n.string("请另选有时间码的字幕") }
                return
            }
            secondaryCues = rows
        } else { secondaryCues = [] }
        if captionOptions.second != url?.path { captionOptions.secondOffset = 0 }
        captionOptions.second = url?.path
        adjustSecondary(0, save: save)
    }

    func adjustSecondary(_ delay: Double, save: Bool = true) {
        captionOptions.secondOffset += delay
        subtitles = SpokenTimeline.combine(primaryCues, secondaryCues, offset: captionOptions.secondOffset)
        if save { persistCaptions() }
        refreshActiveSubtitle()
    }

    private func rememberListening() {
        guard listenBack == nil, let file = state.sourceURL else { return }
        savePlaybackProgress(force: true)
        listenBack = ListeningPoint(file: file, position: state.currentTime, queue: state.playbackQueue,
                                    playing: state.isPlaying, subtitle: state.subtitleURL)
    }

    func goBackToListening() {
        guard let point = listenBack else { return }
        guard FileManager.default.fileExists(atPath: point.file.path) else {
            listenBack = nil
            errorMessage = L10n.string("文件已失效，请重新选择。")
            return
        }
        clearClip()
        if state.sourceURL == point.file {
            listenBack = nil
            state.playbackQueue = point.queue
            if !point.playing { pause() }
            seek(to: point.position)
            if point.playing { play() }
        } else {
            openMedia(url: point.file, queue: point.queue, autoplay: point.playing, start: point.position)
        }
        if let original = point.subtitle, original != state.subtitleURL, FileManager.default.fileExists(atPath: original.path) {
            library?.importSubtitle(from: original, player: self, remember: false)
        }
    }

    func continueListeningHere() {
        listenBack = nil
        clearClip()
        savePlaybackProgress(force: true)
    }

    func jumpLine(forward: Bool) {
        var now = state.currentTime + state.subtitleOffset
        if !forward, let active = state.activeSubtitle, active.contains(now) { now = active.start }
        // A quick second tap in the pre-roll should move past the line just selected.
        if let target = lastLineTarget, now >= target - 0.35, now < target + 0.08 { now = target }
        if let line = SpokenTimeline.destination(subtitles, now: now, forward: forward) {
            listen(line)
        }
    }

    func listen(_ cue: SubtitleCue, through end: SubtitleCue? = nil, repeating: Bool = false) {
        guard state.hasKnownDuration else { return }
        rememberListening()
        clearClip()
        let start = max(0, cue.start - state.subtitleOffset - 0.3)
        if repeating { setRange(start, min(state.duration, (end ?? cue).end - state.subtitleOffset), loop: true) }
        seek(to: start)
        lastLineTarget = cue.start
        play()
    }

    func listenToHit(_ hit: TranscriptHit, media: URL, queue: PlaybackQueue) {
        rememberListening()
        let offset = library?.notes.captions?[media.path]?[hit.file.path]?.offset ?? 0
        openMedia(url: media, queue: queue, autoplay: true, start: max(0,hit.cue.start - offset - 0.3), keepReturn: true)
        library?.importSubtitle(from: hit.file, player: self, remember: false)
    }

    private func setRange(_ start: Double, _ end: Double, loop: Bool) {
        guard end.isFinite, start >= 0, end > start else { return }
        clipRange = ClipRange(start: start, end: end, repeating: loop)
        player.currentItem?.forwardPlaybackEndTime = CMTime(seconds: end, preferredTimescale: 600)
    }

    func clearClip() {
        nextClips = []
        clipRange = nil
        player.currentItem?.forwardPlaybackEndTime = .invalid
    }

    func playClip(_ clip: AudioClip, following: [AudioClip] = []) {
        guard let url = library?.notes.url(clip.media) else {
            errorMessage = L10n.string("文件已失效，请重新选择。")
            pause()
            return
        }
        rememberListening()
        nextClips = following
        if url == state.sourceURL && state.hasKnownDuration {
            setRange(clip.start, min(clip.end, state.duration), loop: false)
            seek(to: clip.start)
            play()
        } else {
            openMedia(url: url, queue: PlaybackQueue(items: [url], currentURL: url),
                      autoplay: true, start: clip.start, keepReturn: true)
            setRange(clip.start, clip.end, loop: false)
        }
    }
}

extension PlayerViewModel {
    func stopSleep() { setSleepTimer(duration: nil) }

    func stopAt(_ boundary: SleepBoundary) {
        guard let file = state.sourceURL else { return }
        stopSleep()
        clearClip()
        sleepBoundary = boundary
        sleepIsPrivate = settings.noHistory
        if boundary == .work, let (work, edition) = library?.workTrack(for: file) {
            state.playbackQueue = PlaybackQueue(source: .work(work.id), items: edition?.tracks ?? [file], currentURL: file)
        }
        recordSleep(.start)
    }

    func extendSleep() {
        let value = (state.remainingSleepTime ?? ((state.remainingPlaybackTime ?? 0) / Double(state.playbackRate))) + 300
        sleepBoundary = nil
        state.sleepTimerDuration = value
        setFade(1)
        startSleepTimer(remaining: value)
        recordSleep(.action)
    }

    private func setFade(_ value: Float) {
        guard value != fade else { return }
        fade = value
        player.volume = state.volume * fade
        sample.volume = state.volume * fade
    }

    private func refreshFade() {
        guard settings.fadeSeconds > 0 else { setFade(1); return }
        let remaining: Double
        if state.isSleepTimerRunning, let value = state.remainingSleepTime {
            remaining = value
        } else if let boundary = sleepBoundary, let value = state.remainingPlaybackTime,
                  boundary == .track || state.playbackQueue.currentIndex == state.playbackQueue.items.indices.last {
            remaining = value / Double(state.playbackRate)
        } else { setFade(1); return }
        setFade(Float(max(0, min(1, remaining / settings.fadeSeconds))))
    }

    private func recordSleep(_ kind: SleepPosition.Kind) {
        guard !settings.noHistory, !sleepIsPrivate, let file = state.sourceURL, let library,
              kind == .start || sleepBoundary != nil || state.remainingSleepTime != nil else { return }
        let pair = library.workTrack(for: file)
        library.editNotes { notes in
            var rows = kind == .start ? [] : (notes.sleep ?? [])
            let ref = notes.reference(to: file)
            rows.removeAll { $0.kind == kind || ($0.media == ref && abs($0.position - state.currentTime) < 0.5) }
            rows.append(.init(kind: kind, media: ref, position: state.currentTime, date: Date(),
                              title: [pair?.0.info.title, state.title].compactMap { $0 }.joined(separator: " · "),
                              edition: pair?.1?.id))
            notes.sleep = rows
        }
    }

    func resumeSleepPosition(_ point: SleepPosition) {
        guard let url = library?.notes.url(point.media) else {
            errorMessage = L10n.string("文件已失效，请重新选择。")
            return
        }
        let work = library?.workTrack(for: url)
        let queue = PlaybackQueue(source: work.map { .work($0.0.id) } ?? .none,
                                  items: work?.1?.tracks ?? [url], currentURL: url)
        openMedia(url: url, queue: queue, autoplay: true, start: point.position)
    }
}

extension PlayerViewModel {
    @discardableResult
    func beginPreview(_ url: URL, timed: Bool = false) -> UUID? {
        guard !MediaLibrary.isVideo(url), FileManager.default.fileExists(atPath: url.path),
              !pictureInPicture.isActive, !pictureInPicture.isStarting else { return nil }
        stopPreview(resume: false)
        let id = UUID()
        previewID = id
        previewURL = url
        previewResume = playbackRequested ? activeDurationToken : nil
        wasMuted = player.isMuted
        player.isMuted = true
        player.pause()
        stopSubtitleSpeech()
        configureAudioSession(activate: true)
        let item = AVPlayerItem(url: url)
        sample.replaceCurrentItem(with: item)
        sample.volume = state.volume * fade
        sampleTask = Task { [weak self] in
            for _ in 0..<25 {
                guard !Task.isCancelled, let self, self.previewID == id else { return }
                if self.player.rate == 0, self.player.timeControlStatus == .paused { break }
                self.player.pause()
                try? await Task.sleep(for: .milliseconds(10))
            }
            guard self?.player.rate == 0, self?.player.timeControlStatus == .paused else {
                self?.endPreview(id)
                return
            }
            if self?.swapRequested == true, StereoExchange.usableRoute {
                let mix = await StereoExchange.mix(for: item.asset)
                guard !Task.isCancelled, self?.previewID == id else { return }
                item.audioMix = mix
            }
            guard !Task.isCancelled, self?.previewID == id else { return }
            self?.sample.playImmediately(atRate: 1)
            var ticks = 0
            while !Task.isCancelled, self?.previewID == id {
                try? await Task.sleep(for: .milliseconds(80))
                guard !Task.isCancelled else { return }
                ticks += 1
                let elapsed = item.currentTime().seconds
                let duration = item.duration.seconds
                if item.status == .failed || (timed && elapsed >= 5) ||
                   (duration.isFinite && elapsed >= duration - 0.01) || (ticks > 60 && !(elapsed > 0)) {
                    self?.endPreview(id)
                    return
                }
            }
        }
        return id
    }

    func endPreview(_ id: UUID) {
        if previewID == id { stopPreview(resume: true) }
    }

    func stopPreview(resume: Bool) {
        guard previewID != nil else { return }
        let timerDue = state.isSleepTimerRunning && (state.remainingSleepTime ?? 1) <= 0
        let shouldResume = resume && !timerDue && previewResume != nil && previewResume == activeDurationToken && playbackRequested
        sampleTask?.cancel()
        sampleTask = nil
        previewID = nil
        previewResume = nil
        sample.pause()
        sample.replaceCurrentItem(with: nil)
        if player.rate != 0 { player.pause() }
        player.isMuted = wasMuted
        previewURL = nil
        if shouldResume { play() }
        else if resume && timerDue { pause() }
    }

    func setSwap(_ enabled: Bool) {
        swapRequested = enabled
        applySwap()
    }

    private func applySwap() {
        swapTask?.cancel()
        swapTask = nil
        defer { resumeAfterMixIfNeeded() }
        swapActive = false
        swapStatus = nil
        guard let item = player.currentItem else { return }
        item.audioMix = nil
        guard swapRequested else { return }
        guard !state.isVideo, state.sourceURL?.isFileURL == true, StereoExchange.usableRoute else {
            swapStatus = L10n.string("此输出或视频不支持互换，保持原声")
            return
        }
        swapTask = Task { [weak self] in
            let mix = await StereoExchange.mix(for: item.asset)
            guard !Task.isCancelled, let self, self.player.currentItem === item, self.swapRequested else { return }
            self.swapTask = nil
            item.audioMix = mix
            self.swapActive = mix != nil
            self.swapStatus = mix == nil ? L10n.string("仅支持本地双声道音频，保持原声") : nil
            self.resumeAfterMixIfNeeded()
        }
    }

    private func resumeAfterMixIfNeeded() {
        guard waitingForMix, swapTask == nil else { return }
        waitingForMix = false
        if playbackRequested && previewURL == nil { player.playImmediately(atRate: state.playbackRate) }
    }
}
