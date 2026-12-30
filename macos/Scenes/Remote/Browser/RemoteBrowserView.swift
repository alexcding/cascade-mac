import AppKit
import Network

/// The picked tab of a paired Mac, live: its picture, which a click taps, a drag or two fingers scroll and a pinch zooms,
/// and which takes the keyboard once clicked, where that Mac says the tab takes what is typed.
/// It watches from the moment it is in a window until it leaves it. The model is kept by what it is shown in.
final class RemoteBrowserView: NSView {
    private let task: String, model: RemoteBrowserModel, read: RemoteBrowserRead
    private let surface = Surface()
    private let wheel = NSProgressIndicator()
    private let problem = NSStackView(), reason = NSTextField.note()
    private let viewOnly = Badge(String(localized: "View only"), font: .preferredFont(forTextStyle: .caption1), color: .secondaryLabelColor, inset: NSSize(width: 8, height: 4))
    private let missed = Badge(String(localized: "Page changed. Tap again."), font: .preferredFont(forTextStyle: .callout), color: .labelColor, inset: NSSize(width: 10, height: 10))
    private let lost = Badge(String(localized: "Some of what you typed may not have arrived."), font: .preferredFont(forTextStyle: .callout), color: .labelColor, inset: NSSize(width: 10, height: 10))
    private var observing: [Observing] = []
    private var hidingLost: Task<Void, Never>?
    private var watching: Task<Void, Never>?, network: Task<Void, Never>?, forgetting: Task<Void, Never>?
    private var expensive = false { didSet { if expensive != oldValue { tellData() } } }

