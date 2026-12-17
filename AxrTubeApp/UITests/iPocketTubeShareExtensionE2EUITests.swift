import XCTest

// MARK: - iPocketTubeShareExtensionE2EUITests
//
// Exercises the real system share UI. Opening the Share Extension alone
// must never play a video. Explicit Open either launches AxrTube or stays in
// its durable inbox until the user returns if the host refuses to launch it.
//
// Prerequisites:
//   • The simulator must have network access (YouTube URL must be navigable in Safari).
//   • The "AxrTube" extension must be enabled in the iOS share sheet.
//     If it has never been used on this simulator, open the share sheet manually
//     once and tap "More" to enable it, or reset the simulator.
//   • These tests are intentionally split from `iPocketTubeShareExtensionUITests` (which uses
//     launch arguments) because here we exercise the real OS-level share path.
//
// Skips gracefully when network is unavailable or Safari UI cannot be navigated.

private let kTestVideoURL  = "https://www.youtube.com/watch?v=dQw4w9WgXcQ"
private let kExtensionName = "AxrTube"   // User-visible CFBundleDisplayName.

final class iPocketTubeShareExtensionE2EUITests: XCTestCase {

    private var safari: XCUIApplication!
    private var iPocketTube: XCUIApplication!

    // MARK: - Lifecycle

    override func setUpWithError() throws {
        continueAfterFailure = false
        safari    = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        iPocketTube = XCUIApplication()
    }

    override func tearDownWithError() throws {
        // Always return to iPocketTube so the test runner can clean up.
        iPocketTube.activate()
        safari    = nil
        iPocketTube = nil
    }

    // MARK: - Player presentation helpers

    private func waitForPlayerToOpen(in app: XCUIApplication, timeout: TimeInterval) -> Bool {
        playerBackButton(in: app).waitForExistence(timeout: timeout)
    }

    private func playerBackButton(in app: XCUIApplication) -> XCUIElement {
        let predicate = NSPredicate(format: "identifier == 'player.backButton' OR identifier == 'tosPlayer.backButton'")
        return app.buttons.matching(predicate).firstMatch
    }

    /// The mini-player container for whichever player backend is active.
    private func miniPlayerBar(in app: XCUIApplication) -> XCUIElement {
        let predicate = NSPredicate(format: "identifier == 'miniPlayer.bar' OR identifier == 'tosPlayer.miniPlayerBar'")
        return app.otherElements.matching(predicate).firstMatch
    }

    // MARK: - Tests

    /// Whether or not Safari allows auto-launch, an explicit tap should open
    /// the video in AxrTube without relying on network-populated title text.
    func testSharingYouTubeURLFromSafariOpensPlayer() throws {
        try openShareSheet()
        try tapShareAction("share.open")
        if !iPocketTube.wait(for: .runningForeground, timeout: 5) {
            iPocketTube.activate()
        }
        XCTAssertTrue(waitForPlayerToOpen(in: iPocketTube, timeout: 10), "Explicit Open was not delivered")
    }

    func testClosingShareWithoutAnActionDoesNotOpenPlayer() throws {
        iPocketTube.launch()
        try openShareSheet()
        // Wait until the video is resolved so a premature shared write would
        // have happened, then close without selecting Open.
        try waitForShareAction("share.open")
        try tapShareAction("share.close")
        iPocketTube.activate()
        XCTAssertFalse(waitForPlayerToOpen(in: iPocketTube, timeout: 5), "A closed share sheet opened playback")
    }

    func testAddingToQueueDoesNotOpenPlayer() throws {
        iPocketTube.launch()
        try openShareSheet()
        try tapShareAction("share.queue")
        try tapShareAction("share.close")
        iPocketTube.activate()
        XCTAssertFalse(waitForPlayerToOpen(in: iPocketTube, timeout: 5), "Add to Queue opened playback")
    }

    func testShareDoesNotReopenPlayerOnSubsequentForeground() throws {
        try openShareSheet()
        try tapShareAction("share.open")
        if !iPocketTube.wait(for: .runningForeground, timeout: 5) {
            iPocketTube.activate()
        }
        let backButton = playerBackButton(in: iPocketTube)
        XCTAssertTrue(backButton.waitForExistence(timeout: 10), "Explicit Open was not delivered")
        backButton.tap()
        let miniBar = miniPlayerBar(in: iPocketTube)
        XCTAssertTrue(miniBar.waitForExistence(timeout: 5), "Player did not minimize before activating again")
        XCUIDevice.shared.press(.home)
        iPocketTube.activate()
        XCTAssertFalse(waitForPlayerToOpen(in: iPocketTube, timeout: 5), "An acknowledged Open was replayed")
    }

