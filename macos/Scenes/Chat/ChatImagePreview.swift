import AppKit
import ImageIO

/// A chat owns one preview. No source is opened as a URL or handed to another application.
@MainActor final class ChatImagePreview: NSPanel {
    private final class Canvas: NSScrollView {
        override func layout() {
            super.layout()
            if documentView?.frame.size != contentSize { documentView?.setFrameSize(contentSize) }
        }
    }
    let scroll: NSScrollView = Canvas()
    private let picture = NSImageView()
    private var loading: Task<Void, Never>?

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 820, height: 540),
                   styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        minSize = NSSize(width: 340, height: 220)
        scroll.allowsMagnification = true
        scroll.minMagnification = 1
        scroll.maxMagnification = 16
        scroll.hasHorizontalScroller = true
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        picture.imageScaling = .scaleProportionallyDown
        scroll.documentView = picture
        contentView = scroll
        let buttons = NSSegmentedControl(labels: ["−", "Fit", "+"], trackingMode: .momentary, target: self, action: #selector(changeZoom))
        buttons.setToolTip("Zoom out", forSegment: 0)
        buttons.setToolTip("Fit to window", forSegment: 1)
        buttons.setToolTip("Zoom in", forSegment: 2)
        buttons.sizeToFit()
        let controls = NSTitlebarAccessoryViewController()
        controls.layoutAttribute = .right
        let bar = NSView(frame: NSRect(x: 0, y: 0, width: buttons.frame.width + 12, height: buttons.frame.height))
        bar.addSubview(buttons)
        controls.view = bar
        addTitlebarAccessoryViewController(controls)
        center()
    }

    func show(_ source: String, folder: String) {
        loading?.cancel()
        let opening = !isVisible
        title = "Image Preview"
        picture.image = nil
        scroll.magnification = 1
        makeKeyAndOrderFront(nil)
        loading = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { Self.load(source, folder: folder) }.value
            guard !Task.isCancelled, let self else { return }
            guard let (name, image) = result else {
                title = "Image unavailable"
                picture.image = NSImage(systemSymbolName: "photo.badge.exclamationmark", accessibilityDescription: title)
                return
            }
            title = name
            let size = NSSize(width: image.width, height: image.height)
            picture.image = NSImage(cgImage: image, size: size)
            if opening, let screen = screen?.visibleFrame {
                let scale = min(1, min(1040, screen.width * 0.8) / size.width, screen.height * 0.8 / size.height)
                setContentSize(NSSize(width: max(340, size.width * scale), height: max(220, size.height * scale)))
                center()
            }
        }
    }

    nonisolated static func load(_ source: String, folder: String) -> (String, CGImage)? {
        let name: String
        let input: CGImageSource?
        if source.hasPrefix("data:image/"), let separator = source.range(of: ";base64,"),
           let bytes = Data(base64Encoded: String(source[separator.upperBound...])) {
            name = "Image Preview"
            input = CGImageSourceCreateWithData(bytes as CFData, nil)
        } else {
            guard let path = ChatFileAccess.confined(source, to: folder) else { return nil }
            let url = URL(fileURLWithPath: path)
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { return nil }
            name = url.lastPathComponent
            input = CGImageSourceCreateWithURL(url as CFURL, nil)
        }
        // Bound the decoded bitmap even when a file has changed since the conversation was drawn.
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: 6144]
        guard let input, let image = CGImageSourceCreateThumbnailAtIndex(input, 0, options as CFDictionary) else { return nil }
        return (name, image)
    }

    @objc private func changeZoom(_ sender: NSSegmentedControl) {
        switch sender.selectedSegment {
        case 0: scroll.magnification = max(scroll.minMagnification, scroll.magnification / 2)
        case 1: scroll.magnification = 1
        case 2: scroll.magnification = min(scroll.maxMagnification, scroll.magnification * 2)
        default: break
        }
    }

    override func cancelOperation(_ sender: Any?) { close() }
    override func close() {
        loading?.cancel()
        picture.image = nil
        super.close()
    }
}
