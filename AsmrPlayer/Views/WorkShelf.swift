import SwiftUI

struct WorkShelf: View {
    @EnvironmentObject var library: LibraryViewModel
    @Binding var compactChrome: Bool
    @State private var clips = false

    var body: some View {
        List {
            if library.works.isEmpty {
                if library.isIndexing { ProgressView() }
                else { ContentUnavailableView("暂无音声作品", systemImage: "books.vertical") }
            }
            ForEach(library.works) { work in
                NavigationLink { WorkDetail(id: work.id) } label: { WorkLabel(work: work) }
            }
        }
        .listStyle(.plain)
        .contentMargins(.bottom, BottomChromeMetrics.stableScrollContentInset(showsMiniPlayer: true), for: .scrollContent)
        .navigationTitle("作品")
        .sheet(isPresented: $clips) { ClipCollection() }
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                BedtimeResumeButton()
                Button { clips = true } label: { Label("片段歌单", systemImage: "bookmark") }
            }
            ToolbarItem(placement: .topBarLeading) {
                Button { library.showsWorks = false } label: { Label("文件", systemImage: "folder") }
                    .accessibilityIdentifier("works.files")
            }
        }
        .onAppear { compactChrome = false }
        .refreshable { await library.reloadIndex() }
    }
}

struct WorkLabel: View {
    let work: VoiceWork
    var reason = ""
    @ObservedObject private var progress = PlaybackProgressStore.shared
    var body: some View {
        HStack(spacing: 14) {
            ArtworkTile(url: work.cover).frame(width: 70, height: 70).clipShape(.rect(cornerRadius: 12))
            VStack(alignment: .leading, spacing: 5) {
                Text(work.info.title).font(.headline).lineLimit(2)
                let details = [work.info.cv, work.info.circle, work.code ?? ""].filter { !$0.isEmpty }
                Text(reason.isEmpty ? details.joined(separator: " · ") : reason)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                if let tracks = work.primary?.tracks, !tracks.isEmpty {
                    let total = tracks.reduce(0.0) { $0 + (progress.record(for: $1)?.progress ?? 0) }
                    if total > 0 { ProgressView(value: total / Double(tracks.count)).tint(.yellow) }
                }
            }
        }.padding(.vertical, 5)
    }
}

struct WorkDetail: View {
    let id: String
    var onPlay: (() -> Void)?
    @EnvironmentObject var library: LibraryViewModel
    @EnvironmentObject var player: PlayerViewModel
    @State private var edit: WorkInfo?
    @State private var selected: String?
    @State private var gallery = false
    @State private var merge = false
    @State private var split = false

