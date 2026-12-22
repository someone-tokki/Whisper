import XCTest

@MainActor
final class TouchTests: XCTestCase {
    private func launch(large: Bool = false, autoHide: Bool = false, works: Bool = false, language: String = "en",
                        bilingual: Bool = false, legacyChinese: Bool = false, savedSleep: Bool = false,
                        manualVideo: Bool = false) -> XCUIApplication {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(\(language))", "-AppleLocale", "en_US"]
        if language == "zh-Hans" { app.launchArguments.append("--zh") }
        if language == "ja" { app.launchArguments.append("--ja") }
        if works { app.launchArguments.append("--works") }
        if bilingual { app.launchArguments.append("--bilingual") }
        if legacyChinese { app.launchArguments.append("--legacy-chinese") }
        if savedSleep { app.launchArguments.append("--saved-sleep") }
        if manualVideo { app.launchArguments.append("--manual-video") }
        if autoHide { app.launchArguments.append("--autoHide") }
        if large {
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        }
        app.launch()
        return app
    }

    private func openVideo(_ app: XCUIApplication) {
        let sample = app.descendants(matching: .any)["Sample"].firstMatch
        XCTAssertTrue(sample.waitForExistence(timeout: 8))
        sample.tap()
        XCTAssertTrue(app.buttons["video.playPause"].waitForExistence(timeout: 8))
        sleep(1)
    }

    private func capture(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testAudioTimelineAndIdle() throws {
        let app = launch()
        let mini = app.buttons["mini.expand"]
        XCTAssertTrue(mini.waitForExistence(timeout: 4))
        XCTAssertFalse(mini.isEnabled)
        app.buttons["Silence"].firstMatch.tap()
        XCTAssertTrue(mini.wait(for: \.isEnabled, toEqual: true, timeout: 4))
        app.buttons["mini.playPause"].tap()
        mini.tap()
        let slider = app.sliders["timeline.slider"]
        XCTAssertTrue(slider.waitForExistence(timeout: 4))
        slider.adjust(toNormalizedSliderPosition: 0.65)
        sleep(1)
        let label = app.staticTexts["timeline.elapsed"].label
        let seconds = try XCTUnwrap(label.split(separator: ":").last.flatMap { Int($0) })
        XCTAssertTrue((33...44).contains(seconds), label)
    }

    func testDeleteConfirmation() {
        let app = launch()
        let row = app.buttons["ToDelete"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 4))
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let y = row.frame.midY - app.frame.minY
        let start = origin.withOffset(.init(dx: app.frame.width * 0.78, dy: y))
        let end = origin.withOffset(.init(dx: app.frame.width * 0.32, dy: y))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .fast, thenHoldForDuration: 0)
        capture("DeleteAction")
        app.buttons["Delete"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Delete this item?"].waitForExistence(timeout: 4))
        let visible = app.buttons.matching(identifier: "Delete").allElementsBoundByIndex
        let confirm = visible.first { $0.isHittable }
        XCTAssertNotNil(confirm)
        confirm?.tap()
        XCTAssertTrue(row.waitForNonExistence(timeout: 3))
    }

