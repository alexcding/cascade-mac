import CoreMedia
import Foundation

/// The host derives the viewer identity from the paired connection. No website data, scripts or
/// arbitrary native events are in this protocol: what is typed is words, or one of a few keys by name.
struct RemoteBrowserRequest: Codable, Sendable {
    struct Input: Codable, Sendable {
        let x: Double
        let y: Double
        /// Down, in heights of the view.
        var scroll: Double?
        /// To the right, in widths of the view; and how many times larger, about `x` and `y`, before either
        /// scroll. Only for a Mac whose pictures say it `zooms`: an older one refuses what it does not know.
        var scrollX: Double?
        var zoom: Double?
        /// What was typed, in order, and nothing else with it. Only for a tab whose pictures say it `types`.
        var typed: [RemoteStroke]?
        /// A tap's clicks, two for a double click. Only to a Mac's screen (`DesktopShare`): a tab's page takes none.
        var clicks: Int?
        /// Nothing but a place: a finger that went down and up there.
        var isTap: Bool { scroll == nil && scrollX == nil && zoom == nil && typed == nil }
    }
    /// A Mac's whole screen, which is no tab of a session's (Remote Access, `DesktopShare`).
    static let desktop = "desktop"
    let task: String
    var tab: String?
    let width: Int
    let height: Int
    var cursor: String?
    var input: Input?
    // Older clients require a full video sample on every read.
    var lowData: Bool?
    // A delayed close must never release a later visit from the same device.
    var stream: String?
    var close: Bool?
    // Set by the Mac's own backend alone, for a viewer that is pushed its pictures (`RemoteLine`):
    // the one a tap was on can be a few before the last.
    var live: Bool?
    var seen: String?

    static func viewport(_ size: CGSize) -> CGSize {
        guard size.width >= 64, size.height >= 64 else { return .zero }
        let scale = min(1, 2048 / max(size.width, size.height))
        return CGSize(width: floor(size.width * scale), height: floor(size.height * scale))
    }
}

/// One thing typed into a tab on another Mac: words, or a key with what was held down.
struct RemoteStroke: Codable, Sendable, Equatable {
    enum Held: String, Codable, Sendable { case shift, control, option, command }
    enum Key: String, Sendable, CaseIterable {
        case enter = "return", tab, escape, delete, forwardDelete, left, right, up, down, home, end, pageUp, pageDown
    }
    var text: String?
    /// A `Key`, or a letter with Control or Command.
    var key: String?
    var held: [Held]?

    static func words(_ text: String) -> Self { .init(text: text) }
    static func key(_ key: Key, _ held: [Held] = []) -> Self { .init(key: key.rawValue, held: held.isEmpty ? nil : held) }
    static func letter(_ letter: Character, _ held: [Held]) -> Self { .init(key: String(letter), held: held) }

    /// The most one request takes (`remote/browser.rs`): strokes, and bytes of words.
    static let most = 64, mostWords = 16 * 1024

    /// Words as strokes the other Mac takes: no control characters, which would be keys, and in pieces it takes at once.
    static func words(from text: String) -> [Self] {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var pieces = [Self](), piece = "", size = 0
        for scalar in lines.unicodeScalars where scalar == "\n" || scalar == "\t" || scalar.properties.generalCategory != .control {
            let bytes = UTF8.width(scalar)
            if size + bytes > mostWords { pieces.append(.words(piece)); (piece, size) = ("", 0) }
            piece.unicodeScalars.append(scalar)
            size += bytes
        }
        return piece.isEmpty ? pieces : pieces + [.words(piece)]
    }
}

struct RemoteBrowserFrame: Codable, Sendable {
    struct Tab: Codable, Identifiable, Sendable, Equatable {
        let id: String
        let title: String
        /// `page`, `file` or the tool's name. Nil from a Mac that does not say, whose tools' ids do.
        var kind: String?
        /// It has nothing in it to look at: Files with no file, or a Simulator whose device is still being chosen. A phone, which can only look, leaves it out.
        var empty: Bool?

