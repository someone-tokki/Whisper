import SwiftUI

struct LibraryView: View {
    @EnvironmentObject private var player: PlayerViewModel
    @EnvironmentObject private var library: LibraryViewModel
    @StateObject private var videoMetadata = VideoMetadataStore.shared
    @StateObject private var progressStore = PlaybackProgressStore.shared
    @Binding var compactChrome: Bool
    @State private var showCreateFolder = false
    @State private var newFolderName = ""
    @State private var confirmDeleteSelection = false
    @State private var previewItem: LibraryItem?
    @State private var chromeScrollTracker = ChromeScrollTracker()
    @State private var pendingDeleteItem: LibraryItem?

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                List {
                    if library.items.isEmpty {
                        emptyState
                            .padding(.top, 40)
                            .listRowInsets(EdgeInsets())
                            .listRowSeparator(.hidden)
                            .listRowBackground(Color.clear)
                    } else {
                        ForEach(library.items) { item in
                            FileManagerRow(
                                item: item,
                                isActive: player.state.sourceURL == item.url || player.state.subtitleURL == item.url,
                                videoMetadata: videoMetadata.metadata(for: item.url),
                                progress: progressStore.record(for: item.url),
                                isSelecting: library.isSelecting,
                                isSelected: library.isSelected(item),
                                toggleSelection: {
                                    library.toggleSelection(item)
                                },
                                beginSelection: {
                                    library.beginSelection(with: item)
                                },
                                delete: {
                                    pendingDeleteItem = item
                                }
                            )
                            .frame(maxWidth: BottomChromeMetrics.maximumContentWidth)
                            .background(Color(.systemBackground))
                            .contentShape(.interaction, Rectangle())
                            .onTapGesture {
                                open(item)
                            }
                            .accessibilityAddTraits(.isButton)
                            .accessibilityAction {
                                open(item)
                            }
                            .frame(maxWidth: .infinity)
                            .listRowInsets(EdgeInsets())
                            .listRowSeparator(.hidden)
                            .listRowBackground(Color(.systemBackground))
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                if !library.isSelecting {
                                    Button(role: .destructive) {
                                        pendingDeleteItem = item
                                    } label: {
                                        Label("删除", systemImage: "trash")
                                    }
                                }
                            }
                        }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .contentMargins(
                    .bottom,
                    BottomChromeMetrics.stableScrollContentInset(showsMiniPlayer: true),
                    for: .scrollContent
                )
                .background(Color(.systemBackground))
                .background(alignment: .topLeading) {
                    ChromeLinkedPanObserver(
                        onDelta: { delta in
                            handleChromePanDelta(delta)
                        },
                        onEnded: {
                            handleChromePanEnded()
                        }
                    )
                    .frame(width: 0, height: 0)
                }
                .id(library.currentDirectory.standardizedFileURL.path)
                .onChange(of: compactChrome) { _, _ in
                    chromeScrollTracker.reset(keepLastOffset: true)
                }
                .navigationTitle(library.directoryTitle)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        leadingToolbarItem
                    }

