import Combine
import Foundation
import UIKit

@MainActor
final class LibraryViewModel: ObservableObject {
    @Published private(set) var currentDirectory: URL
    @Published private(set) var items: [LibraryItem] = []
    @Published var errorMessage: String?
    @Published var statusMessage: String?
    @Published private(set) var isSelecting = false
    @Published private(set) var selectedItemPaths: Set<String> = []
    @Published private(set) var clipboard: LibraryClipboard?
    @Published private(set) var snapshot: LibrarySnapshot
    @Published private(set) var isIndexing = false
    @Published var showsWorks = UserDefaults.standard.bool(forKey: "works.start") {
        didSet { UserDefaults.standard.set(showsWorks, forKey: "works.start") }
    }
    private(set) var trackKeywords = [URL: String]()
    private(set) var worksRevision = UUID()
    @Published private(set) var works: [VoiceWork] = []
    @Published private(set) var notes: ListeningNotes
    let notebook: ListeningStore
    private var worksTask: Task<Void, Never>?
    @Published var conflictingSubtitle: URL?
    var searchableItems: [LibraryItem] { snapshot.items }

    private let fileManager = FileManager.default
    private let subtitleMemoryStore: SubtitleMemoryStore
    let rootDirectory: URL
    private let support: URL
    private let progressStore: PlaybackProgressStore
    private let playlistStore: PlaylistStore
    let transcripts = TranscriptIndex()
    private weak var player: PlayerViewModel?
    private var lastDirectorySignature = ""
    private var lastRootSignature = ""
    private var syncTask: Task<Void, Never>?
    private var searchIndexTask: Task<LibrarySnapshot, Never>?
    private var subtitleTask: Task<Void, Never>?
    private var languageObserver: AnyCancellable?

    init(root: URL? = nil, support: URL = AppStorageLocation.applicationSupportDirectory,
         progress: PlaybackProgressStore = .shared, playlists: PlaylistStore, player: PlayerViewModel) {
        let directory = root ?? Self.documentsDirectory()
        notebook = ListeningStore(directory: support, root: directory)
        notes = notebook.value
        snapshot = LibrarySnapshot(root: directory)
        rootDirectory = directory
        currentDirectory = directory
        self.support = support
        self.progressStore = progress
        self.playlistStore = playlists
        self.player = player
        playlists.player = player
        subtitleMemoryStore = SubtitleMemoryStore(directory: support, root: directory)
        retryPendingChange()
        player.library = self
        player.subtitleAutoloadHandler = { [weak self] mediaURL in
            self?.autoLoadSubtitle(for: mediaURL)
        }
        languageObserver = player.settings.$preferredSubtitleLanguage.dropFirst().sink { [weak self] language in
            Task { @MainActor [weak self] in
                guard let self, let player = self.player, let url = player.state.sourceURL,
                      player.settings.preferredSubtitleLanguage == language,
                      self.subtitleMemoryStore.subtitle(for: url) == nil else { return }
                self.autoLoadSubtitle(for: url)
            }
        }
        refresh()
        if root == nil { startExternalFolderSync() }
    }

    deinit {
        worksTask?.cancel()
        syncTask?.cancel()
        searchIndexTask?.cancel()
        subtitleTask?.cancel()
    }

    var mediaDirectory: URL {
        rootDirectory.appendingPathComponent("media", isDirectory: true)
    }

    var subtitleDirectory: URL {
        rootDirectory.appendingPathComponent("subtitle", isDirectory: true)
    }

    var canGoBack: Bool {
        normalized(currentDirectory.path) != normalized(rootDirectory.path)
    }

    var directoryTitle: String {
        canGoBack ? currentDirectory.lastPathComponent : L10n.string("本地")
    }

    func relativePath(to url: URL) -> String {
        let root = rootDirectory.path
        if url.path == root { return "" }
        guard url.path.hasPrefix(root + "/") else { return url.lastPathComponent }
        return String(url.path.dropFirst(root.count + 1))
    }

