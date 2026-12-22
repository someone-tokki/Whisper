import AVFoundation
import MediaPlayer
import UIKit
import XCTest
@testable import Whisper

@MainActor
final class RegressionTests: XCTestCase {
    private let sandbox = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private lazy var progress = PlaybackProgressStore(directory: sandbox)
    private lazy var settings = AppSettings(defaults: UserDefaults(suiteName: sandbox.lastPathComponent)!)

    private lazy var playlists = PlaylistStore(directory: sandbox)
    private lazy var libraryPlayer = makePlayer()
    private lazy var library = LibraryViewModel(root: sandbox, support: sandbox, progress: progress,
                                                playlists: playlists, player: libraryPlayer)

    override func setUp() async throws {
        let dir = sandbox
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock {
            UserDefaults.standard.removePersistentDomain(forName: dir.lastPathComponent)
            try? FileManager.default.removeItem(at: dir)
        }
    }

    private func makePlayer() -> PlayerViewModel {
        PlayerViewModel(settings: settings, progressStore: progress)
    }

    private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<400 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Timed out waiting for player state", file: file, line: line)
    }

    private func directory(in parent: URL? = nil) throws -> URL {
        let base = parent ?? sandbox
        let folder = base.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    // iOS provides Recently Deleted for shared Documents, not the temporary directory.
    private func libraryWithTrash() throws -> LibraryViewModel {
        let documents = try XCTUnwrap(FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first)
        return LibraryViewModel(root: try directory(in: documents), support: sandbox, progress: progress,
                                playlists: playlists, player: libraryPlayer)
    }

    private func restoreTestFolder(_ folder: URL) throws {
        // The simulator supports trashItem in Documents but rejects .trashDirectory lookup.
        let documents = try XCTUnwrap(FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first)
        let trash = documents.appendingPathComponent(".Trash", isDirectory: true)
        try FileManager.default.moveItem(at: trash.appendingPathComponent(folder.lastPathComponent), to: folder)
    }

    private func silence(_ dir: URL, _ name: String, seconds: Double = 12) throws -> URL {
        let url = dir.appendingPathComponent(name + ".wav")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1))
        let frames = AVAudioFrameCount(16000 * seconds)
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        buffer.floatChannelData?[0].initialize(repeating: 0, count: Int(frames))
        try file.write(from: buffer)
        return url
    }

    private func ready(_ p: PlayerViewModel) async throws {
        for _ in 0..<200 {
            if p.state.hasKnownDuration && p.player.currentItem?.status == .readyToPlay { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("Timed out waiting for the local WAV")
    }

    func testPlayThroughEnd() async throws {
        let d = try directory()
        let a = try silence(d, "A", seconds: 2)
        let b = try silence(d, "B")
        let p = makePlayer()
        defer { p.pause() }
        p.openMedia(url: a, queue: PlaybackQueue(items: [a, b], currentURL: a))
        try await ready(p)
        let first = try XCTUnwrap(p.player.currentItem)
        p.play()
        var lastSample = 0.0
        for _ in 0..<350 {
            if p.state.sourceURL == b { break }
            lastSample = max(lastSample, first.currentTime().seconds)
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(p.state.sourceURL?.lastPathComponent, "B.wav")
        XCTAssertGreaterThan(lastSample, 1.94, "A ended too early")
    }

    func testVeryShortRepeatOne() async throws {
        let a = try silence(directory(), "Loop", seconds: 0.4)
        let p = makePlayer()
        defer { p.pause() }
        p.cyclePlaybackMode()
        p.openMedia(url: a)
        try await ready(p)
        p.play()
        var loops = 0
        var last = 0.0
        try await waitUntil {
            let now = p.player.currentTime().seconds
            if now < last - 0.1 { loops += 1 }
            last = now
            return loops >= 10 && p.player.rate > 0
        }
        XCTAssertGreaterThan(p.player.rate, 0, "Loop stopped at \(p.state.currentTime), UI \(p.state.playbackPhase)")
    }

    func testResumeAfterSeek() async throws {
        let d = try directory()
        let a = try silence(d, "A", seconds: 60)
        let b = try silence(d, "B")
        let p = makePlayer()
        defer { p.pause() }
        p.openMedia(url: a)
        p.play()
        try await ready(p)
        try await waitUntil { p.player.currentTime().seconds > 0.2 }
        p.seek(to: 40)
        try await waitUntil { p.player.currentTime().seconds >= 40 }
        p.pause()
        XCTAssertGreaterThan(p.player.currentTime().seconds, 39)
        p.openMedia(url: b)
        try await ready(p)
        p.openMedia(url: a)
        try await ready(p)
        try await waitUntil { p.player.currentTime().seconds >= 39 }
        XCTAssertEqual(p.state.currentTime, 40, accuracy: 1)
    }

    func testPlayAfterExternalPause() async throws {
        let p = makePlayer()
        defer { p.pause() }
        p.openMedia(url: try silence(directory(), "Pause"))
        p.play()
        try await ready(p)
        try await waitUntil { p.state.playbackPhase == .playing }
        XCTAssertGreaterThan(p.player.rate, 0)
        p.player.pause()
        try await waitUntil { p.state.playbackPhase == .paused }
        p.togglePlay()
        try await waitUntil { p.player.rate > 0 }
        XCTAssertGreaterThan(p.player.rate, 0, "User's first tap should resume playback")
    }

    func testMovePreservesProgress() throws {
        let d = try directory()
        let url = try silence(d, "Quiet")
        let new = d.appendingPathComponent("Moved", isDirectory: true)
        try FileManager.default.createDirectory(at: new, withIntermediateDirectories: false)
        library.enterFolder(url: d)
        progress.save(position: 5, duration: 12, for: url)
        library.beginSelection(with: try XCTUnwrap(library.items.first { $0.title == "Quiet" }))
        library.cutSelection()
        library.clearSelection()
        library.enterFolder(url: new)
        library.pasteClipboard()
        let dest = new.appendingPathComponent("Quiet.wav")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dest.path))
        XCTAssertEqual(progress.record(for: dest)?.position, 5)
    }

    func testMoveFolderAndDeleteWhilePlaying() async throws {
        let library = try libraryWithTrash()
        let source = try directory(in: library.rootDirectory)
        let group = try directory(in: source)
        let dest = try directory(in: library.rootDirectory)
        let a = try silence(group, "Quiet")
        let text = group.appendingPathComponent("Manual.srt")
        try "1\n00:00:00,000 --> 00:00:01,000\nA\n".write(to: text, atomically: true, encoding: .utf8)
        let list = try XCTUnwrap(playlists.createPlaylist(name: "Order", note: ""))
        playlists.addMedia(to: list.id, urls: [a])
        let p = libraryPlayer
        library.importMedia(from: a, player: p)
        try await ready(p)
        p.pause()
        p.seek(to: 5)
        library.importSubtitle(from: text, player: p)
        XCTAssertEqual(p.state.subtitleURL, text)
        library.enterFolder(url: source)
        library.beginSelection(with: try XCTUnwrap(library.items.first))
        library.cutSelection()
        library.enterFolder(url: dest)
        library.pasteClipboard()
        let moved = dest.appendingPathComponent(group.lastPathComponent).appendingPathComponent("Quiet.wav")
        XCTAssertEqual(p.state.sourceURL?.path, moved.path)
        XCTAssertEqual(p.state.playbackQueue.items.map(\.path), [moved.path])
        XCTAssertEqual(playlists.playlist(id: list.id)?.itemPaths, [moved.path])
        XCTAssertNil(progress.record(for: a))
        try await ready(p)
        try await waitUntil { p.player.currentTime().seconds > 4.9 }
        XCTAssertFalse(p.state.isPlaying)
        try await waitUntil { p.state.subtitleURL?.lastPathComponent == "Manual.srt" }
        XCTAssertEqual(p.state.subtitleURL?.path, moved.deletingLastPathComponent().appendingPathComponent("Manual.srt").path)
        p.play()
        try await waitUntil { p.player.rate > 0 }
        library.delete(try XCTUnwrap(library.items.first))
        XCTAssertNil(p.state.sourceURL)
        XCTAssertNil(p.player.currentItem)
        XCTAssertNil(progress.record(for: moved))
        XCTAssertEqual(playlists.playlist(id: list.id)?.itemPaths, [])
        try await Task.sleep(for: .milliseconds(4200))
        XCTAssertNil(PlaybackProgressStore(directory: sandbox).record(for: moved))
        try restoreTestFolder(group)
    }

    func testDeletedWorkFolderCanBeRecoveredWithAllTracks() async throws {
        let fm = FileManager.default
        let library = try libraryWithTrash()
        let parent = library.rootDirectory
        let work = parent.appendingPathComponent("RJ990001 " + UUID().uuidString, isDirectory: true)
        let folder = work.appendingPathComponent("WAV", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let audio = try silence(folder, "01")
        let original = try Data(contentsOf: audio)
        let subtitle = folder.appendingPathComponent("01.zh.srt")
        let script = Data("1\n00:00:00,000 --> 00:00:01,000\nHello\n".utf8)
        try script.write(to: subtitle)
        library.enterFolder(url: parent)
        library.beginSelection(with: try XCTUnwrap(library.items.first { $0.url == work }))
        library.deleteSelection()
        XCTAssertNil(library.errorMessage)
        XCTAssertFalse(fm.fileExists(atPath: work.path))
        try restoreTestFolder(work)
        XCTAssertEqual(try Data(contentsOf: audio), original)
        XCTAssertEqual(try Data(contentsOf: subtitle), script)
        await library.reloadIndex()
        XCTAssertTrue(library.works.contains { $0.allAudio.contains(audio) })
    }

    func testFailedDeletionKeepsProgress() throws {
        let source = try directory()
        let a = try silence(source, "Quiet")
        library.enterFolder(url: source)
        let item = try XCTUnwrap(library.items.first)
        progress.save(position: 5, duration: 12, for: a)
        try FileManager.default.removeItem(at: a)
        library.delete(item)
        XCTAssertNotNil(library.errorMessage)
        XCTAssertEqual(progress.record(for: a)?.position, 5)
    }

    func testInterruptedMoveRepairsAfterRestart() throws {
        let source = try directory()
        let dest = try directory()
        let a = try silence(source, "Quiet")
        _ = try silence(dest, "Quiet")
        var fail = false
        let store = PlaylistStore(directory: sandbox) { data, url in
            if fail { throw CocoaError(.fileWriteNoPermission) }
            try data.write(to: url, options: .atomic)
        }
        let list = try XCTUnwrap(store.createPlaylist(name: "Move", note: ""))
        store.addMedia(to: list.id, urls: [a])
        let lib = LibraryViewModel(root: sandbox, support: sandbox, progress: progress,
                                   playlists: store, player: libraryPlayer)
        lib.enterFolder(url: source)
        lib.beginSelection(with: try XCTUnwrap(lib.items.first))
        lib.cutSelection()
        lib.enterFolder(url: dest)
        fail = true
        lib.pasteClipboard()
        XCTAssertTrue(lib.hasPendingChange)
        XCTAssertNotNil(lib.errorMessage)
        XCTAssertEqual(store.playlist(id: list.id)?.itemPaths, [a.path])
        let reloaded = PlaylistStore(directory: sandbox)
        let second = LibraryViewModel(root: sandbox, support: sandbox, progress: progress,
                                      playlists: reloaded, player: libraryPlayer)
        second.retryPendingChange()
        XCTAssertFalse(second.hasPendingChange)
        XCTAssertEqual(reloaded.playlist(id: list.id)?.itemPaths, [dest.appendingPathComponent("Quiet-1.wav").path])
    }

    func testPauseAtTailAndLastSeekWinsOnRestart() async throws {
        let a = try silence(directory(), "Tail", seconds: 60)
        let p = makePlayer()
        p.openMedia(url: a)
        try await ready(p)
        for t in [3, 20, 57] { p.seek(to: Double(t)) }
        p.pause()
        let disk = PlaybackProgressStore(directory: sandbox)
        XCTAssertEqual(disk.record(for: a)?.position, 57)
        let other = PlayerViewModel(settings: settings, progressStore: disk)
        other.openMedia(url: a)
        try await waitUntil { other.player.currentTime().seconds >= 56.9 }
        XCTAssertFalse(other.state.isPlaying)
    }

    func testCutInPlaceKeepsName() throws {
        let d = try directory()
        let file = try silence(d, "Quiet")
        library.enterFolder(url: d)
        library.beginSelection(with: try XCTUnwrap(library.items.first))
        library.cutSelection()
        library.pasteClipboard()
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    func testCutIntoSelfKeepsClipboard() throws {
        let root = try directory()
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Folder"), withIntermediateDirectories: false)
        library.enterFolder(url: root)
        let folder = try XCTUnwrap(library.items.first)
        library.beginSelection(with: folder)
        library.cutSelection()
        library.clearSelection()
        library.enter(folder)
        library.pasteClipboard()
        XCTAssertTrue(library.canPaste, "A skipped move should be retryable")
    }

    func testRefreshPrunesSelection() throws {
        let d = try directory()
        let file = try silence(d, "Quiet")
        library.enterFolder(url: d)
        library.beginSelection(with: try XCTUnwrap(library.items.first))
        try FileManager.default.removeItem(at: file)
        library.refresh()
        XCTAssertEqual(library.selectedCount, library.selectedItems.count)
    }

    func testPlaylistWriteFailureAndDamagedFile() throws {
        var fail = false
        let store = PlaylistStore(directory: sandbox) { data, url in
            if fail { throw CocoaError(.fileWriteNoPermission) }
            try data.write(to: url, options: .atomic)
        }
        let list = try XCTUnwrap(store.createPlaylist(name: "A", note: ""))
        fail = true
        XCTAssertNil(store.createPlaylist(name: "B", note: ""))
        XCTAssertFalse(store.deletePlaylist(id: list.id))
        XCTAssertNotNil(store.errorMessage)
        XCTAssertNil(store.statusMessage)
        XCTAssertEqual(store.playlists, [list])
        XCTAssertEqual(PlaylistStore(directory: sandbox).playlists, [list])
        let path = sandbox.appendingPathComponent("playlists.json")
        let broken = Data("bad".utf8)
        try broken.write(to: path)
        let damaged = PlaylistStore(directory: sandbox)
        XCTAssertNil(damaged.createPlaylist(name: "Discard", note: ""))
        XCTAssertEqual(try Data(contentsOf: path), broken)
    }

    func testMixedCutAndFolderValidation() throws {
        let root = try directory()
        let a = try silence(root, "A")
        let b = try silence(root, "B")
        library.enterFolder(url: root)
        library.toggleSelectAllCurrentPage()
        library.cutSelection()
        try FileManager.default.removeItem(at: b)
        let dest = try directory()
        _ = try silence(dest, "A")
        library.enterFolder(url: dest)
        library.pasteClipboard()
        XCTAssertEqual(library.clipboard?.items, [b])
        XCTAssertEqual(library.items.count, 2)
        XCTAssertNotNil(library.errorMessage)
        XCTAssertFalse(FileManager.default.fileExists(atPath: a.path))
        for name in [".hidden", "..", "Disc/One", "  "] {
            XCTAssertFalse(FolderNameValidator.isValid(name))
            library.createFolder(named: name)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dest.path).count, 2)
    }

    func testEditPlayingQueue() throws {
        let d = try directory()
        let a = try silence(d, "A"), b = try silence(d, "B"), c = try silence(d, "C")
        let store = playlists
        let list = try XCTUnwrap(store.createPlaylist(name: "Order", note: ""))
        defer { store.deletePlaylist(id: list.id) }
        store.addMedia(to: list.id, urls: [a, b, c])
        let p = libraryPlayer
        _ = library
        p.openMedia(url: a, queue: try XCTUnwrap(store.playbackQueue(for: list.id, currentURL: a)))
        store.removeMedia(from: list.id, paths: [b.standardizedFileURL.path])
        XCTAssertEqual(p.state.playbackQueue.nextURL(mode: .repeatAll)?.lastPathComponent, "C.wav")
    }

    func testRejectUnrelatedLanguageMatch() throws {
        let root = try directory()
        let media = root.appendingPathComponent("Forest.wav")
        let text = root.appendingPathComponent("Ocean.zh.srt")
        let matches = SubtitleMatcher.rankedMatches(for: media, subtitles: [text], preferredLanguage: .chinese)
        XCTAssertTrue(matches.isEmpty, "Matched unrelated track with score \(matches.first?.score ?? 0)")
    }

    func testDenseLyrics() throws {
        let url = try directory().appendingPathComponent("short.lrc")
        try "[00:00.00]A\n[00:00.50]B\n[00:01.00]C\n".write(to: url, atomically: true, encoding: .utf8)
        let p = makePlayer()
        XCTAssertTrue(p.openSubtitle(url: url))
        // Match the lookup used by refreshActiveSubtitle() for single-line LRC.
        XCTAssertEqual(p.subtitles.first { $0.contains(0.8) }?.text, "B")
    }

    func testTextIsParsedOnce() throws {
        let url = try directory().appendingPathComponent("text.txt")
        try "1\n00:00:00,000 --> 00:00:02,000\nA\n".write(to: url, atomically: true, encoding: .utf8)
        XCTAssertEqual(try SubtitleParser.parse(url: url).count, 1)
    }

    func testRemoveCurrentAndSkipMissing() throws {
        let root = try directory()
        let a = try silence(root, "A"), b = try silence(root, "B"), c = try silence(root, "C")
        let list = try XCTUnwrap(playlists.createPlaylist(name: "Queue", note: ""))
        playlists.addMedia(to: list.id, urls: [a, b, b, c])
        let p = libraryPlayer
        let queue = try XCTUnwrap(playlists.playbackQueue(for: list.id, currentURL: b))
        XCTAssertEqual(queue.items.count, 3)
        library.importMedia(from: b, queue: queue, player: p)
        defer { p.pause() }
        playlists.removeMedia(from: list.id, paths: [b.path])
        XCTAssertEqual(p.state.sourceURL, b)
        XCTAssertEqual(p.state.playbackQueue.nextURL(mode: .repeatAll), c)
        try FileManager.default.removeItem(at: c)
        XCTAssertNil(playlists.playbackQueue(for: list.id, currentURL: c))
        XCTAssertEqual(p.state.sourceURL, b)
        p.playNextItem()
        XCTAssertEqual(p.state.sourceURL, a)
        try FileManager.default.removeItem(at: a)
        p.playNextItem()
        XCTAssertFalse(p.state.isPlaying)
        XCTAssertNotNil(p.errorMessage)
    }

    func testSubtitleMatchesAndPreferences() async throws {
        let root = try directory()
        let a = try silence(root, "track1")
        let zh = root.appendingPathComponent("track1.zh.srt")
        let en = root.appendingPathComponent("track1.en.srt")
        let wrong = root.appendingPathComponent("track10.srt")
        let bad = root.appendingPathComponent("Broken.srt")
        for url in [en, zh, wrong] {
            try "1\n00:00:00,000 --> 00:00:01,000\nA\n".write(to: url, atomically: true, encoding: .utf8)
        }
        try "Broken".write(to: bad, atomically: true, encoding: .utf8)
        XCTAssertEqual(SubtitleMatcher.rankedMatches(for: a, subtitles: [en, wrong, zh],
                                                      preferredLanguage: .chinese).map(\.url), [zh, en])
        let p = libraryPlayer
        defer { p.pause() }
        library.importMedia(from: a, player: p)
        try await waitUntil { p.state.subtitleURL == zh }
        XCTAssertEqual(p.state.subtitleURL, zh)
        settings.preferredSubtitleLanguage = .english
        library.importMedia(from: a, player: p)
        try await waitUntil { p.state.subtitleURL == en }
        XCTAssertEqual(p.state.subtitleURL, en)
        library.importSubtitle(from: zh, player: p)
        library.importSubtitle(from: bad, player: p)
        library.importMedia(from: a, player: p)
        try await waitUntil { p.state.subtitleURL == zh }
        XCTAssertEqual(p.state.subtitleURL, zh)
    }

    func testBilingualLyricsAndCaptionFormats() throws {
        let root = try directory()
        let lrc = root.appendingPathComponent("Bilingual.lrc")
        try "[00:00]A\n[00:00]B\n[00:01]C".write(to: lrc, atomically: true, encoding: .utf8)
        XCTAssertEqual(try SubtitleParser.parse(url: lrc).map(\.text), ["A\nB", "C"])
        for ext in ["srt", "vtt", "ass", "ssa"] {
            let file = root.appendingPathComponent("Captions." + ext)
            let source = ext.hasSuffix("s") || ext == "ssa"
                ? "Dialogue: 0,0:00:01.00,0:00:02.00,Default,,0,0,0,,Test"
                : "WEBVTT\n\n00:01.000 --> 00:02.000\nTest"
            try source.write(to: file, atomically: true, encoding: .utf8)
            XCTAssertEqual(try SubtitleParser.parse(url: file).first?.text, "Test")
        }
    }

    func testSleepAndDisconnectPauseRemainPaused() async throws {
        let p = makePlayer()
        p.openMedia(url: try silence(directory(), "Sleep"), autoplay: true)
        try await waitUntil { p.state.playbackPhase == .playing }
        NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification, object: nil,
            userInfo: [AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue])
        try await waitUntil { !p.state.isPlaying }
        XCTAssertEqual(p.player.rate, 0)
        p.play()
        try await waitUntil { p.state.playbackPhase == .playing }
        p.setSleepTimer(duration: 0.05)
        try await waitUntil { !p.state.isPlaying && p.state.remainingSleepTime == nil }
        XCTAssertEqual(p.player.rate, 0)
    }

    func testSeekToEndAdvancesOnceAndIgnoresOldItem() async throws {
        let root = try directory()
        let a = try silence(root, "A"), b = try silence(root, "B"), c = try silence(root, "C")
        let p = makePlayer()
        defer { p.pause() }
        p.openMedia(url: a, queue: PlaybackQueue(items: [a,b,c], currentURL: a), autoplay: true)
        try await ready(p)
        let old = try XCTUnwrap(p.player.currentItem)
        p.setRate(1.5)
        p.seek(to: 12)
        try await waitUntil { p.state.sourceURL == b }
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: old)
        try await waitUntil { p.player.currentTime().seconds > 0.25 }
        XCTAssertEqual(p.state.sourceURL, b)
        XCTAssertEqual(p.player.rate, 1.5)
        XCTAssertTrue(try XCTUnwrap(progress.record(for: a)).completed)
    }

    func testManualPauseVetoesInterruptionResume() async throws {
        let p = makePlayer()
        p.openMedia(url: try silence(directory(), "Pause"), autoplay: true)
        try await waitUntil { p.state.playbackPhase == .playing }
        let center = NotificationCenter.default
        center.post(name: AVAudioSession.interruptionNotification, object: nil, userInfo: [
            AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue
        ])
        try await waitUntil { p.state.playbackPhase == .paused }
        p.pause()
        center.post(name: AVAudioSession.interruptionNotification, object: nil, userInfo: [
            AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
            AVAudioSessionInterruptionOptionKey: AVAudioSession.InterruptionOptions.shouldResume.rawValue
        ])
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertFalse(p.state.isPlaying)
        XCTAssertEqual(p.player.rate, 0)
    }

    private func interrupt(_ type: AVAudioSession.InterruptionType,
                           reason: AVAudioSession.InterruptionReason = .default, resume: Bool = true) {
        NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: nil, userInfo: [
            AVAudioSessionInterruptionTypeKey: type.rawValue,
            AVAudioSessionInterruptionReasonKey: reason.rawValue,
            AVAudioSessionInterruptionOptionKey: resume ? AVAudioSession.InterruptionOptions.shouldResume.rawValue : UInt(0)
        ])
    }

    func testRepeatedInterruptionKeepsOriginalPlayIntent() async throws {
        let p = makePlayer()
        defer { p.pause() }
        p.openMedia(url: try silence(directory(), "Background"), autoplay: true)
        try await waitUntil { p.state.playbackPhase == .playing }
        let item = p.player.currentItem
        p.setRate(1.25)
        interrupt(.began)
        try await waitUntil { p.state.playbackPhase == .paused }
        let pausedAt = p.player.currentTime().seconds
        interrupt(.began)
        interrupt(.ended)
        try await waitUntil { p.state.playbackPhase == .playing && p.player.currentTime().seconds > pausedAt + 0.25 }
        XCTAssertTrue(item === p.player.currentItem)
        XCTAssertEqual(p.player.rate, 1.25)
    }

    func testRouteDisconnectVetoesInterruptionResume() async throws {
        let p = makePlayer()
        defer { p.pause() }
        p.openMedia(url: try silence(directory(), "Headphones"), autoplay: true)
        try await waitUntil { p.state.playbackPhase == .playing }
        interrupt(.began, reason: .routeDisconnected)
        try await waitUntil { p.state.playbackPhase == .paused }
        interrupt(.ended)
        try await Task.sleep(for: .milliseconds(180))
        XCTAssertFalse(p.state.isPlaying)
        XCTAssertEqual(p.player.rate, 0)
    }

    func testUnchangedOutputRouteDoesNotStopBackgroundAudio() async throws {
        let p = makePlayer()
        defer { p.pause() }
        p.openMedia(url: try silence(directory(), "Output"), autoplay: true)
        try await waitUntil { p.state.playbackPhase == .playing }
        let session = AVAudioSession.sharedInstance()
        XCTAssertEqual(session.category, .playback)
        XCTAssertEqual(p.player.audiovisualBackgroundPlaybackPolicy, .continuesIfPossible)
        let route = session.currentRoute
        XCTAssertFalse(route.outputs.isEmpty)
        let before = p.player.currentTime().seconds
        NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification, object: nil, userInfo: [
            AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue,
            AVAudioSessionRouteChangePreviousRouteKey: route
        ])
        try await waitUntil { p.player.currentTime().seconds > before + 0.3 }
        XCTAssertTrue(p.state.isPlaying)
        p.setBackgroundPlaybackEnabled(false)
        XCTAssertEqual(p.player.audiovisualBackgroundPlaybackPolicy, .pauses)
        p.setBackgroundPlaybackEnabled(true)
    }

    private func postPlayerPause(_ reason: AVPlayer.RateDidChangeReason, on p: PlayerViewModel) {
        NotificationCenter.default.post(name: AVPlayer.rateDidChangeNotification, object: p.player,
                                        userInfo: [AVPlayer.rateDidChangeReasonKey: reason.rawValue])
    }

    func testBackgroundPauseRetriesOnlyOnceAndRespectsManualPause() async throws {
        let p = makePlayer()
        defer { p.pause() }
        p.openMedia(url: try silence(directory(), "Background"), autoplay: true)
        try await waitUntil { p.player.currentTime().seconds > 0.25 }
        let item = p.player.currentItem
        p.player.pause()
        let position = p.player.currentTime().seconds
        postPlayerPause(.appBackgrounded, on: p)
        try await waitUntil { p.player.currentTime().seconds > position + 0.25 }
        XCTAssertTrue(p.player.currentItem === item)
        p.player.pause()
        postPlayerPause(.appBackgrounded, on: p)
        try await Task.sleep(for: .milliseconds(180))
        XCTAssertEqual(p.player.rate, 0)
        p.applicationDidBecomeActive()
        XCTAssertEqual(p.player.rate, 0)
        p.pause()
        postPlayerPause(.appBackgrounded, on: p)
        try await Task.sleep(for: .milliseconds(180))
        XCTAssertEqual(p.player.rate, 0)
    }

    func testPlayerInterruptionNeedsPermissionEvenWhenAppReturns() async throws {
        let p = makePlayer()
        defer { p.pause() }
        p.openMedia(url: try silence(directory(), "Keyboard"), autoplay: true)
        try await waitUntil { p.player.currentTime().seconds > 0.25 }
        p.player.pause()
        postPlayerPause(.audioSessionInterrupted, on: p)
        try await waitUntil { p.state.playbackPhase == .paused }
        p.applicationDidBecomeActive()
        postPlayerPause(.appBackgrounded, on: p)
        try await Task.sleep(for: .milliseconds(180))
        XCTAssertEqual(p.player.rate, 0)
        let before = p.player.currentTime().seconds
        interrupt(.ended)
        try await waitUntil { p.player.currentTime().seconds > before + 0.25 }
    }

    func testInterruptionDoesNotOverrideTimerOrSystemPause() async throws {
        let p = makePlayer()
        defer { p.pause(); p.stopSleep() }
        p.openMedia(url: try silence(directory(), "Quiet"), autoplay: true)
        try await waitUntil { p.state.playbackPhase == .playing }
        interrupt(.began)
        try await waitUntil { p.state.playbackPhase == .paused }
        interrupt(.ended, resume: false)
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(p.player.rate, 0)
        p.play()
        try await waitUntil { p.state.playbackPhase == .playing }
        p.setSleepTimer(duration: 0.3)
        interrupt(.began)
        try await waitUntil { p.state.playbackPhase == .paused }
        try await waitUntil { !p.state.sleepTimer.isActive }
        interrupt(.ended)
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(p.player.rate, 0)
    }

    func testChangingItemDuringInterruptionCancelsAutomaticResume() async throws {
        let p = makePlayer()
        defer { p.pause() }
        let root = try directory()
        p.openMedia(url: try silence(root, "Playing"), autoplay: true)
        try await waitUntil { p.state.playbackPhase == .playing }
        interrupt(.began)
        try await waitUntil { p.state.playbackPhase == .paused }
        p.openMedia(url: try silence(root, "Paused"))
        try await ready(p)
        interrupt(.ended)
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(p.player.rate, 0)
    }

    func testCopyInPlaceLeavesOriginalAndProgressIntact() throws {
        let root = try directory()
        let a = try silence(root, "Quiet")
        progress.save(position: 3, duration: 12, for: a)
        library.enterFolder(url: root)
        library.beginSelection(with: try XCTUnwrap(library.items.first))
        library.copySelection()
        library.pasteClipboard()
        let copy = root.appendingPathComponent("Quiet-1.wav")
        XCTAssertEqual(try Data(contentsOf: a), try Data(contentsOf: copy))
        XCTAssertEqual(progress.record(for: a)?.position, 3)
        XCTAssertNil(progress.record(for: copy))
    }

    func testTimerPauseKeepsRemaining() {
        let p = makePlayer()
        p.setSleepTimer(duration: 1800)
        p.pauseSleepTimer()
        p.extendSleep()
        XCTAssertTrue(p.state.isSleepTimerPaused)
        XCTAssertEqual(p.state.sleepTimer.duration, 2100)
        XCTAssertEqual(p.state.remainingSleepTime ?? 0, 2100, accuracy: 1)
        p.toggleSleepTimer(duration: 300)
        XCTAssertEqual(p.state.remainingSleepTime ?? 0, 2100, accuracy: 1)
        XCTAssertEqual(p.state.sleepTimer.duration, 2100)
        p.setSleepTimer(duration: 300)
        XCTAssertEqual(p.state.remainingSleepTime ?? 0, 300, accuracy: 1)
        p.setSleepTimer(duration: nil)
        XCTAssertNil(p.state.sleepTimer.remainingFraction())
    }

    func testCountdownDialAccountsForElapsedTimeWhenExtended() {
        let now = Date()
        let timer = SleepTimer.countdown(until: now.addingTimeInterval(300), duration: 1200)
        XCTAssertEqual(timer.remainingFraction(at: now), 0.25)
        XCTAssertEqual(timer.remainingFraction(at: now.addingTimeInterval(301)), 0)
        XCTAssertEqual(timer.extended(by: 300).remainingFraction(at: now), 0.4)
        let paused = SleepTimer.paused(remaining: 300, duration: 1200).extended(by: 300)
        XCTAssertEqual(paused.remainingFraction(at: now.addingTimeInterval(1800)), 0.4)
        XCTAssertNil(SleepTimer.trackEnd.remainingFraction())
        XCTAssertNil(SleepTimer.workEnd([]).remainingFraction())
    }

    func testSkipCommandInterval() {
        let p = makePlayer()
        let previous = p.settings.skipForwardSeconds
        defer { p.settings.skipForwardSeconds = previous }
        p.settings.skipForwardSeconds = 18
        let interval = MPRemoteCommandCenter.shared().skipForwardCommand.preferredIntervals.first
        XCTAssertEqual(interval?.doubleValue, 18)
    }

    func testNewMediaClearsOldMessage() throws {
        let d = try directory()
        let a = try silence(d, "A"), b = try silence(d, "B")
        let text = d.appendingPathComponent("A.srt")
        try "1\n00:00:00,000 --> 00:00:01,000\nA\n".write(to: text, atomically: true, encoding: .utf8)
        let p = makePlayer()
        p.openMedia(url: a)
        XCTAssertTrue(p.openSubtitle(url: text))
        p.openMedia(url: b)
        XCTAssertFalse(p.statusMessage?.contains("A.srt") == true)
    }
    func testImportWithUnrelatedSubtitles() async throws {
        let folder = try directory()
        let audio = try silence(folder, "Forest")
        let p = libraryPlayer
        defer { p.pause() }
        var created = 0
        for count in [0, 250, 1000] {
            for i in created..<count {
                try Data().write(to: folder.appendingPathComponent("Ocean-\(i).zh.srt"))
            }
            created = count
            library.enterFolder(url: folder)
            var samples = [Double]()
            for _ in 0..<3 {
                let start = CACurrentMediaTime()
                library.importMedia(from: audio, player: p)
                samples.append((CACurrentMediaTime() - start) * 1000)
                try await ready(p)
                try await waitUntil { p.player.currentTime().seconds > 0 }
                XCTAssertNil(p.state.subtitleURL)
            }
            print("BENCH \(count) ms \(samples) median \(samples.sorted()[1])")
        }
        let text = folder.appendingPathComponent("Forest.en.srt")
        try "1\n00:00:00,000 --> 00:00:10,000\nForest\n".write(to: text, atomically: true, encoding: .utf8)
        library.refresh()
        let start = CACurrentMediaTime()
        library.importMedia(from: audio, player: p)
        var firstTime: Double?
        var caption: Double?
        try await waitUntil {
            let elapsed = (CACurrentMediaTime() - start) * 1000
            if p.player.currentTime().seconds > 0 && firstTime == nil { firstTime = elapsed }
            if p.state.subtitleURL == text && caption == nil { caption = elapsed }
            return firstTime != nil && caption != nil
        }
        print("BENCH first advancing media time \(firstTime ?? -1) ms, subtitle \(caption ?? -1) ms")
    }

    func testTimelineCommitCancelAndDiscreteAdjustment() {
        let slider = UISlider()
        var targets: [TimeInterval?] = []
        let coordinator = PlaybackProgressSlider.Coordinator(
            onEditingBegan: {}, onEditingEnded: { targets.append($0) },
            feedback: .init(duration: 100, currentTime: 20)
        )
        coordinator.touchDown(slider)
        slider.value = 0.8
        coordinator.trackingFinished(slider, shouldCommit: false)
        XCTAssertEqual(slider.value, 0.2, accuracy: 0.001)
        XCTAssertNil(targets[0])
        coordinator.touchDown(slider)
        slider.value = 0.5
        coordinator.trackingFinished(slider, shouldCommit: true)
        coordinator.trackingFinished(slider, shouldCommit: true)
        slider.value = 0.75
        coordinator.valueChanged(slider)
        XCTAssertEqual(targets, [nil, 50, 75])
        XCTAssertEqual(MediaMetadataFormatter.time(.infinity), "00:00")
        XCTAssertEqual(MediaMetadataFormatter.time(-10), "00:00")
        XCTAssertEqual(MediaMetadataFormatter.time(3600.6), "1:00:01")
    }

    func testSubtitleCursorOverlapsGapsAndBackwardSeek() {
        let cues = [
            SubtitleCue(index: 1, start: 0, end: 8, text: "A"),
            SubtitleCue(index: 2, start: 1, end: 2, text: "B"),
            SubtitleCue(index: 3, start: 6, end: 10, text: "C"),
            SubtitleCue(index: 4, start: 14, end: 16, text: "D")
        ]
        var cursor = SubtitleCursor(cues)
        for time in [0, 0.5, 1.0, 6, 7.5, 8, 9, 10, 12, 14, 20, 8, 1, -1] {
            XCTAssertEqual(cursor.cue(at: time, in: cues), cues.first { $0.contains(time) })
        }
    }

    func testStaleAutomaticLookupCannotOverrideManualOrNewMedia() async throws {
        let root = try directory()
        let a = try silence(root, "A")
        let b = try silence(root, "B")
        let text = root.appendingPathComponent("Manual.srt")
        let automatic = root.appendingPathComponent("A.srt")
        for url in [text, automatic] {
            try "1\n00:00:00,000 --> 00:00:10,000\nA\n".write(to: url, atomically: true, encoding: .utf8)
        }
        let p = libraryPlayer
        defer { p.pause() }
        library.importMedia(from: a, player: p)
        library.importSubtitle(from: text, player: p)
        try await ready(p)
        XCTAssertEqual(p.state.subtitleURL, text)
        library.importMedia(from: a, player: p)
        library.importMedia(from: b, player: p)
        try await ready(p)
        try await waitUntil { p.player.currentTime().seconds > 0.3 }
        XCTAssertEqual(p.state.sourceURL, b)
        XCTAssertNil(p.state.subtitleURL)
        XCTAssertNil(p.state.activeSubtitle)
    }

    func testCancelPanDoesNotCommit() {
        var previewCount = 0
        var commitCount = 0
        var cancelCount = 0
        let coordinator = VideoInteractionCaptureView.Coordinator(
            onSingleTap: {}, onLeftDoubleTap: {}, onRightDoubleTap: {},
            onPanChanged: { _, _ in previewCount += 1 },
            onPanEnded: { _, _ in commitCount += 1 },
            onPanCancelled: { cancelCount += 1 }
        )
        let view = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let pan = SimulatedPan()
        view.addGestureRecognizer(pan)
        for phase in [UIGestureRecognizer.State.began, .changed, .cancelled] {
            pan.phase = phase
            coordinator.handlePan(pan)
        }
        XCTAssertEqual(previewCount, 1)
        XCTAssertEqual(commitCount, 0)
        XCTAssertEqual(cancelCount, 1)
    }
}

