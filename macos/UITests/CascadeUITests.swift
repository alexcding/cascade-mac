import XCTest

/// The UI test that needs nothing set up. The simulator-touch tests, which need a fixture,
/// are in `SimulatorTouchUITests`.
final class CascadeUITests: XCTestCase {

    override func setUpWithError() throws {
        // In UI tests it is usually best to stop immediately when a failure occurs.
        continueAfterFailure = false
    }

    @MainActor
    func testNativeWindowShowsBackendFailure() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--backend-url", "http://127.0.0.1:1"]
        app.launch()

        XCTAssertTrue(app.outlines["workspace-sidebar"].waitForExistence(timeout: 5))
        app.outlines["workspace-sidebar-top"].descendants(matching: .any)["overview"].firstMatch.click()
        XCTAssertTrue(app.descendants(matching: .any)["native-dashboard"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Reconnect"].waitForExistence(timeout: 15))
    }
}
