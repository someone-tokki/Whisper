import SwiftUI
import UIKit

struct PlayerControlsView: View {
    @EnvironmentObject private var player: PlayerViewModel
    @State private var showMoreControls = false
    var compact = false

    var body: some View {
        VStack(spacing: compact ? 4 : 16) {
            PlaybackTimeline(isVideo: false)
            transportControls
            if !compact { volumeControl }
        }
        .sheet(isPresented: $showMoreControls) {
            PlayerMoreControlsView()
                .environmentObject(player)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
    }

    private var transportControls: some View {
        ViewThatFits(in: .horizontal) {
            transportRow(includesUtilities: true)
                .frame(minWidth: 360)

            VStack(spacing: 10) {
                transportRow(includesUtilities: false)
                compactUtilityControls
            }
        }
    }

    private func transportRow(includesUtilities: Bool) -> some View {
        HStack(alignment: .center, spacing: 0) {
            HStack(spacing: 8) {
                if includesUtilities {
                    utilityTransportButton(
                        "pip.enter",
                        isEnabled: player.canStartPictureInPicture()
                    ) {
                        player.togglePictureInPicture()
                    }
                    .accessibilityLabel("画中画")
                }

                transportButton("backward.end.fill", size: 18) {
                    player.playPreviousItem()
                }
                .accessibilityLabel("上一首曲目")

                transportButton("gobackward", size: 22) {
                    player.skipBackward()
                }
                .accessibilityLabel("快退")
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.trailing, 4)

            Button {
                player.togglePlay()
            } label: {
                ZStack {
                    if player.state.playbackPhase == .buffering {
                        ProgressView()
                            .tint(.white)
                    } else {
                        Image(systemName: player.state.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 30, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                }
                .frame(width: 74, height: 74)
                .background(Color.accentColor, in: Circle())
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(player.state.sourceURL == nil)
            .accessibilityLabel(playPauseAccessibilityLabel)
            .frame(width: 80)
            .padding(.horizontal, 2)

            HStack(spacing: 8) {
                transportButton("goforward", size: 22) {
                    player.skipForward()
                }
                .accessibilityLabel("快进")

                transportButton("forward.end.fill", size: 18) {
                    player.playNextItem()
                }
                .accessibilityLabel("下一首曲目")

                if includesUtilities {
                    utilityTransportButton(
                        player.state.playbackMode.systemImage,
                        isEnabled: player.state.sourceURL != nil
                    ) {
                        player.cyclePlaybackMode()
                    }
                    .accessibilityLabel(player.state.playbackMode.title)
                    .contentTransition(.symbolEffect(.replace))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, 4)
        }
    }

    private var compactUtilityControls: some View {
        HStack(spacing: 12) {
            Button {
                player.togglePictureInPicture()
            } label: {
                Label("画中画", systemImage: "pip.enter")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.bordered)
            .disabled(!player.canStartPictureInPicture())

            Button {
                player.cyclePlaybackMode()
            } label: {
                Label(player.state.playbackMode.title, systemImage: player.state.playbackMode.systemImage)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(.bordered)
            .disabled(player.state.sourceURL == nil)
        }
    }

    private var volumeControl: some View {
        HStack(spacing: 12) {
            Image(systemName: "speaker.fill")
                .font(.callout.weight(.medium))
                .foregroundStyle(.secondary)
                .frame(width: 18)

            Slider(
                value: Binding(
                    get: { Double(player.state.volume) },
                    set: { player.setVolume(Float($0)) }
                ),
                in: 0...1
            )

            Image(systemName: "speaker.wave.2.fill")
                .font(.callout.weight(.medium))
                .foregroundStyle(.secondary)
                .frame(width: 22)

            Button {
                showMoreControls = true
            } label: {
                Image(systemName: "ellipsis")
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 44, height: 44)
                    .background(Color(.tertiarySystemFill), in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("更多播放选项")
        }
    }

    private var playPauseAccessibilityLabel: String {
        player.state.playPauseLabel
    }

    private func transportButton(_ systemName: String, size: CGFloat, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: size, weight: .medium))
                .foregroundStyle(player.state.sourceURL == nil ? Color.secondary.opacity(0.4) : Color.primary)
                .frame(width: 44, height: 46)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(player.state.sourceURL == nil)
    }

    private func utilityTransportButton(
        _ systemName: String,
        isEnabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(isEnabled ? Color.primary : Color.secondary.opacity(0.4))
                .frame(width: 44, height: 46)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
    }
}

struct PlaybackTimeline: View {
    @EnvironmentObject private var player: PlayerViewModel
    let isVideo: Bool
    var onEditingBegan: () -> Void = {}
    var onEditingEnded: () -> Void = {}

    var body: some View {
        let state = player.state
        let token = player.activeDurationToken
        VStack(spacing: 7) {
            if state.playbackPhase == .failed {
                Button("播放失败，点按重试") { player.togglePlay() }
                    .buttonStyle(.bordered)
            } else if state.sourceURL == nil {
                Text("选择一个文件开始播放")
            } else {
                if state.hasKnownDuration {
                    PlaybackProgressSlider(
                        progress: state.currentTime / state.duration,
                        minimumTrackTintColor: isVideo ? .white : .systemYellow,
                        feedback: .init(duration: state.duration, currentTime: state.currentTime),
                        onEditingBegan: onEditingBegan,
                        onEditingEnded: { target in
                            if let target, player.activeDurationToken == token { player.seek(to: target) }
                            onEditingEnded()
                        }
                    )
                    .id(token)
                    .frame(height: 44)
                } else {
                    ProgressView()
                        .progressViewStyle(.linear)
                        .tint(isVideo ? .white : .accentColor)
                        .accessibilityLabel("正在获取媒体时长")
                }
                HStack {
                    Text(MediaMetadataFormatter.time(state.currentTime))
                        .accessibilityIdentifier("timeline.elapsed")
                    Spacer()
                    if let remaining = state.remainingPlaybackTime {
                        Text("-\(MediaMetadataFormatter.time(remaining))")
                    } else {
                        Text("正在获取时长")
                    }
                }
                .font(.caption.monospacedDigit().weight(isVideo ? .medium : .regular))
                .foregroundStyle(isVideo ? Color.white.opacity(0.82) : Color.secondary)
            }
        }
    }
}

/// A stable UIKit-backed scrubber. While a touch is active, SwiftUI state
/// updates never write back into UISlider and therefore cannot interrupt its
/// tracking lifecycle.
struct PlaybackProgressSlider: UIViewRepresentable {
    let progress: Double
    let minimumTrackTintColor: UIColor
    let feedback: Feedback
    let onEditingBegan: () -> Void
    let onEditingEnded: (TimeInterval?) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            onEditingBegan: onEditingBegan,
            onEditingEnded: onEditingEnded,
            feedback: feedback
        )
    }

    func makeUIView(context: Context) -> UISlider {
        let slider = PlaybackTrackingSlider(frame: .zero)
        slider.minimumValue = 0
        slider.maximumValue = 1
        slider.isContinuous = true
        slider.accessibilityIdentifier = "timeline.slider"
        slider.accessibilityLabel = L10n.string("播放进度")
        slider.minimumTrackTintColor = minimumTrackTintColor
        slider.addTarget(context.coordinator, action: #selector(Coordinator.touchDown(_:)), for: .touchDown)
        slider.addTarget(context.coordinator, action: #selector(Coordinator.valueChanged(_:)), for: .valueChanged)
        slider.onTrackingFinished = { [weak coordinator = context.coordinator] slider, shouldCommit in
            coordinator?.trackingFinished(slider, shouldCommit: shouldCommit)
        }
        slider.onRemovedFromWindow = {
            PlaybackSeekFeedbackOverlay.dismiss()
        }
        return slider
    }

    func updateUIView(_ slider: UISlider, context: Context) {
        context.coordinator.onEditingBegan = onEditingBegan
        context.coordinator.onEditingEnded = onEditingEnded
        context.coordinator.feedback = feedback
        slider.minimumTrackTintColor = minimumTrackTintColor

        guard !slider.isTracking else { return }
        let safeProgress = progress.isFinite ? min(max(progress, 0), 1) : 0
        slider.setValue(Float(safeProgress), animated: false)
        slider.accessibilityValue = MediaMetadataFormatter.time(feedback.currentTime)
    }

    @MainActor
    final class Coordinator: NSObject {
        var onEditingBegan: () -> Void
        var onEditingEnded: (TimeInterval?) -> Void
        var feedback: Feedback
        private var scrub = PlaybackScrubState()
        private var start: Feedback?
        private weak var feedbackWindow: UIWindow?

        init(onEditingBegan: @escaping () -> Void, onEditingEnded: @escaping (TimeInterval?) -> Void,
             feedback: Feedback) {
            self.onEditingBegan = onEditingBegan
            self.onEditingEnded = onEditingEnded
            self.feedback = feedback
        }

        @objc func touchDown(_ slider: UISlider) {
            guard !scrub.isSeeking else { return }
            start = feedback
            feedbackWindow = slider.window
            scrub.begin(at: feedback.currentTime, duration: feedback.duration)
            onEditingBegan()
        }

        @objc func valueChanged(_ slider: UISlider) {
            // VoiceOver and keyboard adjustments may have no touch tracking cycle.
            let discrete = !slider.isTracking && !scrub.isSeeking
            touchDown(slider)
            guard let start else { return }
            let target = scrub.update(progress: Double(slider.value), duration: start.duration)
            slider.accessibilityValue = MediaMetadataFormatter.time(target)
            if let feedbackWindow {
                PlaybackSeekFeedbackOverlay.show(in: feedbackWindow, target: target,
                                                 duration: start.duration, delta: target - start.currentTime)
            }
            if discrete { trackingFinished(slider, shouldCommit: true) }
        }

        func trackingFinished(_ slider: UISlider, shouldCommit: Bool) {
            guard let start, scrub.isSeeking else { return }
            let target: TimeInterval?
            if shouldCommit {
                scrub.update(progress: Double(slider.value), duration: start.duration)
                target = scrub.finish(duration: start.duration)
            } else {
                scrub.cancel()
                slider.setValue(Float(scrub.progress(currentTime: feedback.currentTime, duration: feedback.duration)),
                                animated: false)
                slider.accessibilityValue = MediaMetadataFormatter.time(feedback.currentTime)
                target = nil
            }
            if let feedbackWindow {
                PlaybackSeekFeedbackOverlay.dismiss(in: feedbackWindow, after: shouldCommit ? 0.55 : 0)
            }
            self.start = nil
            feedbackWindow = nil
            onEditingEnded(target)
        }
    }

    struct Feedback {
        let duration: TimeInterval
        let currentTime: TimeInterval
    }
}

/// UISlider's control events can be swallowed when another recognizer or a
/// system interruption ends the touch. Tracking callbacks are the lifecycle
/// source of truth and `didMoveToWindow` removes any orphaned feedback view.
private final class PlaybackTrackingSlider: UISlider {
    var onTrackingFinished: ((_ slider: UISlider, _ shouldCommit: Bool) -> Void)?
    var onRemovedFromWindow: (() -> Void)?

    override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
        super.endTracking(touch, with: event)
        onTrackingFinished?(self, true)
    }

    override func cancelTracking(with event: UIEvent?) {
        super.cancelTracking(with: event)
        onTrackingFinished?(self, false)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            onTrackingFinished?(self, false)
            onRemovedFromWindow?()
        }
    }
}

@MainActor
enum PlaybackSeekFeedbackOverlay {
    private static let viewTag = 0x5748534B

    static func show(
        in window: UIWindow? = nil,
        target: TimeInterval,
        duration: TimeInterval,
        delta: TimeInterval
    ) {
        guard let window = window ?? activeWindow else { return }
        let feedbackView: PlaybackSliderFeedbackView
        if let existing = window.viewWithTag(viewTag) as? PlaybackSliderFeedbackView {
            feedbackView = existing
        } else {
            feedbackView = PlaybackSliderFeedbackView()
            feedbackView.tag = viewTag
            feedbackView.translatesAutoresizingMaskIntoConstraints = false
            feedbackView.isUserInteractionEnabled = false
            window.addSubview(feedbackView)
            NSLayoutConstraint.activate([
                feedbackView.centerXAnchor.constraint(equalTo: window.centerXAnchor),
                feedbackView.centerYAnchor.constraint(equalTo: window.centerYAnchor),
                feedbackView.widthAnchor.constraint(greaterThanOrEqualToConstant: 196)
            ])
        }

        window.bringSubviewToFront(feedbackView)
        feedbackView.update(target: target, duration: duration, delta: delta)
        // A final safety net for interrupted touches whose normal ending
        // callback never reaches either gesture owner.
        feedbackView.scheduleRemoval(after: 2.5)
    }

    static func dismiss(in window: UIWindow? = nil, after delay: TimeInterval = 0) {
        let targetWindows = window.map { [$0] } ?? applicationWindows
        for targetWindow in targetWindows {
            guard let feedbackView = targetWindow.viewWithTag(viewTag) as? PlaybackSliderFeedbackView else { continue }
            feedbackView.scheduleRemoval(after: delay)
        }
    }

    private static var activeWindow: UIWindow? {
        applicationWindows.first(where: \.isKeyWindow) ?? applicationWindows.first
    }

    private static var applicationWindows: [UIWindow] {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }
            .flatMap(\.windows)
    }
}

private final class PlaybackSliderFeedbackView: UIView {
    private let iconView = UIImageView()
    private let timeLabel = UILabel()
    private let deltaLabel = UILabel()
    private var removalWorkItem: DispatchWorkItem?
    private var removalGeneration = 0

    override init(frame: CGRect) {
        super.init(frame: frame)

        backgroundColor = UIColor.black.withAlphaComponent(0.68)
        layer.cornerRadius = 8
        layer.cornerCurve = .continuous
        accessibilityElementsHidden = true

        iconView.image = UIImage(systemName: "arrow.left.and.right")
        iconView.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 27, weight: .semibold)
        iconView.tintColor = .white
        iconView.contentMode = .scaleAspectFit

        timeLabel.font = .monospacedDigitSystemFont(ofSize: 17, weight: .semibold)
        timeLabel.textColor = .white
        timeLabel.textAlignment = .center

        deltaLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        deltaLabel.textColor = UIColor.white.withAlphaComponent(0.72)
        deltaLabel.textAlignment = .center

        let stack = UIStackView(arrangedSubviews: [iconView, timeLabel, deltaLabel])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 36),
            iconView.heightAnchor.constraint(equalToConstant: 30),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 16),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 22),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -22),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -16)
        ])
    }

    required init?(coder: NSCoder) {
        nil
    }

    func update(target: TimeInterval, duration: TimeInterval, delta: TimeInterval) {
        removalGeneration &+= 1
        removalWorkItem?.cancel()
        layer.removeAllAnimations()
        alpha = 1
        timeLabel.text = "\(MediaMetadataFormatter.time(target)) / \(MediaMetadataFormatter.time(duration))"
        deltaLabel.text = String(format: "%+.1fs", delta)
    }

    func scheduleRemoval(after delay: TimeInterval) {
        removalGeneration &+= 1
        let generation = removalGeneration
        removalWorkItem?.cancel()
        if delay <= 0 {
            layer.removeAllAnimations()
            removeFromSuperview()
            return
        }

        let workItem = DispatchWorkItem { [weak self] in
            guard let self, self.removalGeneration == generation else { return }
            UIView.animate(
                withDuration: 0.18,
                delay: 0,
                options: [.beginFromCurrentState, .curveEaseInOut, .allowUserInteraction]
            ) {
                self.alpha = 0
            } completion: { [weak self] _ in
                guard let self, self.removalGeneration == generation else { return }
                self.removeFromSuperview()
            }
        }
        removalWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

}