private final class SimulatedPan: UIPanGestureRecognizer {
    var phase: UIGestureRecognizer.State = .possible
    override var state: UIGestureRecognizer.State {
        get { phase }
        set { phase = newValue }
    }
    override func translation(in view: UIView?) -> CGPoint { CGPoint(x: 120, y: 0) }
}

extension RegressionTests {
    func testSearchFilesFiltersAndDepth() async throws {
        let fm = FileManager.default
        let one = sandbox.appendingPathComponent("RJ990001/SEあり/WAV", isDirectory: true)
        for part in ["RJ990001/SEあり/WAV", "RJ990002/SEなし/WAV", "MP3", "FLAC", "SRT"] {
            let folder = sandbox.appendingPathComponent(part, isDirectory: true)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            if part.hasSuffix("WAV") { _ = try silence(folder, "03 Night") }
        }
        try "Notes".write(to: one.appendingPathComponent("Readme.txt"), atomically: true, encoding: .utf8)
        try "[00:00]Hello".write(to: one.appendingPathComponent("カナ 中文.txt"), atomically: true, encoding: .utf8)
        library.refresh()
        try await waitUntil { !self.library.isIndexing }
        let search = library.snapshot
        func find(_ q: String, _ f: SearchFilter) -> [Whisper.LibraryItem] {
            search.matches(q, filters: [f]).flatMap(\.items)
        }
        for q in ["03 Night.wav", ".wav", "wav", "night 03", "０３ Ｎｉｇｈｔ"] {
            XCTAssertEqual(find(q, .audio).count, 2, q)
        }
        XCTAssertEqual(find("RJ990001 Night", .audio).map(\.url), [one.appendingPathComponent("03 Night.wav")])
        XCTAssertEqual(find("wav", .folder).count, 2)
        for q in ["MP3","FLAC","SRT"] { XCTAssertEqual(find(q, .folder).count, 1) }
        XCTAssertEqual(find("ｶﾅ 中文", .subtitle).count, 1)
        XCTAssertEqual(find("Readme", .document).count, 1)
        library.enterFolder(url: one)
        XCTAssertEqual(library.items.first(where: { $0.title == "Readme" })?.kind, .document)
        XCTAssertTrue(find("Readme", .subtitle).isEmpty)
        let suite = UserDefaults(suiteName: sandbox.lastPathComponent)!
        settings.searchFilters = []
        XCTAssertTrue(AppSettings(defaults: suite).searchFilters.isEmpty)
        _ = try silence(one, "New")
        XCTAssertTrue(search.hasChanges(start: 0, limit: 64))
        await library.reloadIndex()
        XCTAssertEqual(library.snapshot.matches("New", filters: [.audio]).first?.items.count, 1)
    }