    func testAutoHideAndRestore() {
        let app = launch(autoHide: true)
        openVideo(app)
        let button = app.buttons["video.playPause"]
        XCTAssertTrue(button.waitForNonExistence(timeout: 6))
        app.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.45)).tap()
        XCTAssertTrue(button.waitForExistence(timeout: 3))
    }

    func testVideoControls() {
        let app = launch()
        openVideo(app)
        capture("Portrait")
        XCUIDevice.shared.orientation = .landscapeLeft
        sleep(1)
        capture("Landscape")
        let button = app.buttons["video.playPause"]
        for offset in [40.0, -40.0, 0.0] {
            let before = button.label
            button.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.5))
                .withOffset(.init(dx: offset, dy: 0)).tap()
            XCTAssertNotEqual(button.label, before)
        }
        app.buttons["video.lock"].tap()
        XCTAssertTrue(app.buttons["video.unlock"].waitForExistence(timeout: 2))
        XCTAssertFalse(button.exists)
        app.buttons["video.unlock"].tap()
        app.buttons["video.close"].tap()
        XCTAssertTrue(button.waitForNonExistence(timeout: 3))
        let mini = app.buttons["mini.playPause"]
        XCTAssertTrue(mini.waitForExistence(timeout: 3))
        mini.tap()
        mini.tap()
        sleep(1)
        XCTAssertFalse(button.exists)
    }

    func testSeekAndCaptions() throws {
        let app = launch()
        openVideo(app)
        app.buttons["video.playPause"].tap()
        let time = app.staticTexts["timeline.elapsed"]
        let caption = app.staticTexts["video.subtitle.primary"]
        let slider = app.sliders["timeline.slider"]
        XCTAssertTrue(caption.waitForExistence(timeout: 3))
        XCTAssertEqual(caption.label, "Caption")
        XCTAssertLessThan(caption.frame.maxY, slider.frame.minY)
        func current() throws -> Int {
            let values = time.label.split(separator: ":").compactMap { Int($0) }
            return try XCTUnwrap(values.last) + (values.dropLast().last ?? 0) * 60
        }
        let start = app.coordinate(withNormalizedOffset: .init(dx: 0.25, dy: 0.41))
        let end = start.withOffset(.init(dx: 176, dy: 0))
        for velocity in [48.0, 450.0] {
            let before = try current()
            start.press(forDuration: 0.1, thenDragTo: end, withVelocity: XCUIGestureVelocity(rawValue: velocity),
                        thenHoldForDuration: 0.1)
            sleep(1)
            let delta = try current() - before
            XCTAssertTrue((4...6).contains(delta), "Seek changed by \(delta) seconds")
        }
        let beforeLock = try current()
        app.buttons["video.lock"].tap()
        start.doubleTap()
        start.press(forDuration: 0.1, thenDragTo: end)
        if !app.buttons["video.unlock"].isHittable { start.tap() }
        app.buttons["video.unlock"].tap()
        XCTAssertEqual(try current(), beforeLock)
        app.buttons["video.options"].tap()
        app.buttons["Subtitle Quick Tools"].tap()
        let close = app.buttons["Close Subtitle Controls"]
        XCTAssertTrue(close.waitForExistence(timeout: 3))
        app.coordinate(withNormalizedOffset: .init(dx: 0.85, dy: 0.13)).doubleTap()
        XCTAssertTrue(close.exists)
        let offset = app.sliders["subtitle.position"]
        offset.adjust(toNormalizedSliderPosition: 0)
        close.tap()
        XCTAssertEqual(try current(), beforeLock)
        XCTAssertLessThan(caption.frame.maxY, slider.frame.minY)
        start.tap()
        XCTAssertTrue(time.waitForNonExistence(timeout: 3))
        capture("CaptionHiddenControls")
        XCTAssertTrue(app.frame.contains(caption.frame))
    }

    func testAddVideoSubtitles() {
        let app = launch(manualVideo: true)
        openVideo(app)
        app.buttons["video.playPause"].tap()
        app.buttons["video.captions"].tap()
        let load = app.buttons["captions.load"]
        XCTAssertTrue(load.waitForExistence(timeout: 4))
        load.tap()
        let primary = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Translation.zh, SRT'")).firstMatch
        let secondary = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Dialogue.ja, VTT'")).firstMatch
        XCTAssertTrue(primary.waitForExistence(timeout: 4))
        primary.tap()
        let dual = app.buttons["Dual"].firstMatch
        XCTAssertTrue(dual.waitForExistence(timeout: 4))
        dual.tap()
        XCTAssertTrue(secondary.waitForExistence(timeout: 4))
        XCTAssertFalse(primary.isEnabled)
        secondary.tap()
        XCTAssertTrue(app.buttons["captions.swap"].waitForExistence(timeout: 4))
        XCTAssertFalse(app.buttons["captions.apply"].exists)
        app.buttons["Done"].firstMatch.tap()
        let zh = app.staticTexts["video.subtitle.primary"]
        let ja = app.staticTexts["video.subtitle.secondary"]
        let slider = app.sliders["timeline.slider"]
        XCTAssertTrue(zh.waitForExistence(timeout: 4))
        XCTAssertTrue(ja.waitForExistence(timeout: 4))
        XCTAssertEqual(zh.label, "晚安")
        XCTAssertEqual(ja.label, "おやすみ")
        XCTAssertLessThan(zh.frame.maxY, ja.frame.minY)
        XCTAssertLessThan(ja.frame.maxY, slider.frame.minY)
        capture("DualVideo")
        slider.adjust(toNormalizedSliderPosition: 0.65)
        XCTAssertTrue(zh.waitForNonExistence(timeout: 4))
        XCTAssertTrue(ja.exists)
        slider.adjust(toNormalizedSliderPosition: 0.15)
        XCTAssertTrue(zh.waitForExistence(timeout: 4))
        app.buttons["video.close"].tap()
        XCTAssertTrue(app.buttons["video.close"].waitForNonExistence(timeout: 3))
        app.buttons["Silence"].firstMatch.tap()
        openVideo(app)
        app.buttons["video.playPause"].tap()
        XCTAssertTrue(zh.waitForExistence(timeout: 4))
        XCTAssertTrue(ja.exists)
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(app.buttons["video.captions"].wait(for: \.isHittable, toEqual: true, timeout: 4))
        XCTAssertLessThan(ja.frame.maxY, slider.frame.minY)
        capture("DualVideoLandscape")
        app.buttons["video.captions"].tap()
        app.buttons["Off"].firstMatch.tap()
        XCTAssertTrue(load.waitForExistence(timeout: 4))
        app.buttons["Done"].firstMatch.tap()
        XCTAssertTrue(ja.waitForNonExistence(timeout: 4))
        XCTAssertFalse(zh.exists)
    }

    func testLargeVideoControls() {
        let app = launch(large: true)
        openVideo(app)
        XCUIDevice.shared.orientation = .landscapeLeft
        sleep(1)
        capture("Large")
        for key in ["video.playPause", "video.close", "video.options", "video.captions", "video.lock"] {
            XCTAssertTrue(app.buttons[key].isHittable, key)
        }
        app.buttons["video.playPause"].tap()
        app.buttons["video.options"].tap()
        XCTAssertTrue(app.buttons["Fit"].waitForExistence(timeout: 3))
    }

    func testSettingsBottomToggle() {
        let app = launch()
        app.buttons["Settings"].tap()
        app.buttons.matching(NSPredicate(format: "label CONTAINS 'General'")).firstMatch.tap()
        XCUIDevice.shared.orientation = .landscapeLeft
        sleep(1)
        let start = app.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.65))
        let end = app.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.18))
        for _ in 0..<3 {
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .fast, thenHoldForDuration: 0)
        }
        sleep(1)
        let toggle = app.switches["Other"].firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        capture("Settings")
        XCTAssertLessThan(toggle.frame.maxY, app.buttons["Search"].frame.minY)
        let before = toggle.value as? String
        toggle.coordinate(withNormalizedOffset: .init(dx: 1, dy: 0.5)).withOffset(.init(dx: -20, dy: 0)).tap()
        XCTAssertTrue(toggle.exists)
        XCTAssertNotEqual(toggle.value as? String, before)
    }
}

