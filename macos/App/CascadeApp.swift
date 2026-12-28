import AppKit

/// The app starts as AppKit's: the delegate makes the main window, the menu bar (`MainMenu`) and Settings.
@main enum CascadeApp {
    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        // The application holds it weakly.
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