    func testSearchNoCrossWorkSubtitle() async throws {
        let root = try directory()
        let media = root.appendingPathComponent("RJ990001/SEあり/WAV/03 Night.wav")
        let wrong = root.appendingPathComponent("RJ990002/Subtitles/03 Night.zh.srt")
        let other = root.appendingPathComponent("RJ990001/SEなし/03 Night.zh.srt")
        let right = root.appendingPathComponent("RJ990001/Subtitles/03 Night.zh.srt")
        XCTAssertEqual(SubtitleMatcher.rankedMatches(for: media, subtitles: [wrong, other, right]).map(\.url), [right])
        let anonymous = root.appendingPathComponent("albumA/01.wav")
        XCTAssertTrue(SubtitleMatcher.rankedMatches(for: anonymous, subtitles: [root.appendingPathComponent("albumB/01.srt")]).isEmpty)
    }

    func testTenThousandSearchRows() {
        let items = (0..<10_000).map { index in
            let url = sandbox.appendingPathComponent("RJ990001/WAV/音声 \(index).wav")
            return LibraryItem(id: url, url: url, kind: .media, title: "音声 \(index)", fileExtension: "WAV",
                               fileSize: 0, modifiedAt: .distantPast, childCount: nil)
        }
        let start = CACurrentMediaTime()
        let index = LibrarySnapshot(items: items, root: sandbox)
        let built = CACurrentMediaTime()
        let hits = index.matches("RJ990001 音声 9999", filters: [.audio])
        print("BENCH SEARCH 10k build ms", (built-start)*1000, "query ms", (CACurrentMediaTime()-built)*1000)
        XCTAssertEqual(hits.first?.items.count, 1)
    }
}

extension RegressionTests {
    func testWorkEditionsAndExtra() async throws {
        let root = sandbox.appendingPathComponent("RJ990001 Rain【特典付き】", isDirectory: true)
        for group in ["SEあり/WAV","SEあり/MP3","SEなし/WAV","SEなし/MP3","特典"] {
            let dir = root.appendingPathComponent(group, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            for n in 1...(group == "特典" ? 1 : 4) {
                let file = dir.appendingPathComponent("Track 0\(n)").appendingPathExtension(group.contains("MP3") ? "mp3" : "wav")
                try Data().write(to: file)
            }
        }
        try Data().write(to: root.appendingPathComponent("cover.jpg"))
        try #"{"title":"Rain","cv":"Sayo","circle":"Studio","tags":"night"}"#.write(to: root.appendingPathComponent("work.json"), atomically: true, encoding: .utf8)
        await library.reloadIndex()
        try await waitUntil { !self.library.works.isEmpty }
        let work = try XCTUnwrap(library.works.first)
        XCTAssertEqual(work.editions.count,4)
        XCTAssertTrue(work.editions.allSatisfy { $0.tracks.count == 4 })
        XCTAssertEqual(work.extra.count,1)
        XCTAssertEqual(work.images.count,1)
        XCTAssertNotNil(work.match("Studio Sayo"))
        let tracks = library.snapshot.matches("Sayo 03", filters: [.audio], trackKeywords: library.trackKeywords)
        XCTAssertEqual(tracks.first?.items.count, 4)
        XCTAssertTrue(tracks.first?.items.allSatisfy { $0.title == "Track 03" } == true)
        XCTAssertEqual(library.relativePath(to: root.appendingPathComponent("SEあり/WAV/Track 03.wav")),
                       "RJ990001 Rain【特典付き】/SEあり/WAV/Track 03.wav")
        XCTAssertEqual(library.relativePath(to: URL(fileURLWithPath: "/outside/other.wav")), "other.wav")
        let mixed = library.snapshot.matches("Sayo Track 4", filters: [.audio], trackKeywords: library.trackKeywords)
        XCTAssertEqual(mixed.first?.items.count, 4)
        library.editNotes { $0.metadata[work.id] = WorkInfo(title:"My work") }
        let fresh = ListeningStore(directory: sandbox)
        XCTAssertEqual(fresh.value.metadata[work.id]?.title, "My work")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).count, 5)
    }
}

extension RegressionTests {
    func testSpokenTimelineAndTwoVersions() {
        let original = [SubtitleCue(index: 1, start: 4, end: 6, text: "A"), SubtitleCue(index: 2, start: 40, end: 43, text: "B")]
        let translation = [SubtitleCue(index: 1, start: 4.7, end: 6, text: "甲"), SubtitleCue(index: 2, start: 28, end: 30, text: "乙")]
        let result = SpokenTimeline.together(original, SpokenTimeline.aligned(translation, lead: 0.5, secondary: true))
        XCTAssertEqual(result.map(\.text), ["A", "甲", "乙", "B"])
        XCTAssertEqual(result[2].start, 27.5, accuracy: 0.01)
        XCTAssertEqual(SpokenTimeline.destination(result, now: 31, forward: false)?.text, "乙")
        XCTAssertEqual(SpokenTimeline.destination(result, now: 31, forward: true)?.text, "B")
    }

    func testClipReferencesAndReopen() throws {
        let first = try silence(directory(),"Track")
        var data = ListeningNotes()
        let id = data.reference(to: first)
        let a = AudioClip(media: id, start: 1, end: 2, title: "First")
        let b = AudioClip(media: id, start: 4, end: 6, title: "Second")
        data.clips = [a,b]
        let target = first.deletingLastPathComponent().appendingPathComponent("New.wav")
        try FileManager.default.moveItem(at: first, to: target)
        data.apply(LibraryChange(first, movingTo: target))
        XCTAssertEqual(data.url(id),target)
        XCTAssertNotEqual(data.clips?.first?.id,data.clips?.last?.id)
        data.apply(LibraryChange(target))
        XCTAssertNil(data.url(id))
    }

    func testSpeechJumpLoopAndReturn() async throws {
        let dir = try directory()
        let audio = try silence(dir, "Words")
        let p = libraryPlayer
        _ = library
        p.openMedia(url: audio)
        try await ready(p)
        let line = SubtitleCue(index: 1, start: 1, end: 1.7, text: "A")
        p.installSubtitles([line], from: dir.appendingPathComponent("Words.zh.srt"), automatic: false)
        p.seek(to: 6)
        try await waitUntil { p.player.currentTime().seconds > 5.9 }
        p.listen(line, through: line, repeating: true)
        try await waitUntil { p.player.currentTime().seconds > 1.05 && p.player.rate > 0 }
        try await Task.sleep(for: .milliseconds(1500))
        XCTAssertLessThan(p.player.currentTime().seconds, 1.85)
        XCTAssertFalse(progress.record(for: audio)?.completed ?? false)
        p.goBackToListening()
        try await waitUntil { p.player.currentTime().seconds > 5.9 }
        XCTAssertFalse(p.state.isPlaying)
    }
}