extension TouchTests {
    func testSearchFilesAndPreview() {
        let app = launch(works: true)
        app.buttons["Search"].firstMatch.tap()
        let input = app.searchFields.firstMatch
        if !input.waitForExistence(timeout: 2) { app.swipeDown() }
        XCTAssertTrue(input.waitForExistence(timeout: 3))
        var previous: String?
        func find(_ text: String, _ label: String) {
            input.tap()
            if previous != nil {
                let clear = input.buttons["Clear text"].firstMatch
                XCTAssertTrue(clear.waitForExistence(timeout: 2))
                clear.tap()
                input.tap()
            }
            input.typeText(text)
            previous = text
            XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", label))
                .firstMatch.waitForExistence(timeout: 4), text)
        }
        find("03 Night.wav", "RJ990001 Night/SE")
        find("RJ990002 Night", "RJ990002 Rain/SE")
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label CONTAINS 'RJ990001 Night/SE'")).firstMatch.exists)
        find("Readme", "Readme, TXT")
        app.buttons.matching(NSPredicate(format: "label CONTAINS 'Readme, TXT'")).firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Readme"].waitForExistence(timeout: 4))
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }
}

extension TouchTests {
    func testWorkReaderAndClip() {
        let app = launch(works: true)
        let library = app.buttons["library.works"]
        XCTAssertTrue(library.waitForExistence(timeout: 6))
        library.tap()
        let work = app.buttons.matching(NSPredicate(format: "label CONTAINS 'RJ990001 Night'")).firstMatch
        XCTAssertTrue(work.waitForExistence(timeout: 6))
        work.tap()
        let song = app.buttons["03 Night"].firstMatch
        XCTAssertTrue(song.waitForExistence(timeout: 4))
        song.tap()
        let mini = app.buttons["mini.expand"]
        XCTAssertTrue(mini.wait(for: \.isEnabled, toEqual: true, timeout: 5))
        mini.tap()
        let reader = app.buttons["Script"].firstMatch
        XCTAssertTrue(reader.waitForExistence(timeout: 4))
        reader.tap()
        let line = app.buttons.matching(NSPredicate(format:"label CONTAINS 'Quiet night'")).firstMatch
        XCTAssertTrue(line.waitForExistence(timeout: 5))
        capture("Reader")
        line.tap()
        let back = app.buttons["read.return"]
        XCTAssertTrue(back.waitForExistence(timeout: 3))
        back.tap()
        app.buttons["read.bookmark"].tap()
        let save = app.buttons["clip.save"].firstMatch
        XCTAssertTrue(save.waitForExistence(timeout: 4))
        save.tap()
        app.buttons["read.clips"].tap()
        XCTAssertTrue(app.buttons["Play in sequence"].waitForExistence(timeout: 4))
        let clip = app.buttons.matching(NSPredicate(format: "label CONTAINS 'RJ990001 Night/SE'")).firstMatch
        XCTAssertTrue(clip.waitForExistence(timeout: 3))
        XCTAssertTrue(clip.label.contains("03 Night.wav"))
    }
}

