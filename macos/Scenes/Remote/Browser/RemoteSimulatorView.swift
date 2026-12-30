import AppKit
import AVFoundation

/// The device a paired Mac's session has open: its own screen and nothing around it, worked with the mouse as with a
/// finger. While none is open there, or where that Mac is too old to pass one on, its Simulator tab as it is drawn there.
final class RemoteSimulatorView: NSView {
    private let task: String, open: RemoteLine.Open, panel: () -> NSView
    private let model = SimulatorModel()
    private let glass: Glass
    private let wheel = NSProgressIndicator()
    private var shownPanel: NSView?
    private var watching: Task<Void, Never>?
    private var observing: Observing?

    init(task: String, open: @escaping RemoteLine.Open, panel: @escaping () -> NSView) {
        (self.task, self.open, self.panel) = (task, open, panel)
        glass = Glass(model)
        super.init(frame: .zero)
        wheel.style = .spinning
        wheel.controlSize = .small
        wheel.isDisplayedWhenStopped = false
        [glass, wheel].forEach(addSubview)
        observing = Observing { [weak self] in self?.show() }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    isolated deinit {
        observing?.end()
        watching?.cancel()
    }

    private func show() {
        glass.isHidden = model.refused
        glass.alphaValue = model.ready ? 1 : 0
        if model.refused || model.ready { wheel.stopAnimation(nil) } else { wheel.startAnimation(nil) }
        guard model.refused != (shownPanel != nil) else { return }
        shownPanel?.removeFromSuperview()
        shownPanel = model.refused ? panel() : nil
        shownPanel?.fill(self)
    }

    override func layout() {
        super.layout()
        glass.frame = bounds
        wheel.sizeToFit()
        wheel.setFrameOrigin(NSPoint(x: bounds.midX - wheel.frame.width / 2, y: bounds.midY - wheel.frame.height / 2))
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        watching?.cancel()
        glass.lift()
        watching = window == nil ? nil : Task { [model, task, open] in await model.follow(task: task, open: open) }
    }

    /// One finger: the mouse while it is down, or two fingers on a trackpad, which drag it as a finger scrolls.
    final class Glass: NSView {
        private let model: SimulatorModel
        lazy var touch: (String, CGPoint) -> Void = { [weak self] in self?.model.touch($0, at: $1) }
        /// Where the finger is, in the device's points; nil while none is down.
        private var finger: CGPoint?
        /// Where two fingers began to scroll, and where they have dragged it to.
        private var scroll: (start: CGPoint, now: CGPoint)?

        init(_ model: SimulatorModel) {
            self.model = model
            super.init(frame: .zero)
            wantsLayer = true
            layer?.addSublayer(model.layer)
            setAccessibilityElement(true)
            setAccessibilityRole(.group)
            setAccessibilityLabel(String(localized: "Simulator"))
            setAccessibilityIdentifier("remote-simulator")
        }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            model.layer.frame = bounds
            CATransaction.commit()
        }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { false }

        /// From the top, as the device counts.
        private func place(_ event: NSEvent) -> CGPoint {
            let point = convert(event.locationInWindow, from: nil)
            return CGPoint(x: point.x, y: bounds.height - point.y)
        }
        private func down(at point: CGPoint) {
            lift()
            guard let place = model.place(point, in: bounds.size, beginning: true) else { return }
            finger = place
            touch("down", place)
        }
        private func move(to point: CGPoint) {
            guard let finger, let place = model.place(point, in: bounds.size, beginning: false), place != finger else { return }
            self.finger = place
            touch("move", place)
        }
        func lift() {
            scroll = nil
            guard let finger else { return }
            self.finger = nil
            touch("up", finger)
        }

        override func mouseDown(with event: NSEvent) { down(at: place(event)) }
        override func mouseDragged(with event: NSEvent) { move(to: place(event)) }
        override func mouseUp(with event: NSEvent) {
            move(to: place(event))
            lift()
        }
        override func scrollWheel(with event: NSEvent) {
            // The device goes on by itself after a flick, as fast as it was let go.
            guard event.momentumPhase.isEmpty else { return }
            if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
                if scroll != nil { lift() }
                return
            }
            let unit: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 16
            drag(by: CGSize(width: event.scrollingDeltaX * unit, height: event.scrollingDeltaY * unit), at: place(event))
            // A wheel with notches never says it has ended.
            if event.phase.isEmpty { lift() }
        }
        func drag(by distance: CGSize, at point: CGPoint) {
            guard distance != .zero, scroll != nil || finger == nil else { return }
            if scroll == nil {
                down(at: point)
                guard finger != nil else { return }
                scroll = (point, point)
            }
            guard var scroll else { return }
            scroll.now = CGPoint(x: scroll.now.x + distance.width, y: scroll.now.y + distance.height)
            // Past the screen's edge a finger is lifted and put down again where it began.
            if !model.screen(in: bounds.size).contains(scroll.now) {
                lift()
                down(at: scroll.start)
                scroll.now = CGPoint(x: scroll.start.x + distance.width, y: scroll.start.y + distance.height)
            }
            self.scroll = scroll
            move(to: scroll.now)
        }
    }
}
