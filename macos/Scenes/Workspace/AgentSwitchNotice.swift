import AppKit

/// A strip of glass floating over a session, which slides up into place and never takes a click. It floats rather than
/// taking a row, which would resize the terminal and reflow the agent's screen.
@MainActor class NoticeView: NSView {
    /// Made with the first thing it says: each session gone to makes a notice, and few ever speak.
    private var glass: NSGlassEffectView?
    private(set) var shown = false
    var content: NSView? {
        get { glass?.contentView }
        set {
            if glass == nil, newValue != nil {
                let glass = NSGlassEffectView()
                glass.fill(self)
                self.glass = glass
                needsLayout = true
            }
            glass?.contentView = newValue
            superview?.needsLayout = true
        }
    }
    var size: NSSize { content?.fittingSize ?? .zero }

    init() {
        super.init(frame: .zero)
        alphaValue = 0
        isHidden = true
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func layout() { super.layout(); glass?.cornerRadius = bounds.height / 2 }

    func setShown(_ value: Bool, then done: (@MainActor () -> Void)? = nil) {
        guard value != shown else { return }
        shown = value
        if value { isHidden = false }
        superview?.needsLayout = true
        if value, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            wantsLayer = true
            let slide = CABasicAnimation(keyPath: "transform.translation.y")
            slide.fromValue = superview?.isFlipped == true ? 24 : -24
            slide.duration = 0.2
            slide.timingFunction = .init(name: .easeOut)
            layer?.add(slide, forKey: "slide")
        }
        NSAnimationContext.runAnimationGroup { animation in
            animation.duration = 0.2
            animator().alphaValue = value ? 1 : 0
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                // Out of reach of VoiceOver and voice control too.
                if let self, !self.shown { self.isHidden = true }
                done?()
            }
        }
    }
}

/// The model the keyboard is choosing, at the foot of the terminal: the presets in Next Model's
/// order on one strip of glass, the chosen one picked out, as the system's own switchers show where
/// a step landed. Like ⌘Tab: each press of Next Model or of a preset's key moves the pick while its
/// modifiers are held, and letting them go takes the strip away and switches the agent to it. The
/// toolbar names no model, so this is where a switch is seen to happen.
final class AgentSwitchNotice: NoticeView {
    private let model: SessionWorkspaceViewModel
    private let keys = KeysView()
    /// The terminal is on screen, with an agent in it.
    var allowed = false { didSet { if allowed != oldValue { update() } } }
    private var observing: Observing?

    init(model: SessionWorkspaceViewModel) {
        self.model = model
        super.init()
        keys.model = model
        addSubview(keys)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        observing = Observing { [weak self] in self?.update() }
    }
    isolated deinit { observing?.end() }

    private func update() {
        guard let notice = model.switchNotice, allowed else { return setShown(false) { [weak self] in if self?.shown == false { self?.content = nil } } }
        content = strip(notice.preset.selection)
        setAccessibilityLabel(String(localized: "Switching to \(title(notice.preset.selection))"))
        setShown(true)
        // A choice made with nothing held, from the menu bar, switches at once.
        if !KeysView.modifiersHeld(NSEvent.modifierFlags) { DispatchQueue.main.async { [model] in model.commitPresetChoice() } }
    }

    func place(in area: NSRect) {
        let size = size
        guard size.width > 0 else { return }
        let width = min(size.width, area.width - 32)
        frame = NSRect(x: area.midX - width / 2, y: area.maxY - 24 - size.height, width: width, height: size.height).integral
    }

