import XCTest

#if os(iOS)
/// Optional network test for #183: a native player item can report duration after
/// ready-to-play. Do not mistake initial playback for a successful seek.
final class SIDScrubberUITests: XCTestCase {
    private static let videoID = "LSMQ3U1Thzw"

    override func setUpWithError() throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["AXR_LIVE_PLAYBACK_UI_TESTS"] == "1",
            "Requires a connected iOS test destination and TEST_RUNNER_AXR_LIVE_PLAYBACK_UI_TESTS=1."
        )
        continueAfterFailure = false
    }

    func testScrubBarShowsNonZeroDurationAndSeekWorks() throws {
        let app = XCUIApplication()
        app.launchArguments = [
            "--uitesting",
            "--uitesting-reset-settings",
            "--uitesting-disable-sponsorblock",
            "--uitesting-disable-tos-player-on-ios",
            "--uitesting-deeplink-video=\(Self.videoID)"
        ]
        app.launch()
        defer { app.terminate() }

        let progress = app.descendants(matching: .any)["player.progressBar"].firstMatch
        let time = app.staticTexts["player.currentTimeLabel"].firstMatch
        let error = app.descendants(matching: .any)["player.errorBanner"].firstMatch
        let ready = waitUntil(timeout: 45) {
            if error.exists || app.state != .runningForeground { return true }
            self.revealControlsIfNeeded(progress: progress, in: app)
            return progress.exists && progress.isHittable && self.timeline(from: time)?.duration ?? 0 > 60
        }
        if !ready || error.exists { captureState("scrubber not ready", in: app) }
        XCTAssertTrue(ready, "The scrubber did not get a playable timeline.")
        XCTAssertEqual(app.state, .runningForeground)
        XCTAssertFalse(error.exists, "The player presented an error.")
        let before = try XCTUnwrap(timeline(from: time))

        let target = before.position < before.duration / 2 ? 0.75 : 0.25
        let start = progress.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let end = progress.coordinate(withNormalizedOffset: CGVector(dx: target, dy: 0.5))
        start.press(forDuration: 0.1, thenDragTo: end)
        let desiredPosition = before.duration * target
        let landed = waitUntil(timeout: 10) {
            self.revealControlsIfNeeded(progress: progress, in: app)
            guard let after = self.timeline(from: time) else { return false }
            return abs(after.position - desiredPosition) <= max(5, before.duration * 0.05)
                && abs(after.position - before.position) > 10
        }
        if !landed { captureState("scrub did not move playback", in: app) }
        XCTAssertTrue(landed, "Dragging to \(Int(target * 100))% did not move the actual playhead.")
    }

    private func revealControlsIfNeeded(progress: XCUIElement, in app: XCUIApplication) {
        if (!progress.exists || !progress.isHittable), app.state == .runningForeground {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4)).tap()
        }
    }

    private func waitUntil(timeout: TimeInterval, _ condition: @escaping () -> Bool) -> Bool {
        let observation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
        return XCTWaiter.wait(for: [observation], timeout: timeout) == .completed
    }

    private func timeline(from element: XCUIElement) -> (position: Double, duration: Double)? {
        guard element.exists else { return nil }
        let clocks = element.label.split(separator: "/")
        guard clocks.count == 2,
              let position = seconds(from: clocks[0]), let duration = seconds(from: clocks[1]) else { return nil }
        return (position, duration)
    }

    private func seconds(from clock: Substring) -> Double? {
        let parts = clock.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":")
        let numbers = parts.compactMap { Double($0) }
        guard (2...3).contains(parts.count), numbers.count == parts.count, numbers.allSatisfy({ $0 >= 0 }) else {
            return nil
        }
        return numbers.reduce(0) { $0 * 60 + $1 }
    }
}
#endif
