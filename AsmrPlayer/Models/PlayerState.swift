import Foundation
import AVFoundation

enum VideoDisplayMode: String, CaseIterable, Identifiable {
    case fit
    case fill
    case crop

    var id: Self { self }

    var title: String {
        switch self {
        case .fit:
            L10n.string("适应")
        case .fill:
            L10n.string("填充")
        case .crop:
            L10n.string("裁剪")
        }
    }

    var videoGravity: AVLayerVideoGravity {
        switch self {
        case .fit:
            .resizeAspect
        case .fill:
            .resize
        case .crop:
            .resizeAspectFill
        }
    }
}

enum PlaybackMode: String, CaseIterable, Identifiable {
    case repeatAll
    case repeatOne
    case shuffle

    var id: Self { self }

    var title: String {
        switch self {
        case .repeatOne:
            L10n.string("单个循环")
        case .repeatAll:
            L10n.string("顺序循环")
        case .shuffle:
            L10n.string("随机播放")
        }
    }

    var systemImage: String {
        switch self {
        case .repeatOne:
            "repeat.1"
        case .repeatAll:
            "repeat"
        case .shuffle:
            "shuffle"
        }
    }
}

enum PlaybackFeedbackFormatter {
    static func skipText(for seconds: TimeInterval) -> String {
        String(format: "%+.0fs", seconds)
    }
}

enum PlaybackPhase: Equatable {
    case idle
    case paused
    case buffering
    case playing
    case failed

    static func resolve(
        hasCurrentItem: Bool,
        intendsToPlay: Bool,
        timeControlStatus: AVPlayer.TimeControlStatus,
        itemFailed: Bool = false
    ) -> PlaybackPhase {
        guard hasCurrentItem else { return .idle }
        if itemFailed { return .failed }
        guard intendsToPlay else { return .paused }

        switch timeControlStatus {
        case .playing:
            return .playing
        case .paused:
            return .paused
        case .waitingToPlayAtSpecifiedRate:
            return .buffering
        @unknown default:
            return .buffering
        }
    }
}

enum VideoSeekGestureDecision {
    static func allowsSeek(hasKnownDuration: Bool) -> Bool {
        hasKnownDuration
    }
}

/// Keeps duration updates monotonic in validity: an unavailable AVFoundation
/// duration must never erase a duration that is already usable by the UI.
struct PlaybackDurationTracker {
    private(set) var duration: TimeInterval = 0
    private(set) var activeMediaID: UUID?

    var hasKnownDuration: Bool {
        duration.isFinite && duration > 0
    }

    @discardableResult
    mutating func beginMedia() -> UUID {
        let mediaID = UUID()
        activeMediaID = mediaID
        duration = 0
        return mediaID
    }

    @discardableResult
    mutating func accept(_ candidate: TimeInterval, for mediaID: UUID) -> Bool {
        guard activeMediaID == mediaID, candidate.isFinite, candidate > 0 else { return false }
        duration = candidate
        return true
    }

    mutating func reset() {
        duration = 0
        activeMediaID = nil
    }
}

/// Shared value semantics for sliders that preview a seek before committing it.
struct PlaybackScrubState {
    private(set) var isSeeking = false
    private(set) var previewTime: TimeInterval = 0

    func displayTime(currentTime: TimeInterval, duration: TimeInterval) -> TimeInterval {
        Self.clampedTime(isSeeking ? previewTime : currentTime, duration: duration)
    }

    func progress(currentTime: TimeInterval, duration: TimeInterval) -> Double {
        guard duration.isFinite, duration > 0 else { return 0 }
        return displayTime(currentTime: currentTime, duration: duration) / duration
    }

    mutating func begin(at currentTime: TimeInterval, duration: TimeInterval) {
        isSeeking = true
        previewTime = Self.clampedTime(currentTime, duration: duration)
    }

    @discardableResult
    mutating func update(progress: Double, duration: TimeInterval) -> TimeInterval {
        isSeeking = true
        let safeProgress = progress.isFinite ? min(max(progress, 0), 1) : 0
        previewTime = Self.clampedTime(safeProgress * duration, duration: duration)
        return previewTime
    }

    mutating func finish(duration: TimeInterval) -> TimeInterval? {
        guard isSeeking else { return nil }
        defer { cancel() }
        return Self.clampedTime(previewTime, duration: duration)
    }

    mutating func cancel() {
        isSeeking = false
        previewTime = 0
    }

    private static func clampedTime(_ time: TimeInterval, duration: TimeInterval) -> TimeInterval {
        guard duration.isFinite, duration > 0, time.isFinite else { return 0 }
        return min(max(time, 0), duration)
    }
}

enum PlaybackMediaKind {
    case audio
    case video

    init(url: URL) {
        self = MediaLibrary.isVideo(url) ? .video : .audio
    }

    func matches(_ url: URL) -> Bool {
        switch self {
        case .audio:
            MediaLibrary.audioExtensions.contains(url.pathExtension.lowercased())
        case .video:
            MediaLibrary.videoExtensions.contains(url.pathExtension.lowercased())
        }
    }
}

enum PlaybackQueueSource {
    case none
    case folder(URL)
    case playlist(String)
    case work(String)
}

struct PlaybackQueue {
    var source: PlaybackQueueSource = .none
    var items: [URL] = []
    var currentURL: URL?
    var successorAfterRemoval: URL?

