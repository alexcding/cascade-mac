import AVFoundation
import Observation

/// A session's device on its Mac, as its encoder makes it, and touched from here: an iPhone's view of it and a paired
/// Mac's (`remote/live.rs`).
@MainActor @Observable final class SimulatorModel {
    private(set) var ready = false
    /// The Mac has no screen to pass on.
    private(set) var refused = false
    @ObservationIgnored let layer = AVSampleBufferDisplayLayer()
    @ObservationIgnored private(set) var points = CGSize.zero
    @ObservationIgnored private(set) var pixels = CGSize.zero
    @ObservationIgnored private var line: RemoteLine?
    @ObservationIgnored private var video = SimulatorVideo()
    @ObservationIgnored private var resynced = ContinuousClock.now - .seconds(1)

    init() { layer.videoGravity = .resizeAspect }

    func follow(task: String, open: RemoteLine.Open) async {
        var losses = 0
        defer { line = nil; ready = false }
        while !Task.isCancelled {
            do {
                let line = try open(task, .simulator)
                self.line = line
                video = SimulatorVideo()
                for try await told in line.told {
                    if Task.isCancelled { return }
                    if let status = told.refused {
                        refused = true
                        // One may be opened yet. A Mac that knows no such line never will.
                        guard status == 409 || status == 503 else { return }
                        break
                    }
                    if let geometry = told.geometry { points = CGSize(width: geometry.pointWidth, height: geometry.pointHeight) }
                    if told.type == "device.frame.paused" { ready = false }
                    if let frame = told.frame {
                        show(frame)
                        // The Mac sends no more while this one is behind, and then goes on from the screen as it is.
                        line.say(.init(shown: ""))
                        losses = 0
                    }
                }
            } catch { if Task.isCancelled { return } }
            line = nil
            losses += 1
            try? await Task.sleep(for: refused ? .seconds(3) : .milliseconds(min(3000, 100 << min(losses, 5))))
        }
    }

    private func show(_ frame: Data) {
        let renderer = layer.sampleBufferRenderer
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
            renderer.flush()
            video.restart()
        }
        do {
            guard let sample = try video.sample(of: frame) else { return }
            if let size = sample.formatDescription?.dimensions { pixels = CGSize(width: Int(size.width), height: Int(size.height)) }
            renderer.enqueue(sample)
            if !ready || refused { (ready, refused) = (true, false) }
        } catch { resync() }
    }

    /// Asks for a picture that needs none before it.
    private func resync() {
        guard video.waiting, resynced.duration(to: .now) > .milliseconds(300) else { return }
        resynced = .now
        line?.say(.resync)
    }

    /// Where the device's screen is in a view of `size`.
    func screen(in size: CGSize) -> CGRect {
        guard pixels.width > 0, pixels.height > 0 else { return .zero }
        return AVMakeRect(aspectRatio: pixels, insideRect: CGRect(origin: .zero, size: size))
    }

    /// `point` of a view of `size` in the device's own points, held to its screen; nil for a touch that begins beside it.
    func place(_ point: CGPoint, in size: CGSize, beginning: Bool) -> CGPoint? {
        let screen = screen(in: size)
        guard screen.width > 0, points.width > 0, !beginning || screen.contains(point) else { return nil }
        let x = min(max(0, (point.x - screen.minX) / screen.width), 1), y = min(max(0, (point.y - screen.minY) / screen.height), 1)
        // The last point of a side is on the screen, one past it is not.
        return CGPoint(x: min(x * points.width, points.width - 1), y: min(y * points.height, points.height - 1))
    }

    func touch(_ phase: String, at point: CGPoint) { line?.say(.touch(phase, at: point)) }
}

/// Reads the device's frames (`crates/cascade-backend/src/device/frame.rs`): H.264 in Annex B behind a small header.
struct SimulatorVideo {
    private var format: CMVideoFormatDescription?
    private var parameters = [Data]()
    /// None can be shown before one that needs none before it.
    private(set) var waiting = true

    mutating func restart() { waiting = true }

    /// Nil for one that only describes the video. Throws for one that cannot be shown yet.
    mutating func sample(of record: Data) throws -> CMSampleBuffer? {
        let bytes = [UInt8](record)
        guard bytes.count > 17, bytes[0] == 0x46, bytes[1] == 0x53, bytes[2] == 1, bytes.count >= 17 + Int(bytes[16]) else {
            throw CocoaError(.coderReadCorrupt)
        }
        let key = bytes[3] & 1 != 0
        var pictures = Data(), found = [Data]()
        for unit in Self.units(bytes, from: 17 + Int(bytes[16])) {
            switch bytes[unit.lowerBound] & 0x1f {
            case 7, 8: found.append(Data(bytes[unit]))
            default:
                withUnsafeBytes(of: UInt32(unit.count).bigEndian) { pictures.append(contentsOf: $0) }
                pictures.append(contentsOf: bytes[unit])
            }
        }
        if found.count >= 2, found != parameters {
            format = try CMVideoFormatDescription(h264ParameterSets: found)
            parameters = found
        }
        guard !pictures.isEmpty else { return nil }
        if key { waiting = false }
        guard let format, !waiting else { throw CocoaError(.coderValueNotFound) }
        let buffer = try CMBlockBuffer(length: pictures.count)
        try pictures.withUnsafeBytes { try buffer.replaceDataBytes(with: $0) }
        let timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
        let sample = try CMSampleBuffer(dataBuffer: buffer, formatDescription: format, numSamples: 1, sampleTimings: [timing], sampleSizes: [pictures.count])
        sample.sampleAttachments[0][.displayImmediately] = true
        if !key { sample.sampleAttachments[0][.notSync] = true }
        return sample
    }

    /// The units between start codes, `00 00 01` with or without a zero before.
    static func units(_ bytes: [UInt8], from start: Int) -> [Range<Int>] {
        var units = [Range<Int>](), began: Int?, at = start
        func add(upTo end: Int) {
            guard let began else { return }
            var end = end
            while end > began, bytes[end - 1] == 0 { end -= 1 }
            if end > began { units.append(began..<end) }
        }
        while at + 2 < bytes.count {
            if bytes[at + 2] > 1 { at += 3 }
            else if bytes[at] == 0, bytes[at + 1] == 0, bytes[at + 2] == 1 {
                add(upTo: at)
                at += 3
                began = at
            } else { at += 1 }
        }
        add(upTo: bytes.count)
        return units
    }
}
