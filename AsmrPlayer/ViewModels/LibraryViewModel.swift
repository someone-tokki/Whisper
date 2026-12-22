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
    private(set) var captionCatalog = CaptionCatalog()
    private var worksTask: Task<Void, Never>?
    @Published var conflictingSubtitle: URL?
    var searchableItems: [LibraryItem] { snapshot.items }

    private let fileManager = FileManager.default
    private let captionStore: CaptionStore
    @Published private(set) var captionPreferences: CaptionPreferences
    private var sessionCaptions: UUID?
    private var privacyObserver: AnyCancellable?
    var conflictIsSecondary = false
    let rootDirectory: URL
    private let support: URL
    private let progressStore: PlaybackProgressStore
    private let playlistStore: PlaylistStore
    let transcripts = TranscriptIndex()
    private weak var player: PlayerViewModel?
    private var lastDirectorySignature = ""
    private var lastRootSignature = ""
    private var syncTask: Task<Void, Never>?
    private var indexPublication: Task<Void, Never>?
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
        captionStore = CaptionStore(directory: support, root: directory)
        captionPreferences = captionStore.value
        if let error = captionStore.failure { errorMessage = error.localizedDescription }
        privacyObserver = player.settings.$noHistory.dropFirst().sink { [weak self] enabled in
            guard let self, !enabled else { return }
            self.captionPreferences = self.captionStore.value
            if let url = self.player?.state.sourceURL { self.autoLoadSubtitle(for: url) }
        }
        if hasPendingChange { retryPendingChange() }
        player.library = self
        player.subtitleAutoloadHandler = { [weak self] mediaURL in
            self?.autoLoadSubtitle(for: mediaURL)
        }
        languageObserver = player.settings.$preferredSubtitleLanguage.dropFirst().sink { [weak self] language in
            Task { @MainActor [weak self] in
                guard let self, let player = self.player, let url = player.state.sourceURL,
                      player.settings.preferredSubtitleLanguage == language,
                      self.captionPreferences.bindings[url.path] == nil,
                      self.sessionCaptions != player.activeDurationToken else { return }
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
        indexPublication?.cancel()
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
        await waitForIndex()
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
        player.openMedia(url: url, queue: queue ?? playbackQueue(for: url), autoplay: true, expandVideo: true, userInitiated: true)
    }

    func importSubtitle(from url: URL, player: PlayerViewModel, remember: Bool = true) {
        if player.state.isVideo && remember {
            chooseCaption(url, secondary: false)
            return
        }
        conflictingSubtitle = nil
        if player.openSubtitle(url: url), let mediaURL = player.state.sourceURL {
            cancelCaptionLoad()
            guard remember, !player.settings.noHistory, !captionCatalog.conflicts(mediaURL, url) else { return }
            saveCaptionSettings(pin: true)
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
                    // Never fall back to permanently deleting a work if iOS refuses the move.
                    try fileManager.trashItem(at: url, resultingItemURL: nil)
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
        let change = try LibraryPaths(root: rootDirectory).journalChange(journal)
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
        try LibraryPaths(root: rootDirectory).journalData(change).write(to: journal, options: .atomic)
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
        var stored = captionStore.value
        stored.apply(change)
        try captionStore.save(stored)
        captionPreferences.apply(change)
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

    private func waitForIndex() async {
        // A second refresh can replace the index while we are awaiting its publication.
        while !Task.isCancelled {
            let publication = indexPublication
            await publication?.value
            let grouping = worksTask
            await grouping?.value
            if publication?.isCancelled != true && grouping?.isCancelled != true && !isIndexing { return }
        }
    }

    private func scheduleSearchIndexRefresh() {
        searchIndexTask?.cancel()
        isIndexing = true
        let task = Task.detached(priority: .utility) { [rootDirectory, snapshot] in
            LibraryScanner.scan(in: rootDirectory, previous: snapshot)
        }
        searchIndexTask = task
        indexPublication?.cancel()
        indexPublication = Task { [weak self] in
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
        let index = snapshot, current = notes, priorCatalog = captionCatalog
        worksTask = Task { [weak self] in
            let task = Task.detached(priority: .utility) {
                let attribution = WorkAttribution(index: index, notes: current)
                let works = VoiceWork.build(index: index, notes: current, attribution: attribution)
                let catalog = CaptionCatalog(index: index, notes: current, previous: priorCatalog, attribution: attribution)
                return (works, VoiceWork.trackKeywords(works), catalog, attribution.legacyAliases)
            }
            let (works, keywords, catalog, aliases) = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
            guard !Task.isCancelled, let self, self.snapshot.id == index.id else { return }
            if !index.failed { self.migrateWorkSettings(aliases) }
            self.captionCatalog = catalog
            self.trackKeywords = keywords
            self.worksRevision = UUID()
            self.works = works
            self.player?.refreshWorkArtwork()
            guard let player = self.player, let media = player.state.sourceURL,
                  self.sessionCaptions != player.activeDurationToken, priorCatalog.workIDs[media] != nil else { return }
            let related = (catalog.forward[media] ?? []).map(\.url) + [player.state.subtitleURL, player.secondaryURL].compactMap { $0 }
            if priorCatalog.forward[media] != catalog.forward[media] || priorCatalog.workIDs[media] != catalog.workIDs[media] ||
                related.contains(where: { priorCatalog.scripts[$0] != catalog.scripts[$0] }) {
                self.autoLoadSubtitle(for: media)
            }
        }
    }

    private func migrateWorkSettings(_ aliases: [String: String]) {
        guard !aliases.isEmpty else { return }
        let metadata = WorkAttribution.migrating(notes.metadata, aliases: aliases)
        let members = notes.members.mapValues { aliases[$0] ?? $0 }
        if metadata != notes.metadata || members != notes.members {
            do {
                try notebook.edit { $0.metadata = metadata; $0.members = members }
                notes = notebook.value
            } catch { errorMessage = error.localizedDescription }
        }
        let choices = WorkAttribution.migrating(captionPreferences.works, aliases: aliases)
        if choices != captionPreferences.works { updatePreferences { $0.works = choices } }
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

    func cancelCaptionLoad() {
        subtitleTask?.cancel()
        sessionCaptions = player?.activeDurationToken
        conflictingSubtitle = nil
    }

    func waitForCaptions() async { await subtitleTask?.value }

    private func commitPreferences(_ next: CaptionPreferences) throws {
        if player?.settings.noHistory != true { try captionStore.save(next) }
        captionPreferences = next
    }

    private func updatePreferences(_ body: (inout CaptionPreferences) -> Void) {
        var next = captionPreferences
        body(&next)
        do { try commitPreferences(next) }
        catch { errorMessage = L10n.format("无法保存字幕关联：%@", error.localizedDescription) }
    }

    func saveCaptionSettings(pin: Bool) {
        guard let player, !player.settings.noHistory, let media = player.state.sourceURL,
              let first = player.state.subtitleURL else { return }
        let second = player.secondaryURL
        let allowedFirst = !captionCatalog.conflicts(media, first)
        let allowedSecond: URL? = second.flatMap { captionCatalog.conflicts(media, $0) ? nil : $0 }
        guard allowedFirst || allowedSecond != nil else { return }
        updatePreferences { prefs in
            if pin && allowedFirst {
                prefs.bindings[media.path] = [first.path, allowedSecond?.path].compactMap { $0 }
                prefs.disconnected[media.path] = nil
            }
            if allowedFirst { prefs.setOffset(player.state.subtitleOffset, media: media, file: first) }
            if let allowedSecond {
                prefs.setOffset(player.captionOptions.secondOffset, media: media, file: allowedSecond)
            }
        }
    }

    func isTemporaryCaption(_ file: URL) -> Bool {
        guard let player, let media = player.state.sourceURL else { return false }
        return player.settings.noHistory || captionCatalog.conflicts(media, file)
    }

    func captionSource(_ url: URL) -> CaptionSource {
        var source = captionCatalog.sources[url] ?? CaptionSource(url)
        source.language = captionPreferences.language(source)
        return source
    }

    func useFileLead(_ file: URL, enabled: Bool) {
        guard let player, let media = player.state.sourceURL else { return }
        if isTemporaryCaption(file) {
            player.useSessionFileLead(file, enabled: enabled)
            return
        }
        updatePreferences { prefs in
            let offset = prefs.offset(media, file, primary: player.state.subtitleURL)
            prefs.setOffset(offset, media: media, file: file)
            if enabled { prefs.ignoreLead[media.path]?.remove(file.path) }
            else { prefs.ignoreLead[media.path, default: []].insert(file.path) }
        }
        player.rebuildCaptions()
    }

    func resetCaptionPreferences() {
        guard player?.settings.noHistory != true else { return }
        cancelCaptionLoad()
        updatePreferences { $0 = CaptionPreferences(root: rootDirectory.path) }
        if let media = player?.state.sourceURL { autoLoadSubtitle(for: media) }
        Task { await transcripts.clear() }
    }

    func correctLanguage(_ language: CaptionLanguage?, file: URL) {
        updatePreferences { $0.languages[file.path] = language }
    }

    // Decoding is a property of the file. Changing it must not pin an automatic
    // selection, reset timing, or stop following the work on the next track.
    func changeCaptionEncoding(_ choice: SubtitleEncoding, for file: URL) async throws {
        guard let player, choice != captionPreferences.encoding(for: file) else { return }
        let token = player.activeDurationToken
        let temporary = player.settings.noHistory
        let rows = try await Task.detached(priority: .userInitiated) {
            try SubtitleParser.parse(url: file, encoding: choice.stringEncoding)
        }.value
        guard !Task.isCancelled, token == player.activeDurationToken, temporary == player.settings.noHistory,
              file == player.state.subtitleURL || file == player.secondaryURL else { return }
        var next = captionPreferences
        next.setEncoding(choice, for: file)
        try commitPreferences(next)
        player.updateCaptionText(rows, for: file)
    }

    func disableTrackCaptions() {
        guard let file = player?.state.sourceURL else { return }
        cancelCaptionLoad()
        player?.clearCaptions()
        updatePreferences { $0.bindings[file.path] = [] }
    }

    func followWorkCaptions() {
        guard let file = player?.state.sourceURL else { return }
        updatePreferences { $0.followWork(file) }
        autoLoadSubtitle(for: file)
    }

    func applyCaptionsToWork() {
        guard let player, let media = player.state.sourceURL, let work = captionCatalog.workIDs[media] else { return }
        let files = [player.state.subtitleURL, player.secondaryURL].compactMap { $0 }
        let selections = files.map { captionSource($0) }
        guard selections.allSatisfy({ $0.language != .unknown && !captionCatalog.conflicts(media, $0.url) }) else {
            errorMessage = L10n.string("请先确认本作品的字幕语言")
            return
        }
        updatePreferences { prefs in
            prefs.works[work] = selections.map { CaptionChoice(language: $0.language, translator: $0.translator) }
            prefs.bindings[media.path] = nil
            prefs.disconnected[media.path] = nil
        }
    }

    func chooseCaption(_ file: URL, secondary: Bool, sessionOffset: Double? = nil,
                       onError: ((String) -> Void)? = nil) {
        guard let player, let media = player.state.sourceURL, let token = player.activeDurationToken else { return }
        if secondary && (player.state.subtitleURL == nil || file == player.state.subtitleURL) {
            let message = L10n.string("请另选有时间码的字幕")
            if let onError { onError(message) } else { player.errorMessage = message }
            return
        }
        cancelCaptionLoad()
        let encoding = captionPreferences.encoding(for: file)
        subtitleTask = Task { [weak self, weak player] in
            let rows = await Task.detached(priority: .userInitiated) {
                try? SubtitleParser.parse(url: file, encoding: encoding.stringEncoding)
            }.value
            guard !Task.isCancelled, let self, let player, player.activeDurationToken == token else { return }
            guard let rows else {
                let message = L10n.string("请另选有时间码的字幕")
                if let onError { onError(message) } else { self.errorMessage = message }
                return
            }
            if !player.state.subtitlesEnabled && sessionOffset == nil { player.setSubtitlesEnabled(true) }
            let conflicts = self.captionCatalog.conflicts(media, file)
            let remember = sessionOffset == nil && !conflicts
            if secondary {
                player.replaceSecondary(file, cues: rows, save: remember)
            } else if file == player.secondaryURL {
                player.swapCaptions(save: remember)
            } else {
                let second = player.secondaryURL
                let other = player.secondaryCues
                player.installPair(file, rows, second, other, automatic: false, firstOffset: sessionOffset)
                if remember { self.saveCaptionSettings(pin: true) }
            }
            if conflicts {
                player.statusMessage = L10n.string("跨作品字幕仅本次使用")
            }
        }
    }

    func autoLoadSubtitle(for url: URL) {
        subtitleTask?.cancel()
        guard let player, let token = player.activeDurationToken else { return }
        let language = player.settings.preferredSubtitleLanguage
        conflictingSubtitle = nil
        sessionCaptions = nil
        subtitleTask = Task { [weak self, weak player] in
            guard let self else { return }
            await waitForIndex()
            guard !Task.isCancelled, player?.activeDurationToken == token else { return }
            let catalog = captionCatalog, prefs = captionPreferences
            let revision = worksRevision
            let task = Task.detached(priority: .userInitiated) { () -> LoadedCaptions in
                var parsed = [URL: [SubtitleCue]]()
                func loadCues(_ file: URL) -> [SubtitleCue]? {
                    guard !Task.isCancelled else { return nil }
                    if let cached = parsed[file] { return cached }
                    let rows = try? SubtitleParser.parse(url: file, encoding: prefs.encoding(for: file).stringEncoding)
                    parsed[file] = rows
                    return rows
                }
                var files = prefs.selection(media: url, catalog: catalog, global: language, loadCues: loadCues)
                let explicit = prefs.bindings[url.path] != nil ||
                    catalog.workIDs[url].flatMap { prefs.works[$0] } != nil
                if !explicit && catalog.workIDs[url] == nil {
                    let directory = url.deletingLastPathComponent()
                    let local = (try? FileManager.default.contentsOfDirectory(at: directory,
                        includingPropertiesForKeys: nil, options: .skipsHiddenFiles))?.filter {
                        MediaLibrary.subtitleExtensions.contains($0.pathExtension.lowercased())
                    } ?? []
                    files = SubtitleMatcher.rankedMatches(for: url, subtitles: local,
                                                         preferredLanguage: language, root: prefs.root.isEmpty ? nil : URL(fileURLWithPath: prefs.root)).map(\.url)
                }
                var result = LoadedCaptions()
                for (i, file) in files.enumerated() {
                    if Task.isCancelled { break }
                    if catalog.conflicts(url, file) {
                        result.conflict = file
                        result.secondaryConflict = i > 0
                        continue
                    }
                    if let rows = loadCues(file) {
                        if result.first == nil { result.first = file; result.primary = rows }
                        else if file != result.first { result.second = file; result.secondary = rows }
                        if result.second != nil || (!explicit && catalog.workIDs[url] == nil) { break }
                    }
                }
                return result
            }
            let result = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
            guard !Task.isCancelled, let player, player.activeDurationToken == token,
                  player.settings.preferredSubtitleLanguage == language else { return }
            guard revision == worksRevision, !isIndexing else {
                autoLoadSubtitle(for: url)
                return
            }
            conflictIsSecondary = result.secondaryConflict
            conflictingSubtitle = result.conflict
            guard let first = result.first else { player.clearCaptions(); return }
            player.installPair(first, result.primary, result.second, result.secondary, automatic: true)
        }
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

private enum LibraryScanner {
    static func ordered(_ lhs: LibraryItem, _ rhs: LibraryItem) -> Bool {
        if lhs.kind == .folder && rhs.kind != .folder { return true }
        if lhs.kind != .folder && rhs.kind == .folder { return false }
        return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
    }

    static func scan(in rootDirectory: URL, previous: LibrarySnapshot) -> LibrarySnapshot {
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
            guard let item = makeItem(url, fileManager: fileManager, previous: previous) else { continue }
            items.append(item)
        }
        return LibrarySnapshot(items: items.sorted(by: ordered), root: rootDirectory, failed: failed)
    }

    static func makeItem(_ url: URL, fileManager: FileManager, previous: LibrarySnapshot? = nil) -> LibraryItem? {
        let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isDirectoryKey])
        let isDirectory = values?.isDirectory == true
        let kind = kind(for: url, isDirectory: isDirectory)
        let isText = kind == .subtitle && url.pathExtension.lowercased() == "txt"
        let childCount = isDirectory ? ((try? fileManager.contentsOfDirectory(atPath: url.path).count) ?? 0) : nil

        var item = LibraryItem(
            id: url,
            url: url,
            kind: kind,
            title: isDirectory ? url.lastPathComponent : MediaLibrary.displayName(for: url),
            fileExtension: url.pathExtension.uppercased(),
            fileSize: Int64(values?.fileSize ?? 0),
            modifiedAt: values?.contentModificationDate ?? .distantPast,
            childCount: childCount,
            textFileNumber: isText ? LibraryItem.fileNumber(url) : nil
        )
        if isText, let previous {
            if let cached = previous.cachedTextFile(item) { return cached }
            do { _ = try SubtitleParser.parse(url: url) }
            catch is SubtitleParser.ParserError { item.kind = .document }
            catch {
                // A temporary read error is not a reliable file classification.
                item.kind = .document
                item.textFileNumber = nil
            }
        }
        return item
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
