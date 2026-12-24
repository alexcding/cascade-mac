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
        // A data folder of its own: without one it leaves at once while an installed Cascade is running.
        let data = FileManager.default.temporaryDirectory.appendingPathComponent("cascade-ui-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: data) }
        app.launchArguments = ["--backend-url", "http://127.0.0.1:1", "--data-dir", data.path,
                               // Voice control left on in a debug build would listen to the microphone here.
                               "-voiceControlEnabled", "NO"] + XCUIApplication.freshSidebar + XCUIApplication.besideTheMainScreen
        app.launch()

        XCTAssertTrue(app.shows(app.outlines["workspace-sidebar"], timeout: 5))
        app.outlines["workspace-sidebar-top"].cells["Dashboard"].firstMatch.click()
        XCTAssertTrue(app.shows(app.descendants(matching: .any)["native-dashboard"], timeout: 5))
        XCTAssertTrue(app.shows(app.buttons["Reconnect"], timeout: 15))
    }
}
