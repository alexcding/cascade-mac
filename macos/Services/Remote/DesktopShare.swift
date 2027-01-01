@preconcurrency import ScreenCaptureKit
import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreImage
import Synchronization
import VideoToolbox

/// This Mac's whole screen, for a paired Mac's Remote Access tab (`RemoteBrowserRequest.tab` `desktop`): no tab here,
/// only that Mac's. It is asked for as a tab's picture is (`browser-frame`), and answered the same way, so that Mac shows,
/// paces and types into it as it does a page. The main display is recorded while it is watched (ScreenCaptureKit), drawn
/// into the viewer's room with bars where the shapes differ, and encoded as a tab is (`BrowserEncoder`).
///
/// Unlike a tab, what comes back is done to the Mac itself: a click, the wheel and keys go to the system as the person's
/// own would (`CGEvent`), which macOS allows only once Cascade is let to control the computer (Accessibility). Without
/// that it is shown only, and the viewer says so. Recording the screen needs its own permission, asked for here once.
@MainActor final class DesktopShare {
    static let shared = DesktopShare()
    static let tab = RemoteBrowserRequest.desktop
    /// Set in Settings → Remote, off by default: no paired device sees or works this Mac's screen until someone here allows it.
    static let enabledKey = "remoteSharesScreen"
    static var allowed: Bool { UserDefaults.standard.bool(forKey: enabledKey) }
    /// Its switch in Settings, which only a person turns: voice control and `cascade-control` never see it (`AppControl`).
    static let switchIdentifier = "settings-remote-share-screen"
    /// One viewer at a time; another may take it once the first has asked for nothing this long.
    private static let grace: Duration = .seconds(30)

    private let encoder = BrowserEncoder()
    private var recording: Recording?
    private var owner: (viewer: String, stream: String?)?
    private var cursor: String?, size = CGSize.zero
    private var asked = ContinuousClock.now
    private var idle: Task<Void, Never>?
    private var askedScreen = false, askedControl = false
    /// Counts the recordings ended, so that one started before an end is not kept after it.
    private var ended = 0
    private var starting: Task<Recording, Error>?
    private var screens: NSObjectProtocol?

