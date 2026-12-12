import SwiftUI

enum PlaylistRowMetrics {
    static let regularHeight: CGFloat = 64
    static let accessibilityHeight: CGFloat = 88

    static func height(isAccessibilitySize: Bool) -> CGFloat {
        isAccessibilitySize ? accessibilityHeight : regularHeight
    }
}

struct PlaylistView: View {
    @EnvironmentObject private var player: PlayerViewModel
    @EnvironmentObject private var library: LibraryViewModel
    @EnvironmentObject private var playlistStore: PlaylistStore
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Binding var compactChrome: Bool

    @State private var selectedPlaylistID: UUID?
    @State private var isSelectingPlaylists = false
    @State private var selectedPlaylistIDs = Set<UUID>()
    @State private var isSelectingMedia = false
    @State private var selectedMediaPaths = Set<String>()
    @State private var selectedAddMediaPaths: [String] = []
    @State private var reorderedMediaPaths: [String] = []
    @State private var draggingMediaPath: String?
    @State private var draggingMediaTranslation: CGFloat = 0
    @State private var dragStartIndex = 0
    @State private var showCreatePlaylist = false
    @State private var showEditPlaylist = false
    @State private var showAddMedia = false
    @State private var showDeletePlaylists = false
    @State private var showDeleteMedia = false
    @State private var draftName = ""
    @State private var draftNote = ""
    @State private var isSwipingRow = false
    @State private var openSwipeRowID: AnyHashable?
    @State private var pendingPlaylistDeleteID: UUID?
    @State private var pendingMediaDeletePath: String?

    private var playlistRowHeight: CGFloat {
        PlaylistRowMetrics.height(isAccessibilitySize: dynamicTypeSize.isAccessibilitySize)
    }

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        BottomChromeScrollObserver(isCompact: $compactChrome, locked: isSelectingPlaylists || isSelectingMedia || draggingMediaPath != nil || isSwipingRow)

