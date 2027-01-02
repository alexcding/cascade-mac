import AppKit

/// Hangs a view under another, as a web app's menus hang: a panel of its own with a rounded edge and a faint shadow, and no
/// popover arrow. It takes the keyboard, for a field in it. A click anywhere else, Escape, the app going to the back or the
/// window closing takes it down; a click on the view it hangs under is left to that view, so a button that opens it closes it too.
/// What it holds sizes itself by its constraints, and the panel follows.
@MainActor final class DropPanel {
    /// `card`: the picker's face with rounder corners, for a menu that stands on the page as a card does.
    enum Style { case standard, glass, card }
    /// It is down, whoever closed it.
    var closed: () -> Void = {}
    var isOpen: Bool { panel != nil }
    private(set) var panel: NSPanel?
    private weak var anchor: NSView?
    /// Where the anchor was when the panel opened, in the window's coordinates, read again only when the window is resized: a
    /// button's label changing as something is picked does not move the panel.
    private var anchorRect = NSRect.zero
    private var chrome: Chrome?
    private var placing = false
    private var monitors: [Any] = []
    private var observers: [any NSObjectProtocol] = []
    /// Room for the shadow, all round.
    static let margin: CGFloat = 20

    func toggle(_ content: @autoclosure () -> NSView, under anchor: NSView, style: Style = .standard) {
        if isOpen { close() } else { open(content(), under: anchor, style: style) }
    }

    func open(_ content: NSView, under anchor: NSView, style: Style = .standard) {
        guard !isOpen, let parent = anchor.window else { return }
        self.anchor = anchor
        anchorRect = anchor.convert(anchor.bounds, to: nil)
        let chrome = Chrome(content, style: style), root = NSView()
        chrome.resized = { [weak self] in self?.placeSoon() }
        chrome.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(chrome)
        NSLayoutConstraint.activate([chrome.topAnchor.constraint(equalTo: root.topAnchor), chrome.leadingAnchor.constraint(equalTo: root.leadingAnchor)])
        let panel = Window(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // The chrome draws a faint one; a window's would be far heavier.
        panel.hasShadow = false
        panel.level = .floating
        panel.animationBehavior = .utilityWindow
        panel.contentView = root
        self.panel = panel
        self.chrome = chrome
        place()
        parent.addChildWindow(panel, ordered: .above)
        panel.makeKeyAndOrderFront(nil)
        watch(parent)
    }

    func close() {
        guard let panel else { return }
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        self.panel = nil
        chrome = nil
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        panel.contentView = nil
        closed()
    }
    isolated deinit { closed = {}; close() }

    /// Once the layout that asked has settled, not in its midst.
    private func placeSoon() {
        guard !placing else { return }
        placing = true
        DispatchQueue.main.async { [weak self] in
            self?.placing = false
            self?.place()
        }
    }

    /// Under the anchor, left edges aligned, kept on the screen; above it when there is no room below.
    private func place() {
        guard let panel, let chrome, let window = anchor?.window else { return }
        let size = chrome.fittingSize, margin = Self.margin, at = window.convertToScreen(anchorRect)
        var origin = NSPoint(x: at.minX - margin, y: at.minY - 4 - size.height + margin)
        if let screen = (window.screen ?? NSScreen.main)?.visibleFrame {
            let left = screen.minX + 8 - margin, right = screen.maxX - size.width - 8 + margin
            origin.x = min(max(origin.x, left), max(left, right))
            if origin.y + margin < screen.minY { origin.y = at.maxY + 4 - margin }
        }
        let frame = NSRect(origin: origin, size: size)
        if panel.frame != frame { panel.setFrame(frame, display: true) }
    }

    private func watch(_ parent: NSWindow) {
        if let monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown], handler: { [weak self] event in
            guard let self, let panel, event.window !== panel else { return event }
            if let anchor, event.window === anchor.window, anchor.bounds.contains(anchor.convert(event.locationInWindow, from: nil)) { return event }
            close()
            return event
        }) { monitors.append(monitor) }
        if let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] event in
            guard let self, let panel, event.keyCode == 53 else { return event }
            // The input method's, while it has words of its own to take back.
            if let field = panel.firstResponder as? NSTextView, field.hasMarkedText() { return event }
            close()
            return nil
        }) { monitors.append(monitor) }
        func on(_ name: Notification.Name, _ object: Any?, _ act: @escaping @MainActor (DropPanel) -> Void) {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { if let self { act(self) } }
            })
        }
        on(NSWindow.willCloseNotification, parent) { $0.close() }
        on(NSWindow.didMiniaturizeNotification, parent) { $0.close() }
        // The panel taking the keyboard is not the window losing it.
        on(NSWindow.didResignKeyNotification, parent) { if NSApp.keyWindow !== $0.panel { $0.close() } }
        on(NSApplication.didResignActiveNotification, nil) { $0.close() }
        on(NSWindow.didResizeNotification, parent) { panel in
            guard let anchor = panel.anchor else { return }
            panel.anchorRect = anchor.convert(anchor.bounds, to: nil)
            panel.place()
        }
    }

    /// A borderless panel that takes the keyboard without bringing the app forward.
    private final class Window: NSPanel { override var canBecomeKey: Bool { true } }

    private final class Chrome: NSView {
        var resized: () -> Void = {}

        init(_ content: NSView, style: Style) {
            super.init(frame: .zero)
            let face: NSView
            switch style {
            case .standard: face = PanelFace(radius: 10)
            case .card: face = PanelFace(radius: 16)
            case .glass:
                let glass = NSGlassEffectView()
                glass.cornerRadius = 13
                face = glass
            }
            for view in [face, content] {
                view.translatesAutoresizingMaskIntoConstraints = false
                addSubview(view)
                NSLayoutConstraint.activate([
                    view.leadingAnchor.constraint(equalTo: leadingAnchor, constant: margin), view.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -margin),
                    view.topAnchor.constraint(equalTo: topAnchor, constant: margin), view.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -margin)])
            }
        }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func setFrameSize(_ size: NSSize) {
            let changed = size != frame.size
            super.setFrameSize(size)
            if changed { resized() }
        }
    }
}

