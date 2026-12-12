import SwiftUI

struct MiniPlayerView: View {
    enum Style {
        case wide
        case compact
    }

    @EnvironmentObject private var player: PlayerViewModel
    @EnvironmentObject private var settings: AppSettings
    let style: Style
    let expand: () -> Void

    var body: some View {
        HStack(spacing: style == .wide ? 12 : 8) {
            Button(action: expand) {
                HStack(spacing: style == .wide ? 12 : 8) {
                    artwork

                    VStack(alignment: .leading, spacing: 2) {
                        Text(settings.privateDisplay ? "Whisper" : player.state.title)
                            .font((style == .wide ? Font.subheadline : Font.caption).weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .animation(.easeInOut(duration: 0.18), value: style)
                        if style == .wide {
                            Text(settings.privateDisplay ? "" : (player.state.activeSubtitle?.text ?? player.statusMessage ?? subtitleStatus))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .transition(.opacity.combined(with: .offset(y: 3)))
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(player.state.sourceURL == nil)
            .accessibilityLabel(L10n.format("当前播放：%@", settings.privateDisplay ? "Whisper" : player.state.title))
            .accessibilityIdentifier("mini.expand")

            Button {
                player.togglePlay()
            } label: {
                ZStack {
                    if player.state.playbackPhase == .buffering {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: player.state.isPlaying ? "pause.fill" : "play.fill")
                            .font(style == .wide ? .title3 : .headline)
                    }
                }
                .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .disabled(player.state.sourceURL == nil)
            .accessibilityLabel(player.state.playPauseLabel)
            .accessibilityIdentifier("mini.playPause")

            if style == .wide {
                Button {
                    player.skipForward()
                } label: {
                    Image(systemName: "goforward")
                        .font(.title3)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .disabled(player.state.sourceURL == nil)
                .accessibilityLabel("快进")
                .transition(.opacity.combined(with: .scale(scale: 0.9)))
            }
        }
        .padding(.horizontal, style == .wide ? 12 : 10)
        .padding(.vertical, style == .wide ? 5 : 4)
        .frame(height: 62)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(alignment: .bottom) {
            progressTrack
                .padding(.horizontal, style == .wide ? 18 : 14)
                .padding(.bottom, 4)
        }
        .clipShape(Capsule())
        .shadow(color: .black.opacity(0.12), radius: 18, y: 8)
        .animation(.interactiveSpring(response: 0.34, dampingFraction: 0.9, blendDuration: 0.08), value: style)
        .accessibilityElement(children: .contain)
    }

    private var progressTrack: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(player.state.sourceURL == nil ? 0 : 0.08))

                if player.state.hasKnownDuration {
                    Capsule()
                        .fill(Color.red)
                        .frame(width: progressWidth(totalWidth: proxy.size.width))
                } else if player.state.sourceURL != nil && player.state.playbackPhase != .failed {
                    ProgressView()
                        .progressViewStyle(.linear)
                        .tint(.red)
                        .frame(maxWidth: .infinity)
                        .accessibilityLabel("正在获取媒体时长")
                }
            }
            .clipShape(Capsule())
        }
        .frame(height: 2)
        .allowsHitTesting(false)
    }

    private var artwork: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [Color.red.opacity(0.82), Color.orange.opacity(0.72)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
            if !settings.privateDisplay, let artwork = player.artwork {
                Image(uiImage: artwork)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: mediaIconName)
                    .font(.headline)
                    .foregroundStyle(.white)
            }
        }
        .frame(width: style == .wide ? 42 : 36, height: style == .wide ? 42 : 36)
        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .contentTransition(.opacity)
    }

    private var mediaIconName: String {
        guard player.state.sourceURL != nil else { return "music.note" }
        return player.state.isVideo ? "film.fill" : "waveform"
    }

    private var subtitleStatus: String {
        if player.state.sourceURL == nil {
            return L10n.string("选择一个文件开始播放")
        }
        if player.state.playbackPhase == .failed { return L10n.string("播放失败，点按重试") }
        return L10n.string(player.state.subtitleURL == nil ? "未加载字幕" : "字幕已加载")
    }

    private func progressWidth(totalWidth: CGFloat) -> CGFloat {
        guard player.state.hasKnownDuration else { return 0 }
        let progress = min(max(player.state.currentTime / player.state.duration, 0), 1)
        return totalWidth * progress
    }
}
