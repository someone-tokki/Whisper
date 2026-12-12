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

    private func directory() throws -> URL {
        let base = sandbox
        let folder = base.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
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
        let source = try directory()
        let group = source.appendingPathComponent("Album", isDirectory: true)
        let dest = try directory()
        try FileManager.default.createDirectory(at: group, withIntermediateDirectories: false)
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
        let moved = dest.appendingPathComponent("Album/Quiet.wav")
        XCTAssertEqual(p.state.sourceURL?.path, moved.path)
        XCTAssertEqual(p.state.playbackQueue.items.map(\.path), [moved.path])
        XCTAssertEqual(playlists.playlist(id: list.id)?.itemPaths, [moved.path])
        XCTAssertNil(progress.record(for: a))
        try await ready(p)
        try await waitUntil { p.player.currentTime().seconds > 4.9 }
        XCTAssertFalse(p.state.isPlaying)
        try await waitUntil { p.state.subtitleURL?.lastPathComponent == "Manual.srt" }
        XCTAssertEqual(p.state.subtitleURL?.path, dest.appendingPathComponent("Album/Manual.srt").path)
        p.play()
        try await waitUntil { p.player.rate > 0 }
        library.delete(try XCTUnwrap(library.items.first))
        XCTAssertNil(p.state.sourceURL)
        XCTAssertNil(p.player.currentItem)
        XCTAssertNil(progress.record(for: moved))
        XCTAssertEqual(playlists.playlist(id: list.id)?.itemPaths, [])
        try await Task.sleep(for: .milliseconds(4200))
        XCTAssertNil(PlaybackProgressStore(directory: sandbox).record(for: moved))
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
        p.toggleSleepTimer(duration: 300)
        XCTAssertEqual(p.state.remainingSleepTime ?? 0, 1800, accuracy: 1)
        p.setSleepTimer(duration: 300)
        XCTAssertEqual(p.state.remainingSleepTime ?? 0, 300, accuracy: 1)
        p.setSleepTimer(duration: nil)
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
        let result = SpokenTimeline.combine(original, translation, offset: 0.5)
        XCTAssertEqual(result.map(\.text), ["A\n甲", "乙", "B"])
        XCTAssertEqual(result[1].start, 27.5, accuracy: 0.01)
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
        p.listenToHit(hit, media: file, queue: queue)
        try await waitUntil { p.player.currentTime().seconds >= 4.68 }
        XCTAssertEqual(p.state.subtitleURL, second)
        p.goBackToListening()
        try await waitUntil { p.player.currentTime().seconds >= 7.98 }
        XCTAssertFalse(p.state.isPlaying)
        XCTAssertEqual(p.state.subtitleURL, first)
        XCTAssertEqual(p.state.subtitleOffset, 0.5)
        XCTAssertEqual(p.captionOptions.secondOffset, 0.1)
        XCTAssertEqual(p.subtitles.first?.text, "おやすみ\n晚安")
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
        p.openMedia(url: a)
        try await ready(p)
        p.cyclePlaybackMode()
        p.stopAt(.work)
        p.play()
        try await waitUntil { p.sleepBoundary == nil && !p.state.isPlaying }
        XCTAssertEqual(p.state.sourceURL, b)
        XCTAssertNil(progress.record(for: c))
        let last = try XCTUnwrap(library.notes.sleep)
        XCTAssertEqual(last.map(\.kind), [.start, .stop])
        XCTAssertEqual(last.compactMap { library.notes.url($0.media) }, [a,b])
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
