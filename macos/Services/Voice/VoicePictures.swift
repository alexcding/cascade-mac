import AppKit
import CoreImage
import WebKit

/// A picture of a terminal or a chat on screen, as the model was sent it.
struct VoicePicture: Equatable, Sendable {
    /// The terminal ("c1") or page ("w2") it is of.
    let id: String
    let file: URL
    /// In pixels: what a place in it is given in.
    let width: Int
    let height: Int
}

/// Pictures of the terminals and chats on screen, taken only when the model asks for one (`look`):
/// what a phrase names is mostly in their text, which costs no wait. Never of the window or of another
/// app: a terminal's own surface is read, and a chat's page draws itself, so neither needs a permission.
@MainActor enum VoicePictures {
    static let key = "voiceControlPictures"
    /// Whether the model may be sent any. On unless switched off in Settings.
    static var allowed: Bool { UserDefaults.standard.object(forKey: key) as? Bool ?? true }
    /// The longest side, in pixels: at a pixel a point a terminal's text is read easily.
    private nonisolated static let longest: CGFloat = 1280
    private nonisolated static let context = CIContext()

    static func take(_ views: [(id: String, view: NSView)]) async -> [VoicePicture] {
        var pictures: [VoicePicture] = []
        for (id, view) in views {
            guard let image = await image(of: view), let picture = write(image, id: id, size: view.bounds.size) else { continue }
            pictures.append(picture)
        }
        return pictures
    }

    static func remove(_ pictures: [VoicePicture]) {
        for picture in pictures { try? FileManager.default.removeItem(at: picture.file) }
    }

    private static func image(of view: NSView) async -> CIImage? {
        if let page = view as? WKWebView {
            let configuration = WKSnapshotConfiguration()
            configuration.afterScreenUpdates = false
            guard let image = try? await page.takeSnapshot(configuration: configuration),
                  let bitmap = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
            return CIImage(cgImage: bitmap)
        }
        // Ghostty draws into a surface it hands its layer.
        guard let contents = view.layer?.contents, CFGetTypeID(contents as CFTypeRef) == IOSurfaceGetTypeID() else { return nil }
        return CIImage(ioSurface: contents as! IOSurfaceRef)
    }

    /// ScreenCaptureKit gives us an immutable frame. Compressing and writing a
    /// full display needn't hold up pointer movement or the call's UI.
    @concurrent static func writeDesktop(_ image: CGImage) async -> VoicePicture? {
        guard !Task.isCancelled else { return nil }
        let frame = CIImage(cgImage: image)
        return write(frame, id: "desktop", size: frame.extent.size)
    }

    /// A JPEG in voice control's own folder, which the backend takes files from; gone once answered.
    nonisolated static func write(_ image: CIImage, id: String, size: CGSize) -> VoicePicture? {
        guard image.extent.width > 0, size.width > 0, size.height > 0 else { return nil }
        let points = min(1, (id == "desktop" ? 1800 : longest) / max(size.width, size.height)) * size.width
        let scale = min(1, points / image.extent.width)
        let small = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let extent = small.extent.integral
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("CascadeVoice", isDirectory: true)
        let file = folder.appendingPathComponent("\(UUID().uuidString).jpg")
        guard let colors = CGColorSpace(name: CGColorSpace.sRGB),
              let data = context.jpegRepresentation(of: small.cropped(to: extent), colorSpace: colors,
                                                    options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.7]) else { return nil }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try data.write(to: file)
        } catch { return nil }
        return VoicePicture(id: id, file: file, width: Int(extent.width), height: Int(extent.height))
    }
}
