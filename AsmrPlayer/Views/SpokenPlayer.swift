import SwiftUI

struct SpokenPlayer: View {
    @EnvironmentObject private var player: PlayerViewModel
    @AppStorage("audio.reading") private var reading = false
    @State private var more = false
    @State private var save = false
    @State private var collection = false
    @State private var transcriptSearch = false
    @State private var captions = false
    @State private var options = false
    let close: () -> Void
    let progress: CGFloat
    let openSleepTimer: () -> Void

    var body: some View {
        NavigationStack {
            GeometryReader { proxy in
                Group {
                    if proxy.size.height < 450 && proxy.size.width > 630 {
                        HStack(spacing: 24) {
                            content
                                .frame(maxWidth: .infinity)
                            transport(compact: true)
                                .frame(width: min(438, max(388, proxy.size.width * 0.55)))
                        }
                    } else {
                        VStack(spacing: 8) {
                            content
                            transport(compact: proxy.size.height < 490)
                        }
                    }
                }
                .padding(.horizontal, proxy.size.width < 360 ? 12 : 20).padding(.bottom, 8)
                .frame(maxWidth: BottomChromeMetrics.maximumContentWidth)
                .frame(maxWidth: .infinity)
            }
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(action: close) { Image(systemName: "chevron.down") }.accessibilityLabel("收起播放器")
                }
                ToolbarItem(placement: .principal) {
                    HStack(spacing: 0) {
                        pageButton("封面", page: false)
                        pageButton("听读", page: true)
                    }
                    .background(.quaternary, in: Capsule())
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("播放界面")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(action: openSleepTimer) {
                        Image(systemName: player.state.sleepTimer.isActive ? "moon.fill" : "moon")
                    }.accessibilityLabel("睡眠定时").accessibilityIdentifier("read.sleep")
                }
                ToolbarItem(placement: .primaryAction) {
                    Button { options = true } label: { Image(systemName: "captions.bubble") }
                        .accessibilityLabel("听读选项").accessibilityIdentifier("read.options")
                        .confirmationDialog("听读选项", isPresented: $options) {
                            Button("搜索台词") { transcriptSearch = true }
                            Button("字幕与语言") { captions = true }
                            if player.secondaryURL != nil {
                                Button("交换主副字幕") { player.swapCaptions() }
                                Button(player.hiddenCaption == nil ? "暂时隐藏副字幕" : "恢复隐藏的字幕") {
                                    if let url = player.hiddenCaption ?? player.secondaryURL { player.toggleCaptionVisibility(url) }
                                }
                            }
                            if player.listenBack != nil { Button("从这里继续") { player.continueListeningHere() } }
                            Button("播放选项") { more = true }
                            Button("取消", role: .cancel) {}
                        }
                }
            }
        }
        .sheet(isPresented: $collection) { ClipCollection() }
        .sheet(isPresented: $save) { ClipEditor(file: player.state.sourceURL, clip: nil) }
        .sheet(isPresented: $more) { PlayerMoreControlsView() }
        .sheet(isPresented: $transcriptSearch) { TranscriptSearch() }
        .sheet(isPresented: $captions) { CaptionPanel() }
    }

    private func pageButton(_ title: LocalizedStringKey, page: Bool) -> some View {
        Button { reading = page } label: {
            Text(title).font(.subheadline.weight(reading == page ? .semibold : .regular))
                .lineLimit(1).minimumScaleFactor(0.72)
                .padding(.horizontal, 9).frame(minWidth: 54, minHeight: 36)
                .background(reading == page ? Color(uiColor: .systemBackground) : .clear, in: Capsule())
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(reading == page ? .isSelected : [])
    }

    @ViewBuilder
    private var content: some View {
        if reading {
            ReadingRows()
        } else {
            GeometryReader { area in
                let captions = player.state.subtitlesEnabled && player.state.subtitleURL != nil
                let reserve: CGFloat = captions ? (player.secondaryURL == nil ? 82 : 110) : 0
                ScrollView {
                    VStack(spacing: 8) {
                        NowPlayingView(contentProgress: progress, height: max(130, min(area.size.height - reserve, 370)))
                            .clipShape(.rect(cornerRadius: 20))
                        if captions { BilingualOverlay() }
                    }
                }
            }
        }
    }

    private func transport(compact: Bool) -> some View {
        VStack(spacing: 8) {
            HStack(spacing: 4) {
                if let previous = player.listenBack {
                    Button { player.goBackToListening() } label: {
                        Label(MediaMetadataFormatter.time(previous.position), systemImage: "arrow.uturn.backward")
                    }.accessibilityIdentifier("read.return")
                }
                if reading {
                    Button { player.jumpLine(forward: false) } label: {
                        Label("上一句", systemImage: "backward.frame")
                    }
                    Button { player.jumpLine(forward: true) } label: {
                        Label("下一句", systemImage: "forward.frame")
                    }
                }
                if player.clipRange != nil {
                    Button { player.clearClip() } label: { Label("退出片段", systemImage: "repeat.1.circle.fill") }
                } else if let cue = player.currentLine {
                    Button { player.listen(cue, repeating: true) } label: {
                        Label("单句循环", systemImage: "repeat.1")
                    }
                }
                Spacer(minLength: 0)
                Button { save = true } label: { Label("收藏片段", systemImage: "bookmark") }
                    .disabled(!player.state.hasKnownDuration).accessibilityIdentifier("read.bookmark")
                Button { collection = true } label: { Label("片段歌单", systemImage: "book.closed") }
                    .accessibilityIdentifier("read.clips")
            }
            .labelStyle(.iconOnly).buttonStyle(ReadingControlStyle())
            .frame(minHeight: 44)
            PlayerControlsView(compact: compact)
        }
    }
}

