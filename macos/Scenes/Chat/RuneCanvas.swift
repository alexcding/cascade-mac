import AppKit
import QuartzCore
import IOSurface
import os

/// Which displays tell when a frame was shown. A virtual one (Screen Sharing's) never does, and a real one tells no time
/// for a frame it skipped, as under another window: one that told a time once is never taken for the other kind.
struct DisplayTimes {
    private var telling: Set<CGDirectDisplayID> = []
    private var untimed: [CGDirectDisplayID: Int] = [:]
    /// As many frames as a layer has, all with no time, before a display is taken to tell none.
    static let silence = 3

    mutating func told(_ display: CGDirectDisplayID, at time: CFTimeInterval) {
        if time > 0 { telling.insert(display) } else { untimed[display, default: 0] += 1 }
    }
    func neverTells(_ display: CGDirectDisplayID) -> Bool {
        !telling.contains(display) && untimed[display, default: 0] >= Self.silence
    }
}

/// What Metal told of one layer's frames.
struct FrameReports {
    private var timed: Int?
    private var last: Int?

    mutating func told(_ frame: Int, at time: CFTimeInterval) {
        last = max(last ?? frame, frame)
        if time > 0 { timed = max(timed ?? frame, frame) }
    }
    /// The frame is on the screen, as far as its display can tell. One not told of yet never is.
    func showed(_ frame: Int, untimed: Bool) -> Bool { timed == frame || (untimed && last == frame) }
}

/// Core Animation may still display an earlier drawable when Rune acquires
/// the next one. Track the pool weakly so resizing can free unused surfaces.
/// The terminal draws on one too.
final class RuneLayer: CAMetalLayer {
    private let surfaces = NSHashTable<IOSurface>.weakObjects()
    private let presented = OSAllocatedUnfairLock(initialState: FrameReports())
    private static let displays = OSAllocatedUnfairLock(initialState: DisplayTimes())
    /// The view it is drawn in, whose window says which display a frame goes to.
    weak var host: NSView?
    private var display: CGDirectDisplayID?
    private weak var latest: IOSurface?
    private var latestID: Int?
    private var idle: Task<Void, Never>?
    private var resting = false
    /// Core Animation fades a layer's old picture into its next one by itself.
    override func action(forKey event: String) -> (any CAAction)? { nil }
    override func nextDrawable() -> (any CAMetalDrawable)? {
        idle?.cancel()
        idle = nil
        if resting { reclaimFrames() }
        let drawable = super.nextDrawable()
        if let drawable, let surface = drawable.texture.iosurface {
            surfaces.add(surface)
            latest = surface
            latestID = drawable.drawableID
            // Rune draws on the main thread alone.
            let host = host
            let display = MainActor.assumeIsolated { host?.window?.screen?.displayNumber }
            self.display = display
            drawable.addPresentedHandler { [presented] frame in
                let id = frame.drawableID, time = frame.presentedTime
                presented.withLock { $0.told(id, at: time) }
                if let display { Self.displays.withLock { $0.told(display, at: time) } }
            }
        }
        return drawable
    }
    // A hover that produces no drawable should neither delay nor repeat cleanup.
    @MainActor func restWhenIdle() {
        guard idle == nil, latest != nil else { return }
        idle = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.releaseSpares()
        }
    }
    private func releaseSpares() {
        // A late or skipped present can leave an earlier buffer on screen.
        guard !resting, let latest, let latestID else { return }
        let untimed = display.map { display in Self.displays.withLock { $0.neverTells(display) } } ?? false
        guard presented.withLock({ $0.showed(latestID, untimed: untimed) }) else { return }
        resting = true
        for surface in surfaces.allObjects where surface !== latest && !surface.isInUse {
            surface.setPurgeable(.purgeableVolatile, oldState: nil)
        }
    }
    func releaseFrames() {
        idle?.cancel()
        idle = nil
        latest = nil
        latestID = nil
        drawableSize = CGSize(width: 1, height: 1)
        for surface in surfaces.allObjects { surface.setPurgeable(.purgeableVolatile, oldState: nil) }
    }
    func reclaimFrames() {
        resting = false
        for surface in surfaces.allObjects { surface.setPurgeable([], oldState: nil) }
    }
}

private extension NSScreen {
    var displayNumber: CGDirectDisplayID? { deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID }
}