    var body: some View {
        if let work = library.works.first(where: { $0.id == id }) {
            let edition = work.editions.first { $0.id == selected } ?? work.primary
            List {
                VStack(spacing: 10) {
                    Button { gallery = true } label: {
                        ArtworkTile(url: work.cover, pixels: 840).frame(width: 172, height: 172)
                            .clipShape(.rect(cornerRadius: 16))
                    }.buttonStyle(.plain).disabled(work.images.isEmpty).accessibilityLabel("作品插画")
                        .accessibilityIdentifier("works.gallery")
                    Text(work.info.title).font(.title2.bold()).multilineTextAlignment(.center)
                    let fields = [work.info.cv.isEmpty ? "" : "CV " + work.info.cv, work.info.circle,
                                  work.info.series, work.code ?? "", work.info.tags].filter { !$0.isEmpty }
                    if !fields.isEmpty {
                        Text(fields.joined(separator: " · ")).font(.subheadline).foregroundStyle(.secondary)
                    }
                    if !work.images.isEmpty {
                        Button { gallery = true } label: { Label("作品插画", systemImage: "photo.stack") }
                            .buttonStyle(.bordered)
                    }
                }.frame(maxWidth: .infinity).listRowBackground(Color.clear)
                if let edition {
                    Section("正篇") {
                        Picker("版本", selection: Binding(get: { edition.id }, set: { newID in
                            selected = newID
                            var info = work.info
                            info.edition = newID
                            library.editNotes { $0.metadata[id] = info }
                        })) {
                            ForEach(work.editions) { item in Text(item.id).tag(item.id) }
                        }.accessibilityIdentifier("works.edition")
                        ForEach(edition.tracks, id: \.self) { url in row(url, work, edition) }
                    }
                }
                if !work.extra.isEmpty {
                    Section("特典 · 不自动连播") {
                        ForEach(work.extra, id: \.self) { url in row(url, work, nil) }
                    }
                }
            }
            .contentMargins(.bottom, BottomChromeMetrics.stableScrollContentInset(showsMiniPlayer: true), for: .scrollContent)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button("编辑作品") { edit = work.info }
                        Button("合并到其他作品") { merge = true }
                            .disabled(library.works.count < 2)
                        Button("拆分音轨") { split = true }.disabled(work.allAudio.count < 2)
                    } label: { Image(systemName: "ellipsis.circle") }
                }
            }
            .sheet(isPresented: $merge) {
                NavigationStack {
                    List(library.works.filter { $0.id != id }) { target in
                        Button(target.info.title) {
                            library.editNotes { notes in
                                for file in work.allAudio + work.images { notes.members[file.path] = target.id }
                            }
                            merge = false
                        }
                    }.navigationTitle("合并到其他作品")
                }
            }
            .sheet(isPresented: $split) { WorkSplit(work: work) }
            .sheet(isPresented: Binding(get: { edit != nil }, set: { if !$0 { edit = nil } })) {
                WorkEditor(info: edit ?? work.info) { info in library.editNotes { $0.metadata[id] = info } }
            }
            .fullScreenCover(isPresented: $gallery) {
                WorkGallery(work: work)
            }
        } else { ContentUnavailableView("作品已变更", systemImage: "folder.badge.questionmark") }
    }

    private func row(_ url: URL, _ work: VoiceWork, _ edition: VoiceEdition?) -> some View {
        HStack {
            Button {
                library.openTrack(url, in: work, edition: edition)
                onPlay?()
            } label: {
                Label(MediaLibrary.displayName(for: url), systemImage: player.state.sourceURL == url ? "waveform" : "play.fill")
                    .frame(maxWidth: .infinity, alignment: .leading).frame(minHeight: 44)
                    .contentShape(Rectangle())
            }.foregroundStyle(player.state.sourceURL == url ? Color.accentColor : Color.primary)
                .buttonStyle(.plain)
            PreviewControl(url: url)
        }
    }
}

private struct WorkSplit: View {
    let work: VoiceWork
    @EnvironmentObject var library: LibraryViewModel
    @Environment(\.dismiss) var dismiss
    @State private var name = ""
    @State private var selected = Set<URL>()
    var body: some View {
        NavigationStack {
            List {
                TextField("作品名", text: $name)
                ForEach(work.allAudio + work.images, id: \.self) { url in
                    Button {
                        if !selected.insert(url).inserted { selected.remove(url) }
                    } label: {
                        Label(url.pathComponents.suffix(3).joined(separator: "/"),
                              systemImage: selected.contains(url) ? "checkmark.circle.fill" : "circle")
                    }
                }
            }
            .navigationTitle("拆分音轨")
            .toolbar {
                Button("完成") {
                    let id = UUID().uuidString
                    library.editNotes { notes in
                        notes.metadata[id] = WorkInfo(title: name)
                        for url in selected { notes.members[url.path] = id }
                    }
                    dismiss()
                }.disabled(name.isEmpty || selected.isDisjoint(with: work.allAudio))
            }
        }
    }
}

private struct WorkEditor: View {
    @State var info: WorkInfo
    var save: (WorkInfo) -> Void
    @Environment(\.dismiss) var dismiss
    var body: some View {
        NavigationStack {
            Form {
                TextField("作品名", text: $info.title)
                TextField("声优与别名", text: $info.cv)
                TextField("社团", text: $info.circle)
                TextField("系列", text: $info.series)
                TextField("标签", text: $info.tags)
            }
            .navigationTitle("编辑作品")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("完成") { save(info); dismiss() } }
            }
        }
    }
}