struct PlayerMoreControlsView: View {
    @EnvironmentObject private var player: PlayerViewModel
    @EnvironmentObject private var library: LibraryViewModel
    @State private var timerMinutes: Double = 30
    @State private var showSubtitlePicker = false
    @State private var subtitlePickerStartDirectory: URL?

    private let rates: [Float] = [0.5, 0.75, 1.0, 1.5, 2.0]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    subtitleCard
                    rateCard
                    if !player.state.isVideo {
                        controlCard {
                            VStack(alignment: .leading, spacing: 6) {
                                Toggle("左右声道互换", isOn: Binding(get: { player.swapRequested }, set: player.setSwap))
                                    .accessibilityIdentifier("audio.swap")
                                if let reason = player.swapStatus {
                                    Text(reason).font(.caption).foregroundStyle(.secondary)
                                } else if player.swapActive {
                                    Text("双声道已互换").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    subtitleOffsetCard
                    sleepTimerCard
                }
                .padding(.horizontal, 20)
                .padding(.top, 16)
                .padding(.bottom, 28)
                .frame(maxWidth: BottomChromeMetrics.maximumContentWidth)
                .frame(maxWidth: .infinity)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("播放选项")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear(perform: syncTimerMinutes)
            .sheet(isPresented: $showSubtitlePicker) {
                SubtitlePickerView(startDirectory: subtitlePickerStartDirectory) { item in
                    library.importSubtitle(from: item.url, player: player)
                    showSubtitlePicker = false
                }
                .environmentObject(library)
            }
        }
    }

    private var subtitleCard: some View {
        controlCard {
            Button {
                subtitlePickerStartDirectory = library.defaultSubtitleDirectory(for: player.state.sourceURL)
                showSubtitlePicker = true
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "captions.bubble")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.red)
                        .frame(width: 36, height: 36)
                        .background(Color.red.opacity(0.12), in: Circle())

                    VStack(alignment: .leading, spacing: 3) {
                        Text("外挂字幕")
                            .font(.headline)
                        Text(player.state.subtitleURL?.lastPathComponent ?? L10n.string("加载字幕文件"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    Spacer()

                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    private var rateCard: some View {
        controlCard {
            VStack(alignment: .leading, spacing: 12) {
                Text("播放速度")
                    .font(.headline)

                Picker("播放速度", selection: Binding(
                    get: { player.state.playbackRate },
                    set: { player.setRate($0) }
                )) {
                    ForEach(rates, id: \.self) { rate in
                        Text(rateLabel(rate)).tag(rate)
                    }
                }
                .pickerStyle(.segmented)
            }
        }
    }

    private var subtitleOffsetCard: some View {
        controlCard {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("字幕同步")
                        .font(.headline)

                    Spacer()

                    Button {
                        player.resetSubtitleOffset()
                    } label: {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(.primary)
                            .frame(width: 44, height: 44)
                            .background(Color(.tertiarySystemFill), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("重置字幕偏移")
                }

                ViewThatFits(in: .horizontal) {
                    subtitleOffsetControls(axis: .horizontal)
                    subtitleOffsetControls(axis: .vertical)
                }
            }
        }
    }

    private var sleepTimerCard: some View {
        controlCard {
            VStack(spacing: 18) {
                ViewThatFits(in: .horizontal) {
                    sleepTimerHeader(axis: .horizontal)
                    sleepTimerHeader(axis: .vertical)
                }

                VStack(spacing: 8) {
                    Slider(value: $timerMinutes, in: 5...180, step: 5)
                    if let current = player.state.sleepTimerDuration, current != timerMinutes * 60 {
                        Button("应用新时长") { player.setSleepTimer(duration: timerMinutes * 60) }
                            .buttonStyle(.bordered)
                    }

                    HStack {
                        Text(L10n.minuteCount(5))
                        Spacer()
                        Text(L10n.minuteCount(Int(timerMinutes)))
                            .fontWeight(.semibold)
                            .foregroundStyle(.primary)
                        Spacer()
                        Text(L10n.minuteCount(180))
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                }

            }
        }
    }

    private func subtitleOffsetControls(axis: Axis) -> some View {
        Group {
            if axis == .horizontal {
                HStack(spacing: 14) { subtitleOffsetControlContent }
            } else {
                VStack(spacing: 12) { subtitleOffsetControlContent }
            }
        }
    }

    @ViewBuilder private var subtitleOffsetControlContent: some View {
        offsetButton(systemName: "minus") { player.nudgeSubtitle(-0.1) }
        Text(String(format: "%+.1fs", player.state.subtitleOffset))
            .font(.title3.monospacedDigit().weight(.semibold))
            .frame(maxWidth: .infinity)
            .contentTransition(.numericText())
        offsetButton(systemName: "plus") { player.nudgeSubtitle(0.1) }
    }

    private func sleepTimerHeader(axis: Axis) -> some View {
        Group {
            if axis == .horizontal {
                HStack(spacing: 16) { sleepTimerHeaderContent }
            } else {
                VStack(spacing: 12) { sleepTimerHeaderContent }
            }
        }
    }

    @ViewBuilder private var sleepTimerHeaderContent: some View {
        sleepTimerRing
        VStack(alignment: .leading, spacing: 7) {
            Text("睡眠定时").font(.headline)
            Text(sleepTimerStatusText)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .contentTransition(.numericText())
        }
        Spacer(minLength: 0)
        HStack(spacing: 10) {
            if player.state.isSleepTimerRunning || player.state.isSleepTimerPaused {
                Button { player.setSleepTimer(duration: nil) } label: {
                    Image(systemName: "xmark")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 44)
                        .background(Color(.tertiarySystemFill), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("取消睡眠定时")
            }
            Button { player.toggleSleepTimer(duration: timerMinutes * 60) } label: {
                Image(systemName: timerActionIcon)
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: 50, height: 50)
                    .background(Color.blue, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(timerActionLabel)
        }
    }

    private var sleepTimerRing: some View {
        ZStack {
            Circle()
                .stroke(Color(.tertiarySystemFill), lineWidth: 7)

            Circle()
                .trim(from: 0, to: player.state.sleepTimerProgress ?? 0)
                .stroke(
                    Color(red: 0.35, green: 0.68, blue: 1.0),
                    style: StrokeStyle(lineWidth: 7, lineCap: .round)
                )
                .rotationEffect(.degrees(-90))

            Image(systemName: player.state.remainingSleepTime == nil ? "moon" : "timer")
                .font(.title3.weight(.semibold))
                .foregroundStyle(player.state.remainingSleepTime == nil ? Color.secondary : Color(red: 0.35, green: 0.68, blue: 1.0))
        }
        .frame(width: 64, height: 64)
        .animation(.smooth(duration: 0.28), value: player.state.sleepTimerProgress)
    }

    private var sleepTimerStatusText: String {
        guard let remaining = player.state.remainingSleepTime else {
            return L10n.string("未开启")
        }
        return L10n.format("剩余 %@", MediaMetadataFormatter.time(remaining))
    }

    private func controlCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func offsetButton(systemName: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.headline.weight(.semibold))
                .frame(width: 54, height: 42)
        }
        .buttonStyle(.bordered)
    }

    private func syncTimerMinutes() {
        if let duration = player.state.sleepTimerDuration {
            timerMinutes = min(max((duration / 60).rounded(), 5), 180)
        } else if let remaining = player.state.remainingSleepTime {
            timerMinutes = min(max((remaining / 60).rounded(), 5), 180)
        }
    }

    private var timerActionIcon: String {
        if player.state.isSleepTimerRunning { return "pause.fill" }
        if player.state.isSleepTimerPaused { return "play.fill" }
        return "play.fill"
    }

    private var timerActionLabel: String {
        if player.state.isSleepTimerRunning { return L10n.string("暂停睡眠定时") }
        if player.state.isSleepTimerPaused { return L10n.string("继续睡眠定时") }
        return L10n.string("开始睡眠定时")
    }

    private func rateLabel(_ rate: Float) -> String {
        rate == 1.0 ? "1x" : String(format: "%.2gx", rate)
    }
}

struct SubtitlePickerView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var library: LibraryViewModel
    @State private var directory: URL
    let select: (LibraryItem) -> Void

    init(startDirectory: URL?, select: @escaping (LibraryItem) -> Void) {
        _directory = State(initialValue: startDirectory ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0])
        self.select = select
    }

    private var items: [LibraryItem] {
        library.subtitleBrowserItems(in: directory)
    }

    var body: some View {
        NavigationStack {
            List {
                if items.isEmpty {
                    ContentUnavailableView(
                        "这个文件夹没有字幕",
                        systemImage: "captions.bubble",
                        description: Text("把 SRT、VTT、LRC、ASS 或 SSA 放进资料库文件夹后再选择。")
                    )
                } else {
                    Section(library.breadcrumbs(for: directory)) {
                        ForEach(items) { item in
                            Button {
                                open(item)
                            } label: {
                                SubtitleBrowserRow(item: item)
                            }
                        }
                    }
                }
            }
            .navigationTitle("选择字幕")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if library.canGoBack(from: directory) {
                        Button {
                            directory = library.parentDirectory(of: directory)
                        } label: {
                            Image(systemName: "chevron.left")
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("返回上级")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") {
                        dismiss()
                    }
                }
            }
            .onAppear {
                library.refresh()
            }
        }
    }

    private func open(_ item: LibraryItem) {
        switch item.kind {
        case .folder:
            directory = item.url
        case .subtitle:
            select(item)
        case .media, .image, .document, .other:
            break
        }
    }
}

private struct SubtitleBrowserRow: View {
    let item: LibraryItem

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: iconName)
                .foregroundStyle(iconColor)
                .frame(width: 24)

            VStack(alignment: .leading, spacing: 3) {
                Text(item.title)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(detailText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if item.kind == .folder {
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private var iconName: String {
        item.kind == .folder ? "folder" : "captions.bubble"
    }

    private var iconColor: Color {
        item.kind == .folder ? .yellow : .blue
    }

    private var detailText: String {
        if item.kind == .folder {
            return L10n.itemCount(item.childCount ?? 0)
        }
        let size = MediaMetadataFormatter.fileSize(item.fileSize)
        let ext = item.fileExtension.isEmpty ? "文件" : item.fileExtension
        return "\(ext) \(size)"
    }
}
