import SwiftUI

// Appended only to the disposable unit target by run_checks.py --scroll.
extension RegressionTests {
    func testTenThousandSearchScroll() async throws {
        let index = library
        let items = (0..<10_000).map { n in
            let url = sandbox.appendingPathComponent("RJ990001/WAV/音声 \(n).wav")
            return LibraryItem(id: url, url: url, kind: .media, title: "音声 \(n)",
                               fileExtension: "WAV", fileSize: 1024, modifiedAt: .distantPast, childCount: nil)
        }
        index.installScrollFixture(LibrarySnapshot(items: items, root: sandbox))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: SearchView().environmentObject(index)
            .environmentObject(settings).environmentObject(libraryPlayer))
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }

        func resultList(in view: UIView) -> UIScrollView? {
            if let scroll = view as? UIScrollView, scroll.contentSize.height > 300_000 { return scroll }
            for child in view.subviews {
                if let found = resultList(in: child) { return found }
            }
            return nil
        }
        try await waitUntil { resultList(in: host.view) != nil }
        let list = try XCTUnwrap(resultList(in: host.view))
        var milliseconds = [Double]()
        for step in 1...120 {
            try await Task.sleep(for: .milliseconds(16))
            let start = CACurrentMediaTime()
            list.setContentOffset(CGPoint(x: 0, y: CGFloat(step * 65)), animated: false)
            host.view.layoutIfNeeded()
            CATransaction.flush()
            milliseconds.append((CACurrentMediaTime() - start) * 1000)
        }
        XCTAssertGreaterThan(list.contentOffset.y, 7000)
        let sorted = milliseconds.sorted()
        print("BENCH SEARCH scroll 10k steps", sorted.count, "median ms", sorted[60],
              "p95 ms", sorted[113], "max ms", sorted[119])
    }
}