    var breadcrumbs: String {
        guard canGoBack else { return AppStorageLocation.localizedFilesPath }
        let relative = currentDirectory.path.replacingOccurrences(of: rootDirectory.path, with: "")
            .split(separator: "/")
            .joined(separator: " > ")
        return AppStorageLocation.localizedFilesPath(relativePath: relative)
    }

    func refresh(rebuildIndex: Bool = true) {
        do {
            try ensureRootDirectory()
            while !isDirectory(currentDirectory), canGoBack {
                currentDirectory.deleteLastPathComponent()
            }
            items = try scan(directory: currentDirectory)
            selectedItemPaths.formIntersection(items.map { pathKey(for: $0.url) })
            lastDirectorySignature = Self.signature(of: items)
            if !canGoBack { lastRootSignature = lastDirectorySignature }
            if rebuildIndex { scheduleSearchIndexRefresh() }
        } catch {
            errorMessage = L10n.format("无法读取资料库：%@", error.localizedDescription)
        }
    }

    func reloadIndex() async {
        scheduleSearchIndexRefresh()
        _ = await searchIndexTask?.value
        while isIndexing && !Task.isCancelled { try? await Task.sleep(for: .milliseconds(10)) }
        await worksTask?.value
    }

    func enter(_ item: LibraryItem) {
        guard item.kind == .folder else { return }
        enterFolder(url: item.url)
    }

    func goBack() {
        guard canGoBack else { return }
        clearSelection()
        currentDirectory.deleteLastPathComponent()
        refresh(rebuildIndex: false)
    }

    func goRoot() {
        clearSelection()
        currentDirectory = rootDirectory
        refresh(rebuildIndex: false)
    }

    func enterFolder(url: URL) {
        guard isDirectory(url), isInsideRoot(url) else { return }
        clearSelection()
        currentDirectory = url
        refresh(rebuildIndex: false)
    }

    func revealStorageLocation() {
        #if os(iOS)
        guard let filesURL = URL(string: "shareddocuments://") else {
            errorMessage = L10n.string("无法打开文件 App，请手动前往应用文件夹。")
            return
        }

        let encodedPath = rootDirectory.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? rootDirectory.path
        let exactFilesURL = URL(string: "shareddocuments://\(encodedPath)")
        UIApplication.shared.open(exactFilesURL ?? filesURL) { [weak self] success in
            guard !success else { return }
            UIApplication.shared.open(filesURL) { [weak self] fallbackSuccess in
                guard !fallbackSuccess else { return }
                Task { @MainActor [weak self] in
                    self?.errorMessage = L10n.string("无法打开文件 App，请手动前往应用文件夹。")
                }
            }
        }
        #endif
    }

    func importMedia(from url: URL, queue: PlaybackQueue? = nil, player: PlayerViewModel) {
        guard FileManager.default.fileExists(atPath: url.path) else {
            errorMessage = L10n.string("文件已失效，请重新选择。")
            return
        }
        player.openMedia(url: url, queue: queue ?? playbackQueue(for: url), autoplay: true, expandVideo: true)
    }

    func importSubtitle(from url: URL, player: PlayerViewModel, remember: Bool = true) {
        conflictingSubtitle = nil
        if player.openSubtitle(url: url), let mediaURL = player.state.sourceURL {
            subtitleTask?.cancel()
            guard remember, !player.settings.noHistory else { return }
            do { try subtitleMemoryStore.save(subtitle: url, for: mediaURL) }
            catch { errorMessage = L10n.format("无法保存字幕关联：%@", error.localizedDescription) }
        }
    }

    func createFolder(named rawName: String) {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard FolderNameValidator.isValid(name) else {
            errorMessage = L10n.string("请输入有效的单层文件夹名称。")
            return
        }
        do {
            let url = uniqueFolder(named: name, in: currentDirectory)
            try fileManager.createDirectory(at: url, withIntermediateDirectories: false)
            refresh()
        } catch {
            errorMessage = L10n.format("新建文件夹失败：%@", error.localizedDescription)
        }
    }

    func delete(_ item: LibraryItem) {
        deleteItems([item.url])
    }

    var selectedItems: [LibraryItem] {
        items.filter { selectedItemPaths.contains(pathKey(for: $0.url)) }
    }