extension RegressionTests {
    func testSleepHistoryPreservesStartAndUsesManualTrackDestination() async throws {
        let root = try directory()
        let a = try silence(root, "First"), b = try silence(root, "Second")
        let p = libraryPlayer
        _ = library
        defer { p.pause(); p.stopSleep() }
        p.openMedia(url: a, queue: PlaybackQueue(items: [a,b], currentURL: a))
        try await ready(p)
        p.setSleepTimer(duration: 300)
        p.pauseSleepTimer()
        XCTAssertEqual(library.notes.sleepChoices.count, 1)
        p.seek(to: 7)
        XCTAssertEqual(library.notes.sleepChoices.map(\.kind), [.start, .action])
        XCTAssertEqual(library.notes.sleepChoices.last?.position, 7)
        progress.save(position: 3, duration: 12, for: b)
        p.playNextItem()
        try await ready(p)
        let choices = library.notes.sleepChoices
        XCTAssertEqual(choices.map(\.kind), [.start, .action])
        XCTAssertEqual(choices.compactMap { library.notes.url($0.media) }, [a,b])
        XCTAssertEqual(choices.last?.position, 3)
    }

    func testCountdownStopsAtPlayerTimeEvenBetweenProgressTicks() async throws {
        let p = libraryPlayer
        _ = library
        defer { p.pause(); p.stopSleep() }
        p.openMedia(url: try silence(directory(), "At deadline"), autoplay: true)
        try await waitUntil { p.state.playbackPhase == .playing }
        p.setSleepTimer(duration: 0.65)
        try await waitUntil { !p.state.sleepTimer.isActive }
        let stop = try XCTUnwrap(library.notes.sleep?.last)
        XCTAssertEqual(stop.kind, .stop)
        XCTAssertEqual(stop.position, p.player.currentTime().seconds, accuracy: 0.025)
        XCTAssertEqual(p.player.rate, 0)
    }

    func testSleepHistoryUsesEventOrderAcrossAutomaticTrackChange() async throws {
        let root = try directory()
        let a = try silence(root, "First", seconds: 4), b = try silence(root, "Second")
        let p = libraryPlayer
        _ = library
        defer { p.pause(); p.stopSleep() }
        p.openMedia(url: a, queue: PlaybackQueue(items: [a,b], currentURL: a))
        try await ready(p)
        p.setSleepTimer(duration: 1.8)
        p.seek(to: 3.5)
        p.play()
        try await waitUntil { !p.state.sleepTimer.isActive }
        let saved = ListeningStore(directory: sandbox).value
        let rows = saved.sleepChoices
        XCTAssertEqual(rows.map(\.kind), [.start, .action, .stop])
        XCTAssertEqual(rows.map(\.date), rows.map(\.date).sorted())
        XCTAssertEqual(rows.compactMap { saved.url($0.media) }, [a,a,b])
        let action = try XCTUnwrap(rows.first { $0.kind == .action })
        let stop = try XCTUnwrap(rows.last)
        XCTAssertEqual(action.position, 3.5)
        XCTAssertLessThan(stop.position, action.position)
        XCTAssertGreaterThan(stop.date, action.date)
        p.resumeSleepPosition(action)
        try await waitUntil { p.state.sourceURL == a && p.player.currentTime().seconds >= 3.45 }
    }

    func testPrivatePauseAndSleepPositions() async throws {
        let url = try silence(directory(), "Silent")
        let p = libraryPlayer
        _ = library
        p.openMedia(url: url)
        try await ready(p)
        p.setSleepTimer(duration: 60)
        p.seek(to: 4)
        try await waitUntil { p.player.currentTime().seconds > 3.9 }
        XCTAssertEqual(library.notes.sleep?.last?.position ?? -1,4,accuracy:0.2)
        settings.noHistory = true
        p.seek(to: 8)
        try await waitUntil { p.player.currentTime().seconds > 7.9 }
        p.pause()
        XCTAssertEqual(library.notes.sleep?.last?.position ?? -1,4,accuracy:0.2)
        XCTAssertEqual(progress.record(for: url)?.position ?? -1,4,accuracy:0.2)
        settings.privateDisplay = true
        XCTAssertFalse(p.canStartPictureInPicture())
        p.setSleepTimer(duration: nil)
    }

    func testEndOfTrackSleepOverridesRepeat() async throws {
        let folder = try directory()
        let a = try silence(folder, "A", seconds: 1.2), b = try silence(folder, "B")
        let p = libraryPlayer
        _ = library
        p.openMedia(url: a, queue: PlaybackQueue(items: [a,b],currentURL:a))
        try await ready(p)
        p.setVolume(0.7)
        p.settings.fadeSeconds = 30
        p.stopAt(.track)
        p.play()
        try await waitUntil { !p.state.isPlaying && p.state.currentTime > 1 }
        XCTAssertEqual(p.state.sourceURL, a)
        XCTAssertEqual(p.player.volume, 0.7, accuracy: 0.01)
        XCTAssertNil(p.sleepBoundary)
        XCTAssertTrue(library.notes.sleep?.contains(where: { $0.kind == .stop }) == true)
    }
}

extension RegressionTests {
    func testPreviewRestoresPausedAndPlayingWithoutHistory() async throws {
        let root = try directory()
        let a = try silence(root,"Original",seconds:60)
        let b = try silence(root,"Preview")
        let p = libraryPlayer
        _ = library
        p.openMedia(url: a, queue: PlaybackQueue(items: [a,b], currentURL:a))
        try await ready(p)
        p.seek(to:40)
        try await waitUntil { p.player.currentTime().seconds > 39.9 }
        let first = p.player.currentItem
        for shouldPlay in [false, true, true, true] {
            if shouldPlay { p.play() }
            let id = try XCTUnwrap(p.beginPreview(b))
            try await waitUntil { p.previewPlaying }
            XCTAssertEqual(p.state.sourceURL,a)
            XCTAssertEqual(p.player.rate,0)
            XCTAssertTrue(p.player.isMuted)
            try await Task.sleep(for: .milliseconds(90))
            XCTAssertEqual(p.player.rate,0)
            XCTAssertTrue(p.previewPlaying)
            p.endPreview(id)
            XCTAssertFalse(p.player.isMuted)
            XCTAssertTrue(p.player.currentItem === first)
            XCTAssertEqual(p.state.playbackQueue.items,[a,b])
            XCTAssertEqual(p.state.isPlaying,shouldPlay)
            XCTAssertEqual(p.player.currentTime().seconds,40,accuracy:0.5)
            XCTAssertNil(progress.record(for:b))
        }
        let id = try XCTUnwrap(p.beginPreview(b))
        p.pause()
        p.endPreview(id)
        XCTAssertFalse(p.state.isPlaying)
        XCTAssertNil(p.previewURL)
        p.play()
        p.setSleepTimer(duration:0.1)
        _ = p.beginPreview(b)
        try await waitUntil { p.state.remainingSleepTime == nil && p.previewURL == nil }
        XCTAssertFalse(p.state.isPlaying)
    }

    func testSwapStereoSamplesAndMonoBypass() throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format,frameCapacity: 512))
        buffer.frameLength = 512
        let channels = try XCTUnwrap(buffer.floatChannelData)
        let left = (0..<512).map { Float(sin(Double($0) * 0.17)) }
        for right in [Array(repeating: Float.zero, count:512), left.map { -$0 },
                      (0..<512).map({ Float(sin(Double($0) * 0.21)) })] {
            for i in left.indices { channels[0][i] = left[i]; channels[1][i] = right[i] }
            for pass in [true,false] {
                StereoExchange.swap(buffer.mutableAudioBufferList, frames:512, bytesPerSample:4)
                XCTAssertEqual(Array(UnsafeBufferPointer(start:channels[0],count:512)),pass ? right : left)
                XCTAssertEqual(Array(UnsafeBufferPointer(start:channels[1],count:512)),pass ? left : right)
            }
        }
        let mono = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate:44100,channels:1))
        let one = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat:mono,frameCapacity:1))
        one.frameLength = 1
        one.floatChannelData?[0][0] = 0.75
        StereoExchange.swap(one.mutableAudioBufferList,frames:1,bytesPerSample:4)
        XCTAssertEqual(one.floatChannelData?[0][0],0.75)
    }
}

extension RegressionTests {
    func testStereoTapThroughAssetReader() async throws {
        let file = try directory().appendingPathComponent("Left.wav")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2))
        let frames: AVAudioFrameCount = 44100
        do {
            let writer = try AVAudioFile(forWriting: file, settings: format.settings)
            let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
            pcm.frameLength = frames
            let channels = try XCTUnwrap(pcm.floatChannelData)
            for i in 0..<Int(frames) {
                channels[0][i] = Float(sin(Double(i) * 0.12) * 0.5)
                channels[1][i] = 0
            }
            try writer.write(from: pcm)
        }
        let asset = AVURLAsset(url: file)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let swap = await StereoExchange.mix(for: asset)
        let mix = try XCTUnwrap(swap)
        for enabled in [false, true] {
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsNonInterleaved: false, AVNumberOfChannelsKey: 2, AVSampleRateKey: 44100
            ])
            if enabled { output.audioMix = mix }
            reader.add(output)
            XCTAssertTrue(reader.startReading())
            var left: Float = 0, right: Float = 0
            while let sample = output.copyNextSampleBuffer() {
                let data = try XCTUnwrap(CMSampleBufferGetDataBuffer(sample))
                let frames = CMSampleBufferGetNumSamples(sample)
                var samples = [Float](repeating: 0, count: frames * 2)
                let status = samples.withUnsafeMutableBytes {
                    CMBlockBufferCopyDataBytes(data, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!)
                }
                XCTAssertEqual(status, noErr)
                for i in 0..<frames {
                    left += abs(samples[i*2])
                    right += abs(samples[i*2+1])
                }
            }
            print("BENCH stereo", enabled, left, right)
            XCTAssertEqual(reader.status,.completed)
            XCTAssertGreaterThan(enabled ? right : left, 100)
            XCTAssertLessThan(enabled ? left : right, 0.01)
        }
        let mono = AVURLAsset(url: try silence(directory(), "Mono"))
        let bypass = await StereoExchange.mix(for: mono)
        XCTAssertNil(bypass)
    }
}

extension RegressionTests {
    func testTranscriptSearchRestoresCaptionAndQueue() async throws {
        let dir = try directory()
        let file = try silence(dir,"Script")
        let first = dir.appendingPathComponent("Script.ja.srt")
        let second = dir.appendingPathComponent("Script.zh.srt")
        try "1\n00:00:01,000 --> 00:00:02,000\nおやすみ\n".write(to: first, atomically: true, encoding: .utf8)
        try "1\n00:00:01,000 --> 00:00:02,000\n晚安\n\n2\n00:00:05,000 --> 00:00:06,000\n你好\n".write(to: second, atomically: true, encoding: .utf8)
        await library.reloadIndex()
        let hits = await library.transcripts.query("你好", files: library.snapshot.items)
        let hit = try XCTUnwrap(hits.first)
        XCTAssertEqual(hit.context, "晚安")
        let p = libraryPlayer
        let queue = PlaybackQueue(items: [file], currentURL: file)
        p.openMedia(url: file, queue: queue)
        try await ready(p)
        library.importSubtitle(from: first, player: p)
        p.nudgeSubtitle(0.5)
        p.setSecondary(second)
        p.adjustSecondary(0.1)
        p.seek(to: 8)
        try await waitUntil { p.player.currentTime().seconds > 7.9 }
        let item = p.player.currentItem
        p.listenToHit(hit, media: file, queue: queue)
        XCTAssertEqual(p.state.currentTime, 4.6, accuracy: 0.01)
        try await waitUntil { p.player.currentTime().seconds >= 4.59 && p.player.currentTime().seconds < 5.2 }
        XCTAssertTrue(p.player.currentItem === item)
        XCTAssertEqual(p.state.subtitleURL, first)
        XCTAssertEqual(p.secondaryURL, second)
        p.goBackToListening()
        try await waitUntil { p.player.currentTime().seconds >= 7.98 }
        XCTAssertFalse(p.state.isPlaying)
        XCTAssertEqual(p.state.subtitleURL, first)
        XCTAssertEqual(p.state.subtitleOffset, 0.5)
        XCTAssertEqual(p.captionOptions.secondOffset, 0.1)
        XCTAssertEqual(p.primaryRows.first?.text, "おやすみ")
        XCTAssertEqual(p.secondaryRows.first?.text, "晚安")
        p.setSecondary(nil)
        p.listenToHit(hit, media: file, queue: queue)
        await library.waitForCaptions()
        XCTAssertEqual(p.state.subtitleURL, second)
        XCTAssertEqual(p.state.subtitleOffset, 0.1, accuracy: 0.001)
        XCTAssertEqual(library.captionPreferences.bindings[file.path], [first.path])
        p.goBackToListening()
        XCTAssertEqual(p.state.subtitleURL, first)
        settings.noHistory = true
        p.nudgeSubtitle(1)
        p.openMedia(url: file)
        try await waitUntil { p.state.subtitleURL != nil }
        XCTAssertEqual(p.state.subtitleURL, first)
        XCTAssertEqual(p.state.subtitleOffset, 0.5)
    }

    func testCrossFileClipAndReturn() async throws {
        let dir = try directory()
        let main = try silence(dir,"Original")
        let clipFile = try silence(dir,"Clips")
        let p = libraryPlayer
        library.editNotes { notes in
            let ref = notes.reference(to: clipFile)
            notes.clips = [AudioClip(media: ref, start: 1, end: 1.6, title: "1"),
                           AudioClip(media: ref, start: 4, end: 4.7, title: "2")]
        }
        let clips = try XCTUnwrap(library.notes.clips)
        p.openMedia(url: main)
        try await ready(p)
        p.seek(to: 8)
        try await waitUntil { p.player.currentTime().seconds > 7.95 }
        p.playClip(clips[0], following: [clips[1]])
        try await waitUntil { p.state.sourceURL == clipFile && p.player.currentTime().seconds > 4.65 && p.clipRange == nil }
        XCTAssertFalse(p.state.isPlaying)
        XCTAssertNil(progress.record(for: clipFile))
        p.goBackToListening()
        try await waitUntil { p.state.sourceURL == main && p.player.currentTime().seconds > 7.95 }
        XCTAssertFalse(p.state.isPlaying)
        XCTAssertNil(progress.record(for: clipFile))
    }
}

extension RegressionTests {
    func testWorkSleepStopsBeforeBonus() async throws {
        let dir = sandbox.appendingPathComponent("RJ990007 【特典付き】", isDirectory: true)
        let wav = dir.appendingPathComponent("WAV", isDirectory: true)
        let extra = dir.appendingPathComponent("特典", isDirectory: true)
        for folder in [wav, extra] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let a = try silence(wav, "01", seconds: 0.8)
        let b = try silence(wav, "02", seconds: 1)
        let c = try silence(extra, "03", seconds: 5)
        await library.reloadIndex()
        let work = try XCTUnwrap(library.works.first)
        XCTAssertEqual(work.primary?.tracks, [a,b])
        XCTAssertEqual(work.extra, [c])
        let p = libraryPlayer
        defer { p.pause() }
        let playlist = PlaybackQueue(source: .playlist("Evening"), items: [a, c], currentURL: a)
        p.openMedia(url: a, queue: playlist)
        try await ready(p)
        p.cyclePlaybackMode()
        p.stopAt(.work)
        p.extendSleep()
        XCTAssertEqual(p.sleepBoundary, .work)
        XCTAssertNil(p.state.remainingSleepTime)
        p.stopSleep()
        XCTAssertEqual(p.state.playbackQueue.items, playlist.items)
        p.stopAt(.work)
        p.play()
        try await waitUntil { p.sleepBoundary == nil && !p.state.isPlaying }
        XCTAssertEqual(p.state.sourceURL, b)
        XCTAssertEqual(p.state.playbackQueue.items, playlist.items)
        XCTAssertEqual(p.state.playbackQueue.currentURL, a)
        XCTAssertNil(progress.record(for: c))
        let last = try XCTUnwrap(library.notes.sleep)
        XCTAssertEqual(last.map(\.kind), [.start, .stop])
        XCTAssertEqual(last.compactMap { library.notes.url($0.media) }, [a,b])
        p.playNextItem()
        XCTAssertEqual(p.state.sourceURL, c)
    }

