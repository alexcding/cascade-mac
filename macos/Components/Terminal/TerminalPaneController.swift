import AppKit

/// The emulator surface, full-bleed. Failures draw *over* it rather than above it, so the
/// terminal keeps one size — and therefore one PTY geometry — no matter what state it is in.
/// The surface and all it shows are the session's: this only attaches it, may go at any time, and shows another's when asked (`show`).
@MainActor final class TerminalPaneController: NSViewController {
    private(set) var session: TerminalSession
    private var observing: Observing?
    private var generation: UUID?
    private weak var surface: WorkspaceTerminalView?
    /// Made with the first thing it says.
    private var banner: TerminalBanner?
    private let dictation: TerminalDictationView
    /// Made once a paired device writes in it.
    private var input: TerminalInputField?
    private var occlusion: (any NSObjectProtocol)?

    init(session: TerminalSession) {
        self.session = session
        dictation = .over(session)
        super.init(nibName: nil, bundle: nil)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        let root = Root()
        root.color = .windowBackgroundColor
        root.controller = self
        view = root
        root.addSubview(dictation)
        observing = Observing { [weak self] in self?.update() }
    }

    func show(_ next: TerminalSession) {
        guard next !== session else { return }
        observing?.end()
        let window = view.window
        if window != nil { moved(to: nil) }
        // Out before the next is told it is on screen, as when the page itself changed.
        surface?.removeFromSuperview()
        input?.removeFromSuperview()
        input = nil
        session = next
        dictation.follow(next)
        generation = nil
        observing = Observing { [weak self] in self?.update() }
        if let window { moved(to: window) }
        view.needsLayout = true
    }

    /// Attaches the session's surface, and another when it is restarted.
    private func update() {
        guard generation != session.surfaceGeneration else { return }
        generation = session.surfaceGeneration
        surface?.removeFromSuperview()
        let next = session.surface.makePlatformView()
        view.addSubview(next, positioned: .below, relativeTo: nil)
        next.frame = surfaceFrame
        session.surface.mount(next)
        surface = next
    }

    /// Never under 240 points high: a shell squeezed to a few rows loses its lines.
    private var surfaceFrame: NSRect {
        NSRect(x: 0, y: 0, width: view.bounds.width, height: max(240, view.bounds.height))
    }

    /// AppKit watches what a view's `layout()` reads from the models, and lays it out again as that changes.
    fileprivate func layout() {
        let bounds = view.bounds
        surface?.frame = surfaceFrame
        let notice = session.notice, takesWords = session.takesWords
        if notice != nil, banner == nil {
            let made = TerminalBanner()
            made.dismiss = { [weak self] in self?.session.dismissNotice() }
            view.addSubview(made)
            banner = made
        }
        banner?.isHidden = notice == nil
        if let notice, let banner {
            banner.message = notice
            let width = max(0, bounds.width - 20)
            banner.frame = NSRect(x: 10, y: 10, width: width, height: banner.height(for: width))
        }
        dictation.isHidden = !takesWords
        let size = dictation.size
        dictation.frame = NSRect(x: bounds.width - size.width - 12, y: bounds.height - size.height - 12, width: size.width, height: size.height)
        // At the top, so the shell prompt at the foot of the terminal stays visible.
        let writes = takesWords && TerminalInputField.shown(session.lineInput)
        if writes, input == nil {
            let field = TerminalInputField(session: session)
            view.addSubview(field, positioned: .below, relativeTo: banner)
            input = field
        }
        input?.isHidden = !writes
        if writes, let input {
            let width = max(0, min(520, bounds.width) - 24)
            input.frame = NSRect(x: bounds.width - width - 12, y: 12, width: width, height: input.height(for: width))
            input.needsLayout = true
        }
    }

    fileprivate func moved(to window: NSWindow?) {
        if let occlusion { NotificationCenter.default.removeObserver(occlusion); self.occlusion = nil }
        guard window != nil else {
            // Nothing on screen would say the microphone is on.
            session.dictation.end()
            return session.presentation.disappear()
        }
        session.presentation.appear()
        occlusion = NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main) { [weak self] note in
            nonisolated(unsafe) let note = note
            MainActor.assumeIsolated { self?.session.presentation.windowOcclusionChanged(note) }
        }
        Task { [session] in await session.presentation.start() }
    }

    isolated deinit {
        observing?.end()
        dictation.leave()
        if let occlusion { NotificationCenter.default.removeObserver(occlusion) }
    }

    private final class Root: PaintedView {
        weak var controller: TerminalPaneController?
        override func layout() { super.layout(); controller?.layout() }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); controller?.moved(to: window) }
        /// A shell still starting takes no clicks.
        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let hit = super.hitTest(point) else { return nil }
            guard let controller, !controller.session.ready, let surface = controller.surface else { return hit }
            return hit.isDescendant(of: surface) ? self : hit
        }
    }
}

/// Dismissible: a failure that has already been read must not keep covering output.
/// Dismissing only hides the banner — it does not clear the underlying error.
private final class TerminalBanner: PaintedView {
    var dismiss: () -> Void = {}
    var message = "" { didSet { if message != oldValue { label.stringValue = message; needsLayout = true } } }
    private let icon = NSImageView(image: NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)!)
    private let label = NSTextField(wrappingLabelWithString: "")
    private let close = NSButton()

    init() {
        super.init(Theme.palette.dangerBackground.nsColor)
        border = Theme.palette.border.nsColor
        radius = 8
        icon.contentTintColor = Theme.palette.danger.nsColor
        icon.symbolConfiguration = .init(pointSize: 12, weight: .regular)
        label.font = .systemFont(ofSize: 12)
        label.isSelectable = true
        close.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: String(localized: "Dismiss"))?
            .withSymbolConfiguration(.init(pointSize: 9, weight: .semibold))
        close.isBordered = false
        close.contentTintColor = Theme.palette.textSecondary.nsColor
        close.setAccessibilityLabel(String(localized: "Dismiss"))
        close.target = self
        close.action = #selector(pressed)
        [icon, label, close].forEach(addSubview)
    }

    @objc private func pressed() { dismiss() }

    private func textWidth(_ width: CGFloat) -> CGFloat { max(40, width - 12 - 16 - 8 - 8 - 16 - 12) }
    func height(for width: CGFloat) -> CGFloat {
        ceil(label.cell!.cellSize(forBounds: NSRect(x: 0, y: 0, width: textWidth(width), height: .greatestFiniteMagnitude)).height) + 18
    }
    override func layout() {
        super.layout()
        icon.frame = NSRect(x: 12, y: 9, width: 16, height: 16)
        label.frame = NSRect(x: 36, y: 9, width: textWidth(bounds.width), height: bounds.height - 18)
        close.frame = NSRect(x: bounds.width - 28, y: 9, width: 16, height: 16)
    }
}
