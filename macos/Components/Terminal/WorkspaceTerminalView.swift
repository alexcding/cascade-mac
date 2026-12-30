import AppKit
import OpenCodeTerminal

// The worker inbox can outlive the view while the pipe drains its last bytes.
final class TerminalStream: @unchecked Sendable {
    private let handle: OpaquePointer
    init(_ handle: OpaquePointer) { self.handle = handle }
    deinit { oc_stream_drop(handle) }
    func resize(_ cols: UInt16, _ rows: UInt16, width: UInt32 = 8, height: UInt32 = 17) {
        oc_grid(handle, cols, rows, width, height)
    }
    func feed(_ bytes: Data) {
        bytes.withUnsafeBytes { oc_feed(handle, $0.bindMemory(to: UInt8.self).baseAddress, $0.count) }
    }
    func waitForStream() -> Bool { oc_wait(handle) }
    func drain() -> Bool { oc_drain(handle) }
}

@MainActor final class TerminalViewState {
    var makePlatformView: () -> WorkspaceTerminalView = { WorkspaceTerminalView(frame: .zero) }
    weak var attachedPlatformView: WorkspaceTerminalView?
    weak var pipe: TerminalPipe?
    var style = TerminalStyle() { didSet { attachedPlatformView?.applyStyle() } }
    /// The grid a paired Mac that uses this terminal has room for, in place of this view's own (`TerminalSession.fit`).
    var fitted: (cols: UInt16, rows: UInt16)? { didSet { attachedPlatformView?.refresh() } }
    /// The view was opened, clicked or typed in, or measured anew.
    var onUse: () -> Void = {}
    /// Someone at this Mac uses the terminal: it is as large as they have it again.
    fileprivate func use() {
        if fitted != nil { fitted = nil }
        onUse()
    }
    var isSurfaceVisible = true { didSet { attachedPlatformView?.setSurfaceVisible(isSurfaceVisible) } }
    /// A session just gone to asks before its page is in the window: the keyboard is given once it is, unless that
    /// takes so long that the person has gone on to something else.
    private var focusWanted: ContinuousClock.Instant?
    func requestFocus() {
        guard let view = attachedPlatformView, view.window != nil else { focusWanted = .now; return }
        focusWanted = nil
        _ = view.acquireProgrammaticFocus()
    }
    /// Whether the keyboard was asked for just before the page came into the window.
    fileprivate func takeFocusWanted() -> Bool {
        defer { focusWanted = nil }
        return focusWanted.map { $0.duration(to: .now) < .seconds(1) } ?? false
    }
    func mount(_ view: WorkspaceTerminalView) {
        attachedPlatformView = view
        view.state = self
        view.setSurfaceVisible(isSurfaceVisible)
        view.refresh()
    }
}

