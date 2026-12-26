import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// A photo or a file that goes with a message. It is read and taken to the Mac from when it is picked, so that Send has little to wait for.
@Observable @MainActor
final class DraftFile: Identifiable {
    enum State: Equatable { case sending(Double), there, failed(String) }
    typealias Load = @Sendable () async throws -> Data

    /// The Mac's own limit.
    nonisolated static let limit = 25 * 1024 * 1024
    /// Small enough for a slow network to take each within the time a request has.
    static let piece = 192 * 1024

    let id = UUID()
    /// A photo that stays the PNG it was says so once it is read.
    private(set) var name: String
    private(set) var preview: UIImage?
    private(set) var state = State.sending(0)
    @ObservationIgnored private let load: Load
    @ObservationIgnored private var data: Data?
    @ObservationIgnored private var upload: Task<Void, Never>?

    init(name: String, load: @escaping Load) {
        self.name = name
        self.load = load
    }

    /// Also after a failure: the Mac takes a piece it has had before.
    func send(to mac: PairedMac, through remote: any RemoteServing) {
        upload?.cancel()
        state = .sending(0)
        upload = Task { [weak self, load, id] in
            do {
                var data = self?.data
                if data == nil {
                    let read = try await load()
                    guard read.count <= Self.limit else { throw RemoteError(message: "Files can be up to 25 MB each.") }
                    let small = await Task.detached { Self.scaled(read, to: 240).map(UIImage.init(cgImage:)) }.value
                    if let name = self?.name, name.hasSuffix(".jpg"), read.starts(with: [0x89, 0x50, 0x4E, 0x47]) { self?.name = name.dropLast(3) + "png" }
                    self?.data = read
                    self?.preview = small
                    data = read
                }
                guard let data, let name = self?.name else { return }
                var offset = 0
                repeat {
                    let part = data.dropFirst(offset).prefix(Self.piece)
                    try await Self.again { try await remote.sendFile(on: mac, FilePiece(id: id, name: name, offset: offset, size: data.count, data: Data(part))) }
                    offset += part.count
                    try Task.checkCancellation()
                    self?.state = .sending(data.isEmpty ? 1 : Double(offset) / Double(data.count))
                } while offset < data.count
                self?.state = .there
            } catch {
                if !Task.isCancelled { self?.state = .failed(error.localizedDescription) }
            }
        }
    }

    func cancel() { upload?.cancel() }

    /// Once the Mac has it.
    func arrives() async throws {
        await upload?.value
        if case .failed(let why) = state { throw RemoteError(message: why) }
        guard state == .there else { throw CancellationError() }
    }

    /// A phone changes networks: a piece that got no answer is sent a few times more.
    private static func again(_ send: () async throws -> Void) async throws {
        for wait in [1, 2, 4] {
            do { return try await send() } catch let error as RemoteError where error.unreachable { try await Task.sleep(for: .seconds(wait)) }
        }
        try await send()
    }

    // MARK: Photos

    /// A photo as an agent takes it: upright, no longer than 2048 points, and a JPEG unless it was small and of a kind it reads.
    nonisolated static func photo(_ data: Data) throws -> Data {
        let kind = CGImageSourceCreateWithData(data as CFData, nil).flatMap(CGImageSourceGetType).flatMap { UTType($0 as String) }
        if let kind, [.jpeg, .png].contains(kind), data.count < 1_500_000 { return data }
        let made = NSMutableData()
        guard let image = scaled(data, to: 2048),
              let jpeg = CGImageDestinationCreateWithData(made, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw RemoteError(message: "Couldn’t read this photo.")
        }
        CGImageDestinationAddImage(jpeg, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(jpeg) else { throw RemoteError(message: "Couldn’t read this photo.") }
        return made as Data
    }

    nonisolated static func scaled(_ data: Data, to size: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: size
        ] as CFDictionary)
    }
}