    func testRapidLineNavigationAndGap() async throws {
        let url = try silence(directory(), "Reading")
        let p = libraryPlayer
        p.openMedia(url: url)
        try await ready(p)
        let lines = [1,4,8].map { SubtitleCue(index: $0, start: Double($0), end: Double($0 + 1), text: String($0)) }
        p.installSubtitles(lines, from: url.deletingPathExtension().appendingPathExtension("srt"), automatic: false)
        p.seek(to: 3)
        p.jumpLine(forward: true)
        p.jumpLine(forward: true)
        XCTAssertEqual(p.state.currentTime, 7.7, accuracy: 0.05)
        p.jumpLine(forward: false)
        XCTAssertEqual(p.state.currentTime, 3.7, accuracy: 0.05)
        p.pause()
    }
}

extension RegressionTests {
    func testSystemArtworkFromBackground() async throws {
        let canvas = UIGraphicsImageRenderer(size: CGSize(width: 20, height: 20))
        let image = canvas.image { ctx in
            UIColor.systemTeal.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 20, height: 20))
        }
        let width = await Task.detached {
            let art = PlayerViewModel.makeSystemArtwork(image)
            return art.image(at: CGSize(width: 20, height: 20))?.size.width
        }.value
        XCTAssertEqual(width, 20)
    }
}

extension RegressionTests {
    private func script(_ dir: URL, _ name: String, _ text: String = "Line") throws -> URL {
        let url = dir.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "1\n00:00:01,000 --> 00:00:09,000\n\(text)\n".write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    func testMultilingualDiscovery() throws {
        func file(_ name: String) -> URL { sandbox.appendingPathComponent(name) }
        let media = file("RJ990001/WAV/01.wav")
        let jp = file("RJ990001/WAV/01.ja.srt")
        for name in ["01_简中.srt","01【繁體中文】.srt","01.组甲.chs.srt","简体中文/01.srt","01.zh-Hant.lrc"] {
            let zh = file("RJ990001/字幕/" + name)
            XCTAssertEqual(SubtitleMatcher.rankedMatches(for: media, subtitles: [jp,zh],
                                                         preferredLanguage: .chinese).first?.url, zh)
        }
        XCTAssertEqual(SubtitleMatcher.rankedMatches(for: file("RJ990001/WAV/01 おやすみ.wav"),
                                                    subtitles: [file("RJ990001/字幕/简体中文/01.srt")]).count, 1)
        let wrong = ["RJ990001/特典/01.srt","RJ990002/01.zh.srt","RJ990001/Free Talk/01.ja.srt"]
        XCTAssertTrue(SubtitleMatcher.rankedMatches(for: media, subtitles: wrong.map(file)).isEmpty)
        XCTAssertTrue(SubtitleMatcher.rankedMatches(for: file("RJ990001/通常版/WAV/01.wav"),
                                                   subtitles: [file("RJ990001/囁き版/字幕/01.srt")]).isEmpty)
        XCTAssertEqual(SubtitleMatcher.rankedMatches(for: file("Book/WAV/01.wav"),
                                                    subtitles: [file("Book/字幕/简体中文/01.srt")]).count, 1)
    }

    func testPreferLanguageAcrossDirectoriesAndBlockForeignSecondary() async throws {
        let root = try directory()
        let audio = root.appendingPathComponent("RJ990001/WAV")
        try FileManager.default.createDirectory(at: audio, withIntermediateDirectories: true)
        let file = try silence(audio, "01")
        let local = try script(audio, "01.ja.srt")
        let zh = try script(root, "RJ990001/字幕/简体中文/01.srt")
        let other = try script(root, "RJ990002/字幕/01.srt", "Other")
        settings.preferredSubtitleLanguage = .chinese
        await library.reloadIndex()
        let p = libraryPlayer
        p.openMedia(url: file)
        try await waitUntil { p.state.subtitleURL != nil }
        XCTAssertEqual(p.state.subtitleURL, zh)
        library.importSubtitle(from: local, player: p)
        p.setSecondary(other)
        XCTAssertEqual(p.captionOptions.second, other.path)
        p.openMedia(url: file)
        try await waitUntil { p.state.subtitleURL == local }
        XCTAssertNil(p.captionOptions.second)
        XCTAssertFalse(p.subtitles.contains { $0.text.contains("Other") })
    }
}

extension RegressionTests {
    // Independent bytes, not a round trip through the decoder under test.
    private var legacyChinese: Data {
        Data("1\r\n00:00:04,000 --> 00:00:15,000\r\n".utf8)
            + Data([0xc7, 0xeb, 0xc4, 0xfa, 0xbd, 0xf8, 0xc8, 0xeb])
            + Data("\r\n\r\n2\r\n00:00:15,000 --> 00:00:18,000\r\n".utf8)
            + Data([0xbe, 0xc3, 0xb5, 0xc8, 0xc1, 0xcb])
            + Data("\r\n\r\n3\r\n00:00:18,000 --> 00:00:24,000\r\n".utf8)
            + Data([0xb8, 0xd0, 0xd0, 0xbb, 0xc4, 0xfa, 0xbd, 0xf1, 0xc8, 0xd5, 0xb9, 0xe2, 0xc1, 0xd9])
            + Data(" happiness\r\n".utf8)
    }

    func testLegacyChineseSubtitleBytesAndTimestamps() throws {
        let file = sandbox.appendingPathComponent("01.srt")
        try legacyChinese.write(to: file)
        let cues = try SubtitleParser.parse(url: file)
        XCTAssertEqual(cues.map(\.text), ["请您进入", "久等了", "感谢您今日光临 happiness"])
        XCTAssertEqual(cues.map(\.start), [4, 15, 18])
        XCTAssertEqual(cues.map(\.end), [15, 18, 24])
        XCTAssertEqual(try Data(contentsOf: file), legacyChinese)
    }

    func testLegacySubtitleDetectionWithAmbiguousBytes() throws {
        let samples: [(String, [UInt8])] = [
            ("久等了", [0xbe, 0xc3, 0xb5, 0xc8, 0xc1, 0xcb]), // also valid Shift-JIS
            ("欢迎回来", [0xbb, 0xb6, 0xd3, 0xad, 0xbb, 0xd8, 0xc0, 0xb4]),
            ("𠀀扩展测试", [0x95, 0x32, 0x82, 0x36, 0xc0, 0xa9, 0xd5, 0xb9, 0xb2, 0xe2, 0xca, 0xd4]),
            ("歡迎回來，晚安。", [0xc5, 0x77, 0xaa, 0xef, 0xa6, 0x5e, 0xa8, 0xd3, 0xa1, 0x41, 0xb1, 0xdf, 0xa6, 0x77, 0xa1, 0x43]),
            ("おやすみなさい。", [0x82, 0xa8, 0x82, 0xe2, 0x82, 0xb7, 0x82, 0xdd, 0x82, 0xc8, 0x82, 0xb3, 0x82, 0xa2, 0x81, 0x42]),
            ("Café – déjà vu", [0x43, 0x61, 0x66, 0xe9, 0x20, 0x96, 0x20, 0x64, 0xe9, 0x6a, 0xe0, 0x20, 0x76, 0x75]),
            ("Straße", [0x53, 0x74, 0x72, 0x61, 0xdf, 0x65])
        ]
        let file = sandbox.appendingPathComponent("01.lrc")
        for (expected, bytes) in samples {
            try (Data("[00:01.50]".utf8) + Data(bytes)).write(to: file)
            XCTAssertEqual(try SubtitleParser.parse(url: file).first?.text, expected)
        }
    }

    func testSubtitleByteOrderAndBOM() throws {
        let file = sandbox.appendingPathComponent("01.srt")
        for encoding: String.Encoding in [.utf8, .utf16, .utf16LittleEndian, .utf16BigEndian] {
            for line in ["Good night", "晚安 おやすみ 🎧", "A\u{feff}B"] {
                let text = "1\n00:00:01,000 --> 00:00:05,000\n\(line)\n"
                try XCTUnwrap(text.data(using: encoding)).write(to: file)
                XCTAssertEqual(try SubtitleParser.parse(url: file).first?.text, line, "\(encoding)")
            }
        }
        let ass = sandbox.appendingPathComponent("01.ass")
        try "\u{feff}Dialogue: 0,0:00:01.00,0:00:03.00,Default,,0,0,0,,晚安".write(
            to: ass, atomically: true, encoding: .utf8)
        XCTAssertEqual(try SubtitleParser.parse(url: ass, encoding: .utf8).first?.text, "晚安")
        let vtt = sandbox.appendingPathComponent("01.vtt")
        let wide = "WEBVTT\n\n00:01.000 --> 00:05.000\n<lang zh-Hant>晚安</lang>"
        try XCTUnwrap(wide.data(using: .utf16BigEndian)).write(to: vtt)
        XCTAssertEqual(CaptionSource.indexed(vtt).language, .traditional)
        XCTAssertEqual(try SubtitleParser.parse(url: vtt).first?.text, "晚安")
    }

    func testEncodingConsistencyAcrossPlaybackAndSearch() async throws {
        let dir = try directory()
        let media = try silence(dir, "01", seconds: 30)
        let file = dir.appendingPathComponent("01.zh.srt")
        try legacyChinese.write(to: file)
        let ja = try script(dir, "01.ja.srt", "どうぞ")
        settings.preferredSubtitleLanguage = .chinese
        await library.reloadIndex()
        let p = libraryPlayer
        defer { p.pause() }
        p.openMedia(url: media)
        try await ready(p)
        await library.waitForCaptions()
        p.seek(to: 16)
        let originalItem = p.player.currentItem
        let files = library.snapshot.items
        let index = library.transcripts
        let hits = await index.query("久等了", files: files, prefs: library.captionPreferences)
        XCTAssertEqual(hits.first?.cue.text, "久等了")
        XCTAssertEqual(p.activePrimary.first?.text, "久等了")
        try await library.changeCaptionEncoding(.windowsCP1252, for: file)
        XCTAssertEqual(p.activePrimary.first?.text, "¾ÃµÈÁË")
        XCTAssertNil(library.captionPreferences.bindings[media.path])
        let stale = await index.query("久等了", files: files, prefs: library.captionPreferences)
        XCTAssertTrue(stale.isEmpty)
        XCTAssertTrue(p.openSubtitle(url: file))
        XCTAssertEqual(p.activePrimary.first?.text, "¾ÃµÈÁË")
        library.importSubtitle(from: ja, player: p)
        p.setSecondary(file)
        p.nudgeSubtitle(0.4)
        p.adjustSecondary(-0.2)
        XCTAssertEqual(p.activeSecondary.first?.text, "¾ÃµÈÁË")
        p.listen(try XCTUnwrap(p.activeSecondary.first))
        p.pause()
        p.toggleCaptionVisibility(ja)
        try await library.changeCaptionEncoding(.gb18030, for: file)
        XCTAssertEqual(p.hiddenCaption, ja)
        XCTAssertEqual(p.state.subtitleOffset, 0.4)
        XCTAssertEqual(p.captionOptions.secondOffset, -0.2)
        XCTAssertEqual(try XCTUnwrap(p.secondaryRows.dropFirst().first).start, 15.2, accuracy: 0.001)
        p.goBackToListening()
        XCTAssertEqual(p.activeSecondary.first?.text, "久等了")
        XCTAssertEqual(p.state.currentTime, 16, accuracy: 0.01)
        XCTAssertTrue(p.player.currentItem === originalItem)
        let restored = await index.query("久等了", files: files, prefs: library.captionPreferences)
        XCTAssertEqual(restored.first?.file, file)
        XCTAssertEqual(CaptionStore(directory: sandbox, root: sandbox).value.encoding(for: file), .gb18030)
        p.openMedia(url: media)
        await library.waitForCaptions()
        XCTAssertEqual(p.secondaryCues.map(\.text), ["请您进入", "久等了", "感谢您今日光临 happiness"])
        XCTAssertEqual(try Data(contentsOf: file), legacyChinese)
    }

    func testEncodingFailureAndTemporarySelection() async throws {
        let dir = try directory()
        let media = try silence(dir, "01", seconds: 30)
        let file = dir.appendingPathComponent("01.srt")
        try legacyChinese.write(to: file)
        await library.reloadIndex()
        let p = libraryPlayer
        p.openMedia(url: media)
        await library.waitForCaptions()
        try await library.changeCaptionEncoding(.gb18030, for: file)
        let store = sandbox.appendingPathComponent("subtitle-tracks-v2.plist")
        let saved = try Data(contentsOf: store)
        let prior = p.primaryCues
        do {
            try await library.changeCaptionEncoding(.utf8, for: file)
            XCTFail("Malformed UTF-8 should not replace the loaded track")
        } catch SubtitleParser.ParserError.unsupportedEncoding {}
        XCTAssertEqual(p.primaryCues, prior)
        XCTAssertEqual(library.captionPreferences.encoding(for: file), .gb18030)
        settings.noHistory = true
        try await library.changeCaptionEncoding(.windowsCP1252, for: file)
        XCTAssertEqual(p.primaryCues.dropFirst().first?.text, "¾ÃµÈÁË")
        XCTAssertEqual(try Data(contentsOf: store), saved)
        settings.noHistory = false
        await library.waitForCaptions()
        XCTAssertEqual(p.primaryCues.dropFirst().first?.text, "久等了")
        try await library.changeCaptionEncoding(.automatic, for: file)
        XCTAssertEqual(CaptionStore(directory: sandbox, root: sandbox).value.encoding(for: file), .automatic)
    }

    func testEncodingLegacySettingsMoveAndReplacement() throws {
        let dir = try directory()
        let file = dir.appendingPathComponent("01.srt")
        try legacyChinese.write(to: file)
        var old = CaptionPreferences(root: dir.path)
        old.shiftJIS = [file.path]
        let store = sandbox.appendingPathComponent("subtitle-tracks-v2.plist")
        try PropertyListEncoder().encode(old).write(to: store)
        var prefs = CaptionStore(directory: sandbox, root: dir).value
        XCTAssertEqual(prefs.encoding(for: file), .shiftJIS)
        prefs.setEncoding(.gb18030, for: file)
        let moved = dir.appendingPathComponent("02.srt")
        try FileManager.default.moveItem(at: file, to: moved)
        prefs.apply(LibraryChange(file, movingTo: moved))
        XCTAssertEqual(prefs.encoding(for: file), .automatic)
        XCTAssertEqual(prefs.encoding(for: moved), .gb18030)
        _ = try script(dir, "02.srt", "新版本")
        XCTAssertEqual(prefs.encoding(for: moved), .automatic)
        prefs.setEncoding(.utf8, for: moved)
        prefs.apply(LibraryChange(moved, movingTo: nil))
        XCTAssertEqual(prefs.encoding(for: moved), .automatic)
    }