private struct ArtworkTile: View {
    let url: URL?
    var pixels = 260
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            Rectangle().fill(.thinMaterial)
            if let image {
                GeometryReader { proxy in
                    Image(uiImage: image).resizable().scaledToFill()
                        .frame(width: proxy.size.width, height: proxy.size.height).clipped()
                }
            } else { Image(systemName: "waveform").font(.title).foregroundStyle(.secondary) }
        }.task(id: url) {
            image = nil
            guard let url else { return }
            let size = pixels
            let result = await Task.detached { MediaLibrary.artwork(url, pixels: size) }.value
            if !Task.isCancelled { image = result.map(UIImage.init(cgImage:)) }
        }
    }
}

struct WorkGallery: View {
    let work: VoiceWork
    @EnvironmentObject var library: LibraryViewModel
    @Environment(\.dismiss) var dismiss
    @State private var index: Int

    init(work: VoiceWork) {
        self.work = work
        _index = State(initialValue: work.images.firstIndex(where: { $0 == work.cover }) ?? 0)
    }

    var body: some View {
        NavigationStack {
            TabView(selection: $index) {
                ForEach(work.images.indices, id: \.self) { i in
                    if abs(i-index) <= 1 { ZoomArtwork(url: work.images[i]).tag(i) }
                    else { Color.clear.tag(i) }
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .background(Color.black)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .safeAreaInset(edge: .bottom) {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal) {
                        LazyHStack {
                            ForEach(work.images.indices, id: \.self) { i in
                                Button { index = i } label: {
                                    ArtworkTile(url: work.images[i]).frame(width: 54, height: 54).clipShape(.rect(cornerRadius: 8))
                                        .opacity(index == i ? 1 : 0.55)
                                }.id(i).accessibilityLabel(Text("\(i+1)"))
                                    .accessibilityIdentifier("gallery.thumbnail.\(i)")
                            }
                        }.padding(.horizontal)
                    }.frame(height: 64).onChange(of: index) { _, i in proxy.scrollTo(i, anchor: .center) }
                }
            }
            .navigationTitle("\(index + 1) / \(work.images.count)").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("完成") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button("设为封面") {
                        guard work.images.indices.contains(index) else { return }
                        var info = work.info
                        info.cover = work.images[index].path
                        library.editNotes { $0.metadata[work.id] = info }
                        dismiss()
                    }.accessibilityIdentifier("gallery.cover")
                }
            }
        }.preferredColorScheme(.dark)
    }
}

private struct ZoomArtwork: View {
    let url: URL
    @State private var image: UIImage?
    @State private var zoom: CGFloat = 1
    @State private var lastZoom: CGFloat = 1
    @State private var offset = CGSize.zero
    @State private var previous = CGSize.zero
    var body: some View {
        GeometryReader { proxy in
            Group {
                if let image { Image(uiImage: image).resizable().scaledToFit() }
                else { Image(systemName: "photo").foregroundStyle(.secondary) }
            }.frame(width: proxy.size.width, height: proxy.size.height)
                .scaleEffect(zoom).offset(offset)
                .gesture(MagnificationGesture().onChanged { value in
                    zoom = min(5, max(1, lastZoom * value))
                }.onEnded { _ in
                    lastZoom = zoom
                    if zoom == 1 { previous = .zero; offset = .zero }
                })
                .gesture(DragGesture().onChanged { drag in
                    let w = proxy.size.width * (zoom - 1) / 2, h = proxy.size.height * (zoom - 1) / 2
                    offset = CGSize(width: min(w,max(-w,previous.width + drag.translation.width)),
                                    height: min(h,max(-h,previous.height + drag.translation.height)))
                }.onEnded { _ in previous = offset }, including: zoom > 1 ? .all : .none)
                .onTapGesture(count: 2) { zoom = zoom > 1 ? 1 : 2; lastZoom = zoom; previous = .zero; offset = .zero }
        }.clipped()
        .task(id: url) {
            let frame = await Task.detached { MediaLibrary.artwork(url, pixels: 3200) }.value
            if !Task.isCancelled { image = frame.map(UIImage.init(cgImage:)) }
        }
    }
}
