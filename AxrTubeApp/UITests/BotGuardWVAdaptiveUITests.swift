import XCTest

#if os(iOS)
/// Live smoke tests for opening a public video and actually reaching playback
/// in the regular embedded player. They do not depend on feed order or how the
/// service resolves media, and cannot pass just because the app remains open.
final class EmbeddedPlaybackStartupUITests: XCTestCase {
    override func setUpWithError() throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["AXR_LIVE_PLAYBACK_UI_TESTS"] == "1",
            "Requires a connected iOS test destination and TEST_RUNNER_AXR_LIVE_PLAYBACK_UI_TESTS=1."
        )
        continueAfterFailure = false
    }

    func testPublicVideoStartsFromDeepLink() {
        assertPlaybackStarts(videoID: "LSMQ3U1Thzw")
    }

    func testAnotherPublicVideoStartsFromDeepLink() {
        assertPlaybackStarts(videoID: "dQw4w9WgXcQ")
    }

    private func assertPlaybackStarts(videoID: String, file: StaticString = #filePath, line: UInt = #line) {
        let app = XCUIApplication()
        app.launchArguments = [
            "--uitesting",
            "--uitesting-reset-settings",
            "--uitesting-enable-tos-player-on-ios",
            "--uitesting-disable-sponsorblock",
            "--uitesting-deeplink-video=\(videoID)"
        ]
        let playing = XCTDarwinNotificationExpectation(notificationName: "com.void.ipockettube.tosplayer.playing")
        let timeline = XCTDarwinNotificationExpectation(notificationName: "com.void.ipockettube.tosplayer.durationknown")
        app.launch()
        defer { app.terminate() }

        let started = XCTWaiter.wait(for: [playing, timeline], timeout: 35)
        if started != .completed { captureState("video \(videoID) did not start", in: app) }
        XCTAssertEqual(started, .completed, "Expected playback and a known duration for \(videoID).", file: file, line: line)
        XCTAssertEqual(app.state, .runningForeground, file: file, line: line)
        XCTAssertTrue(app.staticTexts["tosPlayer.stateLabel"].firstMatch.exists, file: file, line: line)
    }
}
#endif