    func testSubtitleTimingAndFormatEdges() throws {
        let dir = try directory()
        let url = dir.appendingPathComponent("Timing.lrc")
        try "[offset:+500]\n[00:10.00]A\n[00:13.00]\n[00:40]B\n[100:03.25]C".write(to: url, atomically: true, encoding: .utf8)
        let raw = try SubtitleParser.parse(url: url)
        XCTAssertEqual(raw.map(\.text), ["A","B","C"])
        XCTAssertEqual(raw.first?.start, 10)
        let aligned = SpokenTimeline.aligned(raw, lead: 0.25)
        XCTAssertEqual(aligned.first?.start, 9.25)
        XCTAssertEqual(aligned.first?.end, 12.25)
        XCTAssertEqual(aligned.last?.start, 6002.5)
        XCTAssertFalse(aligned.contains { $0.contains(90) })
        let vtt = dir.appendingPathComponent("Overlap.vtt")
        try "WEBVTT\n\n00:10.000 --> 00:13.000\n<lang ja>一</lang>\n\n00:11.000 --> 00:15.000\n二".write(to: vtt, atomically: true, encoding: .utf8)
        let rows = try SubtitleParser.parse(url: vtt)
        var cursor = SubtitleCursor(rows)
        XCTAssertEqual(rows.first?.languages, [.japanese])
        XCTAssertEqual(cursor.active(at: 11.5, in: rows).map(\.text), ["一","二"])
        XCTAssertEqual(cursor.active(at: 13, in: rows).map(\.text), ["二"])
        let sjis = dir.appendingPathComponent("Legacy.srt")
        try XCTUnwrap("1\n00:00:02,000 --> 00:00:06,000\nこんにちは".data(using: .shiftJIS)).write(to: sjis)
        XCTAssertEqual(try SubtitleParser.parse(url: sjis, encoding: .shiftJIS).first?.text, "こんにちは")
    }

    func testTwoSubtitleClocksAndSwap() async throws {
        let dir = try directory()
        let file = try silence(dir, "01", seconds: 20)
        let ja = dir.appendingPathComponent("01.ja.srt")
        let zh = dir.appendingPathComponent("01.zh.srt")
        try "1\n00:00:10,000 --> 00:00:16,000\nJ".write(to: ja, atomically: true, encoding: .utf8)
        try "1\n00:00:10,000 --> 00:00:13,000\n甲\n\n2\n00:00:13,000 --> 00:00:16,000\n乙".write(to: zh, atomically: true, encoding: .utf8)
        let p = libraryPlayer
        p.openMedia(url: file)
        try await ready(p)
        library.importSubtitle(from: ja, player: p)
        p.setSecondary(zh)
        let item = p.player.currentItem
        for (time, text) in [(12.9, "甲"), (13.0, "乙"), (16.0, nil), (11.0, "甲")] {
            p.seek(to: time)
            XCTAssertEqual(p.activeSecondary.first?.text, text)
            XCTAssertEqual(p.state.activeSubtitle?.text, text == nil ? nil : "J")
            XCTAssertEqual(p.state.pictureInPictureSubtitle, text.map { "J\n" + $0 })
        }
        p.nudgeSubtitle(0.5)
        XCTAssertEqual(p.secondaryRows.first?.start, 10)
        p.adjustSecondary(-0.2)
        p.swapCaptions()
        XCTAssertEqual(p.state.subtitleOffset, -0.2)
        XCTAssertEqual(p.captionOptions.secondOffset, 0.5)
        XCTAssertEqual(p.activeSecondary.first?.text, "J")
        XCTAssertEqual(p.state.currentTime, 11, accuracy: 0.01)
        XCTAssertTrue(p.player.currentItem === item)
        XCTAssertFalse(p.state.isPlaying)
        p.setSecondary(ja.deletingLastPathComponent().appendingPathComponent("Missing.srt"))
        XCTAssertEqual(p.captionOptions.second, ja.path)
        p.toggleCaptionVisibility(zh)
        XCTAssertTrue(p.activePrimary.isEmpty)
        XCTAssertEqual(p.state.pictureInPictureSubtitle, "J")
        XCTAssertNil(p.state.activeSubtitle)
        p.setSecondary(nil)
        XCTAssertNil(p.hiddenCaption)
        XCTAssertEqual(p.activePrimary.first?.text, "甲")
    }

    func testVideoCaptionsStayIndependentOfAudioLanguagePreferences() async throws {
        let dir = try directory()
        let video = dir.appendingPathComponent("Night.mp4")
        try Data().write(to: video)
        let audio = try silence(dir, "Night")
        let zh = try script(dir, "Night.zh.srt")
        let ja = try script(dir, "Night.ja.srt")
        await library.reloadIndex()
        let catalog = library.captionCatalog
        let work = try XCTUnwrap(catalog.workIDs[audio])
        XCTAssertEqual(catalog.workIDs[video], work)
        var prefs = CaptionPreferences()
        prefs.works[work] = [CaptionChoice(language: .japanese)]
        XCTAssertEqual(prefs.selection(media: video, catalog: catalog, global: .chinese), [zh])
        prefs.bindings[video.path] = [zh.path, ja.path]
        XCTAssertEqual(prefs.selection(media: video, catalog: catalog, global: .chinese), [zh, ja])
        prefs.bindings[video.path] = []
        XCTAssertTrue(prefs.selection(media: video, catalog: catalog, global: .chinese).isEmpty)
        prefs.followWork(video)
        XCTAssertEqual(prefs.selection(media: video, catalog: catalog, global: .chinese), [zh])
        XCTAssertEqual(prefs.selection(media: audio, catalog: catalog, global: .chinese), [ja])
    }
}

extension RegressionTests {
    func testWorkCaptionPreferenceFollowsFiveTracksAndReopens() async throws {
        let dir = try directory().appendingPathComponent("RJ990009")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tracks = try (1...5).map { try silence(dir,"0\($0)") }
        for i in [1,3,5] { _ = try script(dir, "0\(i).zh-Hans.srt", "中\(i)") }
        for i in [1,2,3,5] { _ = try script(dir, "0\(i).ja.srt", "日\(i)") }
        _ = try script(dir, "02.en.srt", "EN")
        await library.reloadIndex()
        let p = libraryPlayer
        p.openMedia(url: tracks[0])
        await library.waitForCaptions()
        XCTAssertEqual(p.state.subtitleURL?.lastPathComponent,"01.zh-Hans.srt")
        p.setSecondary(dir.appendingPathComponent("01.ja.srt"))
        library.applyCaptionsToWork()
        for i in [2,3,4,5,1] {
            p.openMedia(url: tracks[i-1])
            await library.waitForCaptions()
            XCTAssertEqual(p.primaryRows.first?.text, i == 4 ? nil : i == 2 ? "日2" : "中\(i)")
            XCTAssertEqual(p.secondaryRows.first?.text, [2,4].contains(i) ? nil : "日\(i)")
        }
        p.openMedia(url: tracks[2])
        await library.waitForCaptions()
        library.disableTrackCaptions()
        let next = makePlayer()
        let reopened = LibraryViewModel(root: sandbox, support: sandbox, progress: progress, playlists: playlists, player: next)
        await reopened.reloadIndex()
        next.openMedia(url: tracks[2])
        await reopened.waitForCaptions()
        XCTAssertNil(next.state.subtitleURL)
        reopened.followWorkCaptions()
        await reopened.waitForCaptions()
        XCTAssertEqual(next.secondaryRows.first?.text, "日3")
        next.openMedia(url: tracks[0])
        next.openMedia(url: tracks[1])
        next.openMedia(url: tracks[4])
        reopened.importSubtitle(from: dir.appendingPathComponent("05.ja.srt"), player: next)
        await reopened.waitForCaptions()
        XCTAssertEqual(next.primaryRows.first?.text,"日5")
    }

    func testAmbiguousTranslationsAndManualCorrection() async throws {
        let dir = try directory()
        let file = try silence(dir, "01")
        let a = try script(dir, "01.组甲.chs.srt")
        let b = try script(dir, "01.组乙.chs.srt")
        let jp = try script(dir, "01.ja.srt")
        await library.reloadIndex()
        let catalog = library.captionCatalog
        XCTAssertEqual(catalog.reverse[a], [file])
        XCTAssertEqual(catalog.reverse[b], [file])
        var prefs = CaptionPreferences()
        let work = try XCTUnwrap(catalog.workIDs[file])
        prefs.works[work] = [CaptionChoice(language: .simplified), CaptionChoice(language: .japanese)]
        XCTAssertEqual(prefs.selection(media: file, catalog: catalog, global: .chinese), [jp])
        prefs.works[work]?[0].translator = "组乙"
        XCTAssertEqual(prefs.selection(media: file, catalog: catalog, global: .chinese), [b,jp])
        prefs.languages[b.path] = .traditional
        XCTAssertEqual(prefs.selection(media: file, catalog: catalog, global: .chinese), [jp])
    }
}

extension RegressionTests {
    func testSecondaryHitUsesAlignedTimeAndReturnsAcrossFiles() async throws {
        let dir = try directory()
        let file = try silence(dir,"01",seconds: 30)
        let other = try silence(dir,"02",seconds: 30)
        let ja = try script(dir,"01.ja.srt")
        let zh = dir.appendingPathComponent("01.zh.srt")
        try "1\n00:00:10,000 --> 00:00:14,000\n好梦".write(to: zh, atomically: true, encoding: .utf8)
        _ = try script(dir,"02.ja.srt","翌日")
        await library.reloadIndex()
        let p = libraryPlayer
        let queue = PlaybackQueue(items: [file, other], currentURL: file)
        p.openMedia(url: file, queue: queue)
        try await ready(p)
        library.importSubtitle(from: ja, player: p)
        p.nudgeSubtitle(0.5)
        p.setSecondary(zh)
        p.adjustSecondary(0.3)
        p.seek(to: 22)
        let item = p.player.currentItem
        let hits = await library.transcripts.query("好梦", files: library.snapshot.items)
        let hit = try XCTUnwrap(hits.first)
        p.listenToHit(hit, media: file, queue: queue)
        XCTAssertEqual(p.state.currentTime, 9.4, accuracy: 0.01)
        XCTAssertEqual(p.secondaryRows.first?.start, 9.7)
        XCTAssertTrue(p.player.currentItem === item)
        XCTAssertEqual(p.state.subtitleURL, ja)
        let more = await library.transcripts.query("翌日", files: library.snapshot.items)
        p.listenToHit(try XCTUnwrap(more.first), media: other, queue: queue)
        try await ready(p)
        p.goBackToListening()
        try await ready(p)
        try await waitUntil { p.player.currentTime().seconds > 21.9 }
        XCTAssertFalse(p.state.isPlaying)
        XCTAssertEqual(p.state.subtitleURL, ja)
        XCTAssertEqual(p.secondaryURL, zh)
        XCTAssertEqual(p.captionOptions.secondOffset, 0.3)
        XCTAssertEqual(p.state.playbackQueue.items, queue.items)
    }

    func testBilingualLookupAcrossFortyWorks() async throws {
        let base = try directory()
        for index in 0..<40 {
            let dir = base.appendingPathComponent("RJ\(990000+index)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            _ = try silence(dir,"01",seconds: 2)
            for ja in [false,true] {
                let url = dir.appendingPathComponent(ja ? "01.ja.lrc" : "01.zh.lrc")
                let lines = (0..<100).map { line in
                    String(format:"[%02d:%02d.00]",line/60,line%60) + (ja ? "日本" : "中文") +
                    " \(index) / \(line)" + (line == 50 ? (ja ? " 対象" : " 限定") : "")
                }
                try lines.joined(separator:"\n").write(to: url, atomically: true, encoding: .utf8)
            }
        }
        await library.reloadIndex()
        let ix = library.transcripts, catalog = library.captionCatalog
        let current = base.appendingPathComponent("RJ990039/01.wav")
        let ordered = catalog.transcriptFiles(in: library.snapshot.items, current: current, selected: [], global: true)
        let firstPage = await ix.query("中文", files: ordered)
        XCTAssertEqual(firstPage.count, 100)
        XCTAssertTrue(firstPage.allSatisfy { catalog.reverse[$0.file] == [current] })
        let secondPage = await ix.query("中文", files: ordered, limit: 200)
        XCTAssertEqual(secondPage.count, 200)
        XCTAssertTrue(secondPage.dropFirst(100).allSatisfy { catalog.reverse[$0.file] != [current] })
        let scoped = catalog.transcriptFiles(in: library.snapshot.items, current: current, selected: [], global: false)
        XCTAssertEqual(scoped.count, 2)
        for (query, language) in [("限定",CaptionLanguage.chinese),("対象",.japanese)] {
            let hits = await ix.query(query, files: library.snapshot.items, language: language, catalog: catalog)
            XCTAssertEqual(hits.count, 40)
            for hit in hits {
                let media = try XCTUnwrap(catalog.reverse[hit.file]?.first)
                let peers = await ix.partners(hit, media: media, catalog: catalog, prefs: CaptionPreferences())
                XCTAssertEqual(peers.count,1)
                XCTAssertEqual(peers.first?.text.split(separator: " ").dropFirst().prefix(3),
                               hit.cue.text.split(separator: " ").dropFirst().prefix(3))
            }
        }
    }
}

extension RegressionTests {
    func testCaptionMigrationLegacyRootReopenAndClear() async throws {
        let root = try directory()
        let support = try directory()
        let old = root.appendingPathComponent("OldDocs")
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        let file = try silence(old, "01", seconds: 30)
        let manual = try script(old, "Custom.ja.srt")
        let second = old.appendingPathComponent("Other.zh.lrc")
        try "[offset:+500]\n[00:10]好梦".write(to: second, atomically: true, encoding: .utf8)
        let notesFile = support.appendingPathComponent("voice-library-v1.plist")
        let bindingFile = support.appendingPathComponent("subtitle-matches.plist")
        var notes = ListeningNotes()
        notes.root = old.path
        notes.captions = [file.path: [manual.path: CaptionPreference(offset: 0.5, second: second.path, secondOffset: -0.2)]]
        let encoder = PropertyListEncoder()
        let before = try encoder.encode(notes)
        try before.write(to: notesFile)
        let binding = try encoder.encode([file.path:manual.path])
        try binding.write(to: bindingFile)
        let new = root.appendingPathComponent("NewDocs")
        try FileManager.default.moveItem(at: old, to: new)
        let moved = new.appendingPathComponent("01.wav")
        let p = makePlayer()
        let lib = LibraryViewModel(root: new, support: support, progress: progress, playlists: playlists, player: p)
        p.openMedia(url: moved)
        await lib.waitForCaptions()
        XCTAssertEqual(p.state.subtitleURL?.path,new.appendingPathComponent("Custom.ja.srt").path)
        XCTAssertEqual(p.state.subtitleOffset,0.5)
        XCTAssertEqual(p.captionOptions.secondOffset,0.3,accuracy: 0.0001)
        XCTAssertEqual(p.secondaryRows.first?.start,9.7)
        let active = try XCTUnwrap(p.secondaryURL)
        lib.useFileLead(active,enabled: true)
        XCTAssertEqual(p.secondaryRows.first?.start,9.2)
        let reopened = CaptionStore(directory: support, root: new)
        XCTAssertFalse(reopened.value.ignoresLead(moved,active))
        XCTAssertEqual(reopened.value.bindings[moved.path]?.count,2)
        XCTAssertEqual(try Data(contentsOf: notesFile),before)
        XCTAssertEqual(try Data(contentsOf: bindingFile),binding)
        lib.resetCaptionPreferences()
        XCTAssertTrue(CaptionStore(directory: support, root: new).value.bindings.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: active.path))
    }