/// AppKit owns the layer. Rune attaches only while the view is visible.
/// The display link runs through a scroll, reveal or clock and sleeps at rest.
@MainActor class RuneCanvas: NSView, @MainActor NSTextInputClient {
    let chat: UInt32
    let library: ChatViewLibrary
    private var link: CADisplayLink?
    private var visible = false
    private var tracking: NSTrackingArea?

    private let review: Bool
    var marked = ""
    private var pastedFiles = Set<URL>()

    required init(id: UInt32, library: ChatViewLibrary, review: Bool) {
        self.review = review
        chat = id
        self.library = library
        super.init(frame: .zero)
        wantsLayer = true
        if review { registerForDraggedTypes([.fileURL]) }
    }
    required init?(coder: NSCoder) { nil }
    override func makeBackingLayer() -> CALayer {
        let layer = RuneLayer()
        layer.host = self
        // Keep the previous frame at its native scale if a drawable is late.
        layer.contentsGravity = .topLeft
        // Its colours are sRGB, as the web pages they are taken from (GitHub's, ChatGPT's). A Metal layer has no colour space
        // of its own, and Rune keeps that, so a wide-gamut display took them as its own and showed them too vivid.
        layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        return layer
    }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    func setVisible(_ seen: Bool) {
        guard visible != seen else { if seen { refresh() }; return }
        visible = seen
        if seen {
            (layer as? RuneLayer)?.reclaimFrames()
            drawFrame(0)
        } else {
            stop()
            library.detach(chat)
            (layer as? RuneLayer)?.releaseFrames()
        }
    }
    override func setFrameSize(_ size: NSSize) {
        let previous = bounds.size
        super.setFrameSize(size)
        if previous != bounds.size { drawResizedFrame() }
    }
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        drawResizedFrame()
    }
    /// Window zoom can commit new bounds before the next display-link tick.
    /// Present the matching Metal frame in that same AppKit transaction.
    private func drawResizedFrame() {
        guard visible, window != nil, !bounds.isEmpty, let layer = layer as? CAMetalLayer else { return }
        let previous = layer.presentsWithTransaction
        layer.presentsWithTransaction = true
        defer { layer.presentsWithTransaction = previous }
        drawFrame(0)
    }
    func refresh() {
        guard visible, link == nil, window != nil else { return }
        let link = displayLink(target: self, selector: #selector(tick(_:)))
        self.link = link
        link.add(to: .main, forMode: .common)
    }
    /// The display link runs.
    var isDrawing: Bool { link != nil }
    private func stop() {
        link?.invalidate()
        link = nil
    }
    @objc private func tick(_ link: CADisplayLink) {
        drawFrame(Float(link.targetTimestamp - link.timestamp))
    }
    /// A host frame. Window tests also supply a clock when AppKit suspends
    /// the display link on a locked or headless Mac.
    func drawFrame(_ dt: Float) {
        guard visible, let window, let layer = layer as? RuneLayer, !bounds.isEmpty else { return stop() }
        let scale = window.backingScaleFactor
        layer.contentsScale = scale
        if library.frame(chat, Unmanaged.passUnretained(layer).toOpaque(), Float(bounds.width), Float(bounds.height), Float(scale), dt) {
            refresh()
        } else {
            stop()
            layer.restWhenIdle()
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .inVisibleRect, .mouseMoved, .mouseEnteredAndExited], owner: self)
        addTrackingArea(area)
        tracking = area
    }
    func send(_ phase: UInt8, _ event: NSEvent, dx: CGFloat = 0, dy: CGFloat = 0) {
        let p = convert(event.locationInWindow, from: nil)
        library.pointer(chat, phase, Float(p.x), Float(p.y), Float(dx), Float(dy))
        refresh()
    }
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        send(0, event)
    }
    override func mouseDragged(with event: NSEvent) { send(1, event) }
    override func mouseMoved(with event: NSEvent) { send(1, event) }
    override func mouseUp(with event: NSEvent) { send(2, event) }
    override func mouseExited(with event: NSEvent) { send(3, event) }
    override func scrollWheel(with event: NSEvent) {
        let unit: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 16
        send(4, event, dx: unit * event.scrollingDeltaX, dy: unit * event.scrollingDeltaY)
    }
    override func rightMouseDown(with event: NSEvent) { if review { send(5, event) } }
    override func rightMouseUp(with event: NSEvent) { if review { send(6, event) } }
    @objc func copy(_ sender: Any?) { _ = library.copy(chat, true) }

    private func key(_ value: String) {
        var value = value
        value.withUTF8 { library.reviewKey(chat, $0.baseAddress, $0.count) }
        refresh()
    }

    func edit(_ command: EditCommand) {
        if command == .paste { pasteFromBoard() }
        else { key(command.key) }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard review, window?.firstResponder === self, event.modifierFlags.contains(.command),
              [36, 76].contains(event.keyCode) || event.charactersIgnoringModifiers?.lowercased() == "r"
        else { return super.performKeyEquivalent(with: event) }
        keyDown(with: event)
        return true
    }

    override func keyDown(with event: NSEvent) {
        guard review else { return super.keyDown(with: event) }
        let special: [UInt16: String] = [36: "enter", 76: "enter", 53: "escape", 48: "tab", 51: "backspace",
            117: "delete", 123: "left", 124: "right", 125: "down", 126: "up", 115: "home",
            119: "end", 116: "pageup", 121: "pagedown"]
        let flags = event.modifierFlags
        if marked.isEmpty, special[event.keyCode] != nil || flags.contains(.command) {
            let name = special[event.keyCode] ?? event.charactersIgnoringModifiers?.lowercased() ?? ""
            let prefix = (flags.contains(.command) ? "cmd-" : "") + (flags.contains(.shift) ? "shift-" : "")
                + (flags.contains(.option) ? "alt-" : "") + (flags.contains(.control) ? "ctrl-" : "")
            if prefix + name == "cmd-v" { pasteFromBoard() } else { key(prefix + name) }
        } else { interpretKeyEvents([event]) }
    }

    private func attach(_ urls: [URL], at p: CGPoint) -> Bool {
        guard !urls.isEmpty, let data = try? JSONEncoder().encode(urls.map(\.path)) else { return false }
        let ok = data.withUnsafeBytes { library.reviewFiles(chat, Float(p.x), Float(p.y), $0.baseAddress?.assumingMemoryBound(to: UInt8.self), $0.count) }
        refresh()
        return ok
    }

    private func files(_ board: NSPasteboard) -> [URL] {
        board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        review && !files(sender.draggingPasteboard).isEmpty ? .copy : []
    }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        review && attach(files(sender.draggingPasteboard), at: convert(sender.draggingLocation, from: nil))
    }

    private func pasteFromBoard() {
        let board = SharedView.pasteboard
        let focus = CGPoint(x: -1, y: -1)
        if attach(files(board), at: focus) { return }
        if let words = board.string(forType: .string), !words.isEmpty { return key("paste:" + words) }
        guard let data = board.data(forType: .png) ?? NSImage(pasteboard: board)?.tiffRepresentation.flatMap({ NSBitmapImageRep(data: $0)?.representation(using: .png, properties: [:]) }) else { return }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("cascade-pasted-\(UUID()).png")
        do {
            try data.write(to: url, options: .atomic)
            if attach([url], at: focus) { pastedFiles.insert(url) }
            else { try? FileManager.default.removeItem(at: url) }
        } catch { NSSound.beep() }
    }

    isolated deinit {
        for url in pastedFiles { try? FileManager.default.removeItem(at: url) }
    }

    func plain(_ value: Any) -> String { (value as? NSAttributedString)?.string ?? (value as? String ?? "") }
    func insertText(_ string: Any, replacementRange: NSRange) {
        let text = plain(string)
        if marked.isEmpty && ["t", "j", "k", "n", "p", "c", "i"].contains(text) { key(text) }
        else { key("commit:" + text) }
        marked = ""
    }
    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        marked = plain(string)
        key("marked:" + marked)
    }
    func unmarkText() { marked = ""; key("marked:") }
    func hasMarkedText() -> Bool { !marked.isEmpty }
    func markedRange() -> NSRange { NSRange(location: marked.isEmpty ? NSNotFound : 0, length: marked.utf16.count) }
    func selectedRange() -> NSRange { NSRange(location: marked.utf16.count, length: 0) }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? { nil }
    func characterIndex(for point: NSPoint) -> Int { NSNotFound }
    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        var area = [Float](repeating: 0, count: 4)
        library.caret(chat, &area)
        let rect = NSRect(x: CGFloat(area[0]), y: CGFloat(area[1]), width: CGFloat(area[2]), height: CGFloat(area[3]))
        return window?.convertToScreen(convert(rect, to: nil)) ?? .zero
    }
}
