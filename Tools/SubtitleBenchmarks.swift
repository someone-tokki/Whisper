// Appended to the isolated simulator test target by run_checks.py --subtitles.
extension RegressionTests {
    func testSubtitleBenchmarks() async throws {
        let dir = try directory()
        var items: [Whisper.LibraryItem] = []
        var media: [URL] = []
        var scripts: [Whisper.LibraryItem] = []
        for n in 0..<1000 {
            let root = dir.appendingPathComponent("RJ\(990000+n)")
            let audio = root.appendingPathComponent("WAV/01.wav")
            media.append(audio)
            items.append(Whisper.LibraryItem(id: audio, url: audio, kind: .media, title: "01", fileExtension: "WAV",
                                     fileSize: 48000, modifiedAt: .distantPast, childCount: nil))
            guard n < 40 else { continue }
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            for ja in [true, false] {
                let file = root.appendingPathComponent(ja ? "01.ja.lrc" : "01.zh.lrc")
                var text = ""
                for line in 0..<100 {
                    text += String(format: "[%02d:%02d.00]", line / 60, line % 60)
                    text += (ja ? "雨の音を聞きましょう" : "听一会儿雨声") + " \(n)"
                    text += !ja && line == 50 ? " 限定\n" : "\n"
                }
                try text.write(to: file, atomically: true, encoding: .utf8)
                let item = Whisper.LibraryItem(id: file, url: file, kind: .subtitle, title: "01", fileExtension: "LRC",
                                       fileSize: Int64(text.utf8.count), modifiedAt: .distantPast, childCount: nil)
                scripts.append(item)
                items.append(item)
            }
        }
        var timings: [String: [Double]] = [:]
        func record(_ name: String, since start: Double) {
            timings[name, default: []].append((CACurrentMediaTime()-start)*1000)
        }
        let rows = (0..<10_000).map { i in
            SubtitleCue(index: i, start: Double(i)*2, end: Double(i)*2+2, text: "A")
        }
        let index = LibrarySnapshot(items: items, root: dir)
        for _ in 0..<10 {
            let search = TranscriptIndex()
            let grouped = CACurrentMediaTime()
            let catalog = CaptionCatalog(index: index, notes: ListeningNotes(), previous: CaptionCatalog())
            record("catalog", since: grouped)
            for pass in 1...2 {
                let begin = CACurrentMediaTime()
                let hits = await search.query("限定", files: scripts)
                record(pass == 1 ? "cold" : "repeat", since: begin)
                XCTAssertEqual(hits.count,40)
                guard pass == 2 else { continue }
                let resolve = CACurrentMediaTime()
                let matches = catalog.reverse[hits[0].file] ?? []
                record("resolve", since: resolve)
                XCTAssertEqual(matches.count,1)
                let peerStart = CACurrentMediaTime()
                var count = 0
                for hit in hits {
                    let audio = try XCTUnwrap(catalog.reverse[hit.file]?.first)
                    count += await search.partners(hit, media: audio, catalog: catalog, prefs: CaptionPreferences()).count
                }
                record("peers40", since: peerStart)
                XCTAssertEqual(count,40)
            }
            let prepare = CACurrentMediaTime()
            let display = SpokenTimeline.together(rows, SpokenTimeline.aligned(rows, lead: 0.5, secondary: true))
            record("two10k", since: prepare)
            XCTAssertFalse(display.isEmpty)
        }
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        print("BENCH captions peak resident bytes",usage.ru_maxrss)
        for key in timings.keys.sorted() {
            let sorted = timings[key]!.sorted()
            print("BENCH captions",key,"median ms",(sorted[4]+sorted[5])/2,"max",sorted[9])
        }
    }
}
