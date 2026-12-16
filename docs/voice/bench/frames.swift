import AppKit
// Frames of a window over time: the dashboard, one with an error banner (older), and later plain ones.
let args = CommandLine.arguments
let source = NSImage(contentsOfFile: args[1])!, out = args[2]
let rep = source.representations[0]
let size = NSSize(width: rep.pixelsWide, height: rep.pixelsHigh)
func frame(_ name: String, banner: String?, tint: NSColor?) {
    let image = NSImage(size: size)
    image.lockFocus()
    source.draw(in: NSRect(origin: .zero, size: size))
    if let tint { tint.withAlphaComponent(0.06).setFill(); NSRect(origin: .zero, size: size).fill(using: .sourceAtop) }
    if let banner {
        let box = NSRect(x: 360, y: size.height - 150, width: 820, height: 44)
        NSColor.systemRed.setFill(); NSBezierPath(roundedRect: box, xRadius: 8, yRadius: 8).fill()
        (banner as NSString).draw(at: NSPoint(x: box.minX + 14, y: box.minY + 13),
                                  withAttributes: [.font: NSFont.systemFont(ofSize: 15, weight: .semibold), .foregroundColor: NSColor.white])
    }
    image.unlockFocus()
    let bitmap = NSBitmapImageRep(data: image.tiffRepresentation!)!
    // 0.5 px per point of a window this wide: the dynamic rule.
    let width = Int(size.width * 0.5), height = Int(size.height * 0.5)
    let small = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
                                 hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: small)
    bitmap.draw(in: NSRect(x: 0, y: 0, width: width, height: height))
    NSGraphicsContext.restoreGraphicsState()
    try! small.representation(using: .jpeg, properties: [.compressionFactor: 0.6])!.write(to: URL(fileURLWithPath: out + "/" + name))
}
frame("f1.jpg", banner: nil, tint: nil)
frame("f2.jpg", banner: "Build failed: no provisioning profile matches com.example.tvplayer", tint: nil)
frame("f3.jpg", banner: nil, tint: .systemBlue)
frame("f4.jpg", banner: nil, tint: .systemGreen)
