import AppKit
import CoreImage
import SwiftUI
import WebKit

/// A local window may clip or scroll the viewport but never lays out the
/// shared content at a different size. Closing the pane leaves the stream up.
struct LockedPanelSurface: NSViewRepresentable {
    let viewport: BrowserViewport
    func makeCoordinator() -> BrowserViewport { viewport }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        viewport.attach(to: scroll)
        return scroll
    }
    func updateNSView(_ view: NSScrollView, context: Context) {}
    static func dismantleNSView(_ view: NSScrollView, coordinator: BrowserViewport) {
        coordinator.detach(from: view)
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