    init(task: String, model: RemoteBrowserModel, read: @escaping RemoteBrowserRead) {
        (self.task, self.model, self.read) = (task, model, read)
        super.init(frame: .zero)
        model.hasKeyboard = true
        surface.model = model
        surface.layer = model.display.layer
        surface.wantsLayer = true
        wheel.style = .spinning
        wheel.controlSize = .small
        let icon = NSImageView(image: NSImage(systemSymbolName: "square.on.square", accessibilityDescription: nil)!.withSymbolConfiguration(.init(pointSize: 32, weight: .regular))!)
        icon.contentTintColor = .secondaryLabelColor
        icon.setAccessibilityElement(false)
        problem.setViews([icon, NSTextField.line(String(localized: "Tab unavailable"), font: .systemFont(ofSize: 17, weight: .bold)), reason,
                          PressButton(String(localized: "Try Again")) { model.retry += 1 }], in: .center)
        reason.alignment = .center
        problem.orientation = .vertical
        problem.spacing = 8
        for part in [surface, wheel, problem, viewOnly, missed, lost] { part.translatesAutoresizingMaskIntoConstraints = false; addSubview(part) }
        NSLayoutConstraint.activate([
            surface.topAnchor.constraint(equalTo: topAnchor), surface.bottomAnchor.constraint(equalTo: bottomAnchor),
            surface.leadingAnchor.constraint(equalTo: leadingAnchor), surface.trailingAnchor.constraint(equalTo: trailingAnchor),
            wheel.centerXAnchor.constraint(equalTo: centerXAnchor), wheel.centerYAnchor.constraint(equalTo: centerYAnchor),
            problem.centerXAnchor.constraint(equalTo: centerXAnchor), problem.centerYAnchor.constraint(equalTo: centerYAnchor),
            problem.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -32),
            viewOnly.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10), viewOnly.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
            missed.centerXAnchor.constraint(equalTo: centerXAnchor), missed.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -16),
            lost.centerXAnchor.constraint(equalTo: centerXAnchor), lost.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -16),
        ])
        let before = model.lostTyping
        observing = [
            Observing { [weak self] in self?.show() },
            Observing(reading: { model.missedTap }) { [weak self] in self?.tellMissed($0) },
            Observing(changed: { model.lostTyping }) { [weak self] in if $0 != before { self?.tellLost() } },
            Observing(reading: { model.retry }) { [weak self] _ in self?.watch() },
        ]
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    isolated deinit {
        observing.forEach { $0.end() }
        [watching, network, forgetting, hidingLost].forEach { $0?.cancel() }
    }

    override func layout() { super.layout(); model.size = bounds.size }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        network?.cancel()
        network = window == nil ? nil : Task { [weak self] in
            for await path in NWPathMonitor() {
                self?.expensive = path.isExpensive || path.isConstrained || path.usesInterfaceType(.cellular)
            }
        }
        tellData()
        watch()
    }
    private func tellData() { model.lowData = expensive || UserDefaults.standard.bool(forKey: "browser.lowData") }
    private func watch() {
        watching?.cancel()
        watching = window == nil ? nil : Task { [model, task, read] in await model.stream(task: task, read: read) }
    }

    private func show() {
        let failed = model.error != nil, ready = model.ready
        surface.alphaValue = ready ? 1 : 0
        reason.stringValue = model.error ?? ""
        problem.isHidden = !failed
        wheel.isHidden = failed || ready
        if wheel.isHidden { wheel.stopAnimation(nil) } else { wheel.startAnimation(nil) }
        viewOnly.isHidden = !model.viewOnly
    }
    private func tellMissed(_ id: String?) {
        forgetting?.cancel()
        missed.isHidden = id == nil
        guard let id else { return }
        forgetting = Task { [model] in
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            if model.missedTap == id { model.missedTap = nil }
        }
    }

    private func tellLost() {
        hidingLost?.cancel()
        lost.isHidden = false
        hidingLost = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            self?.lost.isHidden = true
        }
    }

    /// The picture. A trackpad's two fingers scroll the page and pinch it, as they do a web view here. The keyboard is its
    /// once it is clicked: words go as they are written, an input method's too, and other keys by their names.
    final class Surface: NSView, @preconcurrency NSTextInputClient {
        weak var model: RemoteBrowserModel?
        lazy var move: RemoteBrowserMove = { [weak self] in self?.model?.move(at: $0, by: $1, zoom: $2) }
        /// Where a press began, the picture it was of, and how far it went that was scrolled already: nil while it may still be a tap.
        private var press: (start: CGPoint, seen: String, dragged: CGSize?)?
        /// How fast the drag goes, in points a second.
        private var speed = CGSize.zero, last: (at: CGSize, time: TimeInterval)?

        /// From the top, as the picture is counted.
        private func place(_ event: NSEvent) -> CGPoint {
            let point = convert(event.locationInWindow, from: nil)
            return CGPoint(x: point.x, y: isFlipped ? point.y : bounds.height - point.y)
        }
        override func scrollWheel(with event: NSEvent) {
            // A wheel counts lines; a trackpad, points, and goes on by itself after a flick.
            let unit: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 16
            move(place(event), CGSize(width: -event.scrollingDeltaX * unit, height: -event.scrollingDeltaY * unit), 1)
        }
        override func magnify(with event: NSEvent) { move(place(event), .zero, 1 + event.magnification) }

        override var acceptsFirstResponder: Bool { model?.canType == true }
        lazy var type: ([RemoteStroke]) -> Void = { [weak self] in self?.model?.type($0) }
        /// What an input method is still composing, shown where the page was last clicked: the caret is in the picture.
        private var preedit: NSTextField?
        private var chosen = NSRange(location: 0, length: 0), caret = NSPoint.zero

        override func resignFirstResponder() -> Bool {
            let gone = super.resignFirstResponder()
            if gone { inputContext?.discardMarkedText(); unmarkText() }
            return gone
        }
        override func keyDown(with event: NSEvent) {
            guard acceptsFirstResponder else { return super.keyDown(with: event) }
            if !hasMarkedText(), let stroke = RemoteStroke(event) { return type([stroke]) }
            // A command is this Mac's, but for those of the Edit menu below.
            if event.modifierFlags.contains(.command) { return super.keyDown(with: event) }
            interpretKeyEvents([event])
        }
        /// This Mac's clipboard, typed there.
        @objc func paste(_ sender: Any?) {
            guard acceptsFirstResponder, let text = NSPasteboard.general.string(forType: .string), text.utf8.count <= 256 * 1024 else { return NSSound.beep() }
            type(RemoteStroke.words(from: text))
        }
        override func selectAll(_ sender: Any?) { if acceptsFirstResponder { type([.letter("a", [.command])]) } }

        func insertText(_ string: Any, replacementRange: NSRange) {
            unmarkText()
            type(RemoteStroke.words(from: Self.plain(string)))
        }
        /// Every key with a meaning of its own went by name: what is left does nothing, with no beep.
        override func doCommand(by selector: Selector) {}
        func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
            let text = Self.plain(string)
            guard !text.isEmpty else { return unmarkText() }
            let label = preedit ?? NSTextField(labelWithString: "")
            if preedit == nil {
                label.drawsBackground = true
                label.backgroundColor = .textBackgroundColor
                addSubview(label)
                preedit = label
            }
            label.attributedStringValue = NSAttributedString(string: text, attributes: [.underlineStyle: NSUnderlineStyle.single.rawValue, .font: NSFont.systemFont(ofSize: 14),
                                                                                       .foregroundColor: NSColor.labelColor])
            label.sizeToFit()
            label.setFrameOrigin(NSPoint(x: max(0, min(caret.x, bounds.width - label.frame.width)), y: max(0, min(caret.y, bounds.height - label.frame.height))))
            chosen = selectedRange
        }
        private static func plain(_ string: Any) -> String { (string as? NSAttributedString)?.string ?? string as? String ?? "" }
        func unmarkText() {
            preedit?.removeFromSuperview()
            preedit = nil
            chosen = NSRange(location: 0, length: 0)
        }
        func hasMarkedText() -> Bool { preedit != nil }
        func markedRange() -> NSRange { NSRange(location: preedit == nil ? NSNotFound : 0, length: preedit?.attributedStringValue.length ?? 0) }
        func selectedRange() -> NSRange { chosen }
        func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
        func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? { nil }
        func characterIndex(for point: NSPoint) -> Int { NSNotFound }
        func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
            let place = preedit?.frame ?? NSRect(x: caret.x, y: caret.y, width: 1, height: 18)
            return window?.convertToScreen(convert(place, to: nil)) ?? .zero
        }

        override func mouseDown(with event: NSEvent) {
            if acceptsFirstResponder { window?.makeFirstResponder(self) }
            caret = convert(event.locationInWindow, from: nil)
            press = (place(event), model?.presentedCursor ?? "", nil)
            (speed, last) = (.zero, (.zero, event.timestamp))
            model?.touch(true)
        }
        override func mouseDragged(with event: NSEvent) {
            guard let press else { return }
            let now = place(event), to = CGSize(width: now.x - press.start.x, height: now.y - press.start.y)
            guard press.dragged != nil || hypot(to.width, to.height) >= 6 else { return }
            model?.touch(false)
            move(press.start, Self.way(from: to, to: press.dragged ?? .zero), 1)
            if let last, event.timestamp > last.time {
                let time = event.timestamp - last.time
                speed = CGSize(width: (to.width - last.at.width) / time, height: (to.height - last.at.height) / time)
            }
            last = (to, event.timestamp)
            self.press?.dragged = to
        }
        override func mouseUp(with event: NSEvent) {
            guard let press else { return }
            self.press = nil
            model?.touch(false)
            guard press.dragged != nil else { model?.tap(at: press.start, seen: press.seen); return }
            // Held still before it was let go, it goes no further.
            guard let last, event.timestamp - last.time < 0.08 else { return }
            model?.coast(at: press.start, by: CGSize(width: -speed.width * 0.25, height: -speed.height * 0.25))
        }
        /// The page goes the other way than the pointer.
        private static func way(from pointer: CGSize, to before: CGSize) -> CGSize {
            CGSize(width: before.width - pointer.width, height: before.height - pointer.height)
        }
    }

    /// A few words over the picture, which take no click.
    private final class Badge: NSVisualEffectView {
        init(_ text: String, font: NSFont, color: NSColor, inset: NSSize) {
            super.init(frame: .zero)
            material = .popover
            blendingMode = .withinWindow
            state = .active
            wantsLayer = true
            isHidden = true
            NSTextField.line(text, font: font, color: color).pin(to: self, insets: NSEdgeInsets(top: inset.height, left: inset.width, bottom: inset.height, right: inset.width))
        }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func layout() { super.layout(); layer?.cornerRadius = bounds.height / 2 }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