extension TouchTests {
    func testAudioKeepsAdvancingInBackground() throws {
        let app = launch()
        let file = app.buttons["Silence"].firstMatch
        XCTAssertTrue(file.waitForExistence(timeout: 6))
        file.tap()
        app.buttons["mini.expand"].tap()
        let elapsed = app.staticTexts["timeline.elapsed"]
        XCTAssertTrue(elapsed.waitForExistence(timeout: 4))
        let before = try XCTUnwrap(Int(elapsed.label.suffix(2)))
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 5))
        sleep(4)
        app.activate()
        XCTAssertTrue(elapsed.waitForExistence(timeout: 4))
        let after = try XCTUnwrap(Int(elapsed.label.suffix(2)))
        XCTAssertGreaterThanOrEqual(after - before, 4)
        sleep(2)
        XCTAssertGreaterThan(try XCTUnwrap(Int(elapsed.label.suffix(2))), after)
    }

    func testChangeTimerAndSwitchToEndOfTrack() {
        let app = launch(language: "zh-Hans")
        openVideo(app)
        let timer = app.buttons["video.sleep"]
        XCTAssertTrue(timer.waitForExistence(timeout: 5))
        timer.tap()
        let slider = app.sliders["sleep.duration"]
        XCTAssertTrue(slider.waitForExistence(timeout: 5))
        slider.adjust(toNormalizedSliderPosition: 1)
        // XCUITest drags can land a step short of the endpoint on iPad.
        let plus = app.buttons["增加 5 分钟"].firstMatch
        if plus.isEnabled { plus.tap() }
        XCTAssertFalse(plus.isEnabled)
        let dial = app.descendants(matching: .any)["sleep.dial"].firstMatch
        XCTAssertEqual(dial.value as? String, "3:00:00")
        app.buttons["sleep.start"].tap()
        XCTAssertTrue(app.buttons["sleep.pause"].waitForExistence(timeout: 5))
        app.buttons["调整时长"].firstMatch.tap()
        XCTAssertTrue(slider.waitForExistence(timeout: 4))
        slider.adjust(toNormalizedSliderPosition: 0)
        let minus = app.buttons["减少 5 分钟"].firstMatch
        if minus.isEnabled { minus.tap() }
        XCTAssertFalse(minus.isEnabled)
        app.buttons["sleep.start"].tap()
        XCTAssertTrue((dial.value as? String)?.hasPrefix("04:") == true || dial.value as? String == "05:00")
        let end = app.buttons["sleep.track"]
        if !end.isHittable { app.swipeUp() }
        end.tap()
        XCTAssertTrue(dial.waitForNonExistence(timeout: 3))
        XCTAssertFalse(app.buttons["sleep.extend"].exists)
        XCTAssertTrue(app.buttons["sleep.cancel"].exists)
        app.buttons["sleep.cancel"].tap()
        XCTAssertTrue(app.buttons["sleep.start"].waitForExistence(timeout: 4))
        app.buttons["sleep.start"].tap()
        app.buttons["sleep.dark"].tap()
        XCUIDevice.shared.orientation = .landscapeLeft
        sleep(1)
        XCTAssertTrue(app.buttons["sleep.extend"].isHittable)
        capture("DarkLandscape")
    }

    func testSleepAndExtend() {
        let app = launch()
        let file = app.buttons["Silence"].firstMatch
        XCTAssertTrue(file.waitForExistence(timeout: 5))
        file.tap()
        app.buttons["mini.expand"].tap()
        let timer = app.buttons["read.sleep"]
        XCTAssertTrue(timer.waitForExistence(timeout: 4))
        timer.tap()
        let dial = app.descendants(matching: .any)["sleep.dial"].firstMatch
        XCTAssertTrue(dial.waitForExistence(timeout: 4))
        XCTAssertEqual(dial.value as? String, "30:00")
        capture("TimerSelection")
        app.buttons["sleep.start"].tap()
        let pause = app.buttons["sleep.pause"]
        XCTAssertTrue(pause.waitForExistence(timeout: 4))
        let running = dial.value as? String
        sleep(2)
        XCTAssertNotEqual(running, dial.value as? String)
        pause.tap()
        let paused = dial.value as? String
        sleep(2)
        XCTAssertEqual(paused, dial.value as? String)
        capture("TimerPaused")
        app.buttons["sleep.extend"].tap()
        XCTAssertTrue((dial.value as? String)?.hasPrefix("34:") == true || dial.value as? String == "35:00")
        XCTAssertNotEqual(paused, dial.value as? String)
        app.buttons["sleep.resume"].tap()
        XCTAssertTrue(pause.waitForExistence(timeout: 4))
        capture("TimerRunning")
        let dark = app.buttons["sleep.dark"].firstMatch
        if !dark.isHittable { app.swipeUp() }
        dark.tap()
        let extend = app.buttons["sleep.extend"].firstMatch
        XCTAssertTrue(extend.waitForExistence(timeout: 4))
        extend.tap()
        let dimmed = dial.value as? String
        sleep(2)
        XCTAssertNotEqual(dimmed, dial.value as? String)
        capture("Bedtime")
        app.buttons["sleep.close"].tap()
        XCTAssertTrue(timer.waitForExistence(timeout: 4))
    }

    func testBedtimePositionsAcrossMidnight() {
        let app = launch(language: "zh-Hans", savedSleep: true)
        let history = app.buttons["sleep.history"]
        XCTAssertTrue(history.waitForExistence(timeout: 6))
        history.tap()
        let action = app.buttons["sleep.resume.action"]
        let stop = app.buttons["sleep.resume.stop"]
        XCTAssertTrue(stop.waitForExistence(timeout: 5))
        XCTAssertTrue(action.label.contains("23:59:40") && action.label.contains("00:45"), action.label)
        XCTAssertTrue(stop.label.contains("00:00:07") && stop.label.contains("00:12"), stop.label)
        XCTAssertLessThan(action.frame.minY, stop.frame.minY)
        capture("SleepAcrossMidnight")
        stop.tap()
        let mini = app.buttons["mini.expand"]
        XCTAssertTrue(mini.wait(for: \.isEnabled, toEqual: true, timeout: 4))
        XCTAssertTrue(mini.label.contains("ToDelete"), mini.label)
        mini.tap()
        let elapsed = app.staticTexts["timeline.elapsed"]
        XCTAssertTrue(elapsed.waitForExistence(timeout: 4))
        XCTAssertTrue((12...24).contains(Int(elapsed.label.suffix(2)) ?? -1), elapsed.label)
    }

    func testBedtimeHistoryIsOnlyInToolbar() {
        let app = launch(works: true, language: "zh-Hans")
        let file = app.buttons["Silence"].firstMatch
        XCTAssertTrue(file.waitForExistence(timeout: 6))
        let history = app.buttons["sleep.history"]
        XCTAssertFalse(history.exists)
        file.tap()
        app.buttons["mini.expand"].tap()
        let timer = app.buttons["read.sleep"]
        XCTAssertTrue(timer.waitForExistence(timeout: 4))
        timer.tap()
        app.buttons["sleep.start"].tap()
        XCTAssertTrue(app.buttons["sleep.pause"].waitForExistence(timeout: 4))
        capture("ChineseTimer")
        app.buttons["sleep.close"].tap()
        let slider = app.sliders["timeline.slider"]
        XCTAssertTrue(slider.waitForExistence(timeout: 4))
        slider.adjust(toNormalizedSliderPosition: 0.6)
        app.buttons["收起播放器"].firstMatch.tap()
        XCTAssertTrue(history.waitForExistence(timeout: 5))
        let last = app.buttons["sleep.resume.action"].firstMatch
        XCTAssertFalse(last.exists)
        capture("FilesAfterTimer")
        history.tap()
        XCTAssertTrue(last.waitForExistence(timeout: 4))
        XCTAssertTrue(last.label.contains("轨内位置"), last.label)
        XCTAssertTrue(app.buttons["sleep.resume.start"].exists)
        capture("SleepHistory")
        app.buttons["完成"].firstMatch.tap()
        app.buttons["library.works"].tap()
        XCTAssertTrue(app.buttons["works.files"].waitForExistence(timeout: 4))
        XCTAssertFalse(last.exists)
        history.tap()
        XCTAssertTrue(last.waitForExistence(timeout: 4))
        last.tap()
        XCTAssertTrue(last.waitForNonExistence(timeout: 4))
        app.buttons["mini.expand"].tap()
        let elapsed = app.staticTexts["timeline.elapsed"]
        XCTAssertTrue(elapsed.waitForExistence(timeout: 4))
        XCTAssertTrue((30...47).contains(Int(elapsed.label.suffix(2)) ?? -1), elapsed.label)
    }
}