    var selectedCount: Int {
        selectedItemPaths.count
    }

    var allCurrentPageSelected: Bool {
        !items.isEmpty && items.allSatisfy { selectedItemPaths.contains(pathKey(for: $0.url)) }
    }

    var canPaste: Bool {
        clipboard != nil
    }

    var copiedMediaURLs: [URL] {
        guard clipboard?.operation == .copy else { return [] }
        return clipboard?.items.filter { MediaLibrary.mediaExtensions.contains($0.pathExtension.lowercased()) } ?? []
    }

    func isSelected(_ item: LibraryItem) -> Bool {
        selectedItemPaths.contains(pathKey(for: item.url))
    }

    func beginSelection(with item: LibraryItem) {
        isSelecting = true
        selectedItemPaths = [pathKey(for: item.url)]
    }

    func toggleSelectionMode() {
        if isSelecting {
            clearSelection()
        } else {
            isSelecting = true
        }
    }

    func toggleSelection(_ item: LibraryItem) {
        let key = pathKey(for: item.url)
        if selectedItemPaths.contains(key) {
            selectedItemPaths.remove(key)
        } else {
            selectedItemPaths.insert(key)
        }
    }

    func toggleSelectAllCurrentPage() {
        guard !items.isEmpty else { return }
        if allCurrentPageSelected {
            selectedItemPaths.removeAll()
        } else {
            selectedItemPaths = Set(items.map { pathKey(for: $0.url) })
        }
        isSelecting = true
    }

    func copySelection() {
        let urls = selectedItems.map(\.url)
        guard !urls.isEmpty else { return }
        clipboard = LibraryClipboard(operation: .copy, items: urls)
        setStatusMessage(L10n.count("copied_item_count", urls.count))
    }

    func cutSelection() {
        let urls = selectedItems.map(\.url)
        guard !urls.isEmpty else { return }
        clipboard = LibraryClipboard(operation: .cut, items: urls)
        setStatusMessage(L10n.count("cut_item_count", urls.count))
    }

    func pasteClipboard() {
        guard let clipboard else { return }
        var result = FileOperationResult()
        for source in clipboard.items {
            do {
                guard isInsideRoot(source), isInsideRoot(currentDirectory),
                      fileManager.fileExists(atPath: source.path) else { throw CocoaError(.fileNoSuchFile) }
                if clipboard.operation == .cut && pathKey(for: source.deletingLastPathComponent()) == pathKey(for: currentDirectory) {
                    result.skipped += 1
                    continue
                }
                guard !isSameOrAncestor(source, destination: currentDirectory) else {
                    throw CocoaError(.fileWriteInvalidFileName)
                }
                let destination = uniqueDestinationURL(for: source, in: currentDirectory)
                // If a file appeared after the name check, let FileManager report the conflict.
                switch clipboard.operation {
                case .copy:
                    try fileManager.copyItem(at: source, to: destination)
                case .cut:
                    try performChange(LibraryChange(source, movingTo: destination), result: &result) {
                        try fileManager.moveItem(at: source, to: destination)
                    }
                }
                result.succeeded += 1
            } catch {
                result.failed(source, error: error)
            }
        }
        if clipboard.operation == .cut {
            self.clipboard = result.retry.isEmpty ? nil : LibraryClipboard(operation: .cut, items: result.retry)
        }
        finish(result)
    }

    func deleteSelection() {
        deleteItems(selectedItems.map(\.url))
    }

    private func deleteItems(_ urls: [URL]) {
        var result = FileOperationResult()
        for url in urls {
            do {
                guard isInsideRoot(url), pathKey(for: url) != pathKey(for: rootDirectory) else {
                    throw CocoaError(.fileWriteNoPermission)
                }
                try performChange(LibraryChange(url), result: &result) {
                    try fileManager.removeItem(at: url)
                }
                result.succeeded += 1
            } catch {
                result.failed(url, error: error)
            }
        }
        if result.retry.isEmpty { clearSelection() }
        finish(result)
    }

    private var journal: URL { support.appendingPathComponent("pending-library-change.plist") }

