import AppKit
import Network
import Testing
import VideoToolbox

/// A paired Mac's simulator over a real socket: its video is shown, and the mouse and a trackpad touch it in its own points.
@MainActor @Test(.timeLimit(.minutes(1))) func aPairedMacsSimulatorIsShownAndTouchedFromHere() async throws {
    let path = "/tmp/cascade-sim-\(UUID().uuidString.prefix(8)).sock"
    defer { try? FileManager.default.removeItem(atPath: path) }
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .unix(path: path)
    let listener = try NWListener(using: parameters)
    let (accepted, accepts) = AsyncStream<NWConnection>.makeStream()
    listener.newConnectionHandler = { $0.start(queue: .main); accepts.yield($0) }
    listener.start(queue: .main)
    defer { listener.cancel() }

    var opened = 0, panels = 0
    let refuse = [true, false]
    let view = RemoteSimulatorView(task: "s", open: { task, show in
        #expect(task == "s" && show == .simulator)
        defer { opened += 1 }
        let none = refuse[min(opened, 1)]
        return RemoteLine(opening: { none ? .init(refused: 409) : .init(socket: path) })
    }, panel: { panels += 1; return NSView() })
    view.frame = NSRect(x: 0, y: 0, width: 400, height: 400)
    let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = view
    defer { window.contentView = nil; window.close() }
    view.layoutSubtreeIfNeeded()
    let glass = try #require(view.subviews.compactMap { $0 as? RemoteSimulatorView.Glass }.first)
    func until(_ met: () -> Bool) async throws {
        for _ in 0..<800 where !met() { try await Task.sleep(for: .milliseconds(10)) }
        try #require(met())
    }
    // With none open there, the tab as that Mac draws it, where one can be picked; then the device itself.
    try await until { panels == 1 && glass.isHidden }
    var connections = accepted.makeAsyncIterator()
    let there = try #require(await connections.next())
    func send(_ record: Data) { there.send(content: withUnsafeBytes(of: UInt32(record.count).littleEndian) { Data($0) } + record, completion: .idempotent) }
    let heard = Heard()
    heard.hear(there)
    // Half as wide as it is tall: 200 by 400 in the middle of the view.
    send(Data(#"{"type":"device.frame.geometry","geometry":{"pointWidth":100,"pointHeight":200}}"#.utf8))
    send(Data([0x46, 0x53, 1, 1] + [UInt8](repeating: 0, count: 12) + [1, 0x41]) + (try picture(width: 128, height: 256)))
    try await until { !glass.isHidden && glass.alphaValue == 1 && heard.words.contains { $0["shown"] != nil } }
    #expect(view.subviews.count == 2, "the panel gives way to it")

    func mouse(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: 400 - y), modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                        context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    }
    var touches: [String] {
        heard.words.filter { $0["type"]?.string == "device.frame.touch" }.map { word in
            let at = ["x", "y"].map { String(Int((word[$0]?.number ?? -1).rounded())) }
            return "\(word["phase"]?.string ?? "") \(at.joined(separator: ","))"
        }
    }
    // Beside the device there is nothing to touch.
    glass.mouseDown(with: try mouse(.leftMouseDown, 20, 100)); glass.mouseUp(with: try mouse(.leftMouseUp, 20, 100))
    glass.mouseDown(with: try mouse(.leftMouseDown, 200, 100))
    glass.mouseDragged(with: try mouse(.leftMouseDragged, 200, 300))
    // Let go outside, it is lifted at the edge.
    glass.mouseUp(with: try mouse(.leftMouseUp, 390, 300))
    try await until { touches.count >= 4 }
    #expect(touches == ["down 50,50", "move 50,150", "move 99,150", "up 99,150"])
    // Two fingers drag it; past its edge they begin again where they did.
    heard.words = []
    glass.drag(by: CGSize(width: 0, height: -100), at: CGPoint(x: 200, y: 200))
    glass.drag(by: CGSize(width: 0, height: -150), at: CGPoint(x: 200, y: 200))
    // Left while the finger is down, it is lifted there before the line ends.
    window.contentView = NSView()
    try await until { touches.last?.hasPrefix("up") == true && touches.count >= 6 }
    #expect(touches == ["down 50,100", "move 50,50", "up 50,50", "down 50,100", "move 50,25", "up 50,25"])
}

/// What the viewer says, in order.
@MainActor private final class Heard {
    var words = [JSONValue]()
    func hear(_ line: NWConnection) {
        line.receive(minimumIncompleteLength: 4, maximumLength: 4) { head, _, _, _ in
            guard let head, head.count == 4 else { return }
            let length = head.reversed().reduce(0) { $0 << 8 | Int($1) }
            line.receive(minimumIncompleteLength: length, maximumLength: length) { word, _, _, _ in
                MainActor.assumeIsolated {
                    if let word, let said = try? JSONDecoder().decode(JSONValue.self, from: word) { self.words.append(said) }
                    self.hear(line)
                }
            }
        }
    }
}

private final class Made: @unchecked Sendable { var sample: CMSampleBuffer? }

/// One picture, as the device's encoder makes it: its parameter sets and then itself, each behind a start code.
private func picture(width: Int32, height: Int32) throws -> Data {
    var made: VTCompressionSession?
    VTCompressionSessionCreate(allocator: nil, width: width, height: height, codecType: kCMVideoCodecType_H264, encoderSpecification: nil,
                               imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &made)
    let session = try #require(made)
    var buffer: CVPixelBuffer?
    CVPixelBufferCreate(nil, Int(width), Int(height), kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
    let pixels = try #require(buffer)
    let given = Made()
    VTCompressionSessionEncodeFrame(session, imageBuffer: pixels, presentationTimeStamp: .zero, duration: .invalid, frameProperties: nil, infoFlagsOut: nil) { _, _, sample in
        given.sample = sample
    }
    // Returns once it was given.
    VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
    let sample = try #require(given.sample)
    var units = [Data]()
    let format = try #require(sample.formatDescription)
    for index in 0..<2 {
        var bytes: UnsafePointer<UInt8>?, count = 0
        CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: index, parameterSetPointerOut: &bytes, parameterSetSizeOut: &count, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
        units.append(Data(bytes: try #require(bytes), count: count))
    }
    var rest = try #require(sample.dataBuffer).dataBytes()
    while rest.count > 4 {
        let length = rest.prefix(4).reduce(0) { $0 << 8 | Int($1) }
        units.append(Data(rest.dropFirst(4).prefix(length)))
        rest = Data(rest.dropFirst(4 + length))
    }
    return units.reduce(Data()) { $0 + [0, 0, 0, 1] + $1 }
}