/// A picker panel's face: its fill, hairline and shadow.
final class PanelFace: PaintedView {
    init(radius: CGFloat) {
        super.init(Theme.palette.chatPanel.nsColor)
        self.radius = radius
        border = Theme.palette.chatPanelBorder.nsColor
        layer?.cornerCurve = .continuous
        setAccessibilityElement(false)
    }
    override func updateLayer() {
        super.updateLayer()
        layer?.shadowColor = Theme.palette.chatPanelShadow.nsColor.cgColor
        layer?.shadowOpacity = 1
        layer?.shadowRadius = 7
        layer?.shadowOffset = CGSize(width: 0, height: 4)
    }
}

/// A popover under or over a control, which a press opens and closes.
@MainActor final class DropPopover: NSObject, NSPopoverDelegate {
    var closed: () -> Void = {}
    private var popover: NSPopover?
    var isOpen: Bool { popover != nil }

    func toggle(_ content: @autoclosure () -> NSView, from anchor: NSView, edge: NSRectEdge) {
        if let popover { return popover.performClose(nil) }
        guard anchor.window != nil else { return }
        let popover = NSPopover(), holder = Holder(content())
        popover.contentViewController = holder
        popover.behavior = .transient
        popover.delegate = self
        self.popover = popover
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: edge)
    }
    func close() { popover?.performClose(nil) }
    /// The popover is as large as what it holds, and stays so.
    private final class Holder: NSViewController {
        init(_ content: NSView) {
            super.init(nibName: nil, bundle: nil)
            view = NSView()
            content.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(content)
            NSLayoutConstraint.activate([content.topAnchor.constraint(equalTo: view.topAnchor), content.leadingAnchor.constraint(equalTo: view.leadingAnchor)])
            measure()
        }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func viewDidLayout() { super.viewDidLayout(); measure() }
        private func measure() {
            guard let size = view.subviews.first?.fittingSize, size != preferredContentSize else { return }
            preferredContentSize = size
        }
    }
    func popoverDidClose(_ notification: Notification) {
        popover = nil
        closed()
    }
}
