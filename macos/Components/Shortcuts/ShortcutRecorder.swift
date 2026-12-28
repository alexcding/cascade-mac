import AppKit

/// Click, then press the combination. Escape leaves it as it was; Delete clears it. The recording ends too when the view leaves
/// its window or the window closes.
final class ShortcutRecorder: NSView {
    var shortcut: KeyShortcut? { didSet { draw() } }
    private let placeholder: String
    /// Why a combination cannot be used, or nil when it can. A refused press is reported and
    /// the shortcut stays as it was.
    private let conflict: (KeyShortcut) -> String?
    private let rejected: (String?) -> Void
    private let recorded: (KeyShortcut?) -> Void
    private let button = PressButton("", press: {})
    private var monitor: Any?
    private var closing: (any NSObjectProtocol)?
    private static weak var current: ShortcutRecorder?
    /// True while any recorder is waiting for a press, so the app's own key monitor stands aside
    /// and the press is recorded, or refused with its reason, rather than carried out.
    static var recording: Bool { current != nil }

    init(placeholder: String = String(localized: "Add Shortcut"), identifier: String? = nil, conflict: @escaping (KeyShortcut) -> String? = { _ in nil },
         rejected: @escaping (String?) -> Void = { _ in }, recorded: @escaping (KeyShortcut?) -> Void) {
        self.placeholder = placeholder
        self.conflict = conflict
        self.rejected = rejected
        self.recorded = recorded
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        button.toolTip = String(localized: "Click, then press a combination that includes ⌘. Delete clears it.")
        if let identifier { for element in [button, button.cell].compactMap({ $0 as? any NSAccessibilityProtocol }) { element.setAccessibilityIdentifier(identifier) } }
        button.press = { [unowned self] in if monitor == nil { start() } else { stop() } }
        button.translatesAutoresizingMaskIntoConstraints = false
        addSubview(button)
        let snug = widthAnchor.constraint(equalToConstant: 96)
        snug.priority = .defaultHigh
        NSLayoutConstraint.activate([snug, widthAnchor.constraint(greaterThanOrEqualToConstant: 96), widthAnchor.constraint(greaterThanOrEqualTo: button.widthAnchor),
                                     button.centerXAnchor.constraint(equalTo: centerXAnchor), button.topAnchor.constraint(equalTo: topAnchor), button.bottomAnchor.constraint(equalTo: bottomAnchor)])
        draw()
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    isolated deinit { stop() }

    override func viewWillMove(toWindow next: NSWindow?) {
        super.viewWillMove(toWindow: next)
        if next !== window { stop() }
    }
    private func draw() { button.title = monitor != nil ? String(localized: "Press keys…") : shortcut?.title ?? placeholder }

    private func start() {
        Self.current?.stop()
        rejected(nil)
        Self.current = self
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            take(event)
            return nil
        }
        closing = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.stop() } }
        draw()
    }
    /// A press while it records.
    func take(_ event: NSEvent) {
        guard monitor != nil else { return }
        switch event.keyCode {
        case 53: stop()
        case 51, 117: record(nil)
        default:
            guard let value = KeyShortcut(event: event) else { return }
            if let reason = conflict(value) { stop(); rejected(reason) } else { record(value) }
        }
    }
    private func record(_ value: KeyShortcut?) {
        stop()
        shortcut = value
        recorded(value)
    }
    private func stop() {
        guard let monitor else { return }
        NSEvent.removeMonitor(monitor)
        self.monitor = nil
        if let closing { NotificationCenter.default.removeObserver(closing) }
        closing = nil
        if Self.current === self { Self.current = nil }
        draw()
    }
}
