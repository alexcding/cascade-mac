import AppKit

extension NSWindow {
    /// Shown for a test that needs its window drawn: on a monitor other than the main one, where there is
    /// one, so it does not come up over what someone is working on.
    func showAside() {
        moveAside()
        orderFrontRegardless()
    }

    /// Moved there, for a test that shows it in its own way.
    func moveAside() {
        if let screen = NSScreen.screens.dropFirst().first?.visibleFrame {
            setFrameOrigin(NSPoint(x: screen.midX - frame.width / 2, y: screen.midY - frame.height / 2))
        }
    }
}
