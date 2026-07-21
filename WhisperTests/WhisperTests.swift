import AVFoundation
import CoreGraphics
import XCTest
@testable import Whisper

final class WhisperTests: XCTestCase {
    func testChromeTrackerCompactsAndExpandsFromPanDeltas() {
        var tracker = ChromeScrollTracker()

        XCTAssertEqual(tracker.update(delta: -5, isInteractionLocked: false, isCompact: false), .none)
        XCTAssertEqual(tracker.update(delta: -13, isInteractionLocked: false, isCompact: false), .compact)
        XCTAssertEqual(tracker.update(delta: 8, isInteractionLocked: false, isCompact: true), .none)
        XCTAssertEqual(tracker.update(delta: 17, isInteractionLocked: false, isCompact: true), .expand)
    }

    func testChromeTrackerIgnoresLockedInteractions() {
        var tracker = ChromeScrollTracker()

        XCTAssertEqual(tracker.update(delta: -30, isInteractionLocked: true, isCompact: false), .none)
    }

    func testChromePanDirectionGateAcceptsOnlyVerticalDominantMotion() {
        XCTAssertTrue(ChromePanDirectionGate.accepts(velocity: CGPoint(x: 20, y: -120)))
        XCTAssertFalse(ChromePanDirectionGate.accepts(velocity: CGPoint(x: 120, y: -20)))
        XCTAssertFalse(ChromePanDirectionGate.accepts(velocity: CGPoint(x: 10, y: 20)))
    }

    func testChromeScrollGeometryDistinguishesShortFoldersForPanFallback() {
        XCTAssertFalse(
            ChromeScrollGeometry.canScroll(
                contentHeight: 220,
                viewportHeight: 700,
                insetTop: 0,
                insetBottom: 178
            )
        )
        XCTAssertTrue(
            ChromeScrollGeometry.canScroll(
                contentHeight: 620,
                viewportHeight: 700,
                insetTop: 0,
                insetBottom: 178
            )
        )
    }

    func testBottomChromeInsetsFollowVisibleMode() {
        XCTAssertEqual(BottomChromeMetrics.contentInset(showsMiniPlayer: true, isCompact: false), 178)
        XCTAssertEqual(BottomChromeMetrics.contentInset(showsMiniPlayer: true, isCompact: true), 112)
        XCTAssertEqual(BottomChromeMetrics.contentInset(showsMiniPlayer: false, isCompact: false), 112)
        XCTAssertEqual(BottomChromeMetrics.stableScrollContentInset(showsMiniPlayer: true), 178)
    }

    func testSwipeStateLocksDirectionAndRestoresOpenRowAfterVerticalMotion() {
        var state = SwipeActionDragState()
        XCTAssertTrue(state.update(translation: CGSize(width: -70, height: 3), actionWidth: 88))
        XCTAssertTrue(state.finish(predictedTranslation: CGSize(width: -100, height: 3), actionWidth: 88))
        XCTAssertEqual(state.offset, -88)

        XCTAssertFalse(state.update(translation: CGSize(width: 3, height: 40), actionWidth: 88))
        XCTAssertTrue(state.finish(predictedTranslation: CGSize(width: 3, height: 60), actionWidth: 88))
        XCTAssertEqual(state.offset, -88)
    }

    func testSwipeStateCancelsShortHorizontalDrag() {
        var state = SwipeActionDragState()
        XCTAssertTrue(state.update(translation: CGSize(width: -20, height: 1), actionWidth: 88))
        XCTAssertFalse(state.finish(predictedTranslation: CGSize(width: -22, height: 1), actionWidth: 88))
        XCTAssertEqual(state.offset, 0)
    }

    func testVideoDisplayModesHaveDistinctGravities() {
        XCTAssertEqual(VideoDisplayMode.fit.videoGravity, .resizeAspect)
        XCTAssertEqual(VideoDisplayMode.fill.videoGravity, .resize)
        XCTAssertEqual(VideoDisplayMode.crop.videoGravity, .resizeAspectFill)
    }

    func testSkipFeedbackUsesActualConfiguredSeconds() {
        XCTAssertEqual(PlaybackFeedbackFormatter.skipText(for: -7), "-7s")
        XCTAssertEqual(PlaybackFeedbackFormatter.skipText(for: 30), "+30s")
    }