    var hasPendingChange: Bool { fileManager.fileExists(atPath: journal.path) }

    func retryPendingChange() {
        do {
            try recoverPendingChange()
            errorMessage = nil
        } catch {
            errorMessage = L10n.format("文件关联待恢复：%@", error.localizedDescription)
        }
    }

    private func recoverPendingChange() throws {
        guard hasPendingChange else { return }
        let change = try PropertyListDecoder().decode(LibraryChange.self, from: Data(contentsOf: journal))
        let sourceExists = fileManager.fileExists(atPath: change.source)
        let destinationExists = change.destination.map { fileManager.fileExists(atPath: $0) } ?? false
        if !sourceExists && (destinationExists || change.destination == nil) {
            try applyMetadata(change)
        } else if !sourceExists || destinationExists {
            // Both ends missing, or both occupied. Never guess which file belongs to the user.
            throw CocoaError(.fileReadUnknown)
        }
        try fileManager.removeItem(at: journal)
    }

    private func performChange(_ change: LibraryChange, result: inout FileOperationResult, operation: () throws -> Void) throws {
        try recoverPendingChange()
        if let url = player?.state.sourceURL, change.includes(url.standardizedFileURL.path) {
            player?.savePlaybackProgress(force: true)
        }
        try progressStore.persistNow()
        try AppStorageLocation.ensureDirectory(for: journal)
        try PropertyListEncoder().encode(change).write(to: journal, options: .atomic)
        do {
            try operation()
        } catch {
            try? fileManager.removeItem(at: journal)
            throw error
        }
        // A committed move must not be retried as a second file operation.
        do {
            try applyMetadata(change)
            try fileManager.removeItem(at: journal)
        } catch {
            result.repairError = error.localizedDescription
        }
        player?.apply(change)
        VideoMetadataStore.shared.apply(change)
    }

    private func applyMetadata(_ change: LibraryChange) throws {
        try progressStore.apply(change)
        try subtitleMemoryStore.apply(change)
        try playlistStore.apply(change)
        try notebook.edit { $0.apply(change) }
        notes = notebook.value
    }

    private func finish(_ result: FileOperationResult) {
        let summary = L10n.format("成功 %d，跳过 %d，失败 %d", result.succeeded, result.skipped, result.retry.count)
        if let repairError = result.repairError, hasPendingChange {
            statusMessage = nil
            errorMessage = summary + "\n" + L10n.format("文件关联待恢复：%@", repairError)
        } else if let failure = result.failure {
            statusMessage = nil
            errorMessage = summary + "\n" + (hasPendingChange ? L10n.format("文件关联待恢复：%@", failure) : failure)
        } else {
            setStatusMessage(summary)
        }
        refresh()
    }

    func clearSelection() {
        isSelecting = false
        selectedItemPaths.removeAll()
    }

    func subtitleBrowserItems(in directory: URL) -> [LibraryItem] {
        do {
            return try scan(directory: directory).filter { item in
                item.kind == .folder || item.kind == .subtitle
            }
        } catch {
            errorMessage = L10n.format("无法读取字幕目录：%@", error.localizedDescription)
            return []
        }
    }

    func mediaBrowserItems(in directory: URL) -> [LibraryItem] {
        do {
            return try scan(directory: directory).filter { item in
                item.kind == .folder || item.kind == .media
            }
        } catch {
            errorMessage = L10n.format("无法读取媒体目录：%@", error.localizedDescription)
            return []
        }
    }

    func defaultSubtitleDirectory(for mediaURL: URL?) -> URL {
        guard let mediaURL else { return rootDirectory }
        let directory = mediaURL.deletingLastPathComponent()
        guard isInsideRoot(directory), isDirectory(directory) else { return rootDirectory }
        return directory
    }

    func canGoBack(from directory: URL) -> Bool {
        normalized(directory.path) != normalized(rootDirectory.path)
    }

    func parentDirectory(of directory: URL) -> URL {
        guard canGoBack(from: directory) else { return rootDirectory }
        return directory.deletingLastPathComponent()
    }

