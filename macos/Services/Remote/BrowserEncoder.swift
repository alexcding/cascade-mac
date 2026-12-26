import CoreGraphics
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
    private var previous: CVPixelBuffer?
    private var lowData = false

    // Exact comparison avoids both video traffic and unnecessary keyframes
    // while reading a static page. Ignore the row padding.
    private func matches(_ buffer: CVPixelBuffer, in area: CGRect) -> Bool {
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
    // `point` is in parts of the picture, `reach` in its pixels.
    func stillShows(_ image: CGImage, near point: CGPoint, within reach: CGFloat) throws -> Bool {
        let width = min(2048, image.width) & ~1, height = min(2048, image.height) & ~1
        guard previous != nil, size == CGSize(width: width, height: height) else { return false }
        let area = CGRect(x: point.x * CGFloat(width), y: point.y * CGFloat(height), width: 0, height: 0)
            .insetBy(dx: -reach, dy: -reach).integral.intersection(CGRect(origin: .zero, size: size))
        return try pixels(image, width: width, height: height, unless: area) == nil
    }

    /// Nil when `area` is as it was in the last picture.
    private func pixels(_ image: CGImage, width: Int, height: Int, unless area: CGRect?) throws -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        guard let session, let pool = VTCompressionSessionGetPixelBufferPool(session),
              CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let buffer else { throw Self.failed }
        do {
            guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { throw Self.failed }
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            guard let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height,
                    bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
            else { throw Self.failed }
            context.setBlendMode(.copy)
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            if let area, matches(buffer, in: area) { return nil }
        }
        return buffer
    }

    func encode(_ image: CGImage, reset: Bool, lowData: Bool, skipIdentical: Bool) throws -> Packet? {
        let width = min(2048, image.width) & ~1
        let height = min(2048, image.height) & ~1
        let dimensions = CGSize(width: width, height: height)
        guard width > 0, height > 0 else { throw Self.failed }
        let rate: Int32 = lowData ? 6 : 10
        if reset || size != dimensions || session == nil || self.lowData != lowData {
            previous = nil
            self.lowData = lowData
            if let session { VTCompressionSessionInvalidate(session) }
            session = nil
            let attributes = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA] as CFDictionary
            guard VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
                    codecType: kCMVideoCodecType_HEVC, encoderSpecification: nil, imageBufferAttributes: attributes,
                    compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &session) == noErr,
                  let session else { throw Self.failed }
            let settings: [CFString: Any] = [
                kVTCompressionPropertyKey_RealTime: true,
                kVTCompressionPropertyKey_AllowFrameReordering: false,
                kVTCompressionPropertyKey_ExpectedFrameRate: rate,
                kVTCompressionPropertyKey_AverageBitRate: lowData ? 650_000 : 2_500_000,
                // Every stream starts on one and a lost picture asks for another: more would only be weight.
                kVTCompressionPropertyKey_MaxKeyFrameInterval: 300
            ]
            guard VTSessionSetProperties(session, propertyDictionary: settings as CFDictionary) == noErr else { throw Self.failed }
            size = dimensions
        }
        guard let session else { throw Self.failed }
        guard let buffer = try pixels(image, width: width, height: height,
                                      unless: skipIdentical ? CGRect(origin: .zero, size: dimensions) : nil) else { return nil }
        sequence += 1
        let time = CMTime(value: sequence, timescale: rate)
        let result = Mutex<Packet?>(nil)
        let code = VTCompressionSessionEncodeFrame(session, imageBuffer: buffer, presentationTimeStamp: time,
            duration: CMTime(value: 1, timescale: rate), frameProperties: nil, infoFlagsOut: nil) { status, _, sample in
            guard status == noErr, let sample, let format = sample.formatDescription,
                  let bytes = try? sample.dataBuffer?.dataBytes(), bytes.count <= 4 * 1024 * 1024 else { return }
            result.withLock { $0 = Packet(data: bytes, parameters: Array(format.parameterSets)) }
        }
        guard code == noErr, VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: time) == noErr,
              let packet = result.withLock({ $0 }) else { throw Self.failed }
        previous = buffer
        return packet
    }
}
