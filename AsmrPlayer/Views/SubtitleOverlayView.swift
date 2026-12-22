import SwiftUI

struct SubtitleOverlayView: View {
    @EnvironmentObject private var settings: AppSettings
    let primary: [SubtitleCue]
    let secondary: [SubtitleCue]

    var body: some View {
        VStack(spacing: 4) {
            if !primary.isEmpty {
                lines(primary, secondary: false)
            }
            if !secondary.isEmpty {
                lines(secondary, secondary: true)
            }
        }
        .multilineTextAlignment(.center)
        .lineLimit(3)
        .minimumScaleFactor(0.72)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .fixedSize(horizontal: false, vertical: true)
        .background(.black.opacity(0.58), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func lines(_ cues: [SubtitleCue], secondary: Bool) -> some View {
        Text(verbatim: cues.map(\.text).joined(separator: "\n"))
            .font(subtitleFont(secondary: secondary))
            .foregroundStyle(.white.opacity(secondary ? 0.9 : 1))
            .shadow(color: settings.subtitleShadowEnabled ? .black.opacity(0.72) : .clear, radius: 3, x: 0, y: 1)
            .shadow(color: settings.subtitleOutlineEnabled ? .black.opacity(0.65) : .clear, radius: 1, x: 0, y: 0)
            .accessibilityIdentifier(secondary ? "video.subtitle.secondary" : "video.subtitle.primary")
    }

    private func subtitleFont(secondary: Bool) -> Font {
        let weight: Font.Weight = settings.subtitleFontStyle == .bold ? .bold : .medium
        let style: Font.TextStyle = secondary ? .subheadline : .body
        switch settings.subtitleFont {
        case .system:
            return .system(style, weight: weight)
        case .rounded:
            return .system(style, design: .rounded, weight: weight)
        case .pingFang, .helveticaNeue, .avenirNext, .notoSans:
            return .custom(settings.subtitleFont.fontName ?? "HelveticaNeue", size: secondary ? 15 : 17, relativeTo: style)
                .weight(weight)
        }
    }
}
