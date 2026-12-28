import AppKit

private typealias WindowCapture = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?

extension NSWindow {
    /// What the window server shows of this window, glass and all, written to the temporary folder as `cascade-<name>.png` to look at.
    @MainActor @discardableResult func picture(_ name: String) -> NSBitmapImageRep? {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage"),
              let image = unsafeBitCast(symbol, to: WindowCapture.self)(.null, CGWindowListOption.optionIncludingWindow.rawValue, UInt32(windowNumber), 1)?
                .takeRetainedValue() else { return nil }
        let bitmap = NSBitmapImageRep(cgImage: image)
        try? bitmap.representation(using: .png, properties: [:])?
            .write(to: FileManager.default.temporaryDirectory.appendingPathComponent("cascade-\(name).png"))
        return bitmap
    }

    /// A window for a view test, on another monitor where there is one.
    @MainActor static func aside(_ content: NSView, width: CGFloat, height: CGFloat) -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        content.fill(window.contentView!)
        window.showAside()
        return window
    }
}

extension NSView {
    /// The first view under this one that `matches`.
    func first<Found: NSView>(_ type: Found.Type, where matches: @escaping (Found) -> Bool = { _ in true }) -> Found? {
        if let found = self as? Found, matches(found) { return found }
        return subviews.lazy.compactMap { $0.first(type, where: matches) }.first
    }
    func button(_ identifier: String) -> NSButton? {
        first(NSButton.self) { $0.accessibilityIdentifier() == identifier || $0.cell?.accessibilityIdentifier() == identifier }
    }
}

/// Lets the main queue run until `done`, thirty seconds at most: the whole suite runs at once, and a busy Mac is slow to come round.
@MainActor func settle(until done: () -> Bool) async throws {
    let end = Date().addingTimeInterval(30)
    while !done(), Date() < end { try await Task.sleep(for: .milliseconds(10)) }
}
