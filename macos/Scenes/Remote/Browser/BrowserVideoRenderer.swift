import CoreImage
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
    #if targetEnvironment(simulator)
    // The simulator SDK omits MTLDrawable.addPresentedHandler. Present a
    // decoded layer image and check the presentation tree before enabling taps.
    let layer = CALayer()
    private let images = CIContext()

    func show(_ image: CIImage, presented: @escaping @MainActor @Sendable () -> Void) throws {
        guard let bitmap = images.createCGImage(image, from: image.extent) else { throw CocoaError(.coderReadCorrupt) }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                for _ in 0..<30 {
                    guard self.layer.contents as AnyObject? === bitmap else { return }
                    if self.layer.presentation()?.contents as AnyObject? === bitmap {
                        presented()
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

    func show(_ image: CIImage, presented: @escaping @MainActor @Sendable () -> Void) throws {
        layer.drawableSize = image.extent.size
        guard let images, let commands = queue?.makeCommandBuffer(), let drawable = layer.nextDrawable() else {
            throw CocoaError(.coderReadCorrupt)
        }
        Self.render(image, with: images, to: drawable.texture, commands: commands)
        drawable.addPresentedHandler { shown in
            guard shown.presentedTime > 0 else { return }
            Task { @MainActor in presented() }
        }
        commands.present(drawable)
        commands.commit()
    }

    static func render(_ image: CIImage, with context: CIContext, to texture: any MTLTexture,
                       commands: any MTLCommandBuffer) {
        // A Metal texture starts at the top left. Core Image starts at the bottom left.
        context.render(image.oriented(.downMirrored), to: texture, commandBuffer: commands,
                       bounds: image.extent, colorSpace: CGColorSpaceCreateDeviceRGB())
    }
    #endif
}