    mutating func synchronize(with urls: [URL]) {
        // Continue a removed track to its end, preserving its next surviving neighbour.
        if let index = currentIndex, let currentURL, !urls.contains(currentURL) {
            let available = Set(urls)
            successorAfterRemoval = (items.dropFirst(index + 1) + items.prefix(index)).first { available.contains($0) }
        }
        items = urls
        if let successorAfterRemoval, !urls.contains(successorAfterRemoval) {
            self.successorAfterRemoval = nil
        }
    }

    var currentIndex: Int? {
        guard let currentURL else { return nil }
        return items.firstIndex { Self.matches($0, currentURL) }
    }

    mutating func select(_ url: URL) {
        successorAfterRemoval = nil
        currentURL = url
        if items.isEmpty || !items.contains(where: { Self.matches($0, url) }) {
            items = [url]
            source = .none
        }
    }

    func nextURL(mode: PlaybackMode) -> URL? {
        guard !items.isEmpty else { return nil }
        if mode == .shuffle {
            return randomURL()
        }
        guard let currentIndex else { return successorAfterRemoval ?? items.first }
        let nextIndex = items.index(after: currentIndex)
        return nextIndex < items.endIndex ? items[nextIndex] : items.first
    }

    func previousURL(mode: PlaybackMode) -> URL? {
        guard !items.isEmpty else { return nil }
        if mode == .shuffle {
            return randomURL()
        }
        guard let currentIndex else { return items.last }
        let previousIndex = currentIndex - 1
        return previousIndex >= items.startIndex ? items[previousIndex] : items.last
    }

    private func randomURL() -> URL? {
        guard items.count > 1, let currentURL else { return items.first }
        let candidates = items.filter { !Self.matches($0, currentURL) }
        return candidates.randomElement() ?? items.first
    }

    private static func matches(_ lhs: URL, _ rhs: URL) -> Bool {
        lhs.standardizedFileURL.path == rhs.standardizedFileURL.path
    }
}

enum SleepTimer {
    case off
    case countdown(until: Date, duration: TimeInterval)
    case paused(remaining: TimeInterval, duration: TimeInterval)
    case trackEnd
    case workEnd([URL])

    var isActive: Bool {
        if case .off = self { return false }
        return true
    }

    var boundary: SleepBoundary? {
        switch self {
        case .trackEnd: .track
        case .workEnd: .work
        default: nil
        }
    }

    var duration: TimeInterval? {
        switch self {
        case .countdown(_, let duration), .paused(_, let duration): duration
        default: nil
        }
    }

    func remaining(at now: Date = Date()) -> TimeInterval? {
        switch self {
        case .countdown(let end, _): max(0, end.timeIntervalSince(now))
        case .paused(let remaining, _): remaining
        default: nil
        }
    }

    func remainingFraction(at now: Date = Date()) -> Double? {
        guard let duration, duration > 0, let remaining = remaining(at: now) else { return nil }
        return min(1, max(0, remaining / duration))
    }

    func extended(by seconds: TimeInterval) -> Self {
        switch self {
        case .countdown(let end, let duration):
            .countdown(until: end.addingTimeInterval(seconds), duration: duration + seconds)
        case .paused(let remaining, let duration):
            .paused(remaining: remaining + seconds, duration: duration + seconds)
        default: self
        }
    }

    func followingTracks(after file: URL) -> ArraySlice<URL> {
        guard case .workEnd(let tracks) = self,
              let index = tracks.firstIndex(where: { $0.standardizedFileURL.path == file.standardizedFileURL.path })
        else { return [] }
        return tracks.dropFirst(index + 1)
    }

    @MainActor var status: String {
        switch self {
        case .off: L10n.string("未开启")
        case .countdown: L10n.format("剩余 %@", MediaMetadataFormatter.time(ceil(remaining() ?? 0)))
        case .paused(let seconds, _): L10n.format("已暂停 · %@", MediaMetadataFormatter.time(ceil(seconds)))
        case .trackEnd: L10n.string("本轨结束暂停")
        case .workEnd: L10n.string("正篇结束暂停")
        }
    }
}

struct PlayerState {
    var title = L10n.string("未选择音频")
    var sourceURL: URL?
    var playbackQueue = PlaybackQueue()
    var playbackMode: PlaybackMode = .repeatAll
    var isVideo = false
    var videoDisplayMode: VideoDisplayMode = .fit
    var subtitleURL: URL?
    var duration: TimeInterval = 0
    var currentTime: TimeInterval = 0
    var isPlaying = false
    var playbackPhase: PlaybackPhase = .idle
    var playbackRate: Float = 1.0
    var volume: Float = 1.0
    var subtitleOffset: TimeInterval = 0
    var subtitlesEnabled = true
    var subtitleFontScale: Double = 1.0
    var subtitleVerticalOffset: Double = 0
    var sleepTimer: SleepTimer = .off
    var activeSubtitle: SubtitleCue?
    var pictureInPictureSubtitle: String?

    var hasKnownDuration: Bool {
        duration.isFinite && duration > 0
    }

    var playPauseLabel: String {
        if playbackPhase == .failed { return L10n.string("播放失败，点按重试") }
        if playbackPhase == .buffering { return L10n.string("正在缓冲，点按暂停") }
        return L10n.string(isPlaying ? "暂停" : "播放当前媒体")
    }

    var remainingPlaybackTime: TimeInterval? {
        guard hasKnownDuration else { return nil }
        return max(duration - currentTime, 0)
    }

    var remainingSleepTime: TimeInterval? { sleepTimer.remaining() }

    var isSleepTimerRunning: Bool {
        if case .countdown = sleepTimer { return true }
        return false
    }

    var isSleepTimerPaused: Bool {
        if case .paused = sleepTimer { return true }
        return false
    }
}
