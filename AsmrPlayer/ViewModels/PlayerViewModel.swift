import AVFoundation
import Combine
import Foundation
import MediaPlayer
import OSLog
import SwiftUI
import UIKit

@MainActor
final class PlayerViewModel: ObservableObject {
    @Published private(set) var state = PlayerState()
    weak var library: LibraryViewModel?
    private(set) var primaryCues: [SubtitleCue] = []
    private(set) var secondaryCues: [SubtitleCue] = []
    private(set) var primaryRows: [SubtitleCue] = []
    private(set) var secondaryRows: [SubtitleCue] = []
    @Published private(set) var subtitles: [SubtitleCue] = []
    private var secondaryCursor = SubtitleCursor()
    @Published private(set) var activePrimary: [SubtitleCue] = []
    @Published private(set) var activeSecondary: [SubtitleCue] = []
    @Published private(set) var hiddenCaption: URL?
    private var sessionFileLeads: [URL: Bool] = [:]
    var secondaryURL: URL? { captionOptions.second.map(URL.init(fileURLWithPath:)) }
    var currentLine: SubtitleCue? { activePrimary.first ?? activeSecondary.first }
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
    var sleepBoundary: SleepBoundary? { state.sleepTimer.boundary }
    private var fade: Float = 1
    private var sleepIsPrivate = false
    private var sleepTimerTask: Task<Void, Never>?
    private var activeMediaSecurityURL: URL?
    private let progressStore: PlaybackProgressStore
    private var settingsObservers = Set<AnyCancellable>()
    private var endObserver: AnyCancellable?
    private var rateObserver: AnyCancellable?
    private var retriedBackgroundPause = false
    private var pendingSeek: UUID?
    private var remoteTargets: [(MPRemoteCommand, Any)] = []
    private var durationTracker = PlaybackDurationTracker()
    private(set) var activeDurationToken: UUID?
    private var pendingRestoreURL: URL?
    private var lastProgressSaveDate = Date.distantPast
    private var didHandleCurrentItemEnd = false
    private var playbackRequested = false
    private var interruptedItem: UUID?
    private let audioLog = Logger(subsystem: "Whisper", category: "Playback")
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
        progressStore.$warning.compactMap { $0 }.sink { [weak self] message in
            self?.errorMessage = message
        }.store(in: &settingsObservers)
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
            } else {
                self.state.subtitlesEnabled = self.settings.subtitlesEnabled
                self.listenBack = nil
                self.refreshActiveSubtitle()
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

    func openMedia(url: URL, queue: PlaybackQueue? = nil, autoplay: Bool = false, expandVideo: Bool = false,
                   start: Double? = nil, keepReturn: Bool = false, followingSleepPlan: Bool = false,
                   userInitiated: Bool = false) {
        stopPreview(resume: false)
        errorMessage = nil
        savePlaybackProgress(force: true)
        stopSubtitleSpeech()
        if !keepReturn { listenBack = nil; nextClips = [] }
        initialPosition = start
        initialPlayback = start != nil && autoplay
        clipRange = nil
        lastLineTarget = nil
        clearCaptions()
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
        if !followingSleepPlan || state.playbackQueue.items.contains(where: { $0.standardizedFileURL == assetURL.standardizedFileURL }) {
            state.playbackQueue.select(assetURL)
        }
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
        if !followingSleepPlan && sleepBoundary != nil { stopSleep() }
        if userInitiated { recordSleep(.action) }
        if swapRequested && autoplay { configureAudioSession(activate: true) }
        applySwap()
        if autoplay && start == nil {
            play()
        }
    }

    @discardableResult
    func openSubtitle(url: URL, reportsErrors: Bool = true) -> Bool {
        do {
            let cues = try SubtitleParser.parse(url: url, encoding: library?.captionPreferences.encoding(for: url).stringEncoding)
            installSubtitles(cues, from: url, automatic: false)
            return true
        } catch {
            if reportsErrors {
                errorMessage = L10n.format("无法读取字幕：%@", error.localizedDescription)
            }
            return false
        }
    }

    func clearCaptions() {
        stopSubtitleSpeech()
        sessionFileLeads.removeAll()
        primaryCues = []
        secondaryCues = []
        hiddenCaption = nil
        captionOptions = CaptionPreference()
        statusMessage = nil
        state.subtitleURL = nil
        state.subtitleOffset = 0
        rebuildCaptions()
    }

    func installSubtitles(_ cues: [SubtitleCue], from url: URL, automatic: Bool) {
        installPair(url, cues, nil, [], automatic: automatic)
    }

    func installPair(_ first: URL, _ cues: [SubtitleCue], _ second: URL?, _ other: [SubtitleCue], automatic: Bool,
                     firstOffset: Double? = nil) {
        if !automatic { library?.cancelCaptionLoad() }
        if automatic { sessionFileLeads.removeAll() }
        stopSubtitleSpeech()
        hiddenCaption = nil
        primaryCues = cues
        secondaryCues = other
        let prefs = library?.captionPreferences
        let media = state.sourceURL
        let url = first
        let offset = firstOffset ?? media.flatMap { prefs?.offset($0, first) } ?? 0
        var secondOffset = 0.0
        if let media, let second {
            secondOffset = firstOffset != nil && second == secondaryURL ? captionOptions.secondOffset :
                prefs?.offset(media, second, primary: first) ?? 0
        }
        captionOptions = CaptionPreference(offset: offset, second: second?.path, secondOffset: secondOffset)
        state.subtitleOffset = offset
        state.subtitleURL = first
        rebuildCaptions()
        let key = automatic ? "自动匹配字幕：%@" : "已加载字幕：%@"
        statusMessage = L10n.format(key, url.lastPathComponent)
    }

    func ignoresFileLead(_ file: URL?) -> Bool {
        guard let file, let media = state.sourceURL else { return false }
        if let enabled = sessionFileLeads[file] { return !enabled }
        return library?.captionPreferences.ignoresLead(media, file) == true
    }

    func useSessionFileLead(_ file: URL, enabled: Bool) {
        sessionFileLeads[file] = enabled
        rebuildCaptions()
    }

    func updateCaptionText(_ rows: [SubtitleCue], for file: URL) {
        if file == state.subtitleURL {
            stopSubtitleSpeech()
            primaryCues = rows
        } else if file == secondaryURL {
            secondaryCues = rows
        } else { return }
        if listenBack?.captions.first == file { listenBack?.captions.primary = rows }
        if listenBack?.captions.second == file { listenBack?.captions.secondary = rows }
        rebuildCaptions()
    }

    func rebuildCaptions() {
        let duration = state.hasKnownDuration ? state.duration : .infinity
        primaryRows = hiddenCaption != nil && hiddenCaption == state.subtitleURL ? [] :
            SpokenTimeline.aligned(primaryCues, lead: state.subtitleOffset,
                                   ignoreFileLead: ignoresFileLead(state.subtitleURL), duration: duration)
        secondaryRows = hiddenCaption != nil && hiddenCaption == secondaryURL ? [] :
            SpokenTimeline.aligned(secondaryCues, lead: captionOptions.secondOffset, secondary: true,
                                   ignoreFileLead: ignoresFileLead(secondaryURL), duration: duration)
        subtitleCursor = SubtitleCursor(primaryRows)
        secondaryCursor = SubtitleCursor(secondaryRows)
        subtitles = SpokenTimeline.together(primaryRows, secondaryRows)
        lastLineTarget = nil
        refreshActiveSubtitle()
    }

    func toggleCaptionVisibility(_ url: URL) {
        hiddenCaption = hiddenCaption == url ? nil : url
        if hiddenCaption == state.subtitleURL { stopSubtitleSpeech() }
        rebuildCaptions()
    }

    func swapCaptions(save: Bool = true) {
        guard let old = state.subtitleURL, let other = secondaryURL else { return }
        stopSubtitleSpeech()
        swap(&primaryCues, &secondaryCues)
        state.subtitleURL = other
        captionOptions.second = old.path
        let first = state.subtitleOffset
        state.subtitleOffset = captionOptions.secondOffset
        captionOptions.secondOffset = first
        rebuildCaptions()
        if save { persistCaptions(pin: true) }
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
        if finishExpiredCountdown() { return }
        if (didHandleCurrentItemEnd || (state.hasKnownDuration && state.currentTime >= state.duration)) && pendingSeek == nil {
            playbackRequested = true
            seek(to: 0, restarting: true)
            return
        }
        guard configureAudioSession(activate: true) else { pause(); return }
        playbackRequested = true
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
        refreshActiveSubtitle()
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

    private func navigate(forward: Bool, automatic: Bool = false) {
        var queue = state.playbackQueue
        while let url = forward ? queue.nextURL(mode: state.playbackMode) : queue.previousURL(mode: state.playbackMode) {
            if FileManager.default.fileExists(atPath: url.path) {
                openMedia(url: url, queue: queue, autoplay: true, userInitiated: !automatic)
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
        if case .workEnd(let tracks) = state.sleepTimer {
            state.sleepTimer = .workEnd(tracks.compactMap(change.mappedURL))
        }
        if let subtitle = state.subtitleURL, change.includes(subtitle.path) {
            if let target = change.mappedURL(subtitle) { state.subtitleURL = target }
            else { clearCaptions(); statusMessage = nil }
        }
        if let second = secondaryURL, change.includes(second.path) {
            if let target = change.mappedURL(second) { captionOptions.second = target.path }
            else { setSecondary(nil, save: false) }
        }
        hiddenCaption = hiddenCaption.flatMap(change.mappedURL)
        guard let old = state.sourceURL, change.includes(old.standardizedFileURL.path) else { return }
        let resume = state.isPlaying
        // The old record was flushed before the file operation. Never save to it again.
        state.sourceURL = nil
        if let url = change.mappedURL(old) {
            openMedia(url: url, queue: queue, autoplay: resume, followingSleepPlan: sleepBoundary != nil)
        } else {
            if sleepBoundary != nil { stopSleep() }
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
            clearCaptions()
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
        if !settings.noHistory { settings.subtitlesEnabled = state.subtitlesEnabled }
        refreshActiveSubtitle()
    }

    func setSubtitlesEnabled(_ isEnabled: Bool) {
        state.subtitlesEnabled = isEnabled
        if !settings.noHistory { settings.subtitlesEnabled = isEnabled }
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
        rebuildCaptions()
    }

    func resetSubtitleOffset() {
        nudgeSubtitle(-state.subtitleOffset)
    }

    func setSleepTimer(duration: TimeInterval?) {
        stopSleep()
        guard let duration, duration.isFinite, duration > 0 else { return }
        sleepIsPrivate = settings.noHistory || state.sourceURL == nil
        state.sleepTimer = .countdown(until: Date().addingTimeInterval(duration), duration: duration)
        recordSleep(.start)
        runSleepCountdown()
    }

    func pauseSleepTimer() {
        guard case .countdown(_, let duration) = state.sleepTimer, let remaining = state.remainingSleepTime else { return }
        guard remaining > 0 else { finishSleep(); return }
        sleepTimerTask?.cancel()
        sleepTimerTask = nil
        state.sleepTimer = .paused(remaining: remaining, duration: duration)
        setFade(1)
        recordSleep(.action)
    }

    func resumeSleepTimer() {
        guard case .paused(let remaining, let duration) = state.sleepTimer, remaining > 0 else { return }
        state.sleepTimer = .countdown(until: Date().addingTimeInterval(remaining), duration: duration)
        recordSleep(.action)
        runSleepCountdown()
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

    private func runSleepCountdown() {
        sleepTimerTask?.cancel()
        refreshFade()
        sleepTimerTask = Task { @MainActor [weak self] in
            while !Task.isCancelled, let delay = self?.state.remainingSleepTime {
                // Wake at the deadline even if it falls between whole-second display updates.
                try? await Task.sleep(for: .seconds(min(1, delay)))
                guard !Task.isCancelled else { return }
                guard let self else { return }
                guard self.state.isSleepTimerRunning, let remaining = self.state.remainingSleepTime else { return }
                self.refreshFade()
                if remaining <= 0 {
                    self.finishSleep()
                    return
                }
                self.objectWillChange.send()
            }
        }
    }

    private func observeAudioSession() {
        let center = NotificationCenter.default
        observeInterruptions(center)
        center.publisher(for: AVAudioSession.routeChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] note in
                guard let self, self.activeDurationToken != nil || self.previewURL != nil,
                      let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                      let reason = AVAudioSession.RouteChangeReason(rawValue: raw) else { return }
                let previous = note.userInfo?[AVAudioSessionRouteChangePreviousRouteKey] as? AVAudioSessionRouteDescription
                let oldOutputs = previous?.outputs.map(\.uid) ?? []
                let outputs = AVAudioSession.sharedInstance().currentRoute.outputs.map(\.uid)
                // An input-only change doesn't mean headphones were removed. If the
                // old route isn't available, err on the side of keeping audio private.
                if !oldOutputs.isEmpty, Set(oldOutputs) == Set(outputs), reason != .routeConfigurationChange { return }
                if reason == .oldDeviceUnavailable {
                    self.audioLog.info("Output disconnected. Pausing playback.")
                    self.pause()
                }
                if self.swapRequested { self.applySwap() }
            }.store(in: &settingsObservers)
    }

    private func observeInterruptions(_ center: NotificationCenter) {
        #if compiler(>=6.4)
        if #available(iOS 27, *) {
            center.publisher(for: AVAudioSession.didBecomeInactiveNotification)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] note in
                    guard let context = note.userInfo?[AVAudioSession.deactivationContextKey] as? AVAudioSession.DeactivationContext,
                          context.source == .system else { return }
                    self?.beginInterruption(reason: context.interruptionContext?.reason)
                }.store(in: &settingsObservers)
            center.publisher(for: AVAudioSession.resumptionRecommendationNotification)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] note in
                    guard let context = note.userInfo?[AVAudioSession.resumptionContextKey] as? AVAudioSession.ResumptionContext else { return }
                    self?.endInterruption(shouldResume: context.recommendation == .shouldResume)
                }.store(in: &settingsObservers)
            return
        }
        #endif
        center.publisher(for: AVAudioSession.interruptionNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] note in
                guard let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt else { return }
                if type == AVAudioSession.InterruptionType.began.rawValue {
                    let reason = note.userInfo?[AVAudioSessionInterruptionReasonKey] as? UInt
                    self?.beginInterruption(reason: reason.flatMap(AVAudioSession.InterruptionReason.init(rawValue:)))
                } else if type == AVAudioSession.InterruptionType.ended.rawValue {
                    let options = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                    self?.endInterruption(shouldResume: AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume))
                }
            }.store(in: &settingsObservers)
    }

    private func beginInterruption(reason: AVAudioSession.InterruptionReason?) {
        guard playbackRequested || initialPlayback || previewURL != nil || interruptedItem != nil else { return }
        audioLog.info("Audio interruption began, reason \(reason?.rawValue ?? 0).")
        if reason == .routeDisconnected {
            pause()
            return
        }
        // Multiple begin notifications may precede one end. Only the first
        // can tell us whether playback was requested before the interruption.
        guard interruptedItem == nil else { return }
        let token = previewURL == nil ? activeDurationToken : nil
        pause()
        interruptedItem = token
    }

    private func endInterruption(shouldResume: Bool) {
        guard let token = interruptedItem else { return }
        interruptedItem = nil
        audioLog.info("Audio interruption ended, system recommends resume: \(shouldResume).")
        guard shouldResume, token == activeDurationToken, previewURL == nil,
              player.currentItem?.status != .failed,
              settings.backgroundPlaybackEnabled || UIApplication.shared.applicationState != .background else { return }
        play()
    }

    private func handlePlayerPause(_ reason: AVPlayer.RateDidChangeReason, token: UUID) {
        guard activeDurationToken == token, playbackRequested, player.rate == 0,
              previewURL == nil, !waitingForMix, !didHandleCurrentItemEnd else { return }
        switch reason {
        case .audioSessionInterrupted:
            // AVPlayer can pause before the session's begin notification reaches us.
            // Only a positive resumption recommendation may restart this item.
            beginInterruption(reason: nil)
        case .appBackgrounded:
            guard settings.backgroundPlaybackEnabled, !retriedBackgroundPause,
                  interruptedItem == nil, pendingSeek == nil,
                  player.currentItem?.status == .readyToPlay,
                  !AVAudioSession.sharedInstance().secondaryAudioShouldBeSilencedHint else { return }
            retriedBackgroundPause = true
            audioLog.info("Player paused on background transition. Retrying once.")
            play()
        default:
            break
        }
    }

    @discardableResult
    private func configureAudioSession(activate: Bool, reportsErrors: Bool = true) -> Bool {
        player.audiovisualBackgroundPlaybackPolicy = settings.backgroundPlaybackEnabled ? .continuesIfPossible : .pauses
        do {
            let session = AVAudioSession.sharedInstance()
            let category: AVAudioSession.Category = settings.backgroundPlaybackEnabled ? .playback : .ambient
            // Playback-only sessions already support AirPlay and A2DP.
            if session.category != category || session.mode != .default {
                try session.setCategory(category, mode: .default)
            }
            if activate {
                try session.setActive(true)
            }
            return true
        } catch {
            audioLog.error("Audio session configuration failed, code \((error as NSError).code).")
            if reportsErrors {
                errorMessage = L10n.format("音频会话配置失败：%@", error.localizedDescription)
            }
            return false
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
        if finishExpiredCountdown() { return }
        if let range = clipRange {
            if range.repeating {
                didHandleCurrentItemEnd = true
                seek(to: range.start, restarting: true)
            } else if !nextClips.isEmpty {
                let next = nextClips.removeFirst()
                playClip(next, following: nextClips, automatic: true)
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
        if sleepBoundary != nil {
            if let next = nextSleepTrack {
                openMedia(url: next, autoplay: true, followingSleepPlan: true)
            } else {
                state.currentTime = state.duration
                finishSleep()
            }
            return
        }
        if state.playbackQueue.currentIndex == nil {
            navigate(forward: true, automatic: true)
            return
        }
        switch state.playbackMode {
        case .repeatOne:
            seek(to: 0, restarting: true)
        case .repeatAll, .shuffle:
            navigate(forward: true, automatic: true)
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
        register(commandCenter.playCommand) { $0.recordSleep(.action); $0.play() }
        register(commandCenter.pauseCommand) { $0.pause(); $0.recordSleep(.action) }
        register(commandCenter.skipForwardCommand) { $0.skipForward() }
        register(commandCenter.skipBackwardCommand) { $0.skipBackward() }
        register(commandCenter.previousTrackCommand) { $0.performRemoteAction($0.settings.remotePreviousAction) }
        register(commandCenter.nextTrackCommand) { $0.performRemoteAction($0.settings.remoteNextAction) }
    }

    private func register(_ command: MPRemoteCommand, action: @escaping @MainActor (PlayerViewModel) -> Void) {
        command.isEnabled = true
        let target = command.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in
                if let self { action(self) }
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
        rateObserver = NotificationCenter.default.publisher(for: AVPlayer.rateDidChangeNotification, object: player)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] note in
                guard let reason = note.userInfo?[AVPlayer.rateDidChangeReasonKey] as? String else { return }
                self?.handlePlayerPause(.init(rawValue: reason), token: durationToken)
            }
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
        rateObserver = nil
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
        if !primaryCues.isEmpty { rebuildCaptions() }
        if let pending = pendingRestoreURL {
            pendingRestoreURL = nil
            if let position = initialPosition {
                initialPosition = nil
                let launch = initialPlayback
                initialPlayback = false
                seek(to: min(position, max(0, state.duration - 0.01)), restarting: launch, automatic: true)
                if launch { playbackRequested = true }
            } else {
                restoreProgress(for: pending)
            }
        }
        updateNowPlaying()
    }

    func applicationDidBecomeActive() {
        retriedBackgroundPause = false
        guard !finishExpiredCountdown(), state.sourceURL != nil, pendingSeek == nil, previewURL == nil else { return }
        let time = player.currentTime().seconds
        if time.isFinite && time >= 0 { state.currentTime = time }
        refreshActiveSubtitle()
    }

    private func refreshActiveSubtitle() {
        let now = state.currentTime
        let first = state.subtitlesEnabled ? subtitleCursor.active(at: now, in: primaryRows) : []
        let second = state.subtitlesEnabled ? secondaryCursor.active(at: now, in: secondaryRows) : []
        let primaryChanged = activePrimary != first, secondaryChanged = activeSecondary != second
        if primaryChanged || secondaryChanged {
            let visible = (first + second).map(\.text).joined(separator: "\n")
            state.pictureInPictureSubtitle = visible.isEmpty ? nil : visible
            if primaryChanged { activePrimary = first }
            if secondaryChanged { activeSecondary = second }
        }
        if state.activeSubtitle != first.first { state.activeSubtitle = first.first }
        if state.subtitlesEnabled { speakActiveSubtitleIfNeeded() }
        else if lastSpokenSubtitleID != nil { stopSubtitleSpeech() }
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

    private func savedPosition(for url: URL) -> TimeInterval? {
        guard let record = progressStore.record(for: url), !record.completed, record.position > 0,
              record.position < (state.hasKnownDuration ? state.duration : record.duration) else { return nil }
        return record.position
    }

    private func restoreProgress(for url: URL) {
        if let position = savedPosition(for: url) { seek(to: position, automatic: true) }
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

        let coverKey = workArtworkKey.map { "cover|\($0)" as NSString }
        let trackKey = "embedded|\(VideoMetadataStore.cacheKey(url))" as NSString
        if let cached = artworkCache.object(forKey: coverKey ?? trackKey) {
            artwork = cached
            updateNowPlaying()
            return
        }

        artworkLoadTask = Task { [weak self] in
            var image: UIImage?
            var cacheKey = trackKey
            if let cover {
                let thumbnail = await Task.detached(priority: .utility) {
                    MediaLibrary.artwork(cover, pixels: 1000)
                }.value
                guard !Task.isCancelled else { return }
                image = thumbnail.map(UIImage.init(cgImage:))
                if image != nil, let coverKey { cacheKey = coverKey }
            }
            if image == nil {
                if let cached = self?.artworkCache.object(forKey: trackKey) { image = cached }
                else { image = await Self.embeddedArtworkData(for: url).flatMap(UIImage.init(data:)) }
            }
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
    private func persistCaptions(pin: Bool = false) {
        captionOptions.offset = state.subtitleOffset
        library?.saveCaptionSettings(pin: pin)
    }

    func setSecondary(_ url: URL?, save: Bool = true) {
        guard let url else { replaceSecondary(nil, cues: [], save: save); return }
        let encoding = library?.captionPreferences.encoding(for: url)
        guard state.subtitleURL != nil, url != state.subtitleURL,
              let rows = try? SubtitleParser.parse(url: url, encoding: encoding?.stringEncoding) else {
            if save { errorMessage = L10n.string("请另选有时间码的字幕") }
            return
        }
        replaceSecondary(url, cues: rows, save: save)
    }

    func replaceSecondary(_ url: URL?, cues: [SubtitleCue], save: Bool = true) {
        if save { library?.cancelCaptionLoad() }
        if url == nil || hiddenCaption == secondaryURL { hiddenCaption = nil }
        secondaryCues = cues
        captionOptions.second = url?.path
        if let url, let media = state.sourceURL {
            captionOptions.secondOffset = library?.captionPreferences.offset(media, url, primary: state.subtitleURL) ?? 0
        } else { captionOptions.secondOffset = 0 }
        rebuildCaptions()
        if save { persistCaptions(pin: true) }
    }

    func adjustSecondary(_ delay: Double) {
        guard secondaryURL != nil else { return }
        captionOptions.secondOffset += delay
        rebuildCaptions()
        persistCaptions()
    }

    private func rememberListening() {
        guard listenBack == nil, let file = state.sourceURL else { return }
        savePlaybackProgress(force: true)
        listenBack = ListeningPoint(file: file, position: state.currentTime, queue: state.playbackQueue,
                                    playing: state.isPlaying,
                                    captions: LoadedCaptions(first: state.subtitleURL, second: secondaryURL,
                                                             primary: primaryCues, secondary: secondaryCues),
                                    options: captionOptions, hidden: hiddenCaption)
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
            openMedia(url: point.file, queue: point.queue, autoplay: point.playing, start: point.position, userInitiated: true)
        }
        library?.cancelCaptionLoad()
        let pair = point.captions
        if let first = pair.first, FileManager.default.fileExists(atPath: first.path) {
            let second = pair.second.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
            installPair(first, pair.primary, second, second == nil ? [] : pair.secondary, automatic: false)
            state.subtitleOffset = point.options.offset
            captionOptions.offset = point.options.offset
            captionOptions.secondOffset = point.options.secondOffset
            hiddenCaption = point.hidden
            rebuildCaptions()
        } else { clearCaptions() }
    }

    func continueListeningHere() {
        listenBack = nil
        clearClip()
        savePlaybackProgress(force: true)
    }

    func jumpLine(forward: Bool) {
        var now = state.currentTime
        if !forward, let active = state.activeSubtitle, active.contains(now) { now = active.start }
        // A quick second tap in the pre-roll should move past the line just selected.
        if let target = lastLineTarget, now >= target - 0.35, now < target + 0.08 { now = target }
        if let line = SpokenTimeline.destination(primaryRows.isEmpty ? secondaryRows : primaryRows, now: now, forward: forward) {
            listen(line)
        }
    }

    func listen(_ cue: SubtitleCue, through end: SubtitleCue? = nil, repeating: Bool = false) {
        guard state.hasKnownDuration else { return }
        rememberListening()
        clearClip()
        let start = max(0, cue.start - 0.3)
        if repeating { setRange(start, min(state.duration, (end ?? cue).end), loop: true) }
        seek(to: start)
        lastLineTarget = cue.start
        play()
    }

    func lookupPreferences(for media: URL) -> CaptionPreferences {
        var prefs = library?.captionPreferences ?? CaptionPreferences()
        if media == state.sourceURL {
            if let first = state.subtitleURL { prefs.setOffset(state.subtitleOffset, media: media, file: first) }
            if let second = secondaryURL { prefs.setOffset(captionOptions.secondOffset, media: media, file: second) }
            for (file, enabled) in sessionFileLeads {
                if enabled { prefs.ignoreLead[media.path]?.remove(file.path) }
                else { prefs.ignoreLead[media.path, default: []].insert(file.path) }
            }
        }
        return prefs
    }

    func listenToHit(_ hit: TranscriptHit, media: URL, queue: PlaybackQueue) {
        guard FileManager.default.fileExists(atPath: hit.file.path), FileManager.default.fileExists(atPath: media.path) else {
            errorMessage = L10n.string("文件已失效，请重新选择。")
            return
        }
        let same = media == state.sourceURL
        let prefs = lookupPreferences(for: media)
        let lib = library
        let selected = lookupCaptions(for: media, prefs: prefs)
        let primary = selected.first
        let duration = same && state.hasKnownDuration ? state.duration : .infinity
        guard let row = prefs.mediaCue(hit, media: media, primary: primary, duration: duration) else { return }
        if same {
            listen(row)
        } else {
            rememberListening()
            openMedia(url: media, queue: queue, autoplay: true, start: max(0, row.start - 0.3), keepReturn: true, userInitiated: true)
        }
        if !selected.contains(hit.file) || (!same && lib?.captionCatalog.conflicts(media, hit.file) == true) {
            lib?.chooseCaption(hit.file, secondary: false,
                               sessionOffset: prefs.offset(media, hit.file, primary: primary))
        }
    }

    func lookupCaptions(for media: URL, prefs: CaptionPreferences) -> [URL] {
        if media == state.sourceURL { return [state.subtitleURL, secondaryURL].compactMap { $0 } }
        guard let catalog = library?.captionCatalog else { return [] }
        return prefs.selection(media: media, catalog: catalog, global: settings.preferredSubtitleLanguage)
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

    func playClip(_ clip: AudioClip, following: [AudioClip] = [], automatic: Bool = false) {
        guard let url = library?.notes.url(clip.media) else {
            errorMessage = L10n.string("文件已失效，请重新选择。")
            pause()
            return
        }
        rememberListening()
        nextClips = following
        if url == state.sourceURL && state.hasKnownDuration {
            setRange(clip.start, min(clip.end, state.duration), loop: false)
            seek(to: clip.start, automatic: automatic)
            play()
        } else {
            openMedia(url: url, queue: PlaybackQueue(items: [url], currentURL: url),
                      autoplay: true, start: clip.start, keepReturn: true, userInitiated: !automatic)
            setRange(clip.start, clip.end, loop: false)
        }
    }
}

extension PlayerViewModel {
    func stopSleep() {
        sleepTimerTask?.cancel()
        sleepTimerTask = nil
        state.sleepTimer = .off
        setFade(1)
    }

    private func finishExpiredCountdown() -> Bool {
        guard state.isSleepTimerRunning, let remaining = state.remainingSleepTime, remaining <= 0 else { return false }
        finishSleep()
        return true
    }

    private func finishSleep() {
        let stoppedAt = Date()
        audioLog.info("Sleep timer reached its stop condition.")
        listenBack?.playing = false
        pause()
        if let file = state.sourceURL { state.currentTime = sleepPosition(for: file) }
        recordSleep(.stop, date: stoppedAt)
        stopSleep()
    }

    func stopAt(_ boundary: SleepBoundary) {
        guard let file = state.sourceURL else { return }
        let timer: SleepTimer
        switch boundary {
        case .track: timer = .trackEnd
        case .work:
            guard let edition = library?.workTrack(for: file)?.1 else { return }
            timer = .workEnd(edition.tracks)
        }
        stopSleep()
        clearClip()
        state.sleepTimer = timer
        sleepIsPrivate = settings.noHistory
        recordSleep(.start)
    }

    func extendSleep() {
        guard let remaining = state.remainingSleepTime, remaining > 0 else { return }
        state.sleepTimer = state.sleepTimer.extended(by: 300)
        refreshFade()
        recordSleep(.action)
    }

    private var nextSleepTrack: URL? {
        guard let file = state.sourceURL else { return nil }
        return state.sleepTimer.followingTracks(after: file).first { FileManager.default.fileExists(atPath: $0.path) }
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
        } else if sleepBoundary != nil, let value = state.remainingPlaybackTime, nextSleepTrack == nil {
            remaining = value / Double(state.playbackRate)
        } else { setFade(1); return }
        setFade(Float(max(0, min(1, remaining / settings.fadeSeconds))))
    }

    private func sleepPosition(for file: URL) -> TimeInterval {
        // Item changes and seeks update the desired position before AVPlayer catches up.
        if pendingRestoreURL == file { return initialPosition ?? savedPosition(for: file) ?? 0 }
        if pendingSeek != nil || didHandleCurrentItemEnd { return state.currentTime }
        let time = player.currentTime().seconds
        guard time.isFinite, time >= 0 else { return state.currentTime }
        return state.hasKnownDuration ? min(time, state.duration) : time
    }

    private func recordSleep(_ kind: SleepPosition.Kind, date: Date = Date()) {
        guard !settings.noHistory, !sleepIsPrivate, let file = state.sourceURL, let library,
              state.sleepTimer.isActive else { return }
        let position = kind == .stop ? state.currentTime : sleepPosition(for: file)
        let pair = library.workTrack(for: file)
        library.editNotes { notes in
            var rows = kind == .start ? [] : (notes.sleep ?? [])
            let ref = notes.reference(to: file)
            // Merge coincident choices for display only. A later action can move away from the start.
            rows.removeAll { $0.kind == kind }
            rows.append(.init(kind: kind, media: ref, position: position, date: date,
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
        openMedia(url: url, queue: queue, autoplay: true, start: point.position, userInitiated: true)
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
