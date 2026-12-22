import SwiftUI

struct CaptionPanel: View {
    @EnvironmentObject private var player: PlayerViewModel
    @EnvironmentObject private var library: LibraryViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var mode = 0
    @State private var choosing: Slot?
    @State private var selectionError: String?
    private var missing: [String] {
        guard let media = player.state.sourceURL else { return [] }
        let prefs = library.captionPreferences
        let lost = (prefs.bindings[media.path] ?? []).filter { !FileManager.default.fileExists(atPath: $0) }
        return lost + (prefs.disconnected[media.path] ?? [])
    }
    @EnvironmentObject private var settings: AppSettings
    private enum Slot: Int, Identifiable {
        case primary, secondary
        var id: Int { rawValue }
    }

    var body: some View {
        NavigationStack {
            Form {
                if player.state.isVideo && selectedCount == 0 {
                    Section {
                        Button { choosing = .primary } label: {
                            Label("加载字幕文件", systemImage: "folder")
                        }
                        .accessibilityIdentifier("captions.load")
                    } footer: {
                        if !pinned { Text("将字幕和视频放在同一文件夹，使用相同的文件名即可自动匹配。") }
                    }
                } else {
                    Section {
                        Picker("字幕", selection: Binding(get: { displayMode }, set: selectMode)) {
                            Text("关闭").tag(0)
                            Text("单语").tag(1)
                            Text("双语").tag(2)
                        }.pickerStyle(.segmented)
                    }
                }
                if let selectionError {
                    Text(selectionError).font(.callout).foregroundStyle(.red)
                }
                if !player.state.isVideo && !pinned && !pendingLanguages.isEmpty {
                    Section {
                        ForEach(pendingLanguages) { language in
                            Button {
                                choosing = player.state.subtitleURL == nil ? .primary : .secondary
                            } label: {
                                HStack {
                                    Text(language.title)
                                    Spacer()
                                    Text("选择字幕").foregroundStyle(.secondary)
                                }
                            }
                        }
                    } footer: { Text("本轨缺少匹配的字幕或有多个译本。下轨仍按作品设置选择。") }
                }
                if !missing.isEmpty {
                    Section("字幕文件已失联") {
                        ForEach(missing, id: \.self) { path in
                            Text(URL(fileURLWithPath: path).lastPathComponent).font(.caption)
                        }
                        Button("重新选择字幕") { choosing = player.state.subtitleURL == nil ? .primary : .secondary }
                    }
                }
                if displayMode > 0 {
                    track(.primary, file: player.state.subtitleURL)
                    if displayMode == 2 {
                        if player.secondaryURL != nil {
                            Button { player.swapCaptions() } label: {
                                Label("交换主副字幕", systemImage: "arrow.up.arrow.down")
                            }.accessibilityIdentifier("captions.swap")
                        }
                        track(.secondary, file: player.secondaryURL)
                    }
                }
                if player.state.isVideo {
                    videoPreferences
                } else {
                    workPreferences
                }
                if !player.state.isVideo && mode > 0 {
                    Section("听读字号") {
                        Stepper(value: $settings.primarySize, in: 0.8...1.8, step: 0.1) {
                            Text(L10n.string("主字幕") + "  " + settings.primarySize.formatted(.percent.precision(.fractionLength(0))))
                        }
                        if mode == 2 {
                            Stepper(value: $settings.secondarySize, in: 0.7...1.8, step: 0.1) {
                                Text(L10n.string("副字幕") + "  " + settings.secondarySize.formatted(.percent.precision(.fractionLength(0))))
                            }
                        }
                    }
                }
            }
            .navigationTitle("字幕与语言")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
            .onAppear { mode = selectedCount }
            .onChange(of: player.state.sourceURL) { _, _ in choosing = nil; mode = selectedCount }
            .onChange(of: player.state.subtitleURL) { _, _ in
                if mode != 2 || player.state.subtitleURL == nil { mode = selectedCount }
            }
            .onChange(of: player.secondaryURL) { _, _ in mode = selectedCount }
            .sheet(item: $choosing) { slot in
                if player.state.isVideo {
                    SubtitlePickerView(startDirectory: library.defaultSubtitleDirectory(for: player.state.sourceURL),
                                       excluding: slot == .secondary ? player.state.subtitleURL : nil) { item in
                        choosing = nil
                        selectionError = nil
                        library.chooseCaption(item.url, secondary: slot == .secondary) { selectionError = $0 }
                    }
                } else {
                    CaptionChoices(secondary: slot == .secondary)
                }
            }
        }
    }

