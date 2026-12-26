import CoreGraphics
import CoreImage
import CoreMedia
import Foundation
import Synchronization
import VideoToolbox

/// One encoder per live viewport. Resizing or losing a packet starts a fresh
/// prediction chain. CompleteFrames and pixel conversion run off the UI actor.
actor BrowserEncoder {
    struct Packet: Sendable {
        let data: Data
        let parameters: [Data]
    }

    private var session: VTCompressionSession?
    private var size = CGSize.zero
    private var sequence: Int64 = 0
    /// The last pictures, the newest last: a phone that is pushed them taps on one a few before it.
    private var recent = [(id: String, pixels: CVPixelBuffer)]()
    /// As many as may be on their way at once (`AWAY` in `flow.rs`), and the one under the finger.
    static let kept = 13
    private var lowData = false

    // Exact comparison avoids both video traffic and unnecessary keyframes
    // while reading a static page. Ignore the row padding.
    private func matches(_ buffer: CVPixelBuffer, _ previous: CVPixelBuffer?, in area: CGRect) -> Bool {
        guard let previous, CVPixelBufferLockBaseAddress(previous, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(previous, .readOnly) }
        guard let a = CVPixelBufferGetBaseAddress(previous), let b = CVPixelBufferGetBaseAddress(buffer) else { return false }
        let strideA = CVPixelBufferGetBytesPerRow(previous), strideB = CVPixelBufferGetBytesPerRow(buffer)
        let left = Int(area.minX) * 4, width = Int(area.width) * 4
        for row in Int(area.minY)..<Int(area.maxY) where memcmp(a + row * strideA + left, b + row * strideB + left, width) != 0 { return false }
        return true
    }

    private static let failed = BackendError.operation(String(localized: "Could not encode the browser as HEVC."))

    // Compare the same uncompressed pixels used for the last video sample.
    // A failed check must not advance the HEVC prediction chain.
    // Only what is under the finger counts: a clock elsewhere on the page is no reason to refuse a tap.
    // `point` is in parts of the picture, `reach` in its pixels; `seen` is the picture, or the last one.
    func stillShows(_ image: CGImage, near point: CGPoint, within reach: CGFloat, seen: String? = nil) throws -> Bool {
        let (width, height) = Self.fit(image)
        let then = seen == nil ? recent.last : recent.last { $0.id == seen }
        guard let then, size == CGSize(width: width, height: height) else { return false }
        let area = CGRect(x: point.x * CGFloat(width), y: point.y * CGFloat(height), width: 0, height: 0)
            .insetBy(dx: -reach, dy: -reach).integral.intersection(CGRect(origin: .zero, size: size))
        return try pixels(image, width: width, height: height, unless: area, isAsIn: then.pixels) == nil
    }

    /// What a viewer takes at the most, in proportion.
    private static func fit(_ image: CGImage) -> (width: Int, height: Int) {
        let scale = min(1, 2048 / Double(max(image.width, image.height, 1)))
        return (Int((Double(image.width) * scale).rounded()) & ~1, Int((Double(image.height) * scale).rounded()) & ~1)
    }
    private static let scaling = CIContext()

    /// Nil when `area` is as it was in `then`.
    private func pixels(_ image: CGImage, width: Int, height: Int, unless area: CGRect?, isAsIn then: CVPixelBuffer?) throws -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        guard let session, let pool = VTCompressionSessionGetPixelBufferPool(session),
              CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let buffer else { throw Self.failed }
        // A picture copied as it is takes a fifth of a millisecond at an iPad's size. Its colours turned into another
        // space take ten, and scaled on the CPU twenty.
        let space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpaceCreateDeviceRGB()
        let scale = Double(width) / Double(image.width)
        // At its own size, but for an odd last row or column.
        let own = image.width - width <= 1 && image.height - height <= 1
        if !own {
            Self.scaling.render(CIImage(cgImage: image).transformed(by: .init(scaleX: scale, y: Double(height) / Double(image.height)), highQualityDownsample: true),
                                to: buffer, bounds: CGRect(x: 0, y: 0, width: width, height: height), colorSpace: space)
        }
        do {
            guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { throw Self.failed }
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            if own {
                guard let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height,
                        bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: space,
                        bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
                else { throw Self.failed }
                context.setBlendMode(.copy)
                context.interpolationQuality = .none
                // At its own size, an odd last row or column left out.
                context.draw(image, in: CGRect(x: 0, y: height - image.height, width: image.width, height: image.height))
            }
            if let area, matches(buffer, then, in: area) { return nil }
        }
        return buffer
    }

    /// Nil when there is nothing new to send. `live`: as many as 60 a second rather than one for each request. A picture has the same room either way.
    func encode(_ image: CGImage, as id: String = "", reset: Bool, lowData: Bool, live: Bool = false, skipIdentical: Bool) throws -> Packet? {
        let (width, height) = Self.fit(image)
        let dimensions = CGSize(width: width, height: height)
        guard width > 0, height > 0 else { throw Self.failed }
        let rate: Int32 = lowData ? 6 : live ? 60 : 10
        if reset || size != dimensions || session == nil || self.lowData != lowData {
            recent = []
            self.lowData = lowData
            if let session { VTCompressionSessionInvalidate(session) }
            session = nil
            let attributes = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA] as CFDictionary
            // Made for a call: half the size for the same picture, and a little sooner. It leaves out a picture that is over its share.
            let calls = live && !lowData ? [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true] as CFDictionary : nil
            guard VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
                    codecType: kCMVideoCodecType_HEVC, encoderSpecification: calls, imageBufferAttributes: attributes,
                    compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &session) == noErr,
                  let session else { throw Self.failed }
            let settings: [CFString: Any] = [
                kVTCompressionPropertyKey_RealTime: true,
                kVTCompressionPropertyKey_AllowFrameReordering: false,
                kVTCompressionPropertyKey_ExpectedFrameRate: rate,
                kVTCompressionPropertyKey_AverageBitRate: lowData ? 650_000 : Int(rate) * 250_000,
                // Every stream starts on one and a lost picture asks for another: more would only be weight.
                kVTCompressionPropertyKey_MaxKeyFrameInterval: 300
            ]
            guard VTSessionSetProperties(session, propertyDictionary: settings as CFDictionary) == noErr else { throw Self.failed }
            size = dimensions
        }
        guard let session else { throw Self.failed }
        guard let buffer = try pixels(image, width: width, height: height,
                                      unless: skipIdentical ? CGRect(origin: .zero, size: dimensions) : nil,
                                      isAsIn: recent.last?.pixels) else { return nil }
        sequence += 1
        let time = CMTime(value: sequence, timescale: rate)
        let result = Mutex<Packet?>(nil), leftOut = Mutex(false)
        let code = VTCompressionSessionEncodeFrame(session, imageBuffer: buffer, presentationTimeStamp: time,
            duration: CMTime(value: 1, timescale: rate), frameProperties: nil, infoFlagsOut: nil) { status, flags, sample in
            if flags.contains(.frameDropped) { leftOut.withLock { $0 = true } }
            guard status == noErr, let sample, let format = sample.formatDescription,
                  let bytes = try? sample.dataBuffer?.dataBytes(), bytes.count <= 4 * 1024 * 1024 else { return }
            result.withLock { $0 = Packet(data: bytes, parameters: Array(format.parameterSets)) }
        }
        guard code == noErr, VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: time) == noErr else { throw Self.failed }
        guard let packet = result.withLock({ $0 }) else {
            // As if nothing had changed: the page is looked at again in a moment, and is not taken for one the phone has.
            if !reset, leftOut.withLock({ $0 }) { return nil }
            throw Self.failed
        }
        recent = recent.suffix(live ? Self.kept - 1 : 0) + [(id, buffer)]
        return packet
    }
}
