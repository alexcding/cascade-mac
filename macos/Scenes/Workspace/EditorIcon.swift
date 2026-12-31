import AppKit

/// An editor's icon, in one colour and tinted as a symbol is wherever it is drawn: Xcode's hammer, a mark made from the editor's own
/// artwork (`<id>-mono.png`, made by `scripts/make-mono-editor-icons.swift`), or a pair of brackets for any other.
@MainActor enum EditorIcon {
    static func image(_ name: String?, side: CGFloat) -> NSImage {
        if name == "xcode", let hammer = NSImage(systemSymbolName: "hammer.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: side * 0.8, weight: .regular)) { return hammer }
        if let name, let mark = load("\(name)-mono")?.copy() as? NSImage {
            mark.size = NSSize(width: side, height: side)
            mark.isTemplate = true
            return mark
        }
        return brackets(side)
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