                        if let playlist = currentPlaylist {
                            detailContent(for: playlist)
                        } else {
                            listContent
                        }
                    }
                    .frame(maxWidth: BottomChromeMetrics.maximumContentWidth)
                    .frame(maxWidth: .infinity)
                }
                .contentMargins(
                    .bottom,
                    BottomChromeMetrics.stableScrollContentInset(showsMiniPlayer: true),
                    for: .scrollContent
                )
                .background(Color(.systemBackground))
                .navigationTitle(currentPlaylist?.name ?? L10n.string("播放列表"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        leadingToolbar
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        trailingToolbar
                    }
                }
            }
            .sheet(isPresented: $showCreatePlaylist) {
                PlaylistEditorSheet(
                    title: "创建播放列表",
                    name: $draftName,
                    note: $draftNote,
                    cancel: resetDrafts,
                    confirm: createPlaylist
                )
            }
            .sheet(isPresented: $showEditPlaylist) {
                PlaylistEditorSheet(
                    title: "编辑播放列表",
                    name: $draftName,
                    note: $draftNote,
                    cancel: resetDrafts,
                    confirm: updatePlaylist
                )
            }
            .sheet(isPresented: $showAddMedia) {
                if let playlist = currentPlaylist {
                    AddMediaSheet(
                        playlist: playlist,
                        library: library,
                        selectedPaths: $selectedAddMediaPaths
                    ) {
                        let urls = selectedAddMediaPaths.map(URL.init(fileURLWithPath:)).sorted {
                            $0.path.localizedStandardCompare($1.path) == .orderedAscending
                        }
                        guard playlistStore.addMedia(to: playlist.id, urls: urls) else { return }
                        selectedAddMediaPaths.removeAll()
                        showAddMedia = false
                    }
                }
            }
            .confirmationDialog("删除播放列表？", isPresented: $showDeletePlaylists, titleVisibility: .visible) {
                Button("删除", role: .destructive) {
                    if let playlist = currentPlaylist {
                        guard playlistStore.deletePlaylist(id: playlist.id) else { return }
                        selectedPlaylistID = nil
                    } else {
                        guard playlistStore.deletePlaylists(ids: Array(selectedPlaylistIDs)) else { return }
                        selectedPlaylistIDs.removeAll()
                        isSelectingPlaylists = false
                    }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("只会删除播放列表索引，不会删除资料库里的媒体文件。")
            }
            .confirmationDialog("从播放列表移除？", isPresented: $showDeleteMedia, titleVisibility: .visible) {
                Button("移除", role: .destructive) {
                    guard let playlist = currentPlaylist else { return }
                    guard playlistStore.removeMedia(from: playlist.id, paths: selectedMediaPaths) else { return }
                    selectedMediaPaths.removeAll()
                    isSelectingMedia = false
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("只会从这个播放列表移除索引，不会删除资料库里的媒体文件。")
            }
            .confirmationDialog("删除播放列表？", isPresented: Binding(
                get: { pendingPlaylistDeleteID != nil },
                set: { if !$0 { pendingPlaylistDeleteID = nil } }
            ), titleVisibility: .visible) {
                Button("删除", role: .destructive) {
                    if let id = pendingPlaylistDeleteID { playlistStore.deletePlaylist(id: id) }
                    pendingPlaylistDeleteID = nil
                }
                Button("取消", role: .cancel) { pendingPlaylistDeleteID = nil }
            } message: {
                Text("只会删除播放列表索引，不会删除资料库里的媒体文件。")
            }
            .confirmationDialog("从播放列表移除？", isPresented: Binding(
                get: { pendingMediaDeletePath != nil },
                set: { if !$0 { pendingMediaDeletePath = nil } }
            ), titleVisibility: .visible) {
                Button("移除", role: .destructive) {
                    if let playlist = currentPlaylist, let path = pendingMediaDeletePath {
                        playlistStore.removeMedia(from: playlist.id, paths: [path])
                    }
                    pendingMediaDeletePath = nil
                }
                Button("取消", role: .cancel) { pendingMediaDeletePath = nil }
            } message: {
                Text("只会从这个播放列表移除索引，不会删除资料库里的媒体文件。")
            }
            .onChange(of: selectedPlaylistID) { _, _ in
                resetMediaEditingState()
            }
            .edgeBackGesture(isEnabled: canEdgeBack) {
                handleEdgeBack()
            }
        }
    }

    private var canEdgeBack: Bool {
        currentPlaylist != nil && !isSelectingPlaylists && !isSelectingMedia && draggingMediaPath == nil
    }

    private func handleEdgeBack() {
        guard currentPlaylist != nil else { return }
        selectedPlaylistID = nil
        resetMediaEditingState()
    }

    @ViewBuilder
    private var leadingToolbar: some View {
        if currentPlaylist != nil {
            Button {
                selectedPlaylistID = nil
                isSelectingMedia = false
                selectedMediaPaths.removeAll()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.title3.weight(.semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .tint(.yellow)
            .accessibilityLabel("返回播放列表")
        } else if isSelectingPlaylists {
            Button(allPlaylistsSelected ? "取消全选" : "全选") {
                if allPlaylistsSelected {
                    selectedPlaylistIDs.removeAll()
                } else {
                    selectedPlaylistIDs = Set(playlistStore.playlists.map(\.id))
                }
            }
            .tint(.yellow)
        }
    }

    @ViewBuilder
    private var trailingToolbar: some View {
        if let playlist = currentPlaylist {
            if isSelectingMedia {
                HStack(spacing: 16) {
                    detailMenu(for: playlist)
                    Button("完成") {
                        finishMediaSelection()
                    }
                    .tint(.yellow)
                }
            } else {
                detailMenu(for: playlist)
            }
        } else if isSelectingPlaylists {
            HStack(spacing: 16) {
                listMenu
                Button("完成") {
                    isSelectingPlaylists = false
                    selectedPlaylistIDs.removeAll()
                }
                .tint(.yellow)
            }
        } else {
            listMenu
        }
    }

    private var listMenu: some View {
        Menu {
            Button {
                draftName = ""
                draftNote = ""
                showCreatePlaylist = true
            } label: {
                Label("创建播放列表", systemImage: "plus.square.on.square")
            }

            Button {
                isSelectingPlaylists = true
            } label: {
                Label("选择", systemImage: "checkmark.circle")
            }
            Button(role: .destructive) {
                showDeletePlaylists = true
            } label: {
                Label("删除", systemImage: "trash")
            }
            .disabled(selectedPlaylistIDs.isEmpty)
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.title3.weight(.semibold))
        }
        .tint(.yellow)
        .accessibilityLabel("更多")
    }

    private func detailMenu(for playlist: Playlist) -> some View {
        Menu {
            Button {
                selectedAddMediaPaths.removeAll()
                showAddMedia = true
            } label: {
                Label("添加", systemImage: "plus.circle")
            }

            Button {
                draftName = playlist.name
                draftNote = playlist.note
                showEditPlaylist = true
            } label: {
                Label("编辑", systemImage: "pencil")
            }

            Button {
                beginMediaSelection(in: playlist)
            } label: {
                Label("选择", systemImage: "checkmark.circle")
            }

            Divider()

            Button {
                pasteCopiedMedia(into: playlist)
            } label: {
                Label("粘贴", systemImage: "doc.on.clipboard")
            }
            .disabled(library.copiedMediaURLs.isEmpty)

            Button(role: .destructive) {
                showDeleteMedia = true
            } label: {
                Label("删除", systemImage: "trash")
            }
            .disabled(selectedMediaPaths.isEmpty)
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.title3.weight(.semibold))
        }
        .tint(.yellow)
        .accessibilityLabel("更多")
    }

    private var listContent: some View {
        LazyVStack(spacing: 0) {
            if playlistStore.playlists.isEmpty {
                emptyList
                    .padding(.top, 40)
            } else {
                ForEach(playlistStore.playlists) { playlist in
                    PlaylistSummaryRow(
                        playlist: playlist,
                        isSelecting: isSelectingPlaylists,
                        isSelected: selectedPlaylistIDs.contains(playlist.id),
                        open: {
                            if isSelectingPlaylists {
                                togglePlaylistSelection(playlist.id)
                            } else {
                                selectedPlaylistID = playlist.id
                            }
                        },
                        toggleSelection: {
                            togglePlaylistSelection(playlist.id)
                        },
                        beginSelection: {
                            beginPlaylistSelection(with: playlist.id)
                        },
                        delete: {
                            pendingPlaylistDeleteID = playlist.id
                        },
                        openSwipeRowID: $openSwipeRowID,
                        onSwipeInteractionChanged: { isActive in
                            isSwipingRow = isActive
                        }
                    )
                }
            }
        }
    }

    @ViewBuilder
    private func detailContent(for playlist: Playlist) -> some View {
        let mediaPaths = displayedMediaPaths(for: playlist)
        LazyVStack(spacing: 0) {
            PlaylistDetailHeader(playlist: playlist)

            if mediaPaths.isEmpty {
                emptyDetail
                    .padding(.top, 40)
            } else {
                let rows = indexedMediaPaths(mediaPaths)

                ZStack(alignment: .topLeading) {
                    LazyVStack(spacing: 0) {
                        ForEach(rows) { row in
                            mediaItemRow(
                                for: row.path,
                                index: row.index,
                                playlist: playlist,
                                totalCount: mediaPaths.count
                            )
                        }
                    }
                    .zIndex(0)

                    if let draggingPath = draggingMediaPath {
                        draggingMediaOverlay(for: draggingPath)
                    }
                }
                .zIndex(1)
            }
        }
        .animation(.snappy(duration: 0.24), value: mediaPaths)
        .onChange(of: isSelectingMedia) { _, newValue in
            if newValue {
                syncReorderState(with: playlist)
            } else {
                resetMediaEditingState()
            }
        }
        .onChange(of: playlist.itemPaths) { _, newValue in
            guard isSelectingMedia else { return }
            selectedMediaPaths.formIntersection(newValue)
            reorderedMediaPaths = newValue
        }
    }

    private var currentPlaylist: Playlist? {
        guard let selectedPlaylistID else { return nil }
        return playlistStore.playlist(id: selectedPlaylistID)
    }

    private var allPlaylistsSelected: Bool {
        !playlistStore.playlists.isEmpty && selectedPlaylistIDs.count == playlistStore.playlists.count
    }

    private func createPlaylist() {
        if let playlist = playlistStore.createPlaylist(name: draftName, note: draftNote) {
            selectedPlaylistID = playlist.id
            resetDrafts()
        }
    }

    private func updatePlaylist() {
        guard let playlist = currentPlaylist else { return }
        if playlistStore.updatePlaylist(id: playlist.id, name: draftName, note: draftNote) { resetDrafts() }
    }

    private func resetDrafts() {
        draftName = ""
        draftNote = ""
        showCreatePlaylist = false
        showEditPlaylist = false
    }

    private func beginMediaSelection(in playlist: Playlist) {
        openSwipeRowID = nil
        isSwipingRow = false
        syncReorderState(with: playlist)
        isSelectingMedia = true
    }

    private func finishMediaSelection() {
        isSelectingMedia = false
        selectedMediaPaths.removeAll()
        resetMediaEditingState()
    }

    private func syncReorderState(with playlist: Playlist) {
        reorderedMediaPaths = playlist.itemPaths
        draggingMediaPath = nil
        draggingMediaTranslation = 0
        dragStartIndex = 0
    }

    private func resetMediaEditingState() {
        reorderedMediaPaths.removeAll()
        draggingMediaPath = nil
        draggingMediaTranslation = 0
        dragStartIndex = 0
    }

    private func displayedMediaPaths(for playlist: Playlist) -> [String] {
        if isSelectingMedia, !reorderedMediaPaths.isEmpty {
            return reorderedMediaPaths
        }
        return playlist.itemPaths
    }

    private func togglePlaylistSelection(_ id: UUID) {
        if selectedPlaylistIDs.contains(id) {
            selectedPlaylistIDs.remove(id)
        } else {
            selectedPlaylistIDs.insert(id)
        }
    }

    private func beginPlaylistSelection(with id: UUID) {
        isSelectingPlaylists = true
        selectedPlaylistIDs = [id]
    }

    private func toggleMediaSelection(_ path: String) {
        if selectedMediaPaths.contains(path) {
            selectedMediaPaths.remove(path)
        } else {
            selectedMediaPaths.insert(path)
        }
    }

    private func pasteCopiedMedia(into playlist: Playlist) {
        let urls = library.copiedMediaURLs
        guard !urls.isEmpty else { return }
        playlistStore.addMedia(to: playlist.id, urls: urls)
    }

    private func commitMediaReorder(in playlist: Playlist, finalTranslation: CGFloat) {
        guard isSelectingMedia, let draggingPath = draggingMediaPath, !reorderedMediaPaths.isEmpty else { return }
        var paths = reorderedMediaPaths
        guard let sourceIndex = paths.firstIndex(of: draggingPath) else {
            draggingMediaPath = nil
            draggingMediaTranslation = 0
            return
        }
        let item = paths.remove(at: sourceIndex)
        let insertionIndex = dragInsertionIndex(totalCount: playlist.itemPaths.count, translation: finalTranslation)
        let destination = min(max(insertionIndex, 0), paths.count)
        paths.insert(item, at: destination)
        let urls = paths.map(URL.init(fileURLWithPath:))
        reorderedMediaPaths = playlistStore.replaceMedia(in: playlist.id, with: urls) ? paths : playlist.itemPaths
        draggingMediaPath = nil
        draggingMediaTranslation = 0
    }

    private func dragInsertionIndex(totalCount: Int, translation: CGFloat) -> Int {
        let visibleCount = max(totalCount - 1, 0)
        let rawStep = translation / playlistRowHeight
        let step: Int
        if rawStep >= 0 {
            step = Int(floor(rawStep + 0.35))
        } else {
            step = Int(ceil(rawStep - 0.35))
        }
        return min(max(dragStartIndex + step, 0), visibleCount)
    }

    private func indexedMediaPaths(_ paths: [String]) -> [IndexedPlaylistItem] {
        paths.enumerated().map { index, path in
            IndexedPlaylistItem(index: index, path: path)
        }
    }

    private func mediaItemRow(for path: String, index: Int, playlist: Playlist, totalCount: Int) -> some View {
        let url = URL(fileURLWithPath: path)
        return PlaylistItemRow(
            url: url,
            index: index,
            isActive: isActive(url),
            isSelecting: isSelectingMedia,
            isSelected: selectedMediaPaths.contains(path),
            rowHeight: playlistRowHeight,
            totalCount: totalCount,
            open: {
                if isSelectingMedia {
                    toggleMediaSelection(path)
                } else {
                    open(url, in: playlist)
                }
            },
            toggleSelection: {
                toggleMediaSelection(path)
            },
            remove: {
                pendingMediaDeletePath = path
            },
            openSwipeRowID: $openSwipeRowID,
            dragState: MediaDragState(
                draggingPath: $draggingMediaPath,
                translation: $draggingMediaTranslation,
                startIndex: $dragStartIndex
            ),
            commitReorder: { finalTranslation in
                commitMediaReorder(in: playlist, finalTranslation: finalTranslation)
            },
            onSwipeInteractionChanged: { isActive in
                isSwipingRow = isActive
            }
        )
        .opacity(draggingMediaPath == path ? 0.01 : 1)
        .accessibilityHidden(draggingMediaPath == path)
        .offset(y: dragOffset(for: path, at: index, totalCount: totalCount))
        .animation(.snappy(duration: 0.18), value: dragTargetIndex(totalCount: totalCount))
        .zIndex(draggingMediaPath == path ? 1_000 : 0)
    }

    private func dragTargetIndex(totalCount: Int) -> Int {
        dragInsertionIndex(totalCount: totalCount, translation: draggingMediaTranslation)
    }

    private func dragOffset(for path: String, at index: Int, totalCount: Int) -> CGFloat {
        guard let draggingPath = draggingMediaPath, draggingPath != path else { return 0 }
        let targetIndex = dragTargetIndex(totalCount: totalCount)

        if targetIndex > dragStartIndex, index > dragStartIndex, index <= targetIndex {
            return -playlistRowHeight
        }

        if targetIndex < dragStartIndex, index >= targetIndex, index < dragStartIndex {
            return playlistRowHeight
        }

        return 0
    }

    @ViewBuilder
    private func draggingMediaOverlay(for path: String) -> some View {
        mediaDragOverlayRow(for: path)
            .allowsHitTesting(false)
            .zIndex(10_000)
    }

    private func mediaDragOverlayRow(for path: String) -> some View {
        let url = URL(fileURLWithPath: path)
        return PlaylistItemRow(
            url: url,
            index: dragStartIndex,
            isActive: isActive(url),
            isSelecting: true,
            isSelected: selectedMediaPaths.contains(path),
            rowHeight: playlistRowHeight,
            totalCount: currentPlaylist.map { displayedMediaPaths(for: $0).count } ?? 0,
            open: {},
            toggleSelection: {},
            remove: {},
            openSwipeRowID: .constant(nil),
            dragState: MediaDragState(
                draggingPath: $draggingMediaPath,
                translation: $draggingMediaTranslation,
                startIndex: $dragStartIndex
            ),
            commitReorder: { _ in },
            onSwipeInteractionChanged: { _ in }
        )
        .frame(height: playlistRowHeight)
        .offset(y: CGFloat(dragStartIndex) * playlistRowHeight + draggingMediaTranslation)
        .shadow(color: Color.black.opacity(0.18), radius: 14, x: 0, y: 6)
    }

    private func isActive(_ url: URL) -> Bool {
        player.state.sourceURL?.standardizedFileURL.path == url.standardizedFileURL.path
    }

    private func open(_ url: URL, in playlist: Playlist) {
        guard let queue = playlistStore.playbackQueue(for: playlist.id, currentURL: url) else { return }
        library.importMedia(from: url, queue: queue, player: player)
    }

    private var emptyList: some View {
        VStack(spacing: 10) {
            Image(systemName: "play.square.stack")
                .font(.system(size: 42))
                .foregroundStyle(.secondary)
            Text("暂无播放列表")
                .font(.body.weight(.semibold))
            Text("从右上角创建一个播放列表")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }

    private var emptyDetail: some View {
        VStack(spacing: 10) {
            Image(systemName: "music.note.list")
                .font(.system(size: 42))
                .foregroundStyle(.secondary)
            Text("这个列表还没有内容")
                .font(.body.weight(.semibold))
            Text("用右上角更多里的“添加”把资料库中的媒体加入这里")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)
        }
        .frame(maxWidth: .infinity)
    }
}