extension TouchTests {
    func testHoldToPreview() {
        let app = launch()
        let file = app.buttons["Silence"].firstMatch
        XCTAssertTrue(file.waitForExistence(timeout: 5))
        file.tap()
        let current = app.buttons["mini.expand"]
        XCTAssertTrue(current.wait(for: \.isEnabled, toEqual: true, timeout: 5))
        let original = current.label
        let button = app.buttons["preview.ToDelete.wav"].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 5))
        button.press(forDuration: 1.1)
        XCTAssertEqual(current.label, original)
        XCTAssertTrue(button.label.hasPrefix("Preview"))
        button.tap()
        XCTAssertTrue(button.label.hasPrefix("Stop preview"))
        button.tap()
        XCTAssertTrue(button.label.hasPrefix("Preview"))
        XCTAssertEqual(current.label, original)
    }
}

extension TouchTests {
    func testPrivacyAndMiniPlayer() {
        let app = launch()
        let file = app.buttons["Silence"].firstMatch
        XCTAssertTrue(file.waitForExistence(timeout: 5))
        file.tap()
        let mini = app.buttons["mini.expand"]
        XCTAssertTrue(mini.label.contains("Silence"))
        app.buttons["Settings"].tap()
        app.buttons["settings.privacy"].firstMatch.tap()
        for id in ["privacy.display", "privacy.history"] {
            let toggle = app.switches[id].firstMatch
            XCTAssertTrue(toggle.waitForExistence(timeout: 4))
            toggle.coordinate(withNormalizedOffset: .init(dx: 1, dy: 0.5))
                .withOffset(.init(dx: -20, dy: 0)).tap()
            XCTAssertEqual(toggle.value as? String, "1")
        }
        capture("Privacy")
        app.buttons["Library"].tap()
        XCTAssertTrue(mini.waitForExistence(timeout: 4))
        XCTAssertTrue(mini.label.contains("Whisper"))
        XCTAssertFalse(mini.label.contains("Silence"))
    }