@MainActor final class WorkspaceTerminalView: NSView, NSSearchFieldDelegate, @preconcurrency NSTextInputClient {
    weak var state: TerminalViewState?
    @MainActor private final class RendererCache {
        let handle = oc_cache_new()!
        isolated deinit { oc_cache_drop(handle) }
    }
    private static let cache = RendererCache()
    private(set) var metal: RuneLayer?
    private var host: OpaquePointer?
    private(set) var stream: TerminalStream?
    var send: ((Data) -> Void)?
    private var task: Task<Void, Never>?
    private var visible = true
    // Keep pointer coordinates and host-owned PTY sizes aligned with OpenCode's grid.
    let gridInset = CGFloat(oc_grid_inset())
    private var cell = NSSize(width: 8, height: 17)
    private var interpretingKey: NSEvent?
    private var preedit: NSTextField?
    private var markedSelection = NSRange(location: 0, length: 0)
    private var zoom = 0.0
    private var selecting = false
    private var linkClick: (String, Bool, NSPoint)?
    private(set) var submittedFrameCount: UInt64 = 0
    /// The size of the picture up; none until this terminal's own is.
    private var drawn: NSSize?
    private(set) var grid: PtyGeometry?
    /// How wide it is drawn while the column it is in slides to another width: the wider of the two, cut off by the view. At each width between, its
    /// program would be told of a new size and draw its whole screen again, fifteen times in a quarter of a second.
    private var held: CGFloat?
    private var room: NSSize { NSSize(width: held ?? bounds.width, height: bounds.height) }
    var openLink: (String, String?, Bool) -> Void = { _, _, _ in }
    var visibilityChanged: () -> Void = {}
    var refusesFocus: () -> Bool = { false }
    var isMouseCaptured: Bool { host.map { oc_tracking($0) } ?? false }
    override var acceptsFirstResponder: Bool { !refusesFocus() }
    override var isFlipped: Bool { true }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        registerForDraggedTypes(TerminalDrop.types)
        NotificationCenter.default.addObserver(self, selector: #selector(cameToFront), name: NSApplication.didBecomeActiveNotification, object: nil)
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
    isolated deinit {
        task?.cancel()
        if let host { oc_drop(host) }
    }
    override func becomeFirstResponder() -> Bool {
        guard !refusesFocus(), super.becomeFirstResponder() else { return false }
        refresh()
        return true
    }
    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok { unmarkText(); refresh() }
        return ok
    }
    func acquireProgrammaticFocus() -> Bool { !refusesFocus() && window?.makeFirstResponder(self) == true }
    @objc private func cameToFront() {
        if window?.isVisible == true, !isHiddenOrHasHiddenAncestor { state?.use() }
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { state?.use() }
        refresh(); schedule(); visibilityChanged()
        // Whoever holds it lets go of the terminals on show alone, and this one may be back at another width.
        if window == nil { held = nil }
        // After the page is mounted, and the one before it is gone.
        if window != nil, state?.takeFocusWanted() == true { DispatchQueue.main.async { [weak self] in self?.state?.requestFocus() } }
    }
    override func viewDidHide() { super.viewDidHide(); schedule(); visibilityChanged() }
    override func viewDidUnhide() { super.viewDidUnhide(); refresh(); schedule(); visibilityChanged() }
    override func layout() {
        super.layout()
        // Held at one size, a slide moves nothing in it.
        if held == nil || drawn != room { resize() }
    }
    override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); refresh() }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); applyStyle() }
    /// Its column is about to slide, and may come to be this much wider.
    func hold(widening extra: CGFloat) {
        held = max(held ?? 0, bounds.width + max(0, extra))
        clipsToBounds = true
        resize()
    }
    /// The column stands: it is as wide as its view again.
    func letGo() {
        guard held != nil else { return }
        held = nil
        resize()
    }
    private func resize() {
        refresh()
        if drawn != room { tick() }
    }
    func setSurfaceVisible(_ value: Bool) { visible = value; schedule() }

    func refresh() {
        let room = room
        guard let state, room.width >= 32, room.height >= 28 else { return }
        let scale = window?.backingScaleFactor ?? 2
        updateLayerSize(scale)
        if host == nil {
            guard let h = oc_new(Float(room.width), Float(room.height),
                                 Float(scale), UUID().uuidString), let inbox = oc_stream(h) else { return }
            host = h
            let stream = TerminalStream(inbox)
            self.stream = stream
            state.pipe?.install(stream)
            applyStyle()
            schedule()
            return
        }
        guard let host else { return }
        var w: Float = 0, h: Float = 0
        oc_layout(host, Float(room.width), Float(room.height), Float(scale),
                  window?.firstResponder === self, &w, &h)
        guard w > 0, h > 0 else { return }
        cell = NSSize(width: CGFloat(w), height: CGFloat(h))
        let next = PtyGeometry(cols: state.fitted?.cols ?? UInt16(clamping: max(1, Int((room.width - 2 * gridInset) / cell.width))),
                               rows: state.fitted?.rows ?? UInt16(clamping: max(1, Int((room.height - 2 * gridInset) / cell.height))),
                               cellWidthPixels: UInt32((cell.width * scale).rounded()),
                               cellHeightPixels: UInt32((cell.height * scale).rounded()))
        if grid != next {
            grid = next
            if let pipe = state.pipe { pipe.resize(next) }
            else { stream?.resize(next.cols, next.rows, width: next.cellWidthPixels, height: next.cellHeightPixels) }
            state.onUse()
        }
    }
    func applyStyle() {
        guard let host, let style = state?.style else { return }
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let theme = PtyTheme(.resolved(dark ? style.darkTheme : style.lightTheme, dark: dark))
        state?.pipe?.setTheme(theme)
        let size = Float(Double(style.font.size) + zoom)
        oc_style(host, style.renderFamily, size, style.renderWeight, dark, theme.colors, style.thicken)
        refresh()
    }

    private func updateLayerSize(_ scale: CGFloat) {
        metal?.contentsScale = scale
        metal?.drawableSize = CGSize(width: room.width * scale, height: room.height * scale)
    }

    private func schedule() {
        guard let host else { return }
        guard visible, window != nil, !isHiddenOrHasHiddenAncestor else {
            task?.cancel(); task = nil
            oc_trim(host, Self.cache.handle)
            if let metal {
                if layer === metal { layer = CALayer() }
                self.metal = nil
                drawn = nil
                metal.releaseFrames()
            }
            return
        }
        guard task == nil else { return }
        // A new one each time: one that was another terminal's shows that one's picture for a frame, whatever is drawn in it.
        let drawable = RuneLayer()
        drawable.host = self
        metal = drawable
        // Remote panels live in a clear window. WindowServer can hold all
        // its drawables while the display sleeps. Rune reads the pixels
        // directly, so keep that layer out of the window's presentation tree.
        if window?.alphaValue != 0 {
            layer = drawable
            // Each picture goes up with what else changes on the screen, so neither an empty page nor one of another size is
            // seen first. Never turned off again: a layer that goes back to its own time is left empty, one switch in three.
            drawable.presentsWithTransaction = true
        }
        drawable.isHidden = true
        drawable.contentsGravity = .topLeft
        updateLayerSize(window?.backingScaleFactor ?? 2)
        tick()
        task = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                self?.tick()
                try? await Task.sleep(for: .milliseconds(8))
            }
        }
    }
    private func tick(capturing: Bool = false) {
        guard let host, let metal else { return }
        if oc_frame(host, Unmanaged.passUnretained(metal).toOpaque(), Self.cache.handle, capturing) {
            submittedFrameCount &+= 1
            metal.isHidden = false
            drawn = room
            if let preedit { positionPreedit(preedit) }
        } else {
            metal.restWhenIdle()
        }
        pollInput()
    }

    func capture() async -> CGImage? {
        guard let host, let metal else { return nil }
        tick()
        guard let capture = oc_capture(host) else { return nil }
        defer { oc_capture_drop(capture) }
        for _ in 0..<100 {
            guard self.metal === metal, !Task.isCancelled else { return nil }
            tick(capturing: true)
            var count = 0
            if let bytes = oc_captured(capture, &count) {
                return NSBitmapImageRep(data: Data(bytes: bytes, count: count))?.cgImage
            }
            try? await Task.sleep(for: .milliseconds(8))
        }
        return nil
    }

    private func inputQueued() {
        state?.pipe?.personIsTyping()
        guard let stream else { return }
        // Finish even if the tab is hidden before the next display tick.
        Task { [weak self] in
            _ = await Task.detached { stream.waitForStream() }.value
            self?.pollInput()
        }
    }

    private func pollInput() {
        guard let host else { return }
        oc_input(host, Unmanaged.passUnretained(self).toOpaque()) { context, bytes, size in
                guard let context, let bytes else { return }
                MainActor.assumeIsolated {
                    let view = Unmanaged<WorkspaceTerminalView>.fromOpaque(context).takeUnretainedValue()
                    let data = Data(bytes: bytes, count: size)
                    if let send = view.send { send(data) } else { view.state?.pipe?.write(data) }
                }
        }
    }
    func text(_ op: Int32 = 0, _ column: UInt16 = 0, _ row: UInt16 = 0) -> String? {
        guard let host, let p = oc_text(host, op, column, row) else { return nil }
        defer { oc_free(p) }
        return String(cString: p)
    }
    @discardableResult func paste(text: String) -> Bool {
        guard let host, !text.contains("\0") else { return false }
        oc_paste(host, text)
        inputQueued()
        return true
    }
    @objc func copy(_ sender: Any?) {
        guard let value = text(1), !value.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }
    @objc func paste(_ sender: Any?) {
        let board = TerminalPastePayload.clipboard
        if let value = TerminalPastePayload.text(from: board) { paste(text: value) }
        else if let pending = TerminalPastePayload.stageable(from: board) {
            Task { [weak self] in
                if let paths = await TerminalPastePayload.stage(pending) { self?.paste(text: paths) }
            }
        }
    }
    override func selectAll(_ sender: Any?) { if let host { oc_mouse(host, 5, 0, 0, 0, 0, 0) } }
    private func sendBytes(_ data: Data) {
        guard let host else { return }
        data.withUnsafeBytes { oc_raw(host, $0.bindMemory(to: UInt8.self).baseAddress, $0.count) }
        inputQueued()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard let host, event.type == .keyDown, event.modifierFlags.contains(.command), !refusesFocus()
        else { return super.performKeyEquivalent(with: event) }
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let key = event.charactersIgnoringModifiers?.lowercased()
        let searching = findField?.currentEditor().map { $0 === window?.firstResponder } ?? false
        guard window?.firstResponder === self || searching else { return super.performKeyEquivalent(with: event) }
        if !searching, !hasMarkedText(), let binding = state?.style.binding(for: event) {
            sendBytes(binding)
            return true
        }
        if key == "f", flags == .command { showFind(); return true }
        if key == "g", findField != nil, flags == .command || flags == [.command, .shift] {
            oc_find_step(host, !flags.contains(.shift))
            return true
        }
        guard !searching, flags == .command || (flags == [.command, .shift] && key == "+")
        else { return super.performKeyEquivalent(with: event) }
        switch event.keyCode {
        case 123: sendBytes(Data([1]))       // Beginning of line
        case 124: sendBytes(Data([5]))       // End of line
        case 51: sendBytes(Data([21]))       // Delete to beginning
        case 126, 115: oc_scroll_to_edge(host, false)
        case 125, 119: oc_scroll_to_edge(host, true)
        default:
            switch key {
            case "v": paste(nil)
            case "c": copy(nil)
            case "a": selectAll(nil)
            case "k": oc_clear_screen(host)
            case "+", "=": changeZoom(1)
            case "-": changeZoom(-1)
            case "0": zoom = 0; applyStyle()
            default: return super.performKeyEquivalent(with: event)
            }
        }
        return true
    }

    private func changeZoom(_ delta: Double) {
        let base = Double(state?.style.font.size ?? 13)
        zoom = min(96, max(6, base + zoom + delta)) - base
        applyStyle()
    }

    // The field uses the native input method. OpenCode searches the worker's
    // scrollback and paints the matches directly on the terminal grid.
    private var findField: NSSearchField?
    @objc private func showFind() {
        guard let host else { return }
        let field = findField ?? NSSearchField()
        if findField == nil {
            field.placeholderString = String(localized: "Find in Terminal")
            field.setAccessibilityLabel(field.placeholderString)
            field.delegate = self
            field.sendsSearchStringImmediately = true
            field.translatesAutoresizingMaskIntoConstraints = false
            addSubview(field)
            NSLayoutConstraint.activate([
                field.topAnchor.constraint(equalTo: topAnchor, constant: 6),
                field.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
                field.widthAnchor.constraint(lessThanOrEqualToConstant: 280),
                field.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, multiplier: 0.9)
            ])
            let width = field.widthAnchor.constraint(equalToConstant: 280)
            width.priority = .defaultHigh
            width.isActive = true
            findField = field
        }
        if let selection = text(1), !selection.contains("\n"), selection.utf8.count <= 200 {
            field.stringValue = selection
        }
        oc_find(host, field.stringValue)
        window?.makeFirstResponder(field)
        field.selectText(nil)
    }

    private func closeFind() {
        guard let field = findField else { return }
        field.delegate = nil
        findField = nil
        field.removeFromSuperview()
        if let host { oc_find(host, "") }
        _ = acquireProgrammaticFocus()
    }

    func controlTextDidChange(_ notification: Notification) {
        guard let host, let field = findField else { return }
        oc_find(host, field.stringValue)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard let host, control === findField else { return false }
        switch selector {
        case #selector(NSResponder.cancelOperation(_:)): closeFind()
        case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertLineBreak(_:)):
            oc_find_step(host, NSApp.currentEvent?.modifierFlags.contains(.shift) != true)
        default: return false
        }
        return true
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard !isMouseCaptured || event.modifierFlags.contains(.shift) else { return nil }
        let menu = NSMenu()
        func item(_ title: String, _ action: Selector, _ key: String) {
            menu.addItem(withTitle: title, action: action, keyEquivalent: key).target = self
        }
        if text(1)?.isEmpty == false { item(String(localized: "Copy"), #selector(copy(_:)), "c") }
        item(String(localized: "Paste"), #selector(paste(_:)), "v")
        item(String(localized: "Select All"), #selector(selectAll(_:)), "a")
        menu.addItem(.separator())
        item(String(localized: "Find…"), #selector(showFind), "f")
        return menu
    }

    private func mods(_ event: NSEvent) -> UInt8 {
        let flags = event.modifierFlags
        return (flags.contains(.shift) ? 1 : 0) | (flags.contains(.control) ? 2 : 0) | (flags.contains(.option) ? 4 : 0)
    }
    override func keyDown(with event: NSEvent) {
        guard let host, !refusesFocus() else { return }
        state?.use()
        if !hasMarkedText(), let binding = state?.style.binding(for: event) {
            sendBytes(binding)
            return
        }
        if !hasMarkedText() {
            if event.keyCode == 53, findField != nil { closeFind(); return }
            if mods(event) == 4 {
                switch event.keyCode {
                case 123: sendBytes(Data([27, 98])); return
                case 124: sendBytes(Data([27, 102])); return
                case 51: sendBytes(Data([27, 127])); return
                default: break
                }
            }
        }
        let value = event.characters ?? ""
        if hasMarkedText() || (mods(event) & 2 == 0 && !event.modifierFlags.contains(.function) &&
            (value.isEmpty || value.unicodeScalars.allSatisfy { $0.value >= 32 && $0.value != 127 })) {
            interpretingKey = hasMarkedText() ? nil : event
            defer { interpretingKey = nil }
            interpretKeyEvents([event])
            return
        }
        let plain = event.charactersIgnoringModifiers?.unicodeScalars.first?.value ?? 0
        oc_key(host, event.keyCode, mods(event), "", plain)
        inputQueued()
    }
    func insertText(_ string: Any, replacementRange: NSRange) {
        let value = (string as? NSAttributedString)?.string ?? string as? String ?? ""
        unmarkText()
        guard let host, !value.isEmpty else { return }
        if let event = interpretingKey, event.characters == value {
            let plain = event.characters(byApplyingModifiers: []) ?? event.charactersIgnoringModifiers?.lowercased()
            oc_key(host, event.keyCode, mods(event), value, plain?.unicodeScalars.first?.value ?? 0)
        } else {
            oc_key(host, .max, 0, value, 0)
        }
        inputQueued()
    }
    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        interpretingKey = nil
        let value = (string as? NSAttributedString) ?? NSAttributedString(string: string as? String ?? "")
        guard value.length > 0 else { unmarkText(); return }
        let label = preedit ?? NSTextField(labelWithString: "")
        let text = NSMutableAttributedString(attributedString: value)
        let start = min(selectedRange.location, text.length)
        markedSelection = NSRange(location: start, length: min(selectedRange.length, text.length - start))
        let style = state?.style ?? TerminalStyle()
        let size = CGFloat(Double(style.font.size) + zoom)
        let font = NSFont(name: style.renderFamily, size: size) ?? NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
        text.addAttributes([.font: font, .underlineStyle: NSUnderlineStyle.single.rawValue],
                           range: NSRange(location: 0, length: text.length))
        text.addAttribute(.backgroundColor, value: NSColor.selectedTextBackgroundColor, range: markedSelection)
        label.drawsBackground = true
        label.backgroundColor = .textBackgroundColor
        label.attributedStringValue = text
        if preedit == nil { preedit = label; addSubview(label) }
        positionPreedit(label)
        inputContext?.invalidateCharacterCoordinates()
    }
    private func positionPreedit(_ label: NSTextField) {
        let rect = cursorRect
        let width = min(bounds.width, label.intrinsicContentSize.width + 4)
        label.frame = NSRect(x: min(rect.minX, bounds.width - width), y: rect.minY,
                             width: width, height: max(rect.height, label.intrinsicContentSize.height))
    }
    func unmarkText() {
        preedit?.removeFromSuperview()
        preedit = nil
        markedSelection = NSRange(location: 0, length: 0)
    }
    func hasMarkedText() -> Bool { preedit != nil }
    func markedRange() -> NSRange {
        NSRange(location: preedit == nil ? NSNotFound : 0, length: preedit?.attributedStringValue.length ?? 0)
    }
    func selectedRange() -> NSRange { markedSelection }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [.underlineStyle, .markedClauseSegment] }
    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        guard let value = preedit?.attributedStringValue, range.location < value.length else { return nil }
        let part = NSRange(location: range.location, length: min(range.length, value.length - range.location))
        actualRange?.pointee = part
        return value.attributedSubstring(from: part)
    }
    func characterIndex(for point: NSPoint) -> Int { NSNotFound }
    private var cursorRect: NSRect {
        var col: UInt16 = 0, row: UInt16 = 0
        if let host { oc_cursor(host, &col, &row) }
        return NSRect(x: gridInset + CGFloat(col) * cell.width, y: gridInset + CGFloat(row) * cell.height,
                      width: cell.width, height: cell.height)
    }
    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        var rect = cursorRect
        if let preedit {
            let text = preedit.attributedStringValue
            let offset = min(range.location, text.length)
            rect.origin = preedit.frame.origin
            rect.origin.x += text.attributedSubstring(from: NSRange(location: 0, length: offset)).size().width
            actualRange?.pointee = NSRange(location: offset, length: 0)
        }
        return window?.convertToScreen(convert(rect, to: nil)) ?? .zero
    }
    private func mouse(_ event: NSEvent, _ op: Int32) {
        guard let host else { return }
        let point = convert(event.locationInWindow, from: nil)
        let x = max(0, point.x - gridInset), y = max(0, point.y - gridInset)
        let col = UInt16(clamping: Int(x / cell.width)), row = UInt16(clamping: Int(y / cell.height))
        let capture = isMouseCaptured && !event.modifierFlags.contains(.shift)
        let external = event.modifierFlags.contains(.option)
        if op == 1, external || (!capture && event.modifierFlags.contains(.command)),
           let url = text(2, col, row) {
            linkClick = (url, external, point)
            return
        }
        let action: Int32 = capture ? (op == 1 ? 7 : op == 4 ? 9 : 8) : (op == 1 ? Int32(max(1, min(3, event.clickCount))) : op)
        let scale = window?.backingScaleFactor ?? 2
        if capture || op != 8 { oc_mouse(host, action, col, row, Float(x * scale), Float(y * scale), mods(event)) }
    }
    override func mouseDown(with event: NSEvent) {
        _ = acquireProgrammaticFocus()
        state?.use()
        linkClick = nil
        mouse(event, 1)
        selecting = linkClick == nil
    }
    override func mouseDragged(with event: NSEvent) { if selecting { mouse(event, 4) } }
    override func mouseUp(with event: NSEvent) {
        if let (link, external, start) = linkClick {
            let end = convert(event.locationInWindow, from: nil)
            if hypot(start.x - end.x, start.y - end.y) <= 4 {
                let pwd = text(3) ?? ""
                let directory = pwd.hasPrefix("/") ? pwd : URL(string: pwd)?.path
                openLink(link, directory?.hasPrefix("/") == true ? directory : nil, external)
            }
            linkClick = nil
        } else if selecting { mouse(event, 8) }
        selecting = false
    }
    override func scrollWheel(with event: NSEvent) {
        guard let host, event.scrollingDeltaY != 0 else { return }
        state?.use()
        let amount = event.scrollingDeltaY / (event.hasPreciseScrollingDeltas ? cell.height : 1)
        if isMouseCaptured && !event.modifierFlags.contains(.shift) {
            let metalScale = window?.backingScaleFactor ?? 2
            let p = convert(event.locationInWindow, from: nil)
            oc_mouse(host, amount > 0 ? 10 : 11, 0, 0, Float((p.x - gridInset) * metalScale), Float((p.y - gridInset) * metalScale), mods(event))
        } else {
            oc_mouse(host, 6, 0, 0, Float(amount), 0, 0)
        }
    }
}