                    ToolbarItem(placement: .topBarTrailing) {
                        trailingToolbarItem
                    }
                }
            }
            .confirmationDialog("删除选中的项目？", isPresented: $confirmDeleteSelection, titleVisibility: .visible) {
                Button(L10n.count("delete_item_count", library.selectedCount), role: .destructive) {
                    library.deleteSelection()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("这些文件会从资料库文件夹中删除。")
            }
            .confirmationDialog("删除这个项目？", isPresented: Binding(
                get: { pendingDeleteItem != nil },
                set: { if !$0 { pendingDeleteItem = nil } }
            ), titleVisibility: .visible) {
                Button("删除", role: .destructive) {
                    if let item = pendingDeleteItem { library.delete(item) }
                    pendingDeleteItem = nil
                }
                Button("取消", role: .cancel) { pendingDeleteItem = nil }
            } message: {
                Text("这个文件会从资料库文件夹中删除。")
            }
            .alert("新建文件夹", isPresented: $showCreateFolder) {
                TextField("文件夹名称", text: $newFolderName)
                Button("取消", role: .cancel) {
                    newFolderName = ""
                }
                Button("创建") {
                    library.createFolder(named: newFolderName)
                    newFolderName = ""
                }
                .disabled(!FolderNameValidator.isValid(newFolderName))
            }
            .onAppear {
                library.refresh()
            }
            .sheet(item: $previewItem) { item in
                FilePreviewView(item: item) {
                    library.importSubtitle(from: item.url, player: player)
                }
                .environmentObject(library)
            }
            .edgeBackGesture(isEnabled: library.canGoBack && !library.isSelecting) {
                library.goBack()
            }
        }
    }

    @ViewBuilder
    private var leadingToolbarItem: some View {
        if library.isSelecting {
            Button(library.allCurrentPageSelected ? "取消全选" : "全选") {
                library.toggleSelectAllCurrentPage()
            }
            .tint(.yellow)
            .disabled(library.items.isEmpty)
        } else if library.canGoBack {
            Button {
                library.goBack()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.title3.weight(.semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .tint(.yellow)
            .accessibilityLabel("返回上级")
        }
    }

    @ViewBuilder
    private var trailingToolbarItem: some View {
        if library.isSelecting {
            HStack(spacing: 16) {
                selectionMenu

                Button("完成") {
                    library.clearSelection()
                }
                .tint(.yellow)
            }
        } else {
            Menu {
                Button {
                    library.revealStorageLocation()
                } label: {
                    Label("打开文件存放位置", systemImage: "folder")
                }

                Divider()

                Button {
                    showCreateFolder = true
                } label: {
                    Label("创建文件夹", systemImage: "folder.badge.plus")
                }

                Button {
                    library.toggleSelectionMode()
                } label: {
                    Label("选择", systemImage: "checkmark.circle")
                }

                Divider()

                Button {
                    library.copySelection()
                } label: {
                    Label("复制", systemImage: "doc.on.doc")
                }
                .disabled(library.selectedCount == 0)

                Button {
                    library.cutSelection()
                } label: {
                    Label("剪切", systemImage: "scissors")
                }
                .disabled(library.selectedCount == 0)

                Button {
                    library.pasteClipboard()
                } label: {
                    Label("粘贴", systemImage: "doc.on.clipboard")
                }
                .disabled(!library.canPaste)

                Button(role: .destructive) {
                    confirmDeleteSelection = true
                } label: {
                    Label("删除", systemImage: "trash")
                }
                .disabled(library.selectedCount == 0)
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.title3.weight(.semibold))
            }
            .tint(.yellow)
            .accessibilityLabel("更多")
        }
    }

    private var selectionMenu: some View {
        Menu {
            Button {
                library.copySelection()
            } label: {
                Label("复制", systemImage: "doc.on.doc")
            }
            .disabled(library.selectedCount == 0)

            Button {
                library.cutSelection()
            } label: {
                Label("剪切", systemImage: "scissors")
            }
            .disabled(library.selectedCount == 0)

            Button {
                library.pasteClipboard()
            } label: {
                Label("粘贴", systemImage: "doc.on.clipboard")
            }
            .disabled(!library.canPaste)

            Button(role: .destructive) {
                confirmDeleteSelection = true
            } label: {
                Label("删除", systemImage: "trash")
            }
            .disabled(library.selectedCount == 0)
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.title3.weight(.semibold))
        }
        .tint(.yellow)
        .accessibilityLabel("更多")
    }

    private func setChromeCompact(_ isCompact: Bool) {
        guard compactChrome != isCompact else { return }
        withAnimation(.interactiveSpring(response: 0.32, dampingFraction: 0.9, blendDuration: 0.08)) {
            compactChrome = isCompact
        }
        chromeScrollTracker.reset(keepLastOffset: true)
    }

    private func handleChromePanDelta(_ delta: CGFloat) {
        switch chromeScrollTracker.update(
            delta: delta,
            isInteractionLocked: library.isSelecting,
            isCompact: compactChrome
        ) {
        case .compact:
            setChromeCompact(true)
        case .expand:
            setChromeCompact(false)
        case .none:
            break
        }
    }

    private func handleChromePanEnded() {
        chromeScrollTracker.reset(keepLastOffset: true)
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "folder")
                .font(.system(size: 42))
                .foregroundStyle(.secondary)
            Text("这个文件夹是空的")
                .font(.body.weight(.semibold))
            Text(library.breadcrumbs)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)
        }
        .frame(maxWidth: .infinity)
    }

    private func open(_ item: LibraryItem) {
        if library.isSelecting {
            library.toggleSelection(item)
            return
        }

        switch item.kind {
        case .folder:
            library.enter(item)
        case .media:
            library.importMedia(from: item.url, player: player)
            player.play()
        case .subtitle, .image, .document, .other:
            previewItem = item
        }
    }
}