private struct ReadingControlStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 17, weight: .medium))
            .foregroundStyle(.tint)
            .frame(width: 40, height: 34)
            .background(.tint.opacity(configuration.isPressed ? 0.24 : 0.08), in: Capsule())
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
    }
}

private struct ReadingRows: View {
    @EnvironmentObject private var player: PlayerViewModel
    @State private var following = true
    @State private var start: SubtitleCue?
    @State private var bookmark: SubtitleCue?
    @State private var picker = false
    @EnvironmentObject private var settings: AppSettings
    @ScaledMetric private var size: CGFloat = 17
    private var focus: UUID? {
        (player.activePrimary + player.activeSecondary).max { $0.start < $1.start }?.id
    }
    var body: some View {
        VStack(spacing: 4) {
            Text(player.state.title).font(.subheadline.weight(.medium)).lineLimit(1).foregroundStyle(.secondary)
            if player.subtitles.isEmpty || !player.state.subtitlesEnabled {
                Button(player.subtitles.isEmpty ? "加载字幕文件" : "显示字幕") {
                    if player.subtitles.isEmpty { picker = true } else { player.setSubtitlesEnabled(true) }
                }.frame(maxHeight: .infinity)
            } else {
                if let first = start {
                    Button("点选结束句，或取消") { start = nil }.id(first.id)
                }
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(player.subtitles) { row in
                                let active = (row.secondary ? player.activeSecondary : player.activePrimary).contains { $0.id == row.id }
                                Button {
                                    if let from = start {
                                        player.listen(from.start < row.start ? from : row,
                                                      through: from.end > row.end ? from : row, repeating: true)
                                        start = nil
                                    } else { player.listen(row) }
                                    following = true
                                } label: {
                                    VStack(spacing: 5) {
                                        HStack(spacing: 6) {
                                            Text(MediaMetadataFormatter.time(row.start))
                                            if player.secondaryURL != nil {
                                                Text(row.secondary ? "副字幕" : "主字幕")
                                            }
                                        }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                        Text(row.text)
                                            .font(settings.readingFont(size: size, secondary: row.secondary, active: active))
                                            .fixedSize(horizontal: false, vertical: true)
                                            .multilineTextAlignment(.center)
                                            .foregroundStyle(active ? Color.primary : .secondary)
                                    }.padding(.vertical, 10).frame(maxWidth: .infinity)
                                        .background(.tint.opacity(active ? 0.13 : 0), in: .rect(cornerRadius: 14))
                                        .contentShape(Rectangle())
                                }.buttonStyle(.plain).id(row.id)
                                    .contextMenu {
                                        Button("收藏片段") { bookmark = row }
                                        Button("单句循环") { player.listen(row, repeating: true) }
                                        Button("从这句开始循环") { start = row; following = false }
                                    }
                            }
                        }
                    }
                    .simultaneousGesture(DragGesture(minimumDistance: 12).onChanged { _ in following = false })
                    .onChange(of: focus, initial: true) { _, id in
                        guard following, let id else { return }
                        withAnimation(.easeInOut(duration: 0.22)) { proxy.scrollTo(id, anchor: .center) }
                    }
                    .overlay(alignment: .bottom) {
                        if !following && start == nil {
                            Button("回到当前句") {
                                following = true
                                let id = focus ?? SpokenTimeline.destination(
                                    player.subtitles, now: player.state.currentTime, forward: false)?.id
                                if let id { proxy.scrollTo(id, anchor: .center) }
                            }.buttonStyle(.borderedProminent)
                        }
                    }
                }
            }
        }
        .onChange(of: player.state.sourceURL) { _, _ in following = true; start = nil }
        .onChange(of: player.state.subtitleURL) { _, _ in start = nil; following = true }
        .onChange(of: player.secondaryURL) { _, _ in start = nil; following = true }
        .onChange(of: player.hiddenCaption) { _, _ in start = nil }
        .onChange(of: player.captionOptions.secondOffset) { _, _ in start = nil }
        .onChange(of: player.state.subtitleOffset) { _, _ in start = nil }
        .sheet(item: $bookmark) { cue in ClipEditor(file: player.state.sourceURL, clip: nil, seed: cue) }
        .sheet(isPresented: $picker) { CaptionChoices(secondary: false) }
    }
}

private struct BilingualOverlay: View {
    @EnvironmentObject var player: PlayerViewModel
    @EnvironmentObject private var settings: AppSettings
    @ScaledMetric private var size: CGFloat = 17
    var body: some View {
        VStack(spacing: 5) {
            ForEach(player.activePrimary) { cue in
                Text(cue.text).font(settings.readingFont(size: size, secondary: false, active: true))
            }
            ForEach(player.activeSecondary) { cue in
                Text(cue.text).font(settings.readingFont(size: size, secondary: true, active: true)).foregroundStyle(.secondary)
            }
        }
        .foregroundStyle(.primary)
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity, minHeight: 40)
        .fixedSize(horizontal: false, vertical: true)
        .padding(10)
        .background(.thinMaterial, in: .rect(cornerRadius: 14))
        .opacity(player.currentLine == nil ? 0 : 1)
    }
}