private struct PlaylistSummaryRow: View {
    let playlist: Playlist
    let isSelecting: Bool
    let isSelected: Bool
    let open: () -> Void
    let toggleSelection: () -> Void
    let beginSelection: () -> Void
    let delete: () -> Void
    @Binding var openSwipeRowID: AnyHashable?
    let onSwipeInteractionChanged: (Bool) -> Void

    var body: some View {
        SwipeActionRow(
            id: AnyHashable(playlist.id),
            isEnabled: !isSelecting,
            actionLabel: "删除",
            openRowID: $openSwipeRowID,
            delete: delete,
            onInteractionChanged: onSwipeInteractionChanged
        ) {
            rowContent
                .background(Color(.systemBackground))
        }
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color(uiColor: .separator))
                .frame(height: 1 / UIScreen.main.scale)
                .padding(.leading, 78)
                .allowsHitTesting(false)
        }
    }

    private var rowContent: some View {
        Button {
            open()
        } label: {
        HStack(spacing: 14) {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Color.yellow.opacity(0.18))
                .frame(width: 48, height: 48)
                .overlay {
                    Image(systemName: "play.square.stack.fill")
                        .foregroundStyle(.yellow)
                }

            VStack(alignment: .leading, spacing: 4) {
                Text(playlist.name)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(playlist.note.isEmpty ? "无备注" : playlist.note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            if isSelecting {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(isSelected ? Color.yellow : Color.secondary)
                    .frame(width: 44, height: 44)
            } else {
                Text("\(playlist.itemCount)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Image(systemName: "chevron.right")
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        }
        .contentShape(Rectangle())
        .buttonStyle(.plain)
        .accessibilityLabel(playlist.name)
        .accessibilityValue(isSelecting ? L10n.string(isSelected ? "已选择" : "未选择") : L10n.mediaCount(playlist.itemCount))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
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
}

private struct PlaylistDetailHeader: View {
    let playlist: Playlist

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(playlist.name)
                .font(.title3.weight(.semibold))
            if !playlist.note.isEmpty {
                Text(playlist.note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text(L10n.mediaCount(playlist.itemCount))
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
}

private struct PlaylistItemRow: View {
    let url: URL
    let index: Int
    let isActive: Bool
    let isSelecting: Bool
    let isSelected: Bool
    let rowHeight: CGFloat
    let totalCount: Int
    let open: () -> Void
    let toggleSelection: () -> Void
    let remove: () -> Void
    @Binding var openSwipeRowID: AnyHashable?
    @GestureState private var isReordering = false
    let dragState: MediaDragState
    let commitReorder: (CGFloat) -> Void
    let onSwipeInteractionChanged: (Bool) -> Void

    var body: some View {
        SwipeActionRow(
            id: AnyHashable(url.standardizedFileURL.path),
            isEnabled: !isSelecting,
            actionLabel: "移除",
            openRowID: $openSwipeRowID,
            delete: remove,
            onInteractionChanged: onSwipeInteractionChanged
        ) {
            interactionContent
        }
        .onChange(of: isSelecting) { _, newValue in
            if newValue {
                dragState.draggingPath = nil
                dragState.translation = 0
                dragState.startIndex = 0
            }
        }
        .onChange(of: isReordering) { _, active in
            guard !active, isDraggedRow else { return }
            dragState.draggingPath = nil
            dragState.translation = 0
            dragState.startIndex = 0
        }
        .scaleEffect(isDraggedRow ? 1.02 : 1)
        .shadow(color: isDraggedRow ? Color.black.opacity(0.12) : Color.clear, radius: 10, x: 0, y: 4)
        .frame(height: rowHeight)
        .clipped()
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color(uiColor: .separator))
                .frame(height: 1 / UIScreen.main.scale)
                .padding(.leading, 72)
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(MediaLibrary.displayName(for: url))
        .accessibilityValue(accessibilityValue)
        .accessibilityAddTraits(isActive || isSelected ? .isSelected : [])
        .accessibilityActions {
            if isSelecting, index > 0 {
                Button("上移") { move(by: -1) }
            }
            if isSelecting, index < totalCount - 1 {
                Button("下移") { move(by: 1) }
            }
        }
    }

    @ViewBuilder
    private var interactionContent: some View {
        HStack(spacing: 0) {
            rowContent
            if !isSelecting && openSwipeRowID == nil && !MediaLibrary.isVideo(url) {
                PreviewControl(url: url).padding(.trailing, 8)
            }
        }.background(Color(.systemBackground))
    }

    private var rowContent: some View {
        Button {
            if isSelecting { toggleSelection() } else { open() }
        } label: {
            HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isActive ? Color.yellow.opacity(0.16) : Color.secondary.opacity(0.12))
                Image(systemName: MediaLibrary.isVideo(url) ? "film.fill" : "waveform")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(isActive ? Color.yellow : Color.secondary)
            }
            .frame(width: 48, height: 42)

            VStack(alignment: .leading, spacing: 4) {
                Text(MediaLibrary.displayName(for: url))
                    .font(.body.weight(isActive ? .semibold : .regular))
                    .foregroundStyle(isActive ? Color.yellow : Color.primary)
                    .lineLimit(1)
                Text(FileManager.default.fileExists(atPath: url.path) ? url.pathExtension.uppercased() : L10n.string("文件已失效，请重新选择。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            if isSelecting {
                Image(systemName: "line.3.horizontal")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                    .highPriorityGesture(reorderGesture)
                    .accessibilityLabel("拖动排序")

                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(isSelected ? Color.yellow : Color.secondary)
                    .frame(width: 44, height: 44)
            } else {
                Text(String(format: "%02d", index + 1))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var reorderGesture: some Gesture {
        LongPressGesture(minimumDuration: 0.18)
            .sequenced(before: DragGesture(minimumDistance: 0))
            .updating($isReordering) { _, active, _ in active = true }
            .onChanged { value in
                guard isSelecting else { return }
                guard case .second(true, let drag?) = value else { return }
                let path = url.standardizedFileURL.path
                if dragState.draggingPath == nil {
                    dragState.draggingPath = path
                    dragState.startIndex = index
                }
                guard dragState.draggingPath == path else { return }
                dragState.translation = drag.translation.height
            }
            .onEnded { _ in
                guard isSelecting else { return }
                guard dragState.draggingPath == url.standardizedFileURL.path else { return }
                let finalTranslation = dragState.translation
                commitReorder(finalTranslation)
                withAnimation(.snappy(duration: 0.24)) {
                    dragState.translation = 0
                    dragState.draggingPath = nil
                }
            }
    }

    private var isDraggedRow: Bool {
        dragState.draggingPath == url.standardizedFileURL.path
    }

    private func move(by direction: Int) {
        guard isSelecting else { return }
        guard index + direction >= 0 else { return }
        // The visual drag path remains the source of truth for persisted ordering.
        dragState.draggingPath = url.standardizedFileURL.path
        dragState.startIndex = index
        dragState.translation = CGFloat(direction) * rowHeight
        commitReorder(dragState.translation)
    }

    private var accessibilityValue: String {
        var values = [L10n.format("第 %d 项", index + 1), MediaLibrary.isVideo(url) ? L10n.string("视频") : L10n.string("音频")]
        if isActive { values.append(L10n.string("当前播放")) }
        if isSelecting, isSelected { values.append(L10n.string("已选择")) }
        return values.joined(separator: "，")
    }
}

private struct MediaDragState {
    @Binding var draggingPath: String?
    @Binding var translation: CGFloat
    @Binding var startIndex: Int
}

private struct IndexedPlaylistItem: Identifiable {
    let index: Int
    let path: String

    var id: String { path }
}

private struct PlaylistEditorSheet: View {
    @EnvironmentObject private var playlistStore: PlaylistStore
    let title: String
    @Binding var name: String
    @Binding var note: String
    let cancel: () -> Void
    let confirm: () -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section("基本信息") {
                    TextField("名称", text: $name)
                    TextField("备注", text: $note, axis: .vertical)
                        .lineLimit(3, reservesSpace: true)
                }
            }
            .safeAreaInset(edge: .bottom) {
                if let error = playlistStore.errorMessage {
                    Text(error).font(.callout).foregroundStyle(.red).padding()
                }
            }
            .navigationTitle(LocalizedStringKey(title))
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消", role: .cancel, action: cancel)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成", action: confirm)
                        .fontWeight(.semibold)
                        .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}

private struct AddMediaSheet: View {
    @EnvironmentObject private var playlistStore: PlaylistStore
    @Environment(\.dismiss) private var dismiss
    let playlist: Playlist
    let library: LibraryViewModel
    @Binding var selectedPaths: [String]
    let confirm: () -> Void
    @State private var currentDirectory: URL

    init(
        playlist: Playlist,
        library: LibraryViewModel,
        selectedPaths: Binding<[String]>,
        confirm: @escaping () -> Void
    ) {
        self.playlist = playlist
        self.library = library
        self._selectedPaths = selectedPaths
        self.confirm = confirm
        _currentDirectory = State(initialValue: library.rootDirectory)
    }

    var body: some View {
        let items = library.mediaBrowserItems(in: currentDirectory)
        NavigationStack {
            ScrollView {
                if items.isEmpty {
                    ContentUnavailableView(
                        "这个文件夹没有媒体",
                        systemImage: "music.note.list",
                        description: Text("返回上级文件夹，或先把音频和视频导入资料库。")
                    )
                    .frame(maxWidth: .infinity, minHeight: 320)
                } else {
                    LazyVStack(spacing: 0) {
                    ForEach(items) { item in
                        Button {
                            if item.kind == .folder {
                                currentDirectory = item.url
                            } else {
                                toggle(item.url)
                            }
                        } label: {
                            HStack(spacing: 14) {
                                Image(systemName: item.kind == .folder ? "folder" : mediaIcon(for: item.url))
                                    .foregroundStyle(item.kind == .folder ? Color.yellow : Color.secondary)
                                    .frame(width: 30)

                                Text(item.title)
                                    .lineLimit(1)

                                Spacer()

                                if item.kind == .folder {
                                    Image(systemName: "chevron.right")
                                        .foregroundStyle(.secondary)
                                } else {
                                    Image(systemName: selectedPaths.contains(item.url.standardizedFileURL.path) ? "checkmark.circle.fill" : "circle")
                                        .font(.title3.weight(.semibold))
                                        .foregroundStyle(selectedPaths.contains(item.url.standardizedFileURL.path) ? Color.yellow : Color.secondary)
                                }
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .overlay(alignment: .bottom) {
                            Rectangle()
                                .fill(Color(uiColor: .separator))
                                .frame(height: 1 / UIScreen.main.scale)
                                .padding(.leading, 58)
                                .allowsHitTesting(false)
                        }
                    }
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if let error = playlistStore.errorMessage {
                    Text(error).font(.callout).foregroundStyle(.red).padding()
                }
            }
            .navigationTitle(L10n.format("添加到 %@", playlist.name))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarLeading) {
                    Button("取消", role: .cancel) {
                        selectedPaths.removeAll()
                        dismiss()
                    }
                    if library.canGoBack(from: currentDirectory) {
                        Button {
                            currentDirectory = library.parentDirectory(of: currentDirectory)
                        } label: {
                            Image(systemName: "chevron.left")
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("返回上级")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成", action: confirm)
                        .fontWeight(.semibold)
                        .disabled(selectedPaths.isEmpty)
                }
            }
        }
    }

    private func toggle(_ url: URL) {
        let key = url.standardizedFileURL.path
        if selectedPaths.contains(key) {
            selectedPaths.removeAll { $0 == key }
        } else {
            selectedPaths.append(key)
        }
    }

    private func mediaIcon(for url: URL) -> String {
        MediaLibrary.isVideo(url) ? "film.fill" : "waveform"
    }
}
