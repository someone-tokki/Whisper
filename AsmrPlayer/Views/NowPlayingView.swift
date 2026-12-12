import SwiftUI

struct NowPlayingView: View {
    @EnvironmentObject private var player: PlayerViewModel
    let contentProgress: CGFloat
    let height: CGFloat
    @State private var gallery: VoiceWork?

    private var side: CGFloat {
        let allowance: CGFloat = player.state.remainingSleepTime == nil ? 134 : 174
        return max(48, min(164, height - allowance))
    }

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.06, green: 0.07, blue: 0.08),
                    Color(red: 0.11, green: 0.13, blue: 0.15),
                    Color(red: 0.09, green: 0.11, blue: 0.10)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()

            VStack(spacing: 10) {
                if let work = player.activeWork, !work.images.isEmpty {
                    Button { gallery = work } label: { artworkIcon }
                        .buttonStyle(.plain)
                        .accessibilityLabel("作品插画")
                        .accessibilityIdentifier("player.gallery")
                } else { artworkIcon }

                VStack(spacing: 8) {
                    titleText

                    Text(player.state.subtitleURL == nil ? (player.statusMessage ?? L10n.string("未加载字幕")) : player.state.subtitleURL?.lastPathComponent ?? "")
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.62))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .opacity(contentProgress)
                        .offset(y: 6 * (1 - contentProgress))
                }

                if let remaining = player.state.remainingSleepTime {
                    Label(L10n.format("睡眠定时 %@", MediaMetadataFormatter.time(remaining)), systemImage: "timer")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white.opacity(0.75))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(.white.opacity(0.10), in: Capsule())
                        .opacity(contentProgress)
                        .offset(y: 6 * (1 - contentProgress))
                }
            }
            .padding(14)
        }
        .frame(minHeight: height)
        .fullScreenCover(item: $gallery) { work in WorkGallery(work: work) }
    }

    @ViewBuilder
    private var artworkIcon: some View {
        if let artwork = player.artwork {
            Image(uiImage: artwork)
                .resizable()
                .scaledToFill()
                .frame(width: side, height: side)
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(.white.opacity(0.12), lineWidth: 1)
                }
                .shadow(color: .black.opacity(0.28), radius: 22, y: 10)
                .scaleEffect(0.96 + contentProgress * 0.04)
                .transition(.opacity.combined(with: .scale(scale: 0.94)))
                .accessibilityLabel("音频封面")
        } else {
            Image(systemName: player.state.isPlaying ? "waveform.circle.fill" : "moon.zzz.circle.fill")
                .font(.system(size: min(92, side), weight: .light))
                .foregroundStyle(.mint)
                .symbolEffect(.pulse, isActive: player.state.isPlaying)
                .scaleEffect(0.96 + contentProgress * 0.04)
        }
    }

    private var titleText: some View {
        Text(player.state.title)
            .font(.title2.weight(.semibold))
            .foregroundStyle(.white)
            .multilineTextAlignment(.center)
            .lineLimit(2)
            .minimumScaleFactor(0.7)
            .opacity(0.6 + contentProgress * 0.4)
    }
}