    func breadcrumbs(for directory: URL) -> String {
        guard canGoBack(from: directory) else { return AppStorageLocation.localizedFilesPath }
        let relative = directory.path.replacingOccurrences(of: rootDirectory.path, with: "")
            .split(separator: "/")
            .joined(separator: " > ")
        return AppStorageLocation.localizedFilesPath(relativePath: relative)
    }

    private func ensureRootDirectory() throws {
        try fileManager.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
        if rootDirectory == Self.documentsDirectory() { try ensureInitialDefaultFoldersIfNeeded() }
    }

    private func ensureInitialDefaultFoldersIfNeeded() throws {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: Self.defaultFoldersCreatedKey) else { return }
        try fileManager.createDirectory(at: mediaDirectory, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: subtitleDirectory, withIntermediateDirectories: true)
        defaults.set(true, forKey: Self.defaultFoldersCreatedKey)
    }

    private func scan(directory: URL) throws -> [LibraryItem] {
        guard fileManager.fileExists(atPath: directory.path) else { return [] }
        let urls = try fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]
        )

        return urls.compactMap { LibraryScanner.makeItem($0, fileManager: fileManager) }
            .map(snapshot.classified)
            .sorted(by: LibraryScanner.ordered)
    }

    private func startExternalFolderSync() {
        syncTask = Task { [weak self] in
            var cursor = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, let self else { return }
                guard UIApplication.shared.applicationState == .active else { continue }
                let directory = self.currentDirectory
                let root = self.rootDirectory
                let index = self.snapshot
                let start = cursor
                cursor &+= 64
                let snapshot = await Task.detached(priority: .utility) {
                    let current = Self.directorySignature(for: directory)
                    let rootSignature = directory == root ? current : Self.directorySignature(for: root)
                    return (current, rootSignature, index.hasChanges(start: start, limit: 64))
                }.value
                guard !Task.isCancelled, directory == self.currentDirectory else { continue }
                let changed = snapshot.1 != self.lastRootSignature
                self.lastRootSignature = snapshot.1
                if snapshot.0 != self.lastDirectorySignature {
                    self.refresh()
                } else if (changed || (snapshot.2 && self.snapshot.id == index.id)) && !self.isIndexing {
                    self.scheduleSearchIndexRefresh()
                }
            }
        }
    }

    private func scheduleSearchIndexRefresh() {
        searchIndexTask?.cancel()
        isIndexing = true
        let task = Task.detached(priority: .utility) { [rootDirectory] in
            LibraryScanner.scan(in: rootDirectory)
        }
        searchIndexTask = task
        Task { [weak self] in
            let result = await task.value
            guard !task.isCancelled else { return }
            self?.snapshot = result
            if let self, self.items.contains(where: { $0.fileExtension == "TXT" }) {
                self.items = self.items.map(result.classified)
            }
            self?.rebuildWorks()
            self?.isIndexing = false
        }
    }

    func editNotes(_ change: (inout ListeningNotes) -> Void) {
        do {
            try notebook.edit(change)
            let prior = notes
            notes = notebook.value
            if prior.metadata != notes.metadata || prior.members != notes.members { rebuildWorks() }
        } catch { errorMessage = error.localizedDescription }
    }

    private func rebuildWorks() {
        worksTask?.cancel()
        let index = snapshot, current = notes
        worksTask = Task { [weak self] in
            let task = Task.detached(priority: .utility) {
                let works = VoiceWork.build(index: index, notes: current)
                return (works, VoiceWork.trackKeywords(works))
            }
            let (works, keywords) = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
            guard !Task.isCancelled, self?.snapshot.id == index.id else { return }
            self?.trackKeywords = keywords
            self?.worksRevision = UUID()
            self?.works = works
            self?.player?.refreshWorkArtwork()
        }
    }

    func openTrack(_ url: URL, in work: VoiceWork, edition: VoiceEdition?) {
        guard let player else { return }
        let tracks = edition?.tracks ?? [url]
        let queue = PlaybackQueue(source: .work(work.id), items: tracks, currentURL: url)
        importMedia(from: url, queue: queue, player: player)
    }

    func workTrack(for url: URL) -> (VoiceWork, VoiceEdition?)? {
        for work in works {
            if let edition = work.editions.first(where: { $0.tracks.contains(url) }) { return (work, edition) }
            if work.extra.contains(url) { return (work, nil) }
        }
        return nil
    }

    private func playbackQueue(for url: URL) -> PlaybackQueue {
        let directory = url.deletingLastPathComponent()
        let mediaKind = PlaybackMediaKind(url: url)
        let candidates: [LibraryItem]
        if pathKey(for: directory) == pathKey(for: currentDirectory) {
            candidates = items
        } else {
            candidates = searchableItems.filter {
                $0.kind == .media && $0.url.deletingLastPathComponent() == directory
            }
        }
        var urls = candidates.filter { $0.kind == .media && mediaKind.matches($0.url) }.map(\.url)
        if !urls.contains(url), let entries = try? fileManager.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ) {
            // A search result may be opened while its directory is still being indexed.
            urls = entries.filter { mediaKind.matches($0) && !isDirectory($0) }
                .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        }
        return PlaybackQueue(
            source: .folder(directory),
            items: urls.contains(url) ? urls : [url], currentURL: url
        )
    }

    private func autoLoadSubtitle(for url: URL) {
        subtitleTask?.cancel()
        guard let player, let token = player.activeDurationToken else { return }
        let language = player.settings.preferredSubtitleLanguage
        var remembered = subtitleMemoryStore.subtitle(for: url)
        conflictingSubtitle = nil
        if let saved = remembered, WorkIdentity.conflict(url, saved) {
            conflictingSubtitle = saved
            remembered = nil
        }
        let index = searchIndexTask
        let directory = url.deletingLastPathComponent()
        let siblings = pathKey(for: directory) == pathKey(for: currentDirectory) ? items : []
        subtitleTask = Task.detached(priority: .userInitiated) { [weak player] in
            var match = remembered.flatMap(Self.readSubtitle)
            let stem = MediaLibrary.displayName(for: url).lowercased()
            if match == nil, !Task.isCancelled, !siblings.isEmpty {
                let sameTitle = siblings.filter { $0.kind == .subtitle && $0.title.lowercased().hasPrefix(stem) }
                match = Self.match(url, candidates: sameTitle.map(\.url), language: language)
            }
            if match == nil && !Task.isCancelled {
                let local = (try? FileManager.default.contentsOfDirectory(
                    at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles
                )) ?? []
                let candidates = local.filter { MediaLibrary.subtitleExtensions.contains($0.pathExtension.lowercased()) }
                let prefixed = candidates.filter {
                    let name = MediaLibrary.displayName(for: $0).lowercased()
                    return name.hasPrefix(stem)
                }
                match = Self.match(url, candidates: prefixed, language: language)
                if match == nil, prefixed.count < candidates.count, !Task.isCancelled {
                    match = Self.match(url, candidates: candidates, language: language)
                }
                if match == nil, !Task.isCancelled, let index {
                    let items = await index.value.items
                    let others = items.lazy.filter { $0.kind == .subtitle && $0.url.deletingLastPathComponent() != directory }
                    match = Self.match(url, candidates: others.map(\.url), language: language)
                }
            }
            guard !Task.isCancelled, let result = match else { return }
            await MainActor.run { [weak player] in
                guard !Task.isCancelled, let player, player.activeDurationToken == token,
                      player.settings.preferredSubtitleLanguage == language,
                      FileManager.default.fileExists(atPath: result.url.path) else { return }
                player.installSubtitles(result.cues, from: result.url, automatic: true)
            }
        }
    }

    private nonisolated static func match(_ url: URL, candidates: [URL], language: SubtitleLanguage) -> ParsedSubtitle? {
        guard !candidates.isEmpty, !Task.isCancelled else { return nil }
        let matches = SubtitleMatcher.rankedMatches(for: url, subtitles: candidates, preferredLanguage: language)
        for match in matches.prefix(5) {
            guard !Task.isCancelled else { return nil }
            if let parsed = readSubtitle(match.url) { return parsed }
        }
        return nil
    }

    private nonisolated static func readSubtitle(_ url: URL) -> ParsedSubtitle? {
        guard let cues = try? MediaLibrary.secureRead(from: url, operation: { try SubtitleParser.parse(url: url) }) else {
            return nil
        }
        return ParsedSubtitle(url: url, cues: cues)
    }

    private func uniqueFolder(named name: String, in directory: URL) -> URL {
        var candidate = directory.appendingPathComponent(name, isDirectory: true)
        var count = 1
        while fileManager.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("\(name)-\(count)", isDirectory: true)
            count += 1
        }
        return candidate
    }

    private func uniqueDestinationURL(for source: URL, in directory: URL) -> URL {
        let isDirectory = (try? source.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        let fileName = isDirectory ? source.lastPathComponent : source.deletingPathExtension().lastPathComponent
        let fileExtension = isDirectory ? "" : source.pathExtension
        var candidate = destinationURL(named: fileName, extension: fileExtension, isDirectory: isDirectory, in: directory)
        var count = 1
        while fileManager.fileExists(atPath: candidate.path) {
            candidate = destinationURL(named: "\(fileName)-\(count)", extension: fileExtension, isDirectory: isDirectory, in: directory)
            count += 1
        }
        return candidate
    }

    private func destinationURL(named name: String, extension fileExtension: String, isDirectory: Bool, in directory: URL) -> URL {
        if isDirectory {
            return directory.appendingPathComponent(name, isDirectory: true)
        }
        if fileExtension.isEmpty {
            return directory.appendingPathComponent(name)
        }
        return directory.appendingPathComponent(name).appendingPathExtension(fileExtension)
    }

    private func isSameOrAncestor(_ source: URL, destination: URL) -> Bool {
        let sourcePath = normalized(source.path)
        let destinationPath = normalized(destination.path)
        return destinationPath == sourcePath || destinationPath.hasPrefix(sourcePath + "/")
    }

    private func pathKey(for url: URL) -> String {
        normalized(url.path)
    }

    private func setStatusMessage(_ text: String) {
        statusMessage = text
        errorMessage = nil
    }

    private nonisolated static func signature(of items: [LibraryItem]) -> String {
        items.map {
            "\($0.url.lastPathComponent):\($0.kind == .folder ? "d" : "f"):\($0.fileSize):\($0.modifiedAt.timeIntervalSince1970)"
        }.sorted().joined(separator: "|")
    }

    private nonisolated static func directorySignature(for directory: URL) -> String {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey, .isDirectoryKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]
        ) else { return "missing" }
        return urls.map { url in
            let info = try? url.resourceValues(forKeys: keys)
            let flag = info?.isDirectory == true ? "d" : "f"
            let date = info?.contentModificationDate ?? .distantPast
            return "\(url.lastPathComponent):\(flag):\(info?.fileSize ?? 0):\(date.timeIntervalSince1970)"
        }.sorted().joined(separator: "|")
    }

    private func normalized(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.path
    }

    private func isDirectory(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
    }

    private func isInsideRoot(_ url: URL) -> Bool {
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        let root = rootDirectory.resolvingSymlinksInPath().standardizedFileURL.path
        return path == root || path.hasPrefix(root + "/")
    }

    private static func documentsDirectory() -> URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    private static let defaultFoldersCreatedKey = "library.defaultFoldersCreated"
}

