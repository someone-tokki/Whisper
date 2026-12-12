import SwiftUI

struct ClipCollection: View {
    @EnvironmentObject var library: LibraryViewModel
    @EnvironmentObject var player: PlayerViewModel
    @Environment(\.dismiss) var dismiss
    @State private var editing: AudioClip?
    @State private var reconnect: AudioClip?
    @State private var list = ""
    var body: some View {
        let all = library.notes.clips ?? []
        let clips = all.filter { list.isEmpty || $0.list == list }
        NavigationStack {
            List {
                if all.isEmpty {
                    ContentUnavailableView("暂无收藏片段", systemImage: "bookmark")
                } else {
                    Picker("片段歌单", selection: $list) {
                        Text("全部").tag("")
                        ForEach(Set(all.map(\.list)).sorted().filter { !$0.isEmpty }, id: \.self) { Text($0).tag($0) }
                    }
                    Button("连续播放") {
                        let playable = clips.filter { library.notes.url($0.media) != nil }
                        if let first = playable.first {
                            player.playClip(first, following: Array(playable.dropFirst()))
                            dismiss()
                        }
                    }.disabled(!clips.contains { library.notes.url($0.media) != nil })
                }
                ForEach(clips) { clip in
                    let file = library.notes.url(clip.media)
                    Button {
                        if file == nil { reconnect = clip }
                        else { player.playClip(clip); dismiss() }
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(clip.title).font(.headline)
                            if let file {
                                Text(library.relativePath(to: file))
                                    .font(.caption).foregroundStyle(.secondary)
                                    .lineLimit(2).truncationMode(.middle)
                            }
                            if !clip.excerpt.isEmpty { Text(clip.excerpt).lineLimit(2) }
                            if !clip.note.isEmpty { Text(clip.note).font(.subheadline) }
                            Text(file == nil ? L10n.string("点按重新关联") :
                                    MediaMetadataFormatter.time(clip.start) + " – " + MediaMetadataFormatter.time(clip.end))
                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    }.foregroundStyle(.primary)
                    .swipeActions(allowsFullSwipe: false) {
                        Button("删除", role: .destructive) {
                            library.editNotes { $0.clips?.removeAll { $0.id == clip.id } }
                            if clips.count == 1 { list = "" }
                        }
                        Button("编辑") { editing = clip }.tint(.blue)
                    }
                }
            }
            .navigationTitle("片段歌单")
            .toolbar { Button("完成") { dismiss() } }
            .sheet(item: $editing) { ClipEditor(file: library.notes.url($0.media), clip: $0) }
            .sheet(item: $reconnect) { clip in
                NavigationStack {
                    List(library.searchableItems.filter { $0.isPlayable && !MediaLibrary.isVideo($0.url) }) { item in
                        Button(library.relativePath(to: item.url)) {
                            library.editNotes { notes in
                                notes.locations[clip.media] = item.url.path
                                notes.unavailable.remove(clip.media)
                            }
                            reconnect = nil
                        }
                    }.navigationTitle("重新关联原音轨")
                }
            }
        }
    }
}

struct ClipEditor: View {
    let file: URL?
    let clip: AudioClip?
    @EnvironmentObject var library: LibraryViewModel
    @EnvironmentObject var player: PlayerViewModel
    @Environment(\.dismiss) var dismiss
    @State private var draft = AudioClip(media: UUID(), start: 0, end: 1, title: "")
    @State private var duration = 1.0
    @State private var excerpt = true

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("名称", text: $draft.title)
                    TextField("片段歌单", text: $draft.list)
                    TextField("备注", text: $draft.note, axis: .vertical)
                    if !draft.excerpt.isEmpty { Toggle("保存台词摘录", isOn: $excerpt) }
                }
                Section("片段范围") {
                    endpoint("起点", time: $draft.start)
                    endpoint("终点", time: $draft.end)
                }
            }
            .navigationTitle("收藏片段")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        library.editNotes { notes in
                            var copy = draft
                            if !excerpt { copy.excerpt = "" }
                            if let i = notes.clips?.firstIndex(where: { $0.id == copy.id }) {
                                notes.clips?[i] = copy
                            } else if let file {
                                let ref = notes.reference(to: file)
                                var recording = AudioClip(media: ref, start: copy.start, end: copy.end, title: copy.title)
                                recording.note = copy.note
                                recording.excerpt = copy.excerpt
                                recording.list = copy.list
                                notes.clips = (notes.clips ?? []) + [recording]
                            }
                        }
                        dismiss()
                    }.disabled(draft.title.isEmpty || draft.start < 0 || draft.end <= draft.start || draft.end > duration)
                    .accessibilityIdentifier("clip.save")
                }
            }
        }
        .onAppear {
            let s = player.state
            if let clip {
                draft = clip
                duration = max(clip.end, file == s.sourceURL ? s.duration : file.flatMap { PlaybackProgressStore.shared.record(for: $0)?.duration } ?? clip.end)
            } else {
                duration = max(0.1, s.duration)
                let cue = s.activeSubtitle
                draft.title = s.title
                draft.excerpt = cue?.text ?? ""
                draft.start = max(0, min(duration - 0.1, cue.map { $0.start - s.subtitleOffset } ?? s.currentTime))
                draft.end = min(duration, cue.map { $0.end - s.subtitleOffset } ?? draft.start + 10)
            }
        }
    }
    private func endpoint(_ label: LocalizedStringKey, time: Binding<Double>) -> some View {
        VStack {
            Stepper(value: time, in: 0...duration, step: 0.1) {
                HStack { Text(label); Text(String(format: "%.1f s", time.wrappedValue)).monospacedDigit() }
            }
            Slider(value: time, in: 0...duration)
        }
    }
}