    func testGalleryAndChineseWork() {
        let app = launch(works: true, language: "zh-Hans")
        let shelf = app.buttons["library.works"]
        XCTAssertTrue(shelf.waitForExistence(timeout: 5))
        XCTAssertEqual(shelf.label, "作品")
        shelf.tap()
        let work = app.buttons.matching(NSPredicate(format: "label CONTAINS 'RJ990001 Night'")).firstMatch
        XCTAssertTrue(work.waitForExistence(timeout: 5))
        work.tap()
        let song = app.buttons["03 Night"].firstMatch
        XCTAssertTrue(song.waitForExistence(timeout: 4))
        song.tap()
        let mini = app.buttons["mini.expand"]
        let original = mini.label
        app.buttons["works.gallery"].firstMatch.tap()
        app.buttons["gallery.thumbnail.1"].tap()
        XCTAssertTrue(app.navigationBars["2 / 2"].waitForExistence(timeout: 4))
        capture("Gallery")
        app.buttons["gallery.cover"].tap()
        XCTAssertTrue(song.waitForExistence(timeout: 4))
        XCTAssertEqual(mini.label, original)
        capture("Work")
        mini.tap()
        let gallery = app.buttons["player.gallery"].firstMatch
        XCTAssertTrue(gallery.waitForExistence(timeout: 4))
        capture("ChineseCover")
        gallery.tap()
        XCTAssertTrue(app.navigationBars["2 / 2"].waitForExistence(timeout: 4))
    }