private struct FileOperationResult {
    var succeeded = 0
    var skipped = 0
    var retry: [URL] = []
    var failure: String?
    var repairError: String?

    mutating func failed(_ url: URL, error: Error) {
        retry.append(url)
        if failure == nil { failure = url.lastPathComponent + " — " + error.localizedDescription }
    }
}

struct LibraryClipboard {
    enum Operation {
        case copy
        case cut
    }

    let operation: Operation
    let items: [URL]
}

@MainActor
private final class SubtitleMemoryStore {
    private let fileURL: URL
    private var readError: Error?
    private var cache: [String: String]

    init(directory: URL, root: URL) {
        let fileManager = FileManager.default
        fileURL = directory.appendingPathComponent("subtitle-matches.plist")
        let legacyURL = root.appendingPathComponent("subtitle-matches.plist")
        if fileManager.fileExists(atPath: legacyURL.path),
           !fileManager.fileExists(atPath: fileURL.path) {
            try? AppStorageLocation.ensureDirectory(for: fileURL)
            try? fileManager.moveItem(at: legacyURL, to: fileURL)
        }
        do {
            cache = try PropertyListDecoder().decode([String: String].self, from: Data(contentsOf: fileURL))
        } catch {
            cache = [:]
            if (error as? CocoaError)?.code != .fileReadNoSuchFile { readError = error }
        }
    }

