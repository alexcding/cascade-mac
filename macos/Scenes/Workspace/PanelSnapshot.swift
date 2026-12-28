import AppKit
import CoreImage
import WebKit

/// A paired device's view of the panel, seen here too. A local window may clip or scroll the viewport but never lays
/// out the shared content at a different size. Closing the pane leaves the stream up.
final class LockedPanelView: NSView {
    private let viewport: BrowserViewport
    private let scroll = NSScrollView()

    init(viewport: BrowserViewport) {
        self.viewport = viewport
        super.init(frame: .zero)
        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: "rectangle.connected.to.line.below", accessibilityDescription: nil)
        icon.contentTintColor = .secondaryLabelColor
        icon.symbolConfiguration = .init(textStyle: .caption1)
        let label = NSTextField(labelWithString: String(localized: "Sized for remote device"))
        label.font = .preferredFont(forTextStyle: .caption1)
        label.textColor = .secondaryLabelColor
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let bar = NSStackView()
        bar.edgeInsets = NSEdgeInsets(top: 6, left: 6, bottom: 6, right: 6)
        bar.addView(icon, in: .leading)
        bar.addView(label, in: .leading)
        bar.addView(PressButton(String(localized: "End Remote View")) { viewport.end() }, in: .trailing)
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        for part in [bar, scroll] {
            part.translatesAutoresizingMaskIntoConstraints = false
            addSubview(part)
        }
        let foot = scroll.bottomAnchor.constraint(equalTo: bottomAnchor), end = bar.trailingAnchor.constraint(equalTo: trailingAnchor)
        [foot, end].forEach { $0.priority = .defaultHigh }
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: topAnchor), bar.leadingAnchor.constraint(equalTo: leadingAnchor), end,
            bar.heightAnchor.constraint(equalToConstant: 36).belowRequired,
            scroll.topAnchor.constraint(equalTo: bar.bottomAnchor), scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.widthAnchor.constraint(equalTo: widthAnchor), foot,
        ])
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { viewport.detach(from: scroll) } else { viewport.attach(to: scroll) }
    }
}

/// Only the task's content view. WebKit and Rune draw in separate layers
/// that AppKit's normal bitmap cache cannot include.
@MainActor enum PanelSnapshot {
    private static let images = CIContext()

    static func capture(_ root: NSView, scale: CGFloat) async throws -> CGImage {
        root.layoutSubtreeIfNeeded()
        let bounds = root.bounds
        let width = Int(bounds.width * scale), height = Int(bounds.height * scale)
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0),
              let canvas = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw CocoaError(.coderReadCorrupt) }
        bitmap.size = bounds.size
        root.cacheDisplay(in: bounds, to: bitmap)
        let area = CGRect(x: 0, y: 0, width: width, height: height)
        canvas.setFillColor(NSColor.windowBackgroundColor.cgColor)
        canvas.fill(area)
        if let base = bitmap.cgImage { canvas.draw(base, in: area) }
        func rect(_ view: NSView, _ r: CGRect) -> CGRect {
            let frame = root.convert(r, from: view)
            return CGRect(x: frame.minX * scale, y: (root.isFlipped ? bounds.maxY - frame.maxY : frame.minY) * scale,
                          width: frame.width * scale, height: frame.height * scale)
        }
        // Clip to ancestors inside the task only. visibleRect would also clip
        // to the Mac's local scroll view, which can be smaller than the receiver.
        func overlay(_ view: NSView, within region: CGRect) async throws {
            guard !view.isHidden, view.alphaValue > 0 else { return }
            let frame = rect(view, view.bounds), clip = region.intersection(frame)
            guard !clip.isEmpty else { return }
            let image: CGImage?
            if let terminal = view as? WorkspaceTerminalView {
                image = await terminal.capture()
            } else if let web = view as? WKWebView {
                let config = WKSnapshotConfiguration()
                config.afterScreenUpdates = false
                let snapshot = try await web.takeSnapshot(configuration: config)
                image = snapshot.cgImage(forProposedRect: nil, context: nil, hints: nil)
            } else if let contents = view.layer?.contents, CFGetTypeID(contents as CFTypeRef) == IOSurfaceGetTypeID() {
                let surface = CIImage(ioSurface: contents as! IOSurfaceRef)
                image = images.createCGImage(surface, from: surface.extent)
            } else {
                for child in view.subviews { try await overlay(child, within: clip) }
                return
            }
            guard let image, view.isDescendant(of: root) else { return }
            canvas.saveGState()
            canvas.clip(to: clip)
            canvas.draw(image, in: frame)
            canvas.restoreGState()
        }
        try await overlay(root, within: area)
        guard let result = canvas.makeImage() else { throw CocoaError(.coderReadCorrupt) }
        return result
    }
}