    func testJapaneseAudioLayout() {
        let app = launch(language: "ja")
        let file = app.buttons["Silence"].firstMatch
        XCTAssertTrue(file.waitForExistence(timeout: 4))
        file.tap()
        app.buttons["mini.expand"].tap()
        let night = app.buttons["read.sleep"]
        XCTAssertTrue(night.waitForExistence(timeout: 5))
        XCTAssertEqual(night.label, "スリープタイマー")
        XCUIDevice.shared.orientation = .landscapeLeft
        sleep(1)
        XCTAssertTrue(app.sliders["timeline.slider"].isHittable)
        XCTAssertTrue(app.buttons["read.bookmark"].isHittable)
        capture("JapaneseAudio")
    }
}

extension TouchTests {
    func testLegacySubtitleFilePreview() {
        let app = launch(language: "zh-Hans", legacyChinese: true)
        let file = app.buttons["Silence.zh"].firstMatch
        XCTAssertTrue(file.waitForExistence(timeout: 6))
        file.tap()
        XCTAssertTrue(app.buttons["加载字幕"].firstMatch.waitForExistence(timeout: 5))
        let text = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS '久等了'")).firstMatch
        let readable = text.waitForExistence(timeout: 4)
        capture("LegacyChinesePreview")
        XCTAssertTrue(readable)
    }

    func testLegacySubtitleEncodingPicker() {
        let app = launch(language: "zh-Hans", legacyChinese: true)
        let track = app.buttons["Silence"].firstMatch
        XCTAssertTrue(track.waitForExistence(timeout: 6))
        track.tap()
        let mini = app.buttons["mini.expand"]
        XCTAssertTrue(mini.wait(for: \.isEnabled, toEqual: true, timeout: 5))
        app.buttons["mini.playPause"].tap()
        mini.tap()
        XCTAssertTrue(app.staticTexts["久等了"].firstMatch.waitForExistence(timeout: 5))
        app.buttons["听读"].firstMatch.tap()
        let line = app.buttons.matching(NSPredicate(format: "label CONTAINS '久等了'")).firstMatch
        XCTAssertTrue(line.waitForExistence(timeout: 4))
        capture("LegacyChineseReader")
        app.buttons["read.options"].tap()
        app.buttons["字幕与语言"].firstMatch.tap()
        app.buttons["语言与校正"].firstMatch.tap()
        let picker = app.buttons["captions.encoding.first"].firstMatch
        XCTAssertTrue(picker.waitForExistence(timeout: 4))
        picker.tap()
        app.buttons["Windows-1252"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["¾ÃµÈÁË"].firstMatch.waitForExistence(timeout: 4))
        picker.tap()
        app.buttons["GBK / GB18030"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["久等了"].firstMatch.waitForExistence(timeout: 4))
        capture("SubtitleEncoding")
        app.buttons["完成"].firstMatch.tap()
        XCTAssertTrue(line.waitForExistence(timeout: 4))
    }

