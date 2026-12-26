import CoreImage
import CoreImage.CIFilterBuiltins
import Metal
import QuartzCore
import Synchronization
import VideoToolbox

/// Keep HEVC prediction state per stream. Synchronous decoding runs on this
/// actor so that callers can associate each decoded image with its own cursor.
actor BrowserVideoDecoder {
    private var session: VTDecompressionSession?
    private var parameters: [Data]?

    func decode(_ frame: RemoteBrowserFrame) throws -> CIImage {
        let sample = try frame.sample()
        guard let format = sample.formatDescription else { throw CocoaError(.coderReadCorrupt) }
        if session == nil || parameters != frame.parameters {
            if let session { VTDecompressionSessionInvalidate(session) }
            session = nil
            let attributes = [kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary
            guard VTDecompressionSessionCreate(allocator: nil, formatDescription: format,
                decoderSpecification: nil, imageBufferAttributes: attributes, outputCallback: nil,
                decompressionSessionOut: &session) == noErr else { throw CocoaError(.coderReadCorrupt) }
            parameters = frame.parameters
        }
        guard let session else { throw CocoaError(.coderReadCorrupt) }
        let output = Mutex<CIImage?>(nil)
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) {
            status, _, pixels, _, _ in
            guard status == noErr, let pixels else { return }
            output.withLock { $0 = CIImage(cvPixelBuffer: pixels) }
        }
        guard status == noErr, let image = output.withLock({ $0 }) else { throw CocoaError(.coderReadCorrupt) }
        return image
    }
}

/// Command-buffer completion only means the GPU finished drawing. Metal's
/// presentation callback identifies the drawable that actually reached the screen.
@MainActor final class BrowserVideoRenderer {
    /// Told once the picture is on screen, or was dropped on its way there.
    typealias Shown = @MainActor @Sendable (Bool) -> Void

    #if targetEnvironment(simulator)
    // The simulator SDK omits MTLDrawable.addPresentedHandler. Present a
    // decoded layer image and check the presentation tree before enabling taps.
    let layer = CALayer()
    private let images = CIContext()

    func show(_ image: CIImage, _ presented: @escaping Shown) throws {
        guard let bitmap = images.createCGImage(image, from: image.extent) else { throw CocoaError(.coderReadCorrupt) }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                for _ in 0..<30 {
                    guard self.layer.contents as AnyObject? === bitmap else { return }
                    if self.layer.presentation()?.contents as AnyObject? === bitmap {
                        presented(true)
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(16))
                }
            }
        }
        layer.contents = bitmap
        CATransaction.commit()
    }
    #else
    let layer = CAMetalLayer()
    private let queue: (any MTLCommandQueue)?
    private let images: CIContext?

    init() {
        let device = MTLCreateSystemDefaultDevice()
        layer.device = device
        layer.framebufferOnly = false
        queue = device?.makeCommandQueue()
        images = device.map { CIContext(mtlDevice: $0) }
    }

    func show(_ image: CIImage, _ presented: @escaping Shown) throws {
        layer.drawableSize = image.extent.size
        guard let images, let commands = queue?.makeCommandBuffer(), let drawable = layer.nextDrawable() else {
            throw CocoaError(.coderReadCorrupt)
        }
        Self.render(image, with: images, to: drawable.texture, commands: commands)
        drawable.addPresentedHandler { shown in
            let made = shown.presentedTime > 0
            Task { @MainActor in presented(made) }
        }
        commands.present(drawable)
        commands.commit()
    }

    /// `texture` is a drawable's. Core Image already turns the image to a drawable's top-left origin, as it
    /// does for no other texture: turned here too, the page stands on its head.
    static func render(_ image: CIImage, with context: CIContext, to texture: any MTLTexture,
                       commands: any MTLCommandBuffer) {
        context.render(image, to: texture, commandBuffer: commands,
                       bounds: image.extent, colorSpace: CGColorSpaceCreateDeviceRGB())
    }
    #endif

    private static let comparing = CIContext()

    /// Whether two pictures look the same around `point`, but for what the encoding makes of them.
    /// `point` and `reach` are in parts of the picture, from its top left.
    func same(_ a: CIImage, _ b: CIImage, near point: CGPoint, within reach: CGFloat) -> Bool {
        let whole = b.extent
        guard a.extent == whole else { return false }
        let area = CGRect(x: whole.minX + point.x * whole.width, y: whole.maxY - point.y * whole.height, width: 0, height: 0)
            .insetBy(dx: -reach * whole.width, dy: -reach * whole.width).intersection(whole)
        let difference = CIFilter.colorAbsoluteDifference(), most = CIFilter.areaMaximum()
        difference.inputImage = a
        difference.inputImage2 = b
        most.inputImage = difference.outputImage
        most.extent = area
        guard let result = most.outputImage else { return false }
        var pixel = [UInt8](repeating: 255, count: 4)
        Self.comparing.render(result, toBitmap: &pixel, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                              format: .RGBA8, colorSpace: nil)
        return pixel.prefix(3).allSatisfy { $0 < 64 }
    }
}