    func testCaptionPrivacyAndCorruptStore() async throws {
        let dir = try directory()
        let file = try silence(dir, "01")
        let first = try script(dir,"01.ja.srt")
        let other = try script(dir,"01.zh.srt")
        let p = libraryPlayer
        await library.reloadIndex()
        p.openMedia(url: file)
        library.importSubtitle(from: first, player: p)
        p.setSecondary(other)
        let stored = sandbox.appendingPathComponent("subtitle-tracks-v2.plist")
        let data = try Data(contentsOf: stored)
        settings.primarySize = 1.2
        settings.noHistory = true
        settings.primarySize = 1.6
        p.swapCaptions()
        p.nudgeSubtitle(0.5)
        library.correctLanguage(.traditional,file: other)
        library.applyCaptionsToWork()
        library.disableTrackCaptions()
        XCTAssertEqual(try Data(contentsOf: stored), data)
        settings.noHistory = false
        await library.waitForCaptions()
        XCTAssertEqual(p.state.subtitleURL, first)
        XCTAssertEqual(p.secondaryURL, other)
        XCTAssertEqual(p.state.subtitleOffset,0)
        XCTAssertNil(library.captionPreferences.languages[other.path])
        XCTAssertEqual(settings.primarySize,1.2)
        let broken = Data("broken".utf8)
        try broken.write(to: stored)
        let corrupt = CaptionStore(directory: sandbox, root: sandbox)
        XCTAssertNotNil(corrupt.failure)
        XCTAssertThrowsError(try corrupt.save(CaptionPreferences()))
        XCTAssertEqual(try Data(contentsOf: stored),broken)
    }

    func testNestedReleasesKeepArtworkAndSubtitlesLocal() async throws {
        let collection = sandbox.appendingPathComponent("RJ990090 Collection", isDirectory: true)
        let first = collection.appendingPathComponent("RJ990091 Night", isDirectory: true)
        let second = collection.appendingPathComponent("RJ990092 Rain", isDirectory: true)
        let copy = sandbox.appendingPathComponent("Copy/RJ990091 Night", isDirectory: true)
        for folder in [first, second, copy] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let a = try silence(first, "01 Night")
        let b = try silence(second, "01 Night")
        let duplicate = try silence(copy, "01 Night")
        let firstSubtitle = try script(first, "01 Night.zh.srt")
        let secondSubtitle = try script(second, "01 Night.zh.srt")
        let cover = first.appendingPathComponent("cover.jpg")
        let illustration = second.appendingPathComponent("bonus illustration.jpg")
        for photo in [cover, illustration, collection.appendingPathComponent("cover.jpg")] {
            try Data().write(to: photo)
        }
        library.editNotes { $0.metadata["RJ990090"] = WorkInfo(title: "Ambiguous old title") }
        await library.reloadIndex()
        let firstWork = try XCTUnwrap(library.workTrack(for: a)?.0)
        let secondWork = try XCTUnwrap(library.workTrack(for: b)?.0)
        let copiedWork = try XCTUnwrap(library.workTrack(for: duplicate)?.0)
        XCTAssertEqual(Set([firstWork.id, secondWork.id, copiedWork.id]).count, 3)
        XCTAssertEqual(firstWork.cover, cover)
        XCTAssertEqual(secondWork.images, [illustration])
        XCTAssertNil(secondWork.cover)
        XCTAssertNil(copiedWork.cover)
        XCTAssertEqual(library.notes.metadata["RJ990090"]?.title, "Ambiguous old title")
        XCTAssertEqual(library.captionCatalog.reverse[firstSubtitle], [a])
        XCTAssertEqual(library.captionCatalog.reverse[secondSubtitle], [b])
        XCTAssertTrue(library.captionCatalog.conflicts(duplicate, firstSubtitle))
    }

    func testSRTWhitespaceAndVTTNotesPreserveDialogue() throws {
        let dir = try directory()
        let srt = dir.appendingPathComponent("lines.srt")
        try "1\r\n00:00:01,000 --> 00:00:02,000\r\nFirst line\r\nSecond line\r\n \t\r\n2\r\n00:00:03,000 --> 00:00:04,000\r\nNext\r\n3\r\n00:00:05,000 --> 00:00:06,000\r\nLast".write(to: srt, atomically: true, encoding: .utf8)
        let rows = try SubtitleParser.parse(url: srt)
        XCTAssertEqual(rows.map(\.text), ["First line\nSecond line", "Next", "Last"])
        XCTAssertEqual(rows.map(\.start), [1, 3, 5])

        let vtt = dir.appendingPathComponent("lines.vtt")
        try "WEBVTT\n\nNOTE example\n00:01.000 --> 00:02.000\nNot dialogue\n\n00:03.000 --> 00:04.000\nThis is WEBVTT".write(to: vtt, atomically: true, encoding: .utf8)
        XCTAssertEqual(try SubtitleParser.parse(url: vtt).map(\.text), ["This is WEBVTT"])
    }

    func testForeignSecondaryKeepsLocalOffsetAndScopesItsOwnOffset() async throws {
        let own = try directory().appendingPathComponent("RJ990096", isDirectory: true)
        let other = try directory().appendingPathComponent("RJ990097", isDirectory: true)
        let primary = try script(own, "01.ja.srt", "Original")
        let translation = other.appendingPathComponent("01.zh.lrc")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try "[offset:+500]\n[00:03]Translation".write(to: translation, atomically: true, encoding: .utf8)
        let media = try silence(own, "01")
        await library.reloadIndex()
        let p = libraryPlayer
        p.openMedia(url: media)
        await library.waitForCaptions()
        library.chooseCaption(translation, secondary: true)
        await library.waitForCaptions()
        p.nudgeSubtitle(0.6)
        p.adjustSecondary(0.4)
        library.useFileLead(translation, enabled: false)
        let raw = try XCTUnwrap(p.secondaryCues.first)
        let hit = TranscriptHit(file: translation, cue: raw, context: "")
        let display = try XCTUnwrap(p.secondaryRows.first)
        let lookup = p.lookupPreferences(for: media)
        XCTAssertEqual(display.start, 2.6, accuracy: 0.001)
        XCTAssertEqual(lookup.mediaCue(hit, media: media, primary: primary)?.start, display.start)
        let saved = CaptionStore(directory: sandbox, root: sandbox).value
        XCTAssertEqual(saved.offset(media, primary), 0.6, accuracy: 0.001)
        XCTAssertEqual(saved.offset(media, translation), 0)
        XCTAssertFalse(saved.ignoresLead(media, translation))
        XCTAssertNil(saved.bindings[media.path])
    }

    func testFollowWorkPreservesLegacyOffsetsAndReplacedFileStartsFresh() throws {
        let dir = try directory()
        let media = try silence(dir, "01")
        let a = try script(dir, "01.ja.srt")
        let b = try script(dir, "01.zh.srt")
        var prefs = CaptionPreferences()
        prefs.bindings[media.path] = [a.path, b.path]
        prefs.legacyPairs[media.path] = [a.path: CaptionPreference(offset: 0.5, second: b.path, secondOffset: -0.2)]
        XCTAssertEqual(prefs.legacySecondary(for: media, primary: a), b)
        prefs.followWork(media)
        XCTAssertNil(prefs.bindings[media.path])
        XCTAssertNil(prefs.legacySecondary(for: media, primary: a))
        XCTAssertEqual(prefs.offset(media, a), 0.5, accuracy: 0.001)
        XCTAssertEqual(prefs.offset(media, b, primary: a), 0.3, accuracy: 0.001)
        prefs.setOffset(0.7, media: media, file: b)
        prefs.ignoreLead[media.path] = [b.path]
        XCTAssertTrue(prefs.ignoresLead(media, b))
        _ = try script(dir, "01.zh.srt", "An updated version of this subtitle")
        XCTAssertEqual(prefs.offset(media, b, primary: a), 0)
        XCTAssertFalse(prefs.ignoresLead(media, b))
        prefs.setOffset(0.2, media: media, file: b)
        XCTAssertFalse(prefs.ignoresLead(media, b))
    }

    func testCaptionCatalogConflictsAndReindex() async throws {
        let dir = try directory().appendingPathComponent("RJ990001")
        let normal = dir.appendingPathComponent("SEあり")
        let quiet = dir.appendingPathComponent("SEなし")
        for folder in [normal,quiet] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let file = try silence(normal,"01")
        let other = try silence(quiet,"01")
        let ambiguous = try script(dir,"字幕/01.srt")
        let local = try script(normal,"01.ja.srt")
        await library.reloadIndex()
        XCTAssertTrue((library.captionCatalog.reverse[ambiguous] ?? []).isEmpty)
        XCTAssertEqual(library.captionCatalog.reverse[local],[file])
        XCTAssertTrue(library.captionCatalog.forward[other]?.isEmpty == true)
        let p = libraryPlayer
        p.openMedia(url: file)
        await library.waitForCaptions()
        XCTAssertEqual(p.primaryRows.first?.text,"Line")
        _ = try script(normal,"01.ja.srt","Changed")
        await library.reloadIndex()
        await library.waitForCaptions()
        XCTAssertEqual(p.primaryRows.first?.text,"Changed")
        XCTAssertEqual(p.state.sourceURL,file)
    }
}

extension RegressionTests {
    func testMixedVTTAndConflictingTags() async throws {
        let work = try directory()
        let audio = try silence(work,"01")
        let vtt = work.appendingPathComponent("01.vtt")
        try "WEBVTT\n\n00:01.000 --> 00:03.000\n<lang ja>夜</lang>\n<lang zh>晚上</lang>".write(to: vtt, atomically: true, encoding: .utf8)
        let conflict = try script(work, "字幕/日本語/01.zh.srt")
        await library.reloadIndex()
        XCTAssertEqual(library.captionSource(vtt).language,.mixed)
        XCTAssertTrue(library.captionSource(conflict).conflict)
        let p = libraryPlayer
        p.openMedia(url: audio)
        await library.waitForCaptions()
        XCTAssertEqual(p.state.subtitleURL, vtt)
        library.correctLanguage(.chinese, file: conflict)
        p.openMedia(url: audio)
        await library.waitForCaptions()
        XCTAssertEqual(p.state.subtitleURL, conflict)
    }

    func testCaptionRetimingVisibilityAndLoop() async throws {
        let dir = try directory()
        let audio = try silence(dir,"01", seconds: 20)
        let ja = try script(dir,"01.ja.srt","Night")
        let zh = try script(dir,"01.zh.srt","晚安")
        let p = libraryPlayer
        defer { p.pause(); p.stopSleep() }
        await library.reloadIndex()
        p.openMedia(url: audio)
        try await ready(p)
        library.importSubtitle(from: ja, player: p)
        p.setSecondary(zh)
        p.nudgeSubtitle(0.4)
        p.adjustSecondary(-0.4)
        p.setSleepTimer(duration: 1800)
        p.listen(try XCTUnwrap(p.secondaryRows.first),repeating:true)
        try await waitUntil { p.player.rate > 0 }
        let item = p.player.currentItem
        let rate = p.player.rate
        let loop = try XCTUnwrap(p.clipRange)
        XCTAssertEqual(loop.start,1.1,accuracy:0.01)
        XCTAssertEqual(loop.end,9.4,accuracy:0.01)
        p.toggleCaptionVisibility(zh)
        p.swapCaptions()
        XCTAssertEqual(p.hiddenCaption,zh)
        XCTAssertTrue(p.primaryRows.isEmpty)
        XCTAssertEqual(p.secondaryRows.first?.text,"Night")
        p.toggleCaptionVisibility(zh)
        XCTAssertEqual(p.primaryRows.first?.text,"晚安")
        XCTAssertEqual(p.clipRange?.start,loop.start)
        XCTAssertTrue(p.player.currentItem === item)
        XCTAssertTrue(p.state.isSleepTimerRunning)
        XCTAssertEqual(p.player.rate,rate)
    }

    func testPartnerOffsetOneToManyAndTouchingIntervals() async throws {
        let dir = try directory()
        let audio = try silence(dir,"01",seconds: 20)
        let a = dir.appendingPathComponent("01.ja.srt")
        let b = dir.appendingPathComponent("01.zh.srt")
        try "1\n00:00:10,000 --> 00:00:16,000\n原文".write(to:a,atomically:true,encoding:.utf8)
        try "1\n00:00:10,500 --> 00:00:13,500\n甲\n\n2\n00:00:13,500 --> 00:00:16,500\n乙\n\n3\n00:00:16,500 --> 00:00:19,500\n丙".write(to:b,atomically:true,encoding:.utf8)
        await library.reloadIndex()
        var prefs = CaptionPreferences()
        prefs.offsets[audio.path] = [b.path:0.5]
        let catalog = library.captionCatalog
        let search = library.transcripts
        let hits = await search.query("原文", files: library.snapshot.items)
        let matches = await search.partners(try XCTUnwrap(hits.first),media:audio,catalog:catalog,prefs:prefs)
        XCTAssertEqual(matches.map(\.text),["甲","乙"])
        let reverse = await search.query("丙", files:library.snapshot.items)
        let none = await search.partners(try XCTUnwrap(reverse.first),media:audio,catalog:catalog,prefs:prefs)
        XCTAssertTrue(none.isEmpty)
    }
}

extension RegressionTests {
    func testManualSearchBindingAndRelink() async throws {
        let dir = try directory()
        let audio = try silence(dir,"01")
        let manual = try script(dir,"Unrelated.ja.srt","手動")
        let other = try script(dir,"Translation.zh.srt","手工")
        await library.reloadIndex()
        let p = libraryPlayer
        p.openMedia(url: audio)
        library.importSubtitle(from: manual, player: p)
        p.setSecondary(other)
        let prefs = library.captionPreferences
        let lookup = library.captionCatalog.includingBindings(prefs)
        XCTAssertEqual(lookup.reverse[manual],[audio])
        XCTAssertNil(library.captionCatalog.reverse[manual])
        let results = await library.transcripts.query("手工",files: library.snapshot.items)
        let peers = await library.transcripts.partners(try XCTUnwrap(results.first),media:audio,catalog:lookup,prefs:prefs)
        XCTAssertEqual(peers.first?.text,"手動")
        var moved = prefs
        let dest = dir.appendingPathComponent("New.zh.srt")
        moved.apply(LibraryChange(other,movingTo:dest))
        XCTAssertEqual(moved.bindings[audio.path],[manual.path,dest.path])
        moved.apply(LibraryChange(dest))
        XCTAssertEqual(moved.disconnected[audio.path],[dest.path])
        XCTAssertEqual(moved.bindings[audio.path],[manual.path])
    }