    func subtitle(for mediaURL: URL) -> URL? {
        cache[mediaURL.standardizedFileURL.path].map(URL.init(fileURLWithPath:))
    }

    func save(subtitle: URL, for mediaURL: URL) throws {
        var next = cache
        next[mediaURL.standardizedFileURL.path] = subtitle.standardizedFileURL.path
        try commit(next)
    }

    func apply(_ change: LibraryChange) throws {
        var next: [String: String] = [:]
        for (key, value) in cache {
            if let media = change.mapped(key), let subtitle = change.mapped(value) {
                next[media] = subtitle
            }
        }
        try commit(next)
    }

    private func commit(_ next: [String: String]) throws {
        if let readError { throw readError }
        guard next != cache else { return }
        try AppStorageLocation.ensureDirectory(for: fileURL)
        try PropertyListEncoder().encode(next).write(to: fileURL, options: .atomic)
        cache = next
    }
}

private struct ParsedSubtitle: Sendable {
    let url: URL
    let cues: [SubtitleCue]
}

private enum LibraryScanner {
    static func ordered(_ lhs: LibraryItem, _ rhs: LibraryItem) -> Bool {
        if lhs.kind == .folder && rhs.kind != .folder { return true }
        if lhs.kind != .folder && rhs.kind == .folder { return false }
        return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
    }