struct TranscriptSearch: View {
    @EnvironmentObject var library: LibraryViewModel
    @EnvironmentObject var player: PlayerViewModel
    @Environment(\.dismiss) var dismiss
    @State private var query = ""
    @State private var global = true
    @State private var hits: [TranscriptHit] = []
    @State private var searching = false
    @State private var selection: TranscriptHit?
    @State private var matches: [URL] = []
    @State private var limit = 100
    var onOpen: (() -> Void)? = nil
    private struct Search: Equatable {
        let query: String
        let global: Bool
        let version: UUID
        let limit: Int
        let source: URL?
    }

    var body: some View {
        NavigationStack {
            List {
                Picker("搜索范围", selection: $global) {
                    Text("当前作品").tag(false)
                    Text("全部").tag(true)
                }.pickerStyle(.segmented)
                if searching { ProgressView() }
                else if hits.isEmpty && !query.isEmpty { Text("没有找到匹配的项目") }
                ForEach(hits) { hit in
                    Button { resolve(hit) } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(hit.cue.text).font(.headline)
                            Text(hit.context).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            Text(library.relativePath(to: hit.file) + " · " + MediaMetadataFormatter.time(hit.cue.start))
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    }.foregroundStyle(.primary)
                }
                if hits.count == limit { Button("更多") { limit += 100 } }
            }
            .navigationTitle("搜索台词")
            .searchable(text: $query)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("完成") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button("清除索引") {
                        query = ""
                        hits = []
                        Task { await library.transcripts.clear() }
                    }
                }
            }
            .task(id: Search(query: query, global: global, version: library.snapshot.id, limit: limit, source: player.state.sourceURL)) {
                searching = true
                try? await Task.sleep(for: .milliseconds(220))
                guard !Task.isCancelled else { return }
                let source = player.state.sourceURL
                let files = library.snapshot.items
                let all = global
                let active = player.state.subtitleURL
                let filtered = await Task.detached {
                    files.filter { item in
                        guard item.kind == .subtitle else { return false }
                        if all || active == item.url { return true }
                        guard let source else { return false }
                        if let code = WorkIdentity.code(source.path) { return WorkIdentity.code(item.url.path) == code }
                        return WorkIdentity.base(source) == WorkIdentity.base(item.url)
                    }
                }.value
                let rows = await library.transcripts.query(query, files: filtered, limit: limit)
                guard !Task.isCancelled else { return }
                hits = rows
                searching = false
            }
            .sheet(item: $selection) { hit in
                NavigationStack {
                    List(matches, id: \.self) { file in
                        Button(library.relativePath(to: file)) { play(hit, file) }
                    }.navigationTitle("选择音轨")
                }
            }
        }
    }

    private func resolve(_ hit: TranscriptHit) {
        if player.state.sourceURL != nil, player.state.subtitleURL == hit.file {
            player.listen(hit.cue)
            dismiss()
            onOpen?()
            return
        }
        let items = library.snapshot.items
        Task {
            let candidates = await Task.detached {
                items.filter { $0.isPlayable && !MediaLibrary.isVideo($0.url) }.map(\.url)
                    .filter { !SubtitleMatcher.rankedMatches(for: $0, subtitles: [hit.file]).isEmpty }
            }.value
            if candidates.count == 1, let file = candidates.first { play(hit, file) }
            else {
                matches = candidates.isEmpty ? items.filter { $0.isPlayable && !MediaLibrary.isVideo($0.url) }.map(\.url) : candidates
                selection = hit
            }
        }
    }

    private func play(_ hit: TranscriptHit, _ file: URL) {
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        let pair = library.workTrack(for: file)
        let queue = PlaybackQueue(source: pair.map { .work($0.0.id) } ?? .none,
                                  items: pair?.1?.tracks ?? [file], currentURL: file)
        player.listenToHit(hit, media: file, queue: queue)
        selection = nil
        dismiss()
        onOpen?()
    }
}