private struct FileManagerRow: View {
    let item: LibraryItem
    let isActive: Bool
    let videoMetadata: VideoMetadata?
    let progress: PlaybackProgressRecord?
    let isSelecting: Bool
    let isSelected: Bool
    let toggleSelection: () -> Void
    let beginSelection: () -> Void
    let delete: () -> Void

    var body: some View {
        rowContent
            .background(Color(.systemBackground))
            .onAppear {
                VideoMetadataStore.shared.loadIfNeeded(for: item.url)
            }
    }

    private var rowContent: some View {
        ZStack {
            Rectangle()
                .fill(Color(.systemBackground))

            HStack(spacing: 14) {
                icon

                VStack(alignment: .leading, spacing: 4) {
                    Text(item.title)
                        .font(.body.weight(isActive ? .semibold : .regular))
                        .foregroundStyle(isActive ? Color.yellow : Color.primary)
                        .lineLimit(1)

                    Text(detailText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    if let progress, item.kind == .media, progress.progress > 0, !progress.completed {
                        ProgressView(value: progress.progress)
                            .tint(.yellow)
                            .frame(height: 3)
                    }
                }

                Spacer(minLength: 0)

                trailingContent
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .frame(maxWidth: .infinity, minHeight: 70, alignment: .leading)
        .accessibilityLabel(item.title)
        .accessibilityValue(isActive ? "当前播放" : detailText)
        .accessibilityHint(item.kind == .folder ? "打开文件夹" : "打开项目")
        .accessibilityAddTraits(isActive ? .isSelected : [])
        .contextMenu {
            if !isSelecting {
                Button {
                    beginSelection()
                } label: {
                    Label("选择", systemImage: "checkmark.circle")
                }

                Button(role: .destructive) {
                    delete()
                } label: {
                    Label("删除", systemImage: "trash")
                }
            }
        }
        .accessibilityAction(named: Text("选择")) {
            if isSelecting {
                toggleSelection()
            } else {
                beginSelection()
            }
        }
    }

    @ViewBuilder
    private var trailingContent: some View {
        if isSelecting {
            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                .font(.title3.weight(.semibold))
                .foregroundStyle(isSelected ? Color.yellow : Color.secondary)
                .frame(width: 44, height: 44)
        } else {
            if item.kind == .folder {
                Image(systemName: "chevron.right")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.secondary)
            } else if isActive {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.yellow)
            }
        }
    }

    private var icon: some View {
        ZStack {
            if item.kind == .folder {
                Image(systemName: "folder")
                    .font(.system(size: 38, weight: .light))
            } else if videoMetadata?.thumbnailURL != nil,
                      let image = VideoMetadataStore.shared.cachedThumbnail(for: item.url) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 58, height: 44)
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay(alignment: .bottomTrailing) {
                        Image(systemName: "play.fill")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.white)
                            .padding(5)
                            .background(.black.opacity(0.48), in: Circle())
                            .padding(4)
                    }
            } else {
                Circle()
                    .fill(iconColor.opacity(0.12))
                Image(systemName: iconName)
                    .font(.body.weight(.semibold))
            }
        }
        .foregroundStyle(iconColor)
        .frame(width: 58, height: 46)
    }

    private var iconName: String {
        switch item.kind {
        case .folder:
            "folder"
        case .media:
            MediaLibrary.isVideoExtension(item.fileExtension) ? "film.fill" : "waveform"
        case .subtitle:
            "captions.bubble"
        case .image:
            "photo"
        case .document:
            "doc.text"
        case .other:
            "doc"
        }
    }

    private var iconColor: Color {
        switch item.kind {
        case .folder:
            .yellow
        case .media:
            .yellow
        case .subtitle:
            .blue
        case .image:
            .green
        case .document:
            .purple
        case .other:
            .secondary
        }
    }

    private var detailText: String {
        switch item.kind {
        case .folder:
            return L10n.itemCount(item.childCount ?? 0)
        case .media, .subtitle, .image, .document, .other:
            let size = MediaMetadataFormatter.fileSize(item.fileSize)
            let ext = item.fileExtension.isEmpty ? "文件" : item.fileExtension
            let duration = videoMetadata?.duration.map { "\(formatTime($0)) " } ?? ""
            return "\(duration)\(ext) \(size) \(dateText)"
        }
    }

    private var dateText: String {
        return MediaMetadataFormatter.date(item.modifiedAt)
    }

    private func formatTime(_ interval: TimeInterval) -> String {
        let total = max(0, Int(interval.rounded()))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%02d:%02d", minutes, seconds)
    }
}