    func testDualSubtitlesAndSearch() {
        let app = launch(works: true, bilingual: true)
        let works = app.buttons["library.works"]
        XCTAssertTrue(works.waitForExistence(timeout: 6))
        works.tap()
        let work = app.buttons.matching(NSPredicate(format: "label CONTAINS 'RJ990001 Night'")).firstMatch
        XCTAssertTrue(work.waitForExistence(timeout: 5))
        work.tap()
        let song = app.buttons["03 Night"].firstMatch
        XCTAssertTrue(song.waitForExistence(timeout: 4))
        song.tap()
        let mini = app.buttons["mini.expand"]
        XCTAssertTrue(mini.wait(for: \.isEnabled, toEqual: true, timeout: 5))
        // Hold the same sentence while opening multiple sheets on slower simulators.
        app.buttons["mini.playPause"].tap()
        mini.tap()
        let read = app.buttons["Script"].firstMatch
        XCTAssertTrue(read.waitForExistence(timeout: 5))
        read.tap()
        let english = app.buttons.matching(NSPredicate(format:"label CONTAINS 'Quiet night'")).firstMatch
        XCTAssertTrue(english.waitForExistence(timeout: 4))
        app.buttons["read.options"].tap()
        app.buttons["Subtitle languages"].firstMatch.tap()
        let dual = app.buttons["Dual"].firstMatch
        XCTAssertTrue(dual.waitForExistence(timeout: 4))
        dual.tap()
        let japanese = app.buttons.matching(NSPredicate(format:"label CONTAINS '03 Night.ja.srt'")).firstMatch
        XCTAssertTrue(japanese.waitForExistence(timeout: 5))
        japanese.tap()
        let swap = app.buttons["captions.swap"]
        XCTAssertTrue(swap.waitForExistence(timeout: 5))
        swap.tap()
        let first = app.buttons["captions.first"]
        XCTAssertTrue(first.label.contains("Japanese"))
        capture("SubtitlePanel")
        app.buttons["Done"].firstMatch.tap()
        let original = app.buttons.matching(NSPredicate(format:"label CONTAINS '静かな夜'")).firstMatch
        XCTAssertTrue(original.waitForExistence(timeout: 4))
        XCTAssertTrue(english.exists)
        capture("BilingualReader")
        app.buttons["read.options"].tap()
        app.buttons["Find dialogue"].firstMatch.tap()
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        search.typeText("Quiet")
        let peer = app.buttons.matching(NSPredicate(format:"label CONTAINS 'Quiet night' AND label CONTAINS '静かな夜'")).firstMatch
        XCTAssertTrue(peer.waitForExistence(timeout: 6))
        XCTAssertTrue(peer.label.contains("RJ990001 Night"))
        XCTAssertFalse(peer.label.contains("RJ990002 Rain"))
        capture("BilingualSearch")
        peer.tap()
        XCTAssertTrue(app.buttons["read.return"].waitForExistence(timeout: 5))
        app.buttons["read.return"].tap()
        XCTAssertTrue(original.waitForExistence(timeout: 4))
    }
}

extension TouchTests {
    func testCaptionMenuDuringPlayback() {
        let app = launch(works: true)
        let library = app.buttons["library.works"]
        XCTAssertTrue(library.waitForExistence(timeout: 6))
        library.tap()
        let work = app.buttons.matching(NSPredicate(format: "label CONTAINS 'RJ990001 Night'")).firstMatch
        XCTAssertTrue(work.waitForExistence(timeout: 5))
        work.tap()
        let song = app.buttons["03 Night"].firstMatch
        XCTAssertTrue(song.waitForExistence(timeout: 4))
        song.tap()
        let mini = app.buttons["mini.expand"]
        XCTAssertTrue(mini.wait(for: \.isEnabled, toEqual: true, timeout: 5))
        mini.tap()
        let menu = app.buttons["read.options"]
        XCTAssertTrue(menu.waitForExistence(timeout: 4))
        let text = app.staticTexts["Quiet night"].firstMatch
        XCTAssertTrue(text.waitForExistence(timeout: 4))
        capture("AudioCoverCaption")
        menu.tap()
        let languages = app.buttons["Subtitle languages"].firstMatch
        XCTAssertTrue(languages.waitForExistence(timeout: 4))
        languages.tap()
        XCTAssertTrue(app.buttons["captions.first"].waitForExistence(timeout: 5))
        app.buttons["Done"].firstMatch.tap()
        XCTAssertTrue(menu.waitForExistence(timeout: 4))
        XCTAssertTrue(app.buttons["pause.fill"].firstMatch.exists)
    }
}