    @ViewBuilder
    private var videoPreferences: some View {
        let files = [player.state.subtitleURL, player.secondaryURL].compactMap { $0 }
        let temporary = files.contains(where: library.isTemporaryCaption)
        if pinned || temporary {
            Section {
                Button("恢复自动匹配") {
                    selectionError = nil
                    if !player.state.subtitlesEnabled { player.setSubtitlesEnabled(true) }
                    library.followWorkCaptions()
                }
                .accessibilityIdentifier("captions.auto")
            } footer: {
                if settings.noHistory { Text("无痕收听期间仅本次生效") }
                else if temporary { Text("跨作品字幕仅本次使用") }
                else { Text("仅为本视频指定") }
            }
        }
    }

    private var workPreferences: some View {
        Section {
            Button("将字幕语言应用到本作品") { library.applyCaptionsToWork() }
                .accessibilityIdentifier("captions.apply")
                .disabled(mode != selectedCount || workID == nil || (mode == 0 && !pinned))
            Button("恢复跟随作品") { library.followWorkCaptions() }
                .disabled(!pinned)
        } footer: {
            if player.settings.noHistory { Text("无痕收听期间仅本次生效") }
            else if pinned { Text("仅为本音轨指定") }
            else if let id = workID, let choices = library.captionPreferences.works[id] {
                Text(choices.isEmpty ? L10n.string("关闭") : choices.map { $0.language.title }.joined(separator: " + "))
            } else { Text("根据首选字幕语言自动选择") }
        }
    }

    private var pendingLanguages: [CaptionLanguage] {
        guard let id = workID, let desired = library.captionPreferences.works[id] else { return [] }
        let chosen = [player.state.subtitleURL, player.secondaryURL].compactMap { $0 }.map { library.captionSource($0) }
        var pending = [CaptionLanguage]()
        for choice in desired {
            if !chosen.contains(where: { choice.matches(language: $0.language, translator: $0.translator) }),
               !pending.contains(choice.language) { pending.append(choice.language) }
        }
        return pending
    }

    private var workID: String? { player.state.sourceURL.flatMap { library.captionCatalog.workIDs[$0] } }
    private var pinned: Bool {
        guard let file = player.state.sourceURL else { return false }
        return library.captionPreferences.bindings[file.path] != nil
    }
    private var selectedCount: Int { player.state.subtitleURL == nil ? 0 : player.secondaryURL == nil ? 1 : 2 }
    private var displayMode: Int {
        guard player.state.isVideo else { return mode }
        return player.state.subtitlesEnabled ? selectedCount : 0
    }

    private func selectMode(_ value: Int) {
        selectionError = nil
        mode = value
        if value == 0 { library.disableTrackCaptions(); return }
        if !player.state.subtitlesEnabled { player.setSubtitlesEnabled(true) }
        if player.state.subtitleURL == nil { choosing = .primary }
        else if value == 1 { player.setSecondary(nil) }
        else if player.secondaryURL == nil { choosing = .secondary }
    }

    @ViewBuilder
    private func track(_ slot: Slot, file: URL?) -> some View {
        let second = slot == .secondary
        Section {
            Button { choosing = slot } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        if let file {
                            let source = library.captionSource(file)
                            Text([source.language.title, source.translator, file.pathExtension.uppercased()]
                                .compactMap { $0 }.joined(separator: " · "))
                            Text(library.relativePath(to: file)).font(.caption).foregroundStyle(.secondary)
                                .lineLimit(2).truncationMode(.middle)
                        } else { Text("选择字幕") }
                    }
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption)
                }.contentShape(Rectangle())
            }.disabled(second && player.state.subtitleURL == nil)
                .accessibilityIdentifier(second ? "captions.second" : "captions.first")
            if let file {
                CaptionTools(file: file, second: second)
            }
        } header: { Text(second ? "副字幕" : "主字幕") }
          footer: { if !second && file != nil { Text("正值提前显示，负值延后显示。") } }
    }
}

private struct CaptionTools: View {
    @EnvironmentObject var library: LibraryViewModel
    @EnvironmentObject var player: PlayerViewModel
    let file: URL
    let second: Bool
    @State private var suggestion: CaptionLanguage?
    @State private var decoding = false
    @State private var encodingError: String?
    private var raw: [SubtitleCue] { second ? player.secondaryCues : player.primaryCues }
    private var offset: Double { second ? player.captionOptions.secondOffset : player.state.subtitleOffset }