        var shows: String { kind ?? (id.hasPrefix("tool:") ? String(id.dropFirst(5).prefix { $0 != ":" }) : "page") }
        var symbol: String {
            switch shows {
            case "file", "files": "doc.text"
            case "changes": "plus.forwardslash.minus"
            case "simulator": "iphone"
            case "terminal": "terminal"
            case "chat": "bubble.left.and.bubble.right"
            default: "globe"
            }
        }
    }

    let cursor: String
    let tab: String
    let tabs: [Tab]
    var document: String = ""
    var acceptsInput = false
    // HEVC length-prefixed access unit and VPS/SPS/PPS.
    var packet: Data?
    var parameters: [Data]?
    var unchanged: Bool?
    var missedTap: Bool?
    /// The page can be zoomed and moved sideways (`Input.zoom`, `Input.scrollX`). Nil from an older Mac.
    var zooms: Bool?
    /// The tab takes what is typed (`Input.typed`): a web page that takes input, or a terminal. Nil from an older Mac.
    var types: Bool?
    /// Where a web page is. Nil for any other tab, and from an older Mac.
    var page: Page?
    struct Page: Codable, Sendable, Equatable {
        let address: String
        let back: Bool
        let forward: Bool
        let loading: Bool
    }

    func sample() throws -> CMSampleBuffer {
        guard let packet, !packet.isEmpty, packet.count <= 4 * 1024 * 1024,
              let parameters, (3...8).contains(parameters.count),
              parameters.allSatisfy({ !$0.isEmpty && $0.count < 65536 }) else {
            throw CocoaError(.coderReadCorrupt)
        }
        let format = try CMVideoFormatDescription(hevcParameterSets: parameters)
        let size = format.dimensions
        guard (1...2048).contains(size.width), (1...2048).contains(size.height) else {
            throw CocoaError(.coderReadCorrupt)
        }
        let buffer = try CMBlockBuffer(length: packet.count)
        try packet.withUnsafeBytes { try buffer.replaceDataBytes(with: $0) }
        let timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
        let sample = try CMSampleBuffer(dataBuffer: buffer, formatDescription: format, numSamples: 1,
                                        sampleTimings: [timing], sampleSizes: [packet.count])
        sample.sampleAttachments[0][.displayImmediately] = true
        return sample
    }
}

/// What a Mac says on a line of moving pictures (`crates/cascade-backend/src/remote/live.rs`).
struct RemoteLive: Decodable, Sendable {
    struct Geometry: Decodable, Sendable, Equatable { let pointWidth: Double; let pointHeight: Double }
    /// There is no such line, or nothing to show on it.
    var refused: Int?
    // A session's tabs: a picture of the view asked for by that number, or why there are no more.
    var view: Int?
    var picture: RemoteBrowserFrame?
    var error: String?
    // Its simulator: a frame as its encoder made it, and the screen's size in its own points.
    var frame: Data?
    var geometry: Geometry?
    /// `device.frame.paused`: no more for now, as the Mac shows another device.
    var type: String?
}

/// What a viewer says on one.
struct RemoteLiveWord: Encodable, Sendable {
    struct View: Encodable, Sendable, Equatable { var number = 0; var tab: String?; let width: Int; let height: Int; let lowData: Bool }
    var view: View?
    var input: RemoteBrowserRequest.Input?
    var seen: String?
    var shown: String?
    var hold: Bool?
    // A simulator's.
    var type: String?
    var phase: String?
    var x: Double?
    var y: Double?

    static func touch(_ phase: String, at point: CGPoint) -> Self { .init(type: "device.frame.touch", phase: phase, x: point.x, y: point.y) }
    static let resync = Self(type: "device.frame.resync")
}

/// An open line. It ends when it is let go.
@MainActor final class RemoteLine {
    enum Show: String, Sendable { case tabs, simulator }
    typealias Open = @MainActor (_ task: String, _ show: Show) throws -> RemoteLine

    let told: AsyncThrowingStream<RemoteLive, Error>
    let say: (RemoteLiveWord) -> Void
    private let end: () -> Void
    init(told: AsyncThrowingStream<RemoteLive, Error>, say: @escaping (RemoteLiveWord) -> Void, end: @escaping () -> Void = {}) {
        self.told = told
        self.say = say
        self.end = end
    }
    isolated deinit { end() }
}

typealias RemoteBrowserRead = @Sendable (RemoteBrowserRequest) async throws -> RemoteBrowserFrame
