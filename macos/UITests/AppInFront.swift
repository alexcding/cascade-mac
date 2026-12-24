import XCTest

/// Someone may be working at the Mac as a test runs, and an app that comes in front takes the test's keys and
/// clicks, and its windows out of what the test can find. So each step has the app in front first.
extension XCUIApplication {
    /// The sidebar as a new install has it, whatever a development build here was left with.
    static let freshSidebar = ["-sidebar.list", "<7b7d>", "-sidebar.hiddenSections", "()", "-sidebar.collapsed", "()"]

    /// The main window on a monitor other than the main one, where there is one, so that a test does not
    /// cover what someone is working on, nor their windows it. With one monitor, wherever it opens.
    @MainActor static var besideTheMainScreen: [String] {
        guard let screen = NSScreen.screens.dropFirst().first?.visibleFrame else { return [] }
        let size = CGSize(width: min(1200, screen.width), height: min(720, screen.height))
        let numbers = [screen.midX - size.width / 2, screen.midY - size.height / 2, size.width, size.height,
                       screen.minX, screen.minY, screen.width, screen.height]
        // The space it begins with: a value that began with the minus of a monitor to the left would be read as another setting.
        return ["-NSWindow Frame CascadeNativeMain", " " + numbers.map { String(Int($0)) }.joined(separator: " ") + " "]
    }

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
}
