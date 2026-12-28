import AppKit

/// An editor's icon in the toolbar: our artwork, the installed app's own, or a pair of brackets.
@MainActor enum EditorIcon {
    static func image(_ name: String?, side: CGFloat) -> NSImage {
        if name == "xcode" { return xcode(side) }
        return name.flatMap { load($0) ?? InstalledAppIcon.image(forEditor: $0) } ?? brackets(side)
    }

    /// Xcode's own activity-view tile: it draws a hammer symbol on a blue rounded square with an
    /// inset hairline, not a bitmap, so this is the same composition from the public symbol. The
    /// tile takes the theme's accent; the white is the artwork's own ink, as in the bundled brand PNGs.
    private static func xcode(_ side: CGFloat) -> NSImage {
        NSImage(size: NSSize(width: side, height: side), flipped: false) { bounds in
            Theme.palette.accent.nsColor.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: side * 0.23, yRadius: side * 0.23).fill()
            let line = max(1, side * 0.045), inner = bounds.insetBy(dx: side * 0.1 + line / 2, dy: side * 0.1 + line / 2)
            NSColor.white.withAlphaComponent(0.55).setStroke()
            let edge = NSBezierPath(roundedRect: inner, xRadius: side * 0.13, yRadius: side * 0.13)
            edge.lineWidth = line
            edge.stroke()
            if let hammer = NSImage(systemSymbolName: "hammer.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: side * 0.5, weight: .medium).applying(.init(paletteColors: [.white]))) {
                hammer.draw(in: NSRect(x: bounds.midX - hammer.size.width / 2, y: bounds.midY - hammer.size.height / 2, width: hammer.size.width, height: hammer.size.height))
            }
            return true
        }
    }

    private static func brackets(_ side: CGFloat) -> NSImage {
        let image = NSImage(size: NSSize(width: side, height: side), flipped: true) { bounds in
            let path = NSBezierPath(), scale = side / 24
            for points in [[(9, 17), (4, 12), (9, 7)], [(15, 7), (20, 12), (15, 17)]] as [[(CGFloat, CGFloat)]] {
                path.move(to: NSPoint(x: points[0].0 * scale, y: points[0].1 * scale))
                points.dropFirst().forEach { path.line(to: NSPoint(x: $0.0 * scale, y: $0.1 * scale)) }
            }
            path.lineWidth = 1.8 * scale
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            path.stroke()
            return true
        }
        image.isTemplate = true
        return image
    }

    /// Read once per name, a miss too: the artwork is the app's own and does not change while it runs.
    private static var loaded: [String: NSImage?] = [:]

    private static func load(_ name: String) -> NSImage? {
        if let image = loaded[name] { return image }
        let image = read(name)
        loaded[name] = image
        return image
    }

    private static func read(_ name: String) -> NSImage? {
        let filename = "\(name).png"
        let bundled = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Resources/CascadeImages")
            .appendingPathComponent(filename)
        if let image = NSImage(contentsOf: bundled) { return image }

        // Xcode development builds do not run the packaging script, so resolve the
        // same committed artwork from the checkout while iterating.
        var directory = URL(fileURLWithPath: #filePath)
        for _ in 0..<8 {
            directory.deleteLastPathComponent()
            let candidate = directory.appendingPathComponent("macos/Resources/ProviderImages")
                .appendingPathComponent(filename)
            if let image = NSImage(contentsOf: candidate) { return image }
        }
        return nil
    }
}

/// The installed IDE's own icon, as Finder and the Dock draw it, for an IDE with no artwork of ours:
/// found by its bundle ID wherever LaunchServices knows it, else by the name `open -a` opens it by
/// (`ExternalTool.editors`). A miss is kept for a minute, so the toolbar's redraws do not look
/// again each time and an IDE installed later is still found.
@MainActor enum InstalledAppIcon {
    private static var found: [String: NSImage] = [:]
    private static var missed: [String: Date] = [:]

    static func image(forEditor id: String) -> NSImage? {
        if let image = found[id] { return image }
        if let missed = missed[id], Date().timeIntervalSince(missed) < 60 { return nil }
        guard let tool = ExternalTool.editors.first(where: { $0.id == id }),
              let url = tool.bundleID.flatMap(NSWorkspace.shared.urlForApplication(withBundleIdentifier:))
                ?? location(of: tool.application) else { missed[id] = Date(); return nil }
        missed[id] = nil
        let image = NSWorkspace.shared.icon(forFile: url.path)
        found[id] = image
        return image
    }

    /// At a menu item's size: a menu draws an image as large as it says it is.
    static func menuImage(forEditor id: String?) -> NSImage? {
        guard let id, let icon = image(forEditor: id)?.copy() as? NSImage else { return nil }
        icon.size = NSSize(width: 16, height: 16)
        return icon
    }

    private static func location(of application: String) -> URL? {
        let folders = [URL(fileURLWithPath: "/Applications"),
                       FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications"),
                       URL(fileURLWithPath: "/System/Applications")]
        return folders.map { $0.appendingPathComponent("\(application).app") }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }
}
