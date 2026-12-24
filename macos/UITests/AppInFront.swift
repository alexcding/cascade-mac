import XCTest

/// Someone may be working at the Mac as a test runs, and an app that comes in front takes the test's keys and
/// clicks, and its windows out of what the test can find. So each step has the app in front first.
extension XCUIApplication {
    /// The sidebar as a new install has it, whatever a development build here was left with.
    static let freshSidebar = ["-sidebar.list", "<7b7d>", "-sidebar.hiddenSections", "()", "-sidebar.collapsed", "()"]

    @MainActor func bringToFront() {
        guard state != .runningForeground else { return }
        activate()
        _ = wait(for: .runningForeground, timeout: 3)
    }

    /// Waits for the element with the app kept in front.
    @MainActor func shows(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        repeat {
            bringToFront()
            if element.waitForExistence(timeout: 1) { return true }
        } while Date() < end
        return false
    }

    /// Presses a key in the app, in front.
    @MainActor func press(_ key: String, _ modifiers: XCUIElement.KeyModifierFlags) {
        bringToFront()
        typeKey(key, modifierFlags: modifiers)
    }
}
