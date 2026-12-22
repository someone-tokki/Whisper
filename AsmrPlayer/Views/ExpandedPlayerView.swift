import SwiftUI
import UIKit

struct ExpandedPlayerView: View {
    @EnvironmentObject private var player: PlayerViewModel
    @State private var showSleepTimer = false
    let close: () -> Void
    let contentProgress: CGFloat

    var body: some View {
        Group {
            if player.state.isVideo {
                FullscreenVideoPlayerView(close: close, contentProgress: contentProgress, showSleepTimer: $showSleepTimer)
            } else {
                SpokenPlayer(close: close, progress: contentProgress, openSleepTimer: { showSleepTimer = true })
            }
        }
        .fullScreenCover(isPresented: $showSleepTimer) { BedtimeView() }
    }
}

private struct FullscreenVideoPlayerView: View {
    @EnvironmentObject private var player: PlayerViewModel
    @EnvironmentObject private var library: LibraryViewModel
    @EnvironmentObject private var settings: AppSettings
    let close: () -> Void
    let contentProgress: CGFloat
    @Binding var showSleepTimer: Bool
    @State private var showControls = true
    @State private var showMoreControls = false
    @State private var showSubtitleTools = false
    @State private var showCaptionPanel = false
    @State private var showSubtitlePicker = false
    @State private var isInterfaceLocked = false
    @State private var hideControlsTask: Task<Void, Never>?
    @State private var topBarHeight: CGFloat = 0
    @State private var bottomBarHeight: CGFloat = 0
    @State private var captionHeight: CGFloat = 58
    @State private var gestureMedia: UUID?
    @State private var gestureMode: VideoGestureMode?
    @State private var gestureStartTime: TimeInterval = 0
    @State private var gestureTargetTime: TimeInterval = 0
    @State private var gestureStartVolume: Float = 1
    @State private var gestureStartBrightness: CGFloat = UIScreen.main.brightness
    @State private var hud: VideoHUD?
    @State private var hudTask: Task<Void, Never>?
    @State private var lockedControlsVisible = true
    @State private var hideLockedControlsTask: Task<Void, Never>?
    @State private var controlsAutoHideToken = 0
    @State private var lockedControlsAutoHideToken = 0
    @State private var hudHideToken = 0
    @State private var lastControlTapTime: TimeInterval = 0
    var body: some View {
        GeometryReader { proxy in
            let safeArea = effectiveSafeArea(proxy.safeAreaInsets, size: proxy.size)

            ZStack {
                Color.black.ignoresSafeArea()

                VideoSurfaceView(
                    player: player.player,
                    videoGravity: player.state.videoDisplayMode.videoGravity,
                    onLayerReady: { layer in
                        player.setVideoPlayerLayer(layer)
                    }
                )
                .frame(width: proxy.size.width, height: proxy.size.height)
                .ignoresSafeArea()
                .transaction { transaction in
                    transaction.animation = nil
                }
                .animation(nil, value: showControls)
                .animation(nil, value: showSubtitleTools)
                .animation(nil, value: isInterfaceLocked)
                .animation(nil, value: lockedControlsVisible)

                if !isInterfaceLocked && !showSubtitleTools && !showMoreControls && !showCaptionPanel {
                    interactionLayer(in: proxy.size, safeArea: safeArea)
                        .id(player.activeDurationToken)
                        .zIndex(1)
                }
                subtitleLayer(size: proxy.size, safeArea: safeArea)
                    .zIndex(2)

                if let hud {
                    VideoHUDView(hud: hud)
                        .opacity(1)
                        .allowsHitTesting(false)
                        .zIndex(4)
                }

                if isInterfaceLocked {
                    lockedOverlay(safeArea: safeArea, size: proxy.size)
                        .zIndex(3)
                } else if showSubtitleTools {
                    subtitleTools
                        .frame(maxWidth: 620)
                        .frame(height: subtitleToolsHeight(size: proxy.size, safeArea: safeArea))
                        .padding(.horizontal, 18)
                        .padding(.bottom, safeArea.bottom)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                        .zIndex(6)
                } else if showControls {
                    controlOverlay(safeArea: safeArea, size: proxy.size)
                        .zIndex(5)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .transaction { transaction in
                transaction.disablesAnimations = false
            }
        }
        .onAppear {
            scheduleControlsAutoHide()
        }
        .onChange(of: player.activeDurationToken) { _, _ in
            cancelGesture()
            showCaptionPanel = false
            showSubtitlePicker = false
            showSubtitleTools = false
            scheduleControlsAutoHide()
        }
        .onChange(of: showSubtitleTools) { _, opened in
            if opened { cancelGesture() }
        }
        .onDisappear {
            cancelGesture()
            cancelControlsAutoHide()
            cancelLockedControlsAutoHide()
            cancelHUDHide()
            PlaybackSeekFeedbackOverlay.dismiss()
            OrientationManager.shared.unlock()
        }
        .sheet(isPresented: $showMoreControls) {
            PlayerMoreControlsView()
                .environmentObject(player)
                .environmentObject(library)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showCaptionPanel) {
            CaptionPanel()
                .presentationDetents(player.state.subtitleURL == nil ? [.medium, .large] : [.large])
                .presentationDragIndicator(.visible)
        }
        .onChange(of: showCaptionPanel) { _, opened in
            if opened { cancelGesture() }
            scheduleControlsAutoHide()
        }
        .sheet(isPresented: $showSubtitlePicker) {
            SubtitlePickerView(startDirectory: library.defaultSubtitleDirectory(for: player.state.sourceURL)) { item in
                library.importSubtitle(from: item.url, player: player)
                showSubtitlePicker = false
            }
            .environmentObject(library)
        }
        .onChange(of: showMoreControls) { _, newValue in
            newValue ? cancelControlsAutoHide() : scheduleControlsAutoHide()
        }
        .onChange(of: showSleepTimer) { _, newValue in
            newValue ? cancelControlsAutoHide() : scheduleControlsAutoHide()
        }
        .onChange(of: player.state.isPlaying) { _, _ in
            scheduleControlsAutoHide()
        }
        .animation(nil, value: showControls)
        .animation(nil, value: isInterfaceLocked)
        .animation(nil, value: showSubtitleTools)
        .animation(nil, value: showMoreControls)
    }

    private func effectiveSafeArea(_ proxySafeArea: EdgeInsets, size: CGSize) -> EdgeInsets {
        let windowInsets = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }?
            .windows
            .first { $0.isKeyWindow }?
            .safeAreaInsets ?? .zero
        let isPortrait = size.height >= size.width

        return EdgeInsets(
            top: max(proxySafeArea.top, windowInsets.top, isPortrait ? 64 : 8),
            leading: max(proxySafeArea.leading, windowInsets.left, isPortrait ? 0 : 44),
            bottom: max(proxySafeArea.bottom, windowInsets.bottom, isPortrait ? 34 : 21),
            trailing: max(proxySafeArea.trailing, windowInsets.right, isPortrait ? 0 : 44)
        )
    }

    @ViewBuilder
    private func subtitleLayer(size: CGSize, safeArea: EdgeInsets) -> some View {
        if !player.activePrimary.isEmpty || !player.activeSecondary.isEmpty {
            let visible = showControls && !isInterfaceLocked && !showSubtitleTools
            let scale = CGFloat(player.state.subtitleFontScale)
            let top = max(safeArea.top, visible ? topBarHeight : 0)
            let panelHeight = showSubtitleTools ? subtitleToolsHeight(size: size, safeArea: safeArea) : 0
            let bottom = max(safeArea.bottom + panelHeight + 8, visible ? bottomBarHeight : 0)
            let available = max(1, size.height - top - bottom)
            let actualScale = min(scale, available / max(captionHeight, 1))
            let height = captionHeight * actualScale
            // Leave room for the floating lock button beside long lines in landscape.
            let margin: CGFloat = visible && size.width > size.height ? 70 : 24
            let width = max(1, size.width - safeArea.leading - safeArea.trailing - 2 * margin)
            let desired = bottom + 20 + CGFloat(player.state.subtitleVerticalOffset)
            let inset = min(max(bottom, desired), max(bottom, size.height - top - height))
            SubtitleOverlayView(primary: player.activePrimary, secondary: player.activeSecondary)
                .frame(width: width / max(1, scale))
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { captionHeight = $0 }
                .scaleEffect(actualScale)
                .position(x: size.width / 2, y: size.height - inset - height / 2)
                .allowsHitTesting(false)
        }
    }

    private func controlOverlay(safeArea: EdgeInsets, size: CGSize) -> some View {
        let isLandscape = size.width > size.height
        return ZStack(alignment: .topLeading) {
            VStack(spacing: 0) {
                topBar(safeArea: safeArea, isLandscape: isLandscape)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { topBarHeight = $0 }

                Spacer(minLength: 0)

                bottomBar(safeArea: safeArea, isLandscape: isLandscape)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { bottomBarHeight = $0 }
            }

            floatingLockButton(safeArea: safeArea, size: size, isLandscape: isLandscape, isLocked: isInterfaceLocked)
        }
        .foregroundStyle(.white)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .opacity(0.35 + contentProgress * 0.65)
    }

    private func lockedOverlay(safeArea: EdgeInsets, size: CGSize) -> some View {
        let isLandscape = size.width > size.height
        return ZStack(alignment: .topLeading) {
            lockedTapLayer
            if lockedControlsVisible {
                floatingLockButton(
                    safeArea: safeArea,
                    size: size,
                    isLandscape: isLandscape,
                    isLocked: true
                )
            }
        }
    }

    private func topBar(safeArea: EdgeInsets, isLandscape: Bool) -> some View {
        HStack(spacing: 8) {
            overlayButton("xmark", isLandscape: isLandscape, action: close)
                .accessibilityLabel("关闭视频")
                .accessibilityIdentifier("video.close")

            Text(player.state.title)
                .font(isLandscape ? .caption.weight(.semibold) : .subheadline.weight(.semibold))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity)
                .allowsHitTesting(false)

            let hasCaptions = player.state.subtitlesEnabled && player.state.subtitleURL != nil
            overlayButton(hasCaptions ? "captions.bubble.fill" : "captions.bubble", isLandscape: isLandscape) {
                showCaptionPanel = true
            }
            .accessibilityLabel("字幕与语言")
            .accessibilityIdentifier("video.captions")

            overlayButton(player.state.sleepTimer.isActive ? "moon.fill" : "moon", isLandscape: isLandscape) {
                showSleepTimer = true
            }
            .accessibilityLabel("睡眠定时")
            .accessibilityIdentifier("video.sleep")

            Menu {
                Section("画面比例") {
                    ForEach(VideoDisplayMode.allCases) { mode in
                        Button {
                            player.setVideoDisplayMode(mode)
                            showHUD(.message(mode.title, systemImage: "rectangle.arrowtriangle.2.inward"))
                            scheduleHUDHide()
                            scheduleControlsAutoHide()
                        } label: {
                            Label(mode.title, systemImage: player.state.videoDisplayMode == mode ? "checkmark" : "rectangle")
                        }
                    }
                }

                Button {
                    showSubtitleTools = true
                    cancelControlsAutoHide()
                } label: {
                    Label("字幕快捷调整", systemImage: "captions.bubble")
                }

                Button {
                    showMoreControls = true
                } label: {
                    Label("播放选项", systemImage: "ellipsis")
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.title3.weight(.semibold))
                    .frame(width: 52, height: 52)
                    .background(.black.opacity(0.26), in: Circle())
                    .contentShape(Circle())
            }
            .accessibilityLabel("视频选项")
            .accessibilityIdentifier("video.options")
        }
        .padding(.leading, safeArea.leading + 18)
        .padding(.trailing, safeArea.trailing + 18)
        .padding(.top, isLandscape ? max(safeArea.top - 2, 2) : max(safeArea.top - 12, 6))
        .padding(.bottom, isLandscape ? 10 : 16)
        .background {
            LinearGradient(
                colors: [.black.opacity(0.62), .black.opacity(0.34), .clear],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea(edges: .top)
        }
    }

    private func floatingLockButton(safeArea: EdgeInsets, size: CGSize, isLandscape: Bool, isLocked: Bool) -> some View {
        let topOffset = isLandscape
            ? max((size.height - 44) / 2, safeArea.top + 72)
            : max(safeArea.top + size.height * 0.34, 260)

        return Button {
            isLocked ? unlockInterface() : lockInterface()
        } label: {
            Image(systemName: isLocked ? "lock.fill" : "lock.open")
                .font(.system(size: isLandscape ? 18 : 20, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: isLandscape ? 44 : 52, height: isLandscape ? 44 : 52)
                .background(.black.opacity(0.34), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(isLocked ? "video.unlock" : "video.lock")
        .accessibilityLabel(L10n.string(isLocked ? "解锁播放器界面" : "锁定播放器界面"))
        .padding(.leading, safeArea.leading + 18)
        .padding(.top, topOffset)
    }

    private var lockedTapLayer: some View {
        Color.clear
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .onTapGesture {
                toggleLockButtonVisibility()
            }
    }

    private func bottomBar(safeArea: EdgeInsets, isLandscape: Bool) -> some View {
        VStack(spacing: isLandscape ? 10 : 18) {
            PlaybackTimeline(
                isVideo: true,
                onEditingBegan: { hideControlsTask?.cancel() },
                onEditingEnded: { scheduleControlsAutoHide() }
            )
            transportControls(isLandscape: isLandscape)
        }
        .padding(.leading, safeArea.leading + (isLandscape ? 18 : 24))
        .padding(.trailing, safeArea.trailing + (isLandscape ? 18 : 24))
        .padding(.top, isLandscape ? 14 : 34)
        .padding(.bottom, max(safeArea.bottom + (isLandscape ? 10 : 16), isLandscape ? 16 : 28))
        .background {
            LinearGradient(
                colors: [.clear, .black.opacity(0.40), .black.opacity(0.72)],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea(edges: .bottom)
        }
    }

    private func transportControls(isLandscape: Bool) -> some View {
        ViewThatFits(in: .horizontal) {
            videoTransportRow(isLandscape: isLandscape, includesUtilities: true)
                .frame(minWidth: isLandscape ? 486 : 368)

            VStack(spacing: 8) {
                videoTransportRow(isLandscape: isLandscape, includesUtilities: false)
                compactVideoUtilityControls(isLandscape: isLandscape)
            }
        }
    }

    private func videoTransportRow(isLandscape: Bool, includesUtilities: Bool) -> some View {
        HStack(spacing: 0) {
            HStack(spacing: isLandscape ? 18 : 6) {
                if includesUtilities {
                    videoUtilityButton(
                        "pip.enter",
                        iconSize: isLandscape ? 19 : 18,
                        isLandscape: isLandscape,
                        isEnabled: player.canStartPictureInPicture()
                    ) {
                        player.togglePictureInPicture()
                        scheduleControlsAutoHide()
                    }
                    .accessibilityLabel("画中画")
                }

                videoTransportButton("backward.end.fill", iconSize: isLandscape ? 18 : 18, isLandscape: isLandscape) {
                    player.playPreviousItem()
                    scheduleControlsAutoHide()
                }

                videoTransportButton("gobackward", iconSize: isLandscape ? 22 : 22, isLandscape: isLandscape) {
                    skipBackwardWithFeedback()
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.trailing, isLandscape ? 6 : 0)

            Button {
                player.togglePlay()
                scheduleControlsAutoHide()
            } label: {
                ZStack {
                    if player.state.playbackPhase == .buffering {
                        ProgressView()
                            .tint(.white)
                    } else {
                        Image(systemName: player.state.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: isLandscape ? 26 : 38, weight: .semibold))
                    }
                }
                .frame(width: isLandscape ? 110 : 74, height: isLandscape ? 44 : 74)
                .background(.white.opacity(0.20), in: RoundedRectangle(cornerRadius: isLandscape ? 14 : 37, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: isLandscape ? 14 : 37, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(player.state.playPauseLabel)
            .accessibilityIdentifier("video.playPause")
            .frame(width: isLandscape ? 118 : 80)
            .padding(.horizontal, isLandscape ? 4 : 0)

            HStack(spacing: isLandscape ? 18 : 6) {
                videoTransportButton("goforward", iconSize: isLandscape ? 22 : 22, isLandscape: isLandscape) {
                    skipForwardWithFeedback()
                }

                videoTransportButton("forward.end.fill", iconSize: isLandscape ? 18 : 18, isLandscape: isLandscape) {
                    player.playNextItem()
                    scheduleControlsAutoHide()
                }

                if includesUtilities {
                    videoUtilityButton(
                        player.state.playbackMode.systemImage,
                        iconSize: isLandscape ? 19 : 18,
                        isLandscape: isLandscape,
                        isEnabled: player.state.sourceURL != nil
                    ) {
                        cycleVideoPlaybackMode()
                    }
                    .accessibilityLabel(player.state.playbackMode.title)
                    .contentTransition(.symbolEffect(.replace))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, isLandscape ? 6 : 0)
        }
    }

    private func compactVideoUtilityControls(isLandscape: Bool) -> some View {
        HStack(spacing: 12) {
            videoUtilityLabelButton(
                title: L10n.string("画中画"),
                systemImage: "pip.enter",
                isEnabled: player.canStartPictureInPicture()
            ) {
                player.togglePictureInPicture()
                scheduleControlsAutoHide()
            }

            videoUtilityLabelButton(
                title: player.state.playbackMode.title,
                systemImage: player.state.playbackMode.systemImage,
                isEnabled: player.state.sourceURL != nil
            ) {
                cycleVideoPlaybackMode()
            }
        }
        .frame(maxWidth: isLandscape ? 420 : .infinity)
    }

    private func cycleVideoPlaybackMode() {
        player.cyclePlaybackMode()
        showHUD(.message(player.state.playbackMode.title, systemImage: player.state.playbackMode.systemImage))
        scheduleHUDHide()
        scheduleControlsAutoHide()
    }

    private func subtitleToolsHeight(size: CGSize, safeArea: EdgeInsets) -> CGFloat {
        let available = size.height - safeArea.top - safeArea.bottom
        return min(410, max(124, available - 90))
    }

    private var subtitleTools: some View {
        VStack(spacing: 10) {
            HStack {
                Label("字幕", systemImage: "captions.bubble")
                    .font(.headline)
                Spacer()
                Button {
                    showSubtitleTools = false
                    scheduleControlsAutoHide()
                } label: {
                    Image(systemName: "xmark")
                        .font(.subheadline.weight(.bold))
                        .frame(width: 44, height: 44)
                        .background(.white.opacity(0.14), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭字幕调整")
            }

            ScrollView {
                VStack(spacing: 16) {
                    Toggle("显示字幕", isOn: Binding(
                        get: { player.state.subtitlesEnabled },
                        set: { _ in player.toggleSubtitlesEnabled() }
                    ))
                    .tint(.blue)

                    Button {
                        showSubtitlePicker = true
                    } label: {
                        HStack {
                            Label(player.state.subtitleURL?.lastPathComponent ?? L10n.string("选择外挂字幕"), systemImage: "folder")
                                .lineLimit(1)
                            Spacer()
                            Image(systemName: "chevron.right")
                        }
                    }
                    .buttonStyle(.plain)

                    HStack(spacing: 12) {
                        Button("-0.1s") { player.nudgeSubtitle(-0.1) }
                        Text(String(format: "%+.1fs", player.state.subtitleOffset))
                            .font(.headline.monospacedDigit())
                            .frame(maxWidth: .infinity)
                        Button("+0.1s") { player.nudgeSubtitle(0.1) }
                        Button {
                            player.resetSubtitleOffset()
                        } label: {
                            Image(systemName: "arrow.counterclockwise")
                        }
                    }
                    .buttonStyle(.bordered)

                    VStack(alignment: .leading, spacing: 8) {
                        Text("字号")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.72))
                        Slider(
                            value: Binding(
                                get: { player.state.subtitleFontScale },
                                set: { player.setSubtitleFontScale($0) }
                            ),
                            in: 0.75...1.8
                        )
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("位置")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.72))
                        Slider(
                            value: Binding(
                                get: { player.state.subtitleVerticalOffset },
                                set: { player.setSubtitleVerticalOffset($0) }
                            ),
                            in: -120...120
                        )
                        .accessibilityIdentifier("subtitle.position")
                    }
                }
                .padding(.horizontal, 3)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .foregroundStyle(.white)
        .padding(16)
        .background(.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func interactionLayer(in size: CGSize, safeArea: EdgeInsets) -> some View {
        let topExclusion = showControls ? max(safeArea.top, topBarHeight) : 0
        let bottomExclusion = showControls ? max(safeArea.bottom, bottomBarHeight) : 0

        return VideoInteractionCaptureView(
            excludedTopHeight: topExclusion,
            excludedBottomHeight: bottomExclusion,
            onSingleTap: {
                toggleControls()
            },
            onLeftDoubleTap: {
                skipBackwardWithFeedback()
            },
            onRightDoubleTap: {
                skipForwardWithFeedback()
            },
            onPanChanged: { startLocation, translation in
                handleDragChanged(startLocation: startLocation, translation: translation, size: size)
            },
            onPanEnded: { _, _ in
                handleDragEnded()
            },
            onPanCancelled: {
                cancelGesture()
                scheduleControlsAutoHide()
            }
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
    }

    private func handleDragChanged(startLocation: CGPoint, translation: CGSize, size: CGSize) {
        guard !isInterfaceLocked else { return }
        cancelControlsAutoHide()
        if gestureMode == nil {
            let horizontal = abs(translation.width)
            let vertical = abs(translation.height)
            guard max(horizontal, vertical) >= 12 else { return }
            gestureMedia = player.activeDurationToken
            if horizontal > vertical {
                guard VideoSeekGestureDecision.allowsSeek(hasKnownDuration: player.state.hasKnownDuration) else {
                    showHUD(.message("时长不可用", systemImage: "clock.badge.exclamationmark"))
                    scheduleHUDHide()
                    return
                }
                gestureMode = .seek
                gestureStartTime = player.state.currentTime
                gestureTargetTime = gestureStartTime
            } else {
                gestureMode = startLocation.x < size.width / 2 ? .brightness : .volume
                gestureStartVolume = player.state.volume
                gestureStartBrightness = UIScreen.main.brightness
            }
        }

        switch gestureMode {
        case .seek:
            let sensitivity = min(max(player.state.duration / 3600, 0.03), 0.16)
            let delta = TimeInterval(translation.width) * sensitivity
            gestureTargetTime = min(max(gestureStartTime + delta, 0), max(player.state.duration, 0))
            PlaybackSeekFeedbackOverlay.show(
                target: gestureTargetTime,
                duration: player.state.duration,
                delta: gestureTargetTime - gestureStartTime
            )
        case .brightness:
            let next = min(max(gestureStartBrightness - translation.height / max(size.height, 1), 0), 1)
            UIScreen.main.brightness = next
            showHUD(.level(title: "亮度", systemImage: "sun.max.fill", value: Double(next)))
        case .volume:
            let next = min(max(Double(gestureStartVolume) - Double(translation.height / max(size.height, 1)), 0), 1)
            player.setVolume(Float(next))
            showHUD(.level(title: "音量", systemImage: "speaker.wave.2.fill", value: next))
        case nil:
            break
        }
    }

    private func cancelGesture() {
        gestureMode = nil
        gestureMedia = nil
        cancelHUDHide()
        hud = nil
        PlaybackSeekFeedbackOverlay.dismiss()
    }

    private func handleDragEnded() {
        guard !isInterfaceLocked, !showSubtitleTools, gestureMedia == player.activeDurationToken else {
            cancelGesture()
            scheduleControlsAutoHide()
            return
        }
        gestureMedia = nil
        let completedMode = gestureMode
        if completedMode == .seek, player.state.hasKnownDuration {
            player.seek(to: gestureTargetTime)
        }
        gestureMode = nil
        if completedMode == .seek {
            PlaybackSeekFeedbackOverlay.dismiss(after: 0.55)
        } else {
            scheduleHUDHide()
        }
        scheduleControlsAutoHide()
    }

    private func toggleControls() {
        guard !isInterfaceLocked else { return }
        guard !showMoreControls, !showSubtitleTools else { return }
        let now = CACurrentMediaTime()
        guard now - lastControlTapTime > 0.18 else { return }
        lastControlTapTime = now

        if showControls {
            hideVideoControls()
        } else {
            showVideoControls()
        }
    }

    private func lockInterface() {
        cancelGesture()
        cancelControlsAutoHide()
        cancelLockedControlsAutoHide()
        cancelHUDHide()
        OrientationManager.shared.lockToCurrentOrientation()
        withAnimation(.easeInOut(duration: 0.2)) {
            isInterfaceLocked = true
            showControls = false
            showSubtitleTools = false
            showMoreControls = false
            lockedControlsVisible = true
            hud = nil
        }
        scheduleLockedControlsAutoHide()
    }

    private func unlockInterface() {
        cancelLockedControlsAutoHide()
        OrientationManager.shared.unlock()
        withAnimation(.easeInOut(duration: 0.2)) {
            isInterfaceLocked = false
            showControls = true
            lockedControlsVisible = true
        }
        scheduleControlsAutoHide()
    }

    private func skipWithFeedback(_ seconds: TimeInterval) {
        player.skip(seconds)
        showHUD(.skip(seconds))
        scheduleHUDHide()
        scheduleControlsAutoHide()
    }

    private func showVideoControls() {
        cancelControlsAutoHide()
        withAnimation(.easeInOut(duration: 0.2)) {
            showControls = true
        }
        scheduleControlsAutoHide()
    }

    private func hideVideoControls() {
        cancelControlsAutoHide()
        withAnimation(.easeInOut(duration: 0.18)) {
            showControls = false
        }
    }

    private func skipForwardWithFeedback() {
        skipWithFeedback(settings.skipForwardSeconds)
    }

    private func skipBackwardWithFeedback() {
        skipWithFeedback(-settings.skipBackwardSeconds)
    }

    private func showHUD(_ next: VideoHUD) {
        cancelHUDHide()
        withAnimation(.easeInOut(duration: 0.16)) {
            hud = next
        }
    }

    private func cancelHUDHide() {
        hudHideToken &+= 1
        hudTask?.cancel()
        hudTask = nil
    }

    private func scheduleHUDHide() {
        cancelHUDHide()
        let token = hudHideToken
        hudTask = Task {
            try? await Task.sleep(for: .seconds(0.9))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard !Task.isCancelled else { return }
                guard hudHideToken == token else { return }
                withAnimation(.easeInOut(duration: 0.18)) {
                    hud = nil
                }
            }
        }
    }

    private func cancelControlsAutoHide() {
        controlsAutoHideToken &+= 1
        hideControlsTask?.cancel()
        hideControlsTask = nil
    }

    private func scheduleControlsAutoHide() {
        cancelControlsAutoHide()
        guard !isInterfaceLocked else {
            scheduleLockedControlsAutoHide()
            return
        }
        guard settings.autoHideVideoControls, player.state.isPlaying, showControls,
              !showMoreControls, !showCaptionPanel, !showSubtitleTools, !showSleepTimer else { return }
        let token = controlsAutoHideToken
        hideControlsTask = Task {
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard !Task.isCancelled else { return }
                guard controlsAutoHideToken == token else { return }
                guard player.state.isPlaying, !isInterfaceLocked, !showMoreControls,
                      !showCaptionPanel, !showSubtitleTools, !showSleepTimer else { return }
                withAnimation(.easeInOut(duration: 0.24)) {
                    showControls = false
                }
            }
        }
    }

    private func toggleLockButtonVisibility() {
        guard isInterfaceLocked else {
            lockInterface()
            return
        }
        withAnimation(.easeInOut(duration: 0.2)) {
            lockedControlsVisible.toggle()
        }
        if lockedControlsVisible {
            scheduleLockedControlsAutoHide()
        } else {
            cancelLockedControlsAutoHide()
        }
    }

    private func cancelLockedControlsAutoHide() {
        lockedControlsAutoHideToken &+= 1
        hideLockedControlsTask?.cancel()
        hideLockedControlsTask = nil
    }

    private func scheduleLockedControlsAutoHide() {
        cancelLockedControlsAutoHide()
        guard isInterfaceLocked, lockedControlsVisible else { return }
        let token = lockedControlsAutoHideToken
        hideLockedControlsTask = Task {
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard !Task.isCancelled else { return }
                guard lockedControlsAutoHideToken == token else { return }
                guard isInterfaceLocked, lockedControlsVisible else { return }
                withAnimation(.easeInOut(duration: 0.24)) {
                    lockedControlsVisible = false
                }
            }
        }
    }

    private func videoTransportButton(_ systemName: String, iconSize: CGFloat, isLandscape: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: iconSize, weight: .semibold))
                .frame(width: isLandscape ? 48 : 44, height: isLandscape ? 48 : 44)
                .background(.white.opacity(isLandscape ? 0.16 : 0.0), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
    }

    private func videoUtilityButton(
        _ systemName: String,
        iconSize: CGFloat,
        isLandscape: Bool,
        isEnabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: iconSize, weight: .semibold))
                .foregroundStyle(.white.opacity(isEnabled ? 1 : 0.38))
                .frame(width: isLandscape ? 48 : 44, height: isLandscape ? 48 : 44)
                .background(.white.opacity(isLandscape ? 0.16 : 0), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
    }

    private func videoUtilityLabelButton(
        title: String,
        systemImage: String,
        isEnabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white.opacity(isEnabled ? 1 : 0.38))
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .contentShape(Rectangle())
                .contentTransition(.symbolEffect(.replace))
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
    }

    private func overlayButton(_ systemName: String, isLandscape: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: isLandscape ? 18 : 21, weight: .semibold))
                .frame(width: isLandscape ? 44 : 52, height: isLandscape ? 44 : 52)
                .background(.black.opacity(0.26), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
    }
}

private enum VideoGestureMode {
    case seek
    case brightness
    case volume
}

private enum VideoHUD: Equatable {
    case skip(TimeInterval)
    case level(title: String, systemImage: String, value: Double)
    case message(String, systemImage: String)
}

private struct VideoHUDView: View {
    let hud: VideoHUD

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: iconName)
                .font(.title.weight(.semibold))

            Text(primaryText)
                .font(.headline.monospacedDigit())

            if let secondaryText {
                Text(secondaryText)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.76))
            }

            if let level {
                ProgressView(value: level)
                    .tint(.white)
                    .frame(width: 140)
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 22)
        .padding(.vertical, 16)
        .background(.black.opacity(0.64), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var iconName: String {
        switch hud {
        case .skip(let seconds):
            seconds < 0 ? "gobackward" : "goforward"
        case .level(_, let systemImage, _), .message(_, let systemImage):
            systemImage
        }
    }

    private var primaryText: String {
        switch hud {
        case .skip(let seconds):
            PlaybackFeedbackFormatter.skipText(for: seconds)
        case .level(let title, _, let value):
            "\(title) \(Int((value * 100).rounded()))%"
        case .message(let text, _):
            text
        }
    }

    private var secondaryText: String? {
        nil
    }

    private var level: Double? {
        if case .level(_, _, let value) = hud {
            return value
        }
        return nil
    }

}