    func testCaptionLegacyCollisionAndReadOnlyFallback() throws {
        let dir = try directory()
        let support = try directory()
        let audio = try silence(dir,"01")
        let one = try script(dir,"First.ja.srt")
        let two = try script(dir,"Second.ja.srt")
        let shared = try script(dir,"Common.zh.srt")
        var notes = ListeningNotes()
        notes.root = dir.path
        notes.captions = [audio.path: [
            one.path: CaptionPreference(offset: 0.5, second: shared.path, secondOffset: -0.2),
            two.path: CaptionPreference(offset: -0.4, second: shared.path, secondOffset: 0.1)
        ]]
        let encoder = PropertyListEncoder()
        try encoder.encode(notes).write(to:support.appendingPathComponent("voice-library-v1.plist"))
        try encoder.encode([audio.path:one.path]).write(to:support.appendingPathComponent("subtitle-matches.plist"))
        let store = CaptionStore(directory:support,root:dir)
        XCTAssertEqual(store.value.offset(audio,shared,primary:one),0.3,accuracy:0.001)
        XCTAssertEqual(store.value.offset(audio,shared,primary:two),-0.3,accuracy:0.001)
        let file = support.appendingPathComponent("subtitle-tracks-v2.plist")
        let invalid = Data("partial".utf8)
        try invalid.write(to:file)
        let fallback = CaptionStore(directory:support,root:dir)
        XCTAssertNotNil(fallback.failure)
        XCTAssertEqual(fallback.value.bindings[audio.path],[one.path,shared.path])
        XCTAssertThrowsError(try fallback.save(store.value))
        XCTAssertEqual(try Data(contentsOf:file),invalid)
    }
}

extension RegressionTests {
    func testPortableRecordsAndPendingMoveAfterContainerChange() throws {
        let support = try directory()
        let old = try directory().appendingPathComponent("Documents", isDirectory: true)
        let new = try directory().appendingPathComponent("Documents", isDirectory: true)
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        let track = try silence(old, "01 夜雨")
        let moved = old.appendingPathComponent("02 夜雨.wav")
        let store = PlaybackProgressStore(directory: support, root: old)
        store.save(position: 6, duration: 12, for: track)
        try store.persistNow()
        let lists = PlaylistStore(directory: support, root: old)
        let list = try XCTUnwrap(lists.createPlaylist(name: "Night", note: ""))
        XCTAssertTrue(lists.addMedia(to: list.id, urls: [track]))
        let journal = support.appendingPathComponent("pending-library-change.plist")
        try LibraryPaths(root: old).journalData(LibraryChange(track, movingTo: moved)).write(to: journal)
        for file in [journal, support.appendingPathComponent("playlists.json"), support.appendingPathComponent("playback-progress.plist")] {
            XCTAssertNil(try Data(contentsOf: file).range(of: Data(old.path.utf8)))
        }
        try FileManager.default.moveItem(at: track, to: moved)
        try FileManager.default.moveItem(at: old, to: new)
        let progress = PlaybackProgressStore(directory: support, root: new)
        let playlists = PlaylistStore(directory: support, root: new)
        let player = PlayerViewModel(settings: settings, progressStore: progress)
        let lib = LibraryViewModel(root: new, support: support, progress: progress, playlists: playlists, player: player)
        XCTAssertFalse(lib.hasPendingChange)
        let expected = new.appendingPathComponent(moved.lastPathComponent)
        XCTAssertEqual(playlists.playbackQueue(for: list.id)?.items, [expected])
        XCTAssertEqual(PlaybackProgressStore(directory: support, root: new).record(for: expected)?.position, 6)
        XCTAssertEqual(PlaylistStore(directory: support, root: new).playlist(id: list.id)?.itemPaths, [expected.path])
    }

    func testLegacyProgressAndPlaylistsMigrateOnceWithoutGuessing() throws {
        let support = try directory(), root = try directory()
        let audio = try silence(root, "夜雨")
        let oldRoot = "/var/mobile/Containers/Data/Application/\(UUID().uuidString)/Documents"
        let old = oldRoot + "/夜雨.wav"
        let external = "/external/Documents/夜雨.wav"
        let collision = root.appendingPathComponent("collision.wav").path
        let previous = oldRoot + "/collision.wav"
        let list = Playlist(name: "Saved", note: "", itemPaths: [old, external])
        let oldLists = try JSONEncoder().encode([list])
        try oldLists.write(to: support.appendingPathComponent("playlists.json"))
        let first = PlaybackProgressRecord(position: 3, duration: 12, updatedAt: Date(), completed: false)
        let second = PlaybackProgressRecord(position: 7, duration: 12, updatedAt: Date(), completed: false)
        let oldProgress = try PropertyListEncoder().encode([old: first, collision: second, previous: first, external: second])
        try oldProgress.write(to: support.appendingPathComponent("playback-progress.plist"))
        for _ in 0..<2 {
            let store = PlaybackProgressStore(directory: support, root: root)
            let playlists = PlaylistStore(directory: support, root: root)
            XCTAssertEqual(store.record(for: audio)?.position, 3)
            XCTAssertEqual(store.records[collision]?.position, 7)
            XCTAssertEqual(store.records[previous]?.position, 3)
            XCTAssertEqual(store.records[external]?.position, 7)
            XCTAssertEqual(playlists.playlist(id: list.id)?.itemPaths, [audio.path, external])
            XCTAssertEqual(playlists.playbackQueue(for: list.id)?.items, [audio])
        }
        let backups = try FileManager.default.contentsOfDirectory(at: support, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension.hasPrefix("legacy-") }
        XCTAssertEqual(try Set(backups.map { try Data(contentsOf: $0) }), [oldLists, oldProgress])
        XCTAssertEqual(backups.count, 2)
        let journal = support.appendingPathComponent("legacy-journal.plist")
        let change = LibraryChange(URL(fileURLWithPath: old), movingTo: URL(fileURLWithPath: previous))
        try PropertyListEncoder().encode(change).write(to: journal)
        let restored = try LibraryPaths(root: root).journalChange(journal)
        XCTAssertEqual(restored.source, audio.path)
        XCTAssertEqual(restored.destination, collision)
        XCTAssertThrowsError(try LibraryPaths(root: root).expanded("../outside.wav"))
    }

    func testDamagedProgressPreservesOriginalAndAllowsMoves() throws {
        let root = try directory(), support = try directory()
        let source = try directory(in: root), dest = try directory(in: root)
        let audio = try silence(source, "Rain")
        let file = support.appendingPathComponent("playback-progress.plist")
        let bad = Data("broken".utf8)
        try bad.write(to: file)
        let store = PlaybackProgressStore(directory: support, root: root)
        let p = PlayerViewModel(settings: settings, progressStore: store)
        XCTAssertNotNil(p.errorMessage)
        let copy = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: support, includingPropertiesForKeys: nil)
            .first { $0.pathExtension.hasPrefix("corrupt-") })
        XCTAssertEqual(try Data(contentsOf: copy), bad)
        let lib = LibraryViewModel(root: root, support: support, progress: store, playlists: playlists, player: p)
        store.save(position: 4, duration: 12, for: audio)
        lib.enterFolder(url: source)
        lib.beginSelection(with: try XCTUnwrap(lib.items.first))
        lib.cutSelection()
        lib.enterFolder(url: dest)
        lib.pasteClipboard()
        XCTAssertNil(lib.errorMessage)
        let moved = dest.appendingPathComponent(audio.lastPathComponent)
        XCTAssertTrue(FileManager.default.fileExists(atPath: moved.path))
        let recovered = PlaybackProgressStore(directory: support, root: root)
        XCTAssertNil(recovered.warning)
        XCTAssertEqual(recovered.record(for: moved)?.position, 4)
    }

    func testDeferredWriteFailureRetriesAndFutureVersionStaysReadOnly() async throws {
        let dir = try directory()
        let track = try silence(dir, "Rain")
        let file = dir.appendingPathComponent("playback-progress.plist")
        let store = PlaybackProgressStore(directory: dir, root: dir)
        let p = PlayerViewModel(settings: settings, progressStore: store)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        store.save(position: 4, duration: 12, for: track)
        try await waitUntil { p.errorMessage != nil }
        try FileManager.default.removeItem(at: file)
        try store.persistNow()
        XCTAssertNil(store.warning)
        XCTAssertEqual(PlaybackProgressStore(directory: dir, root: dir).record(for: track)?.position, 4)
        let future = try PropertyListEncoder().encode(["version": 100])
        try future.write(to: file)
        let unknown = PlaybackProgressStore(directory: dir, root: dir)
        XCTAssertNotNil(unknown.warning)
        XCTAssertThrowsError(try unknown.persistNow())
        XCTAssertEqual(try Data(contentsOf: file), future)
    }
}

extension RegressionTests {
    func testAsmrSubtitleDeliverySamples() async throws {
        for ext in ["vtt", "srt"] {
            let dir = try directory()
            let media = dir.appendingPathComponent("01 Quiet 夜.mp4")
            try Data().write(to: media)
            let subtitles = dir.appendingPathComponent("subtitles", isDirectory: true)
            try FileManager.default.createDirectory(at: subtitles, withIntermediateDirectories: true)
            let sample = try XCTUnwrap(Bundle(for: RegressionTests.self).url(
                forResource: "01 Quiet 夜.zh", withExtension: ext, subdirectory: "Fixtures/player"))
            let file = subtitles.appendingPathComponent(sample.lastPathComponent)
            try FileManager.default.copyItem(at: sample, to: file)
            let cues = try SubtitleParser.parse(url: file)
            XCTAssertEqual(cues.map(\.text), ["晚上好。", "晚安。"])
            XCTAssertEqual(cues.map(\.start), [0.125, 3723.456])
            XCTAssertEqual(cues.map(\.end), [1.25, 3724.789])
            await library.reloadIndex()
            let catalog = library.captionCatalog
            XCTAssertEqual(catalog.sources[file]?.language, .chinese)
            XCTAssertEqual(CaptionPreferences().selection(media: media, catalog: catalog, global: .chinese), [file])
        }
    }

    func testMalformedTimestampsAreSkippedWithoutMovingText() throws {
        let dir = try directory()
        let file = dir.appendingPathComponent("invalid.vtt")
        let invalid = ["X:00:01.00", "00:xx:01.00", "00:60:01", "01:60", "00:-1", "00:00.4x",
                       "00:00.", "00::02", "00:01.2.3", "00:00:00:01", "00:00:01x", "00:01 xyz"]
        let blocks = invalid.map { "\($0) --> 12:00:00.000\nbad" }.joined(separator: "\n\n")
        let source = "WEBVTT\n\n00:00.120 --> 00:02.000 align:start\nok\n" + blocks
        try source.write(to: file, atomically: true, encoding: .utf8)
        let cues = try SubtitleParser.parse(url: file)
        XCTAssertEqual(cues.map(\.text), ["ok"])
        XCTAssertEqual(cues.first?.start, 0.12)
        let lrc = dir.appendingPathComponent("invalid.lrc")
        try "[00:65]bad\n[125:09.4]ok".write(to: lrc, atomically: true, encoding: .utf8)
        XCTAssertEqual(try SubtitleParser.parse(url: lrc).map(\.text), ["ok"])
    }

    func testASSAndSSAUseEventFormatAndKeepCommas() throws {
        let dir = try directory()
        for ext in ["ass", "ssa"] {
            let file = dir.appendingPathComponent("events." + ext)
            let source = """
            [V4+ Styles]
            Format: Style, Text
            [Events]
            Dialogue: 0,0:00:01.10,0:00:02.00,Default,,0,0,0,,default, text
            Format: Marked, End, TEXT, Start, Name
            Dialogue: Marked=0,0:00:05.30,{\\i1}one, two\\Nthree,0:00:03.25,A
            Dialogue: 0,0:00:06.00,broken,xx:00:04.00,B
            Format: Name, Text
            Dialogue: X,skip
            [Fonts]
            Dialogue: 0,0:00:08.10,0:00:09.00,Default,,0,0,0,,ignored
            """
            try source.write(to: file, atomically: true, encoding: .utf8)
            let cues = try SubtitleParser.parse(url: file)
            XCTAssertEqual(cues.map(\.text), ["default, text", "one, two\nthree"])
            XCTAssertEqual(cues.map(\.start), [1.1, 3.25])
            XCTAssertEqual(cues.map(\.end), [2, 5.3])
        }
    }
}

extension RegressionTests {
    func testAudioPictureInPictureReusesPixelsOnlyForUnchangedContent() throws {
        let service = PictureInPictureService()
        var state = PlayerState()
        state.isPlaying = true
        state.pictureInPictureSubtitle = "Good night\n晚安"
        let first = try XCTUnwrap(service.makeSubtitleSampleBuffer(state: state, time: 2, force: true))
        XCTAssertNil(service.makeSubtitleSampleBuffer(state: state, time: 2.25, force: false))
        let repeatFrame = try XCTUnwrap(service.makeSubtitleSampleBuffer(state: state, time: 2.5, force: true))
        XCTAssertEqual(CMSampleBufferGetPresentationTimeStamp(repeatFrame).seconds, 2.5)
        let pixels = try XCTUnwrap(CMSampleBufferGetImageBuffer(first))
        XCTAssertTrue(CMSampleBufferGetImageBuffer(repeatFrame) === pixels)
        state.pictureInPictureSubtitle = "Good night"
        let single = try XCTUnwrap(service.makeSubtitleSampleBuffer(state: state, time: 3, force: false))
        XCTAssertFalse(CMSampleBufferGetImageBuffer(single) === pixels)
        state.isPlaying = false
        XCTAssertNotNil(service.makeSubtitleSampleBuffer(state: state, time: 4, force: false))
        state.pictureInPictureSubtitle = nil
        XCTAssertNotNil(service.makeSubtitleSampleBuffer(state: state, time: 5, force: false))
    }

    func testTextClassificationDetectsSameSizeReplacement() async throws {
        let dir = try directory()
        let url = dir.appendingPathComponent("text.txt")
        let time = Date(timeIntervalSince1970: 1_700_000_000)
        let lyrics = "[00:01]voice"
        try String(repeating: "a", count: lyrics.utf8.count).write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: time], ofItemAtPath: url.path)
        await library.reloadIndex()
        let before = library.snapshot
        let original = try XCTUnwrap(before.items.first { $0.url == url })
        XCTAssertEqual(original.kind, .document)
        await library.reloadIndex()
        let unchanged = try XCTUnwrap(library.snapshot.items.first { $0.url == url })
        XCTAssertEqual(before.cachedTextFile(unchanged), original)
        try lyrics.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: time], ofItemAtPath: url.path)
        XCTAssertTrue(LibrarySnapshot(items: [original], root: dir).hasChanges(start: 0, limit: 1))
        await library.reloadIndex()
        let updated = try XCTUnwrap(library.snapshot.items.first { $0.url == url })
        XCTAssertEqual(updated.fileSize, original.fileSize)
        XCTAssertEqual(updated.modifiedAt, original.modifiedAt)
        XCTAssertNil(before.cachedTextFile(updated))
        XCTAssertEqual(updated.kind, .subtitle)
        XCTAssertTrue(library.captionCatalog.sources.keys.contains(url))
    }

    func testVideoMetadataInvalidationDropsRunningAndQueuedWork() async throws {
        let dir = try directory()
        let urls = (0..<6).map { dir.appendingPathComponent("preview\($0).mp4") }
        let store = VideoMetadataStore.shared
        defer { urls.forEach { store.remove(for: $0) } }
        for url in urls {
            try Data().write(to: url)
            store.loadIfNeeded(for: url)
            store.loadIfNeeded(for: url)
        }
        store.remove(for: urls[0])
        store.remove(for: urls[2])
        try await waitUntil { [1, 3, 4, 5].allSatisfy { store.metadata(for: urls[$0]) != nil } }
        XCTAssertNil(store.metadata(for: urls[0]))
        XCTAssertNil(store.metadata(for: urls[2]))
        store.loadIfNeeded(for: urls[2])
        try await waitUntil { store.metadata(for: urls[2]) != nil }
    }
}

extension RegressionTests {
    func testDualFormatExportOnlyCollapsesIdenticalTranslations() async throws {
        let dir = try directory()
        let media = try silence(dir, "01 Quiet 夜")
        let vtt = dir.appendingPathComponent("01 Quiet 夜.zh.vtt")
        let srt = dir.appendingPathComponent("01 Quiet 夜.zh.srt")
        for file in [vtt, srt] {
            let sample = try XCTUnwrap(Bundle(for: RegressionTests.self).url(
                forResource: "01 Quiet 夜.zh", withExtension: file.pathExtension, subdirectory: "Fixtures/player"))
            try FileManager.default.copyItem(at: sample, to: file)
        }
        await library.reloadIndex()
        let p = libraryPlayer
        p.openMedia(url: media)
        await library.waitForCaptions()
        XCTAssertEqual(p.state.subtitleURL, vtt)
        XCTAssertNil(p.secondaryURL)
        let script = try String(contentsOf: srt, encoding: .utf8)
        for changed in [script.replacingOccurrences(of: "晚安。", with: "再见。"),
                        script.replacingOccurrences(of: "00,125", with: "00,250")] {
            try changed.write(to: srt, atomically: true, encoding: .utf8)
            await library.reloadIndex()
            p.openMedia(url: media)
            await library.waitForCaptions()
            XCTAssertNil(p.state.subtitleURL)
        }
        library.importSubtitle(from: srt, player: p)
        p.openMedia(url: media)
        await library.waitForCaptions()
        XCTAssertEqual(p.state.subtitleURL, srt)
    }
}
