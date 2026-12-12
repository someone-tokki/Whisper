import SwiftUI

struct SearchView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var player: PlayerViewModel
    @EnvironmentObject private var library: LibraryViewModel
    @EnvironmentObject private var settings: AppSettings
    @StateObject private var videoMetadata = VideoMetadataStore.shared
    @StateObject private var progressStore = PlaybackProgressStore.shared
    var openLibrary: () -> Void = {}
    @State private var transcripts = false
    @State private var query = ""
    @State private var previewItem: LibraryItem?
    @State private var results: [SearchResultSection] = []
    @State private var stale = false
    @State private var foundWorks: [VoiceWork] = []
    @State private var waiting = false

    private struct Request: Equatable {
        let id: UUID
        let worksRevision: UUID
        let query: String
        let filters: Set<SearchFilter>
    }

    var body: some View {
        let request = Request(id: library.snapshot.id, worksRevision: library.worksRevision, query: query, filters: settings.searchFilters)
        NavigationStack {
            List {
                Section {
                    Menu {
                        ForEach(SearchFilter.allCases) { filter in
                            Toggle(filter.title, isOn: settings.binding(for: filter))
                        }
                        Button("恢复默认筛选") { settings.searchFilters = SearchFilter.defaultSet }
                    } label: {
                        Label(settings.searchFilters.isEmpty ? L10n.string("未选择搜索类型") :
                                SearchFilter.allCases.filter(settings.searchFilters.contains).map(\.title).joined(separator: " · "),
                              systemImage: "line.3.horizontal.decrease.circle")
                            .font(.subheadline)
                    }
                    if settings.searchFilters.isEmpty {
                        Button("恢复默认筛选") { settings.searchFilters = SearchFilter.defaultSet }
                    }
                    if library.isIndexing || waiting {
                        ProgressView("正在搜索")
                    } else if library.snapshot.failed || stale {
                        Button("文件有变化，点按刷新") { Task { await refresh() } }
                    } else if results.isEmpty && foundWorks.isEmpty && !settings.searchFilters.isEmpty {
                        Text("没有找到匹配的项目").foregroundStyle(.secondary)
                    }
                }
                if !foundWorks.isEmpty {
                    Section("作品") {
                        ForEach(foundWorks) { work in
                            NavigationLink { WorkDetail(id: work.id, onPlay: { dismiss() }) } label: {
                                WorkLabel(work: work, reason: work.match(query) ?? "")
                            }
                        }
                    }
                }
                ForEach(results) { section in
                    Section(section.filter.title) {
                        ForEach(section.items) { item in
                            searchResultButton(for: item)
                        }
                    }
                }
            }
            .refreshable { await refresh() }
            .frame(maxWidth: BottomChromeMetrics.maximumContentWidth)
            .frame(maxWidth: .infinity)
            .navigationTitle("搜索")
            .searchable(text: $query, prompt: "作品、声优、音轨或文件")
            .task(id: request) {
                waiting = true
                if !request.query.isEmpty { try? await Task.sleep(for: .milliseconds(120)) }
                guard !Task.isCancelled else { return }
                let index = library.snapshot
                let works = library.works
                let keywords = library.trackKeywords
                let worker = Task.detached(priority: .userInitiated) {
                    let found = request.filters.contains(.audio) && !request.query.isEmpty ?
                        works.filter { !Task.isCancelled && $0.match(request.query) != nil } : []
                    return (index.matches(request.query, filters: request.filters, trackKeywords: keywords), found)
                }
                let matches = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
                guard !Task.isCancelled, library.snapshot.id == request.id else { return }
                results = matches.0
                foundWorks = matches.1
                waiting = false
            }
            .sheet(isPresented: $transcripts) { TranscriptSearch { dismiss() } }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("搜索台词") { transcripts = true }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .sheet(item: $previewItem) { item in
            FilePreviewView(item: item) {
                library.importSubtitle(from: item.url, player: player)
            }
        }
    }

    private func refresh() async {
        await library.reloadIndex()
        stale = false
    }

    private func locate(_ item: LibraryItem) {
        guard FileManager.default.fileExists(atPath: item.url.path) else { stale = true; return }
        library.showsWorks = false
        library.enterFolder(url: item.kind == .folder ? item.url : item.url.deletingLastPathComponent())
        openLibrary()
        dismiss()
    }

    @ViewBuilder
    private func searchResultButton(for item: LibraryItem) -> some View {
        HStack {
            Button {
                open(item)
            } label: {
                SearchResultRow(
                    item: item,
                    parent: library.relativePath(to: item.url.deletingLastPathComponent()),
                    videoMetadata: videoMetadata.metadata(for: item.url),
                    progress: progressStore.record(for: item.url)
                )
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .contextMenu {
                Button("所在文件夹") { locate(item) }
            }
            .buttonStyle(.plain)
            if item.isPlayable && !MediaLibrary.isVideo(item.url) {
                PreviewControl(url: item.url)
            }
        }
    }

    private func open(_ item: LibraryItem) {
        guard FileManager.default.fileExists(atPath: item.url.path) else { stale = true; return }
        switch item.kind {
        case .folder:
            locate(item)
        case .media:
            if let (work, edition) = library.workTrack(for: item.url) {
                library.openTrack(item.url, in: work, edition: edition)
            } else {
                library.importMedia(from: item.url, player: player)
            }
            dismiss()
        case .subtitle, .image, .document, .other:
            previewItem = item
        }
    }
}

private struct SearchResultRow: View {
    let item: LibraryItem
    let parent: String
    let videoMetadata: VideoMetadata?
    let progress: PlaybackProgressRecord?

    var body: some View {
        HStack(spacing: 12) {
            icon

            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                if !parent.isEmpty {
                    Text(parent).font(.caption).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
                }
                Text(detailText)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if let progress, item.kind == .media, progress.progress > 0, !progress.completed {
                    ProgressView(value: progress.progress)
                        .tint(.yellow)
                        .frame(height: 3)
                }
            }
        }
        .task(id: item.modifiedAt) {
            VideoMetadataStore.shared.loadIfNeeded(for: item.url)
        }
    }

    private var icon: some View {
        ZStack {
            if videoMetadata?.thumbnailURL != nil,
               let image = VideoMetadataStore.shared.cachedThumbnail(for: item.url) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 44, height: 34)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            } else {
                Image(systemName: iconName)
                    .foregroundStyle(iconColor)
            }
        }
        .frame(width: 44, height: 34)
    }

    private var iconName: String {
        if item.kind == .folder {
            return "folder"
        }
        switch item.kind {
        case .media:
            return MediaLibrary.isVideoExtension(item.fileExtension) ? "film.fill" : "waveform"
        case .subtitle:
            return "captions.bubble"
        case .image:
            return "photo"
        case .document:
            return "doc.text"
        case .folder:
            return "folder"
        case .other:
            return "doc"
        }
    }

    private var iconColor: Color {
        if item.kind == .folder {
            return .yellow
        }
        switch item.kind {
        case .media:
            return MediaLibrary.isVideoExtension(item.fileExtension) ? .purple : .red
        case .subtitle:
            return .blue
        case .image:
            return .green
        case .document:
            return .purple
        case .folder:
            return .yellow
        case .other:
            return .secondary
        }
    }

    private var detailText: String {
        if item.kind == .folder {
            return L10n.itemCount(item.childCount ?? 0)
        }
        let duration = videoMetadata?.duration.map { "\(MediaMetadataFormatter.time($0)) · " } ?? ""
        return "\(duration)\(item.fileExtension) · \(MediaMetadataFormatter.fileSize(item.fileSize))"
    }
}