    var body: some View {
        let active = second ? player.activeSecondary : player.activePrimary
        let source = library.captionSource(file)
        let concealed = player.hiddenCaption == file
        if !concealed, let preview = active.first {
            Text(preview.text).font(.callout).lineLimit(3)
        } else if !concealed {
            Text("当前无字幕").font(.caption).foregroundStyle(.secondary)
        }
        HStack {
            Stepper(onIncrement: { adjust(0.1) }, onDecrement: { adjust(-0.1) }) {
                Text(String(format: "%+.1f s", offset)).monospacedDigit()
            }
            Button { adjust(-offset) } label: {
                Image(systemName: "arrow.counterclockwise").frame(width: 44, height: 44)
            }.buttonStyle(.borderless).accessibilityLabel("重置字幕偏移")
        }
        if library.isTemporaryCaption(file) {
            Text("偏移仅本次生效").font(.caption).foregroundStyle(.secondary)
        }
        DisclosureGroup("语言与校正") {
            Menu {
                ForEach(CaptionLanguage.allCases) { tag in
                    Button(tag.title) { library.correctLanguage(tag, file: file) }
                }
                Button("自动识别") { library.correctLanguage(nil, file: file) }
            } label: {
                HStack { Text("指定语言"); Spacer(); Text(source.language.title) }
            }
            if source.language == .unknown, let suggestion {
                Button(L10n.string("建议语言") + " · " + suggestion.title) {
                    library.correctLanguage(suggestion, file: file)
                }
            }
            if let lead = raw.first?.fileLead, lead != 0 {
                Toggle(L10n.string("采用文件偏移") + String(format: "  %+.2f s", lead), isOn: Binding(
                    get: { !player.ignoresFileLead(file) }, set: { library.useFileLead(file, enabled: $0) }))
            }
            Picker("字幕编码", selection: Binding(
                get: { library.captionPreferences.encoding(for: file) },
                set: changeEncoding
            )) {
                ForEach(SubtitleEncoding.allCases, id: \.self) { choice in
                    Text(choice.title).tag(choice)
                }
            }
            .pickerStyle(.menu)
            .disabled(decoding)
            .accessibilityIdentifier(second ? "captions.encoding.second" : "captions.encoding.first")
            if let encodingError {
                Text(encodingError).font(.footnote).foregroundStyle(.red)
            }
            if !concealed, active.isEmpty, let sample = raw.first {
                LabeledContent("首句预览") { Text(sample.text).lineLimit(3) }.font(.callout)
            }
        }
        .task(id: raw.first?.id) {
            suggestion = nil
            guard source.language == .unknown else { return }
            let sample = Array(raw.prefix(32))
            let hint = await Task.detached {
                let labels = Set(sample.flatMap(\.languages))
                return labels.count > 1 ? CaptionLanguage.mixed : labels.first ?? CaptionLanguage.suggestion(sample)
            }.value
            if !Task.isCancelled { suggestion = hint }
        }
        .onChange(of: file) { _, _ in encodingError = nil }
        if player.secondaryURL != nil {
            Button(concealed ? "恢复隐藏的字幕" : "暂时隐藏此字幕") { player.toggleCaptionVisibility(file) }
        }
    }

    private func changeEncoding(_ choice: SubtitleEncoding) {
        guard !decoding else { return }
        decoding = true
        encodingError = nil
        Task {
            defer { decoding = false }
            do { try await library.changeCaptionEncoding(choice, for: file) }
            catch is SubtitleParser.ParserError {
                encodingError = L10n.string("所选编码无法读取这份字幕，已保留原设置。")
            } catch { encodingError = error.localizedDescription }
        }
    }

    private func adjust(_ delta: Double) {
        if second { player.adjustSecondary(delta) } else { player.nudgeSubtitle(delta) }
    }
}

struct CaptionChoices: View {
    @EnvironmentObject var library: LibraryViewModel
    @EnvironmentObject var player: PlayerViewModel
    @Environment(\.dismiss) var dismiss
    @State private var manual = false
    let secondary: Bool

    var body: some View {
        let candidates = player.state.sourceURL.flatMap { library.captionCatalog.forward[$0] } ?? []
        let grouped = Dictionary(grouping: candidates, by: library.captionPreferences.language)
        NavigationStack {
            List {
                Button("手动指定文件") { manual = true }
                ForEach(CaptionLanguage.allCases) { language in
                    if let files = grouped[language] {
                        Section(language.title) {
                            ForEach(files) { source in
                                Button { select(source.url) } label: {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(source.url.lastPathComponent).foregroundStyle(.primary)
                                        Text(library.relativePath(to: source.url))
                                            .font(.caption).foregroundStyle(.secondary)
                                        if source.conflict && library.captionPreferences.languages[source.url.path] == nil {
                                            Text("语言标记冲突，请确认").font(.caption)
                                        }
                                    }
                                }.disabled(secondary && source.url == player.state.subtitleURL)
                            }
                        }
                    }
                }
            }
            .navigationTitle(secondary ? "副字幕" : "主字幕")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } } }
            .sheet(isPresented: $manual) {
                SubtitlePickerView(startDirectory: library.defaultSubtitleDirectory(for: player.state.sourceURL)) {
                    manual = false
                    select($0.url)
                }
            }
        }
    }

    private func select(_ file: URL) {
        library.chooseCaption(file, secondary: secondary)
        dismiss()
    }
}