    private func openShareSheet() throws {
        safari.launch()
        try navigateSafari(to: kTestVideoURL)
        try safariShareButton().tap()
        try tapExtension(named: kExtensionName)
    }

    @discardableResult
    private func waitForShareAction(_ identifier: String) throws -> XCUIElement {
        let button = safari.buttons[identifier].firstMatch
        guard button.waitForExistence(timeout: 8) else {
            try captureAndSkip("Share UI button \(identifier) is not exposed by Safari on this simulator.", in: safari)
        }
        return button
    }

    private func tapShareAction(_ identifier: String) throws {
        try waitForShareAction(identifier).tap()
    }

    // MARK: - Safari helpers

    /// Types `urlString` into Safari's address bar and waits for the page to begin loading.
    private func navigateSafari(to urlString: String) throws {
        // The address bar appears as a text field when focused, or as an "Address" button
        // (URL display) when a page is already loaded.
        let textField = safari.textFields["Address"].firstMatch
        if textField.waitForExistence(timeout: 4) {
            textField.tap()
        } else {
            // Tap the URL display button to put the bar into editing mode.
            let urlButton = safari.buttons["Address"].firstMatch
            if urlButton.waitForExistence(timeout: 4) {
                urlButton.tap()
            } else {
                try captureAndSkip("Cannot locate Safari address bar — layout may differ on this OS version", in: safari)
            }
        }

        let editField = safari.textFields["Address"].firstMatch
        guard editField.waitForExistence(timeout: 5) else {
            try captureAndSkip("Safari address text field did not become editable", in: safari)
        }

        editField.typeText(urlString + "\n")

        // Wait briefly for the web view to appear — we don't need the page to fully
        // load; the URL is what the share sheet will offer to the extension.
        _ = safari.webViews.firstMatch.waitForExistence(timeout: 10)
    }

    /// Returns the share button from Safari's toolbar or navigation bar.
    /// Tries multiple known identifiers/labels to handle Safari toolbar changes across iOS versions.
    private func safariShareButton() throws -> XCUIElement {
        // iOS 26 moved the address bar to the bottom; the share button may be in a
        // different container or use a different identifier than older releases.
        // Candidates are ordered from most-specific to most-general.
        let candidates: [XCUIElement] = [
            safari.toolbars.buttons["Share"].firstMatch,
            safari.navigationBars.buttons["Share"].firstMatch,
            safari.buttons["ShareButton"].firstMatch,           // iOS 26 bottom toolbar
            safari.buttons["Share"].firstMatch,
            safari.buttons["square.and.arrow.up"].firstMatch,  // SF Symbol name fallback
        ]
        for candidate in candidates where candidate.waitForExistence(timeout: 3) {
            return candidate
        }
        // If the bottom toolbar is collapsed (page was scrolled), scroll up to reveal it.
        safari.webViews.firstMatch.swipeDown()
        Thread.sleep(forTimeInterval: 0.5)
        for candidate in candidates where candidate.waitForExistence(timeout: 3) {
            return candidate
        }
        try captureAndSkip("Safari share button not found — layout may have changed on this OS version", in: safari)
    }

    // MARK: - Share sheet helpers

    /// Finds and taps the named activity in the iOS share sheet.
    ///
    /// Activities are rendered as buttons inside a `UICollectionView`. If the
    /// desired extension is not immediately visible, the row is scrolled left
    /// to reveal extensions that may be off-screen.
    private func tapExtension(named name: String) throws {
        let extensionButton = safari.buttons[name].firstMatch

        if !extensionButton.waitForExistence(timeout: 5) {
            // Scroll the apps row in the share sheet to expose hidden extensions.
            let appsRow = safari.collectionViews.firstMatch
            if appsRow.waitForExistence(timeout: 3) {
                appsRow.swipeLeft()
                appsRow.swipeLeft()
            }
        }

        guard extensionButton.waitForExistence(timeout: 5) else {
            try captureAndSkip(
                "'\(name)' extension not visible in the share sheet. " +
                "Open the share sheet manually on this simulator, tap 'More', and enable \(name).",
                in: iPocketTube
            )
        }

        extensionButton.tap()
    }
}