    private init() {
        // Another arrangement of displays: the recording's place on them is read again with the next picture.
        screens = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { DesktopShare.shared.drop() }
        }
    }

    nonisolated static var macName: String { Host.current().localizedName ?? String(localized: "that Mac") }

    func frame(viewer: String, request: RemoteBrowserRequest) async throws -> RemoteBrowserFrame {
        guard Self.allowed else {
            if owner?.viewer == viewer { stop() }
            throw BackendError.operation(String(localized: "\(Self.macName) does not share its screen. Turn it on there in Settings → Remote."))
        }
        if request.close == true {
            if owner?.viewer == viewer, owner?.stream == request.stream { stop() }
            return RemoteBrowserFrame(cursor: "", tab: Self.tab, tabs: [])
        }
        if let owner, owner.viewer != viewer, ContinuousClock.now - asked < Self.grace {
            throw BackendError.operation(String(localized: "Another device is using this Mac’s screen."))
        }
        if owner?.viewer != viewer || owner?.stream != request.stream { cursor = nil }
        owner = (viewer, request.stream)
        asked = .now
        watchIdle()
        guard CGPreflightScreenCaptureAccess() else {
            // Asked of whoever is at this Mac, once a launch: the system's own prompt.
            if !askedScreen { askedScreen = true; _ = CGRequestScreenCaptureAccess() }
            throw BackendError.operation(String(localized: "Cascade on \(Self.macName) may not record the screen. Allow it there in System Settings → Privacy & Security → Screen & System Audio Recording."))
        }
        let recording = try await running()
        guard let screen = await recording.picture(within: .seconds(2)) else {
            throw BackendError.operation(String(localized: "The screen of \(Self.macName) could not be recorded."))
        }
        let controls = AXIsProcessTrusted()
        if !controls, !askedControl {
            askedControl = true
            // `kAXTrustedCheckOptionPrompt`, by its value: the constant is a global the compiler will not share.
            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        }
        let room = RemoteBrowserRequest.viewport(CGSize(width: request.width, height: request.height))
        guard room != .zero else { throw BackendError.operation(String(localized: "The panel is too small.")) }
        let restart = cursor == nil || request.cursor != cursor || room != size
        if restart, request.input != nil { throw Self.stale }
        size = room
        let shown = Self.fitted(CGSize(width: screen.image.width, height: screen.image.height), in: room)
        if let input = request.input, controls {
            Self.apply(input, room: room, shown: shown, display: screen.display)
        }
        // A picture taken after what was done, which may have changed it.
        let image = request.input == nil ? screen.image : (await recording.picture(after: screen.time, within: .milliseconds(120)) ?? screen).image
        let canvas = try Self.canvas(image, room: room, shown: shown)
        let made = UUID().uuidString
        let skip = request.lowData != nil && !restart && request.input == nil
        let packet = try await encoder.encode(canvas, as: made, reset: restart, lowData: request.lowData == true, live: request.live == true, skipIdentical: skip)
        guard owner?.viewer == viewer else { throw Self.stale }
        if packet != nil { cursor = made }
        guard let cursor else { throw Self.stale }
        return RemoteBrowserFrame(cursor: cursor, tab: Self.tab, tabs: [], acceptsInput: controls, packet: packet?.data, parameters: packet?.parameters,
                                  unchanged: packet == nil ? true : nil, zooms: false, types: controls)
    }

    private static var stale: BackendError {
        .operation(String(localized: "The screen changed. Reconnect to see it as it is."))
    }

    /// The recording, started once however many ask at the same time; one that an end overtook is stopped, not kept.
    private func running() async throws -> Recording {
        if let recording { return recording }
        let epoch = ended
        let task = starting ?? Task { try await Recording.start() }
        starting = task
        let made: Recording
        do { made = try await task.value } catch {
            if ended == epoch { starting = nil }
            throw error
        }
        guard ended == epoch, owner != nil else { made.stop(); throw Self.stale }
        starting = nil
        if let recording, recording !== made { made.stop(); return recording }
        made.stopped = { [weak self, weak made] in
            Task { @MainActor in if let self, let made, self.recording === made { self.drop() } }
        }
        recording = made
        return made
    }

    /// Lets the recording go, as when it stopped by itself or the displays changed: the next picture starts another, and the
    /// viewer reconnects to it.
    private func drop() {
        guard recording != nil || starting != nil else { return }
        recording?.stop()
        recording = nil
        starting = nil
        ended += 1
        cursor = nil
    }

    /// Ends whatever is watched, as when sharing is turned off.
    func end() { stop() }

    private func watchIdle() {
        idle?.cancel()
        idle = Task { [weak self] in
            do { try await Task.sleep(for: Self.grace) } catch { return }
            self?.stop()
        }
    }

    private func stop() {
        idle?.cancel()
        idle = nil
        owner = nil
        cursor = nil
        recording?.stop()
        recording = nil
        starting = nil
        ended += 1
    }

    // MARK: The picture

    /// Where a picture of `picture`'s shape stands in `room`, as large as it fits, in the middle.
    static func fitted(_ picture: CGSize, in room: CGSize) -> CGRect {
        guard picture.width > 0, picture.height > 0 else { return CGRect(origin: .zero, size: room) }
        let scale = min(room.width / picture.width, room.height / picture.height)
        let size = CGSize(width: picture.width * scale, height: picture.height * scale)
        return CGRect(x: (room.width - size.width) / 2, y: (room.height - size.height) / 2, width: size.width, height: size.height)
    }

    /// The screen in the viewer's room, from the top, two pixels a point at the most, as the encoder takes it.
    private static func canvas(_ image: CGImage, room: CGSize, shown: CGRect) throws -> CGImage {
        let scale = min(2, 2048 / max(room.width, room.height))
        let width = Int(room.width * scale), height = Int(room.height * scale)
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else {
            throw BackendError.operation(String(localized: "The screen could not be drawn."))
        }
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .high
        // Counted from the bottom here.
        context.draw(image, in: CGRect(x: shown.minX * scale, y: (room.height - shown.maxY) * scale, width: shown.width * scale, height: shown.height * scale))
        guard let made = context.makeImage() else { throw BackendError.operation(String(localized: "The screen could not be drawn.")) }
        return made
    }

    // MARK: What the viewer does

    /// Where on the screen, in the system's points from its top left, the viewer's `x` and `y` (parts of its room) are;
    /// nil on the bars.
    static func place(x: Double, y: Double, room: CGSize, shown: CGRect, display: CGRect) -> CGPoint? {
        let point = CGPoint(x: x * room.width, y: y * room.height)
        guard shown.contains(point), shown.width > 0, shown.height > 0 else { return nil }
        return CGPoint(x: display.minX + (point.x - shown.minX) / shown.width * display.width,
                       y: display.minY + (point.y - shown.minY) / shown.height * display.height)
    }

    private static func apply(_ input: RemoteBrowserRequest.Input, room: CGSize, shown: CGRect, display: CGRect) {
        if let typed = input.typed {
            typed.forEach(type)
            return
        }
        guard let point = place(x: input.x, y: input.y, room: room, shown: shown, display: display) else { return }
        let source = CGEventSource(stateID: .hidSystemState)
        if input.scroll != nil || input.scrollX != nil {
            // In the viewer's heights and widths of its room, as many of the screen's points.
            let perPoint = shown.width > 0 ? display.width / shown.width : 1
            let down = (input.scroll ?? 0) * room.height * perPoint, right = (input.scrollX ?? 0) * room.width * perPoint
            CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
            let wheel = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: Int32(clamping: Int(-down.rounded())),
                                wheel2: Int32(clamping: Int(-right.rounded())), wheel3: 0)
            wheel?.location = point
            wheel?.post(tap: .cghidEventTap)
            return
        }
        guard input.isTap else { return }
        CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
        // Each click says which of a run it is, as the system counts them: the viewer's double click comes as two, and taps sent
        // one by one count on when they follow quickly where the last was.
        let follows = lastTap.map { ContinuousClock.now - $0.time < .seconds(NSEvent.doubleClickInterval) && hypot($0.point.x - point.x, $0.point.y - point.y) < 5 } ?? false
        var count = follows ? (lastTap?.count ?? 0) : 0
        for _ in 0..<max(1, min(3, input.clicks ?? 1)) {
            count = count % 3 + 1
            for type in [CGEventType.leftMouseDown, .leftMouseUp] {
                let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: .left)
                event?.setIntegerValueField(.mouseEventClickState, value: Int64(count))
                event?.post(tap: .cghidEventTap)
            }
        }
        lastTap = (point, .now, count)
    }
    /// The last click made, to count the next one on from.
    private static var lastTap: (point: CGPoint, time: ContinuousClock.Instant, count: Int)?

    private static let keys: [RemoteStroke.Key: Int] = [
        .enter: kVK_Return, .tab: kVK_Tab, .escape: kVK_Escape, .delete: kVK_Delete, .forwardDelete: kVK_ForwardDelete,
        .left: kVK_LeftArrow, .right: kVK_RightArrow, .up: kVK_UpArrow, .down: kVK_DownArrow,
        .home: kVK_Home, .end: kVK_End, .pageUp: kVK_PageUp, .pageDown: kVK_PageDown,
    ]
    private static let letters: [Character: Int] = [
        "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E, "f": kVK_ANSI_F, "g": kVK_ANSI_G, "h": kVK_ANSI_H,
        "i": kVK_ANSI_I, "j": kVK_ANSI_J, "k": kVK_ANSI_K, "l": kVK_ANSI_L, "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O, "p": kVK_ANSI_P,
        "q": kVK_ANSI_Q, "r": kVK_ANSI_R, "s": kVK_ANSI_S, "t": kVK_ANSI_T, "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X,
        "y": kVK_ANSI_Y, "z": kVK_ANSI_Z,
    ]
    /// The key that types `character` in this Mac's keyboard layout, as a shortcut goes by it: ⌘A is A wherever A is.
    private static func layoutKey(_ character: Character) -> Int? {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
        let wanted = String(character)
        return data.withUnsafeBytes { bytes -> Int? in
            guard let layout = bytes.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return nil }
            for code in 0..<128 {
                var dead: UInt32 = 0, length = 0
                var chars = [UniChar](repeating: 0, count: 4)
                let status = UCKeyTranslate(layout, UInt16(code), UInt16(kUCKeyActionDown), 0, UInt32(LMGetKbdType()),
                                            OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, chars.count, &length, &chars)
                if status == noErr, length > 0, String(utf16CodeUnits: chars, count: length).lowercased() == wanted { return code }
            }
            return nil
        }
    }
    private static let flags: [RemoteStroke.Held: CGEventFlags] = [.shift: .maskShift, .control: .maskControl, .option: .maskAlternate, .command: .maskCommand]

    /// Words as they are written, whatever the keyboard there; a key by its name, with what is held.
    private static func type(_ stroke: RemoteStroke) {
        let source = CGEventSource(stateID: .hidSystemState)
        if let text = stroke.text {
            let units = Array(text.utf16)
            // A key event carries a few characters at the most.
            for start in stride(from: 0, to: units.count, by: 16) {
                let piece = Array(units[start..<min(start + 16, units.count)])
                for down in [true, false] {
                    let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down)
                    event?.keyboardSetUnicodeString(stringLength: piece.count, unicodeString: piece)
                    event?.flags = []
                    event?.post(tap: .cghidEventTap)
                }
            }
            return
        }
        guard let name = stroke.key else { return }
        let code = RemoteStroke.Key(rawValue: name).flatMap { keys[$0] }
            ?? (name.count == 1 ? name.lowercased().first.flatMap { layoutKey($0) ?? letters[$0] } : nil)
        guard let code else { return }
        let held = (stroke.held ?? []).reduce(into: CGEventFlags()) { $0.insert(flags[$1] ?? []) }
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: down)
            event?.flags = held
            event?.post(tap: .cghidEventTap)
        }
    }

    // MARK: Recording

    /// The main display, recorded as it changes: only the newest picture is kept.
    private final class Recording: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
        struct Picture: @unchecked Sendable {
            let image: CGImage
            /// Where the display is, in the system's points from the top left of the main one.
            let display: CGRect
            let time: ContinuousClock.Instant
        }
        private var stream: SCStream!
        private let display: CGRect
        private let latest = Mutex<Picture?>(nil)
        private let queue = DispatchQueue(label: "cascade.desktop-share", qos: .userInteractive)
        /// Told when the system stops the recording by itself (a display gone, the permission taken back).
        var stopped: @Sendable () -> Void = {}

        private init(display: CGRect) { self.display = display }

        static func start() async throws -> Recording {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let main = CGMainDisplayID()
            guard let display = content.displays.first(where: { $0.displayID == main }) ?? content.displays.first else {
                throw BackendError.operation(String(localized: "\(DesktopShare.macName) has no screen to show."))
            }
            let frame = CGDisplayBounds(display.displayID)
            let configuration = SCStreamConfiguration()
            let scale = CGFloat(CGDisplayPixelsWide(display.displayID)) / max(frame.width, 1)
            // What a viewer takes at the most: the encoder makes nothing larger.
            let fit = min(1, 2048 / max(frame.width * scale, frame.height * scale))
            configuration.width = Int(frame.width * scale * fit)
            configuration.height = Int(frame.height * scale * fit)
            configuration.pixelFormat = kCVPixelFormatType_32BGRA
            configuration.minimumFrameInterval = CMTime(value: 1, timescale: 60)
            configuration.queueDepth = 4
            configuration.showsCursor = true
            let recording = Recording(display: frame)
            let stream = SCStream(filter: SCContentFilter(display: display, excludingWindows: []), configuration: configuration, delegate: recording)
            recording.stream = stream
            try stream.addStreamOutput(recording, type: .screen, sampleHandlerQueue: recording.queue)
            try await stream.startCapture()
            return recording
        }

        func stop() { stopped = {}; stream.stopCapture { _ in } }

        func stream(_ stream: SCStream, didStopWithError error: any Error) {
            latest.withLock { $0 = nil }
            stopped()
        }

        func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
            guard type == .screen, sample.isValid, let buffer = sample.imageBuffer else { return }
            // A picture the same as the last says so, and has none.
            if let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
               let raw = info[.status] as? Int, SCFrameStatus(rawValue: raw) != .complete { return }
            var image: CGImage?
            guard VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &image) == noErr, let image else { return }
            latest.withLock { $0 = Picture(image: image, display: display, time: .now) }
        }

        /// The newest picture, waited for while there is none yet.
        func picture(within wait: Duration) async -> Picture? {
            await picture(after: nil, within: wait)
        }
        /// One newer than `time`, waited for that long; nil when none came.
        func picture(after time: ContinuousClock.Instant?, within wait: Duration) async -> Picture? {
            let until = ContinuousClock.now + wait
            while true {
                if let picture = latest.withLock({ $0 }), time.map({ picture.time > $0 }) ?? true { return picture }
                guard ContinuousClock.now < until else { return nil }
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
    }
}
