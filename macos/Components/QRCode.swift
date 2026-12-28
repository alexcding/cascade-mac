import AppKit
import CoreImage.CIFilterBuiltins

/// `text` as a QR code. Always black on white with its quiet margin, whatever the theme: a camera reads it.
final class QRCode: NSView {
    var text = "" { didSet { if text != oldValue { image = Self.make(text); needsDisplay = true } } }
    private var image: CGImage?

    init(side: CGFloat, label: String) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([widthAnchor.constraint(equalToConstant: side), heightAnchor.constraint(equalToConstant: side)])
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel(label)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private static func make(_ text: String) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        // A pairing link is long: more correction makes its squares too small to read off a screen.
        filter.correctionLevel = "L"
        return filter.outputImage.flatMap { CIContext().createCGImage($0, from: $0.extent) }
    }
    override func draw(_ dirtyRect: NSRect) {
        guard let image, let context = NSGraphicsContext.current?.cgContext else { return }
        NSColor.white.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
        context.interpolationQuality = .none
        context.draw(image, in: bounds.insetBy(dx: 10, dy: 10))
    }
}