    func testUnavailableDurationDoesNotReplaceKnownDuration() {
        var tracker = PlaybackDurationTracker()
        let mediaID = tracker.beginMedia()

        XCTAssertTrue(tracker.accept(180, for: mediaID))
        XCTAssertFalse(tracker.accept(.infinity, for: mediaID))
        XCTAssertFalse(tracker.accept(0, for: mediaID))
        XCTAssertEqual(tracker.duration, 180)
        XCTAssertTrue(tracker.hasKnownDuration)
    }

    func testDelayedDurationBecomesAvailable() {
        var tracker = PlaybackDurationTracker()
        let mediaID = tracker.beginMedia()

        XCTAssertFalse(tracker.hasKnownDuration)
        XCTAssertTrue(tracker.accept(245.5, for: mediaID))
        XCTAssertEqual(tracker.duration, 245.5)
        XCTAssertTrue(tracker.hasKnownDuration)
    }

    func testObsoleteMediaDurationCannotUpdateCurrentMedia() {
        var tracker = PlaybackDurationTracker()
        let oldMediaID = tracker.beginMedia()
        let currentMediaID = tracker.beginMedia()

        XCTAssertFalse(tracker.accept(90, for: oldMediaID))
        XCTAssertTrue(tracker.accept(120, for: currentMediaID))
        XCTAssertEqual(tracker.duration, 120)
    }

    func testScrubStateCancelsAndReturnsToLiveTime() {
        var scrubState = PlaybackScrubState()
        scrubState.begin(at: 12, duration: 100)
        scrubState.update(progress: 0.48, duration: 100)

        scrubState.cancel()
        XCTAssertFalse(scrubState.isSeeking)
        XCTAssertEqual(scrubState.displayTime(currentTime: 19, duration: 100), 19)
        XCTAssertNil(scrubState.finish(duration: 100))
    }

    func testScrubStateClampsInvalidAndOutOfRangeValues() {
        var scrubState = PlaybackScrubState()
        scrubState.begin(at: 150, duration: 100)
        XCTAssertEqual(scrubState.previewTime, 100)

        XCTAssertEqual(scrubState.update(progress: .infinity, duration: 100), 0)
        XCTAssertEqual(scrubState.update(progress: 1.5, duration: 100), 100)
        XCTAssertEqual(scrubState.finish(duration: 100), 100)
        XCTAssertEqual(scrubState.progress(currentTime: 150, duration: 100), 1)
    }

    func testRemainingPlaybackTimeUsesKnownDurationAndClampsAtZero() {
        var state = PlayerState()
        state.duration = 120
        state.currentTime = 35
        XCTAssertEqual(state.remainingPlaybackTime, 85)

        state.currentTime = 125
        XCTAssertEqual(state.remainingPlaybackTime, 0)
    }

    func testRemainingPlaybackTimeIsUnavailableWithoutDuration() {
        var state = PlayerState()
        state.currentTime = 20

        XCTAssertNil(state.remainingPlaybackTime)
    }

    func testUnknownDurationVideoGestureCannotSeek() {
        XCTAssertFalse(VideoSeekGestureDecision.allowsSeek(hasKnownDuration: false))
        XCTAssertTrue(VideoSeekGestureDecision.allowsSeek(hasKnownDuration: true))
    }

    func testPlaybackPhaseKeepsBufferingPauseReachable() {
        XCTAssertEqual(
            PlaybackPhase.resolve(
                hasCurrentItem: true,
                intendsToPlay: true,
                timeControlStatus: .waitingToPlayAtSpecifiedRate
            ),
            .buffering
        )
        XCTAssertEqual(
            PlaybackPhase.resolve(
                hasCurrentItem: true,
                intendsToPlay: false,
                timeControlStatus: .paused
            ),
            .paused
        )
        XCTAssertEqual(
            PlaybackPhase.resolve(
                hasCurrentItem: false,
                intendsToPlay: false,
                timeControlStatus: .paused
            ),
            .idle
        )
    }

    func testPlaylistRowMetricsGrowForAccessibilityText() {
        XCTAssertEqual(PlaylistRowMetrics.height(isAccessibilitySize: false), 64)
        XCTAssertEqual(PlaylistRowMetrics.height(isAccessibilitySize: true), 88)
    }

    func testBlankFolderNamesAreRejected() {
        XCTAssertFalse(FolderNameValidator.isValid("  \n"))
        XCTAssertTrue(FolderNameValidator.isValid("subtitle"))
    }
}