    /// The presets, or only the choice when it is none of them.
    private func strip(_ selection: AgentSelection) -> NSView {
        let presets = model.agentPresets
        let chosen = presets.first { model.agentCatalog.selection($0.selection, isRunning: selection, among: presets) }
        let rows = chosen == nil ? [AgentPreset(id: "chosen", selection: selection)] : presets
        let stack = NSStackView(views: rows.map { preset in pill(preset, on: chosen == nil || preset.id == chosen?.id) })
        stack.spacing = 2
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 4, bottom: 4, right: 4)
        return stack
    }

    private func pill(_ preset: AgentPreset, on: Bool) -> NSView {
        // Black on a light window, white on a dark one: the pick, in no agent's colour.
        let ink: NSColor = on ? .windowBackgroundColor : Theme.palette.textSecondary.nsColor
        let text = NSMutableAttributedString(string: title(preset.selection),
                                             attributes: [.font: NSFont.systemFont(ofSize: 13, weight: on ? .semibold : .regular), .foregroundColor: ink])
        if let shortcut = preset.shortcut {
            text.append(NSAttributedString(string: "  " + shortcut.title, attributes: [
                .font: NSFont.systemFont(ofSize: 13), .foregroundColor: on ? ink.withAlphaComponent(0.6) : Theme.palette.textTertiary.nsColor]))
        }
        let label = NSTextField(labelWithAttributedString: text)
        let pill = PaintedView(on ? .labelColor : .clear)
        pill.radius = 15
        label.translatesAutoresizingMaskIntoConstraints = false
        pill.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 12), label.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -12),
            label.centerYAnchor.constraint(equalTo: pill.centerYAnchor), pill.heightAnchor.constraint(equalToConstant: 30)])
        return pill
    }

    private func title(_ selection: AgentSelection) -> String {
        let listed = model.agentCatalog.model(selection.model)
        let effort = listed?.efforts.first { $0.id == selection.effort }?.name
        return [listed?.name ?? selection.model, effort].compactMap { $0 }.joined(separator: " ")
    }
}

/// A command the agent could not be given, on the same glass, which goes by itself.
final class AgentCommandErrorNotice: NoticeView {
    static let time: Duration = .seconds(5)
    private let model: SessionWorkspaceViewModel
    private let label = NSTextField(wrappingLabelWithString: "")
    private var observing: Observing?
    private var ending: (error: String, task: Task<Void, Never>)?

    init(model: SessionWorkspaceViewModel) {
        self.model = model
        super.init()
        setAccessibilityIdentifier("workspace-agent-error")
        observing = Observing { [weak self] in self?.update() }
    }
    isolated deinit { observing?.end(); ending?.task.cancel() }

    private func strip() -> NSView {
        let icon = NSImageView(image: NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: nil)!)
        icon.contentTintColor = Theme.palette.warn.nsColor
        label.font = .systemFont(ofSize: 12)
        label.textColor = Theme.palette.warn.nsColor
        label.isSelectable = false
        label.maximumNumberOfLines = 2
        let stack = NSStackView(views: [icon, label])
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 6, left: 14, bottom: 6, right: 14)
        return stack
    }

    private func update() {
        // Not over the switcher, which stands where it does.
        guard let error = model.agentCommandError, model.switchNotice == nil else {
            ending?.task.cancel(); ending = nil
            return setShown(false)
        }
        if content == nil { content = strip() }
        label.stringValue = error
        superview?.needsLayout = true
        setShown(true)
        guard ending?.error != error else { return }
        ending?.task.cancel()
        ending = (error, Task { [model] in
            do { try await Task.sleep(for: Self.time) } catch { return }
            model.dismissAgentCommandError(error)
        })
    }

    func place(in area: NSRect, atTop: Bool) {
        let room = max(0, area.width - 32)
        label.preferredMaxLayoutWidth = max(0, room - 28 - 22)
        let size = size
        let width = min(size.width, room), height = max(30, size.height)
        frame = NSRect(x: area.midX - width / 2, y: atTop ? area.minY + 24 : area.maxY - 24 - height, width: width, height: height).integral
    }
}

/// The keys that end a choice: letting go of the shortcut's modifiers switches, Escape keeps the
/// model. Leaving the app, whose modifiers it then never sees let go, switches too.
private final class KeysView: NSView {
    weak var model: SessionWorkspaceViewModel?
    private var monitor: Monitor?
    private var resign: Observer?

    static func modifiersHeld(_ flags: NSEvent.ModifierFlags) -> Bool {
        !flags.intersection([.command, .control, .option, .shift]).isEmpty
    }

    final class Monitor: @unchecked Sendable {
        let token: Any
        init(_ token: Any) { self.token = token }
        deinit { NSEvent.removeMonitor(token) }
    }
    final class Observer: @unchecked Sendable {
        let token: NSObjectProtocol
        init(_ token: NSObjectProtocol) { self.token = token }
        deinit { NotificationCenter.default.removeObserver(token) }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        monitor = nil
        resign = nil
        guard window != nil else { return }
        let token = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { [weak self] event in
            guard let self, let model = self.model, model.switchNotice != nil else { return event }
            if event.type == .keyDown {
                guard event.keyCode == 53, event.window === self.window else { return event }
                model.cancelPresetChoice()
                return nil
            }
            if !Self.modifiersHeld(event.modifierFlags) { model.commitPresetChoice() }
            return event
        }
        monitor = token.map(Monitor.init)
        resign = Observer(NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.model?.commitPresetChoice() }
        })
    }
}