    static func scan(in rootDirectory: URL) -> LibrarySnapshot {
        var failed = false
        let fileManager = FileManager.default
        guard let enumerator = fileManager.enumerator(
            at: rootDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey, .isDirectoryKey],
            options: [.skipsHiddenFiles],
            errorHandler: { _, _ in failed = true; return true }
        ) else { return LibrarySnapshot(root: rootDirectory, failed: true) }

        var items: [LibraryItem] = []
        for case let url as URL in enumerator {
            if Task.isCancelled { return LibrarySnapshot(root: rootDirectory) }
            guard let item = makeItem(url, fileManager: fileManager, classifyText: true) else { continue }
            items.append(item)
        }
        return LibrarySnapshot(items: items.sorted(by: ordered), root: rootDirectory, failed: failed)
    }

    static func makeItem(_ url: URL, fileManager: FileManager, classifyText: Bool = false) -> LibraryItem? {
        let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isDirectoryKey])
        let isDirectory = values?.isDirectory == true
        var kind = kind(for: url, isDirectory: isDirectory)
        if classifyText, kind == .subtitle, url.pathExtension.lowercased() == "txt",
           (try? SubtitleParser.parse(url: url)) == nil { kind = .document }
        let childCount = isDirectory ? ((try? fileManager.contentsOfDirectory(atPath: url.path).count) ?? 0) : nil

        return LibraryItem(
            id: url,
            url: url,
            kind: kind,
            title: isDirectory ? url.lastPathComponent : MediaLibrary.displayName(for: url),
            fileExtension: url.pathExtension.uppercased(),
            fileSize: Int64(values?.fileSize ?? 0),
            modifiedAt: values?.contentModificationDate ?? .distantPast,
            childCount: childCount
        )
    }

    private static func kind(for url: URL, isDirectory: Bool) -> LibraryItem.Kind {
        if isDirectory { return .folder }
        let ext = url.pathExtension.lowercased()
        if MediaLibrary.mediaExtensions.contains(ext) { return .media }
        if MediaLibrary.subtitleExtensions.contains(ext) { return .subtitle }
        if MediaLibrary.imageExtensions.contains(ext) { return .image }
        if MediaLibrary.documentExtensions.contains(ext) { return .document }
        return .other
    }
}
