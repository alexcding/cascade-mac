import AppKit
import Network

/// The picked tab of a paired Mac, live: its picture, which a click taps, a drag or two fingers scroll and a pinch zooms.
/// It watches from the moment it is in a window until it leaves it. The model is kept by what it is shown in.
final class RemoteBrowserView: NSView {
    private let task: String, model: RemoteBrowserModel, read: RemoteBrowserRead
    private let surface = Surface()
    private let wheel = NSProgressIndicator()
    private let problem = NSStackView(), reason = NSTextField.note()
    private let viewOnly = Badge(String(localized: "View only"), font: .preferredFont(forTextStyle: .caption1), color: .secondaryLabelColor, inset: NSSize(width: 8, height: 4))
    private let missed = Badge(String(localized: "Page changed. Tap again."), font: .preferredFont(forTextStyle: .callout), color: .labelColor, inset: NSSize(width: 10, height: 10))
    private var observing: [Observing] = []
    private var watching: Task<Void, Never>?, network: Task<Void, Never>?, forgetting: Task<Void, Never>?
    private var expensive = false { didSet { if expensive != oldValue { tellData() } } }

    init(task: String, model: RemoteBrowserModel, read: @escaping RemoteBrowserRead) {
        (self.task, self.model, self.read) = (task, model, read)
        super.init(frame: .zero)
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
        for part in [surface, wheel, problem, viewOnly, missed] { part.translatesAutoresizingMaskIntoConstraints = false; addSubview(part) }
        NSLayoutConstraint.activate([
            surface.topAnchor.constraint(equalTo: topAnchor), surface.bottomAnchor.constraint(equalTo: bottomAnchor),
            surface.leadingAnchor.constraint(equalTo: leadingAnchor), surface.trailingAnchor.constraint(equalTo: trailingAnchor),
            wheel.centerXAnchor.constraint(equalTo: centerXAnchor), wheel.centerYAnchor.constraint(equalTo: centerYAnchor),
            problem.centerXAnchor.constraint(equalTo: centerXAnchor), problem.centerYAnchor.constraint(equalTo: centerYAnchor),
            problem.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -32),
            viewOnly.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10), viewOnly.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
            missed.centerXAnchor.constraint(equalTo: centerXAnchor), missed.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -16),
        ])
        observing = [
            Observing { [weak self] in self?.show() },
            Observing(reading: { model.missedTap }) { [weak self] in self?.tellMissed($0) },
            Observing(reading: { model.retry }) { [weak self] _ in self?.watch() },
        ]
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    isolated deinit {
        observing.forEach { $0.end() }
        [watching, network, forgetting].forEach { $0?.cancel() }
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

    /// The picture. A trackpad's two fingers scroll the page and pinch it, as they do a web view here.
    final class Surface: NSView {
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

        override func mouseDown(with event: NSEvent) {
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
