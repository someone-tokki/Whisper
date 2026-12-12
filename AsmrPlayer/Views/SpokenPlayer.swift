import SwiftUI

struct SpokenPlayer: View {
    @EnvironmentObject private var player: PlayerViewModel
    @EnvironmentObject private var library: LibraryViewModel
    @AppStorage("audio.reading") private var reading = false
    @State private var bedtime = false
    @State private var more = false
    @State private var save = false
    @State private var collection = false
    @State private var transcriptSearch = false
    @State private var secondary = false
    let close: () -> Void
    let progress: CGFloat

    var body: some View {
        NavigationStack {
            GeometryReader { proxy in
                Group {
                    if proxy.size.height < 450 && proxy.size.width > 630 {
                        HStack(spacing: 24) {
                            content(height: min(300, proxy.size.height - 10))
                                .frame(maxWidth: .infinity)
                            transport(compact: true)
                                .frame(width: min(438, max(388, proxy.size.width * 0.55)))
                        }
                    } else {
                        VStack(spacing: 8) {
                            content(height: proxy.size.height * 0.48)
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
                    Picker("播放界面", selection: $reading) {
                        Text("封面").tag(false)
                        Text("听读").tag(true)
                    }.pickerStyle(.segmented).frame(maxWidth: 174)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { bedtime = true } label: {
                        Image(systemName: player.state.remainingSleepTime != nil || player.sleepBoundary != nil ? "moon.fill" : "moon")
                    }.accessibilityLabel("睡前").accessibilityIdentifier("read.sleep")
                }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button("搜索台词") { transcriptSearch = true }
                        Button("第二字幕") { secondary = true }.disabled(player.state.subtitleURL == nil)
                        if player.captionOptions.second != nil {
                            Button("关闭第二字幕") { player.setSecondary(nil) }
                            Button("第二字幕 +0.1s") { player.adjustSecondary(0.1) }
                            Button("第二字幕 −0.1s") { player.adjustSecondary(-0.1) }
                            Text(String(format: "%+.1f s", player.captionOptions.secondOffset))
                        }
                        if player.listenBack != nil {
                            Button("从这里继续") { player.continueListeningHere() }
                        }
                        Button("播放选项") { more = true }
                    } label: { Image(systemName: "captions.bubble") }
                    .accessibilityLabel("听读选项")
                }
            }
        }
        .fullScreenCover(isPresented: $bedtime) { BedtimeView() }
        .sheet(isPresented: $collection) { ClipCollection() }
        .sheet(isPresented: $save) { ClipEditor(file: player.state.sourceURL, clip: nil) }
        .sheet(isPresented: $more) { PlayerMoreControlsView() }
        .sheet(isPresented: $transcriptSearch) { TranscriptSearch() }
        .sheet(isPresented: $secondary) {
            SubtitlePickerView(startDirectory: library.defaultSubtitleDirectory(for: player.state.sourceURL)) {
                player.setSecondary($0.url)
                secondary = false
            }
        }
    }

    @ViewBuilder
    private func content(height: CGFloat) -> some View {
        if reading {
            ReadingRows()
        } else {
            ScrollView {
                NowPlayingView(contentProgress: progress, height: max(200, min(height, 370)))
                    .clipShape(.rect(cornerRadius: 20))
                SubtitleOverlayView(cue: player.state.activeSubtitle)
                    .padding(.vertical, 10)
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
                } else if let cue = player.state.activeSubtitle {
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
    @State private var picker = false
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
                                let active = player.state.activeSubtitle?.id == row.id
                                Button {
                                    if let from = start {
                                        player.listen(from.start < row.start ? from : row,
                                                      through: from.end > row.end ? from : row, repeating: true)
                                        start = nil
                                    } else { player.listen(row) }
                                    following = true
                                } label: {
                                    VStack(spacing: 5) {
                                        Text(MediaMetadataFormatter.time(max(0, row.start - player.state.subtitleOffset)))
                                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                        Text(row.text).font(.body.weight(active ? .semibold : .regular))
                                            .multilineTextAlignment(.center)
                                            .foregroundStyle(active ? Color.primary : .secondary)
                                    }.padding(.vertical, 10).frame(maxWidth: .infinity)
                                        .background(.tint.opacity(active ? 0.13 : 0), in: .rect(cornerRadius: 14))
                                        .contentShape(Rectangle())
                                }.buttonStyle(.plain).id(row.id)
                                    .contextMenu {
                                        Button("单句循环") { player.listen(row, repeating: true) }
                                        Button("从这句开始循环") { start = row; following = false }
                                    }
                            }
                        }
                    }
                    .simultaneousGesture(DragGesture(minimumDistance: 12).onChanged { _ in following = false })
                    .onChange(of: player.state.activeSubtitle?.id, initial: true) { _, id in
                        guard following, let id else { return }
                        withAnimation(.easeInOut(duration: 0.22)) { proxy.scrollTo(id, anchor: .center) }
                    }
                    .overlay(alignment: .bottom) {
                        if !following && start == nil {
                            Button("回到当前句") {
                                following = true
                                let id = player.state.activeSubtitle?.id ?? SpokenTimeline.destination(
                                    player.subtitles, now: player.state.currentTime + player.state.subtitleOffset, forward: false)?.id
                                if let id { proxy.scrollTo(id, anchor: .center) }
                            }.buttonStyle(.borderedProminent)
                        }
                    }
                }
            }
        }
        .onChange(of: player.state.sourceURL) { _, _ in following = true; start = nil }
        .sheet(isPresented: $picker) { PrimaryCaptionPicker() }
    }
}

private struct PrimaryCaptionPicker: View {
    @EnvironmentObject var player: PlayerViewModel
    @EnvironmentObject var library: LibraryViewModel
    @Environment(\.dismiss) var dismiss
    var body: some View {
        SubtitlePickerView(startDirectory: library.defaultSubtitleDirectory(for: player.state.sourceURL)) {
            library.importSubtitle(from: $0.url, player: player)
            player.setSubtitlesEnabled(true)
            dismiss()
        }
    }
}
