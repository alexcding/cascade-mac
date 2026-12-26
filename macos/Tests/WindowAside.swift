import AppKit

extension NSWindow {
    /// Shown for a test that needs its window drawn: on a monitor other than the main one, where there is
    /// one, so it does not come up over what someone is working on.
    func showAside() {
        moveAside()
        orderFrontRegardless()
    }

    /// For a small window whose test waits for what it draws or reads it back: macOS draws none that others cover whole, and
    /// tests run side by side. It stands over the other tests' windows, each in a corner of its own, and leaves the middle to them.
    func showInSight() {
        let screens = NSScreen.screens
        if let screen = (screens.dropFirst().first ?? screens.first)?.visibleFrame {
            Self.inSight += 1
            setFrameOrigin(NSPoint(x: Self.inSight % 2 == 0 ? screen.minX : screen.maxX - frame.width,
                                   y: Self.inSight / 2 % 2 == 0 ? screen.minY : screen.maxY - frame.height))
        }
        level = .floating
        orderFrontRegardless()
    }
    private static var inSight = 0

    /// Moved there, for a test that shows it in its own way.
    func moveAside() {
        if let screen = NSScreen.screens.dropFirst().first?.visibleFrame {
            setFrameOrigin(NSPoint(x: screen.midX - frame.width / 2, y: screen.midY - frame.height / 2))
        }
    }
}
