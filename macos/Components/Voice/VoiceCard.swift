import AppKit

/// Whether the microphone's card is up. It opens by itself, when a permission or the shared screen needs
/// the person; a click anywhere else, or on the card itself, closes it, and still does what it was for.
@MainActor @Observable final class VoiceCardState {
    private(set) var shown = false
    @ObservationIgnored private var monitor: Any?

    func open() {
        guard !shown else { return }
        shown = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            self?.clicked(event)
            return event
        }
    }

    /// A click anywhere in the app while the card is up: off it, the card closes.
    func clicked(_ event: NSEvent) {
        if !VoiceCardRegion.holds(event) { close() }
    }

    func close() {
        guard shown else { return }
        shown = false
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}

/// The card's place, and the microphone's: a click there is about voice control itself, so it neither
/// closes the card nor counts as your taking over from it (`UserInputWatch`). Over the switch it takes
/// the right click, a Control-click included, and does nothing with it, so it never presses the switch;
/// every other click goes to what is under it.
final class VoiceCardRegion: NSView {
    private static let all = NSHashTable<VoiceCardRegion>.weakObjects()
    var ignoresRightClick = false

    /// Whether a mouse event is in one of them.
    static func holds(_ event: NSEvent) -> Bool {
        guard let window = event.window else { return false }
        return holds(event.locationInWindow, in: window)
    }
    static func holds(_ point: NSPoint, in window: NSWindow) -> Bool {
        all.allObjects.contains { $0.window === window && !$0.isHiddenOrHasHiddenAncestor && $0.bounds.contains($0.convert(point, from: nil)) }
    }

    override init(frame: NSRect = .zero) {
        super.init(frame: frame)
        Self.all.add(self)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private static func isRightClick(_ event: NSEvent?) -> Bool {
        guard let event else { return false }
        return event.type == .rightMouseDown || event.type == .leftMouseDown && event.modifierFlags.contains(.control)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        ignoresRightClick && Self.isRightClick(NSApp.currentEvent) ? super.hitTest(point) : nil
    }
    override func rightMouseDown(with event: NSEvent) {}
    override func mouseDown(with event: NSEvent) {}
}

/// Floats the microphone's card at the foot of a view, the sidebar, over its lists and within its sides. The view holds it.
@MainActor final class VoiceCardOverlay {
    private weak var over: NSView?
    private let voice: VoiceControl, state: VoiceCardState
    private var card: VoiceCard?
    private var observing: [Observing] = []

    init(voice: VoiceControl, state: VoiceCardState, over view: NSView) {
        (self.voice, self.state, over) = (voice, state, view)
        var asked = voice.permissionHelp
        observing = [
            Observing(reading: { state.shown }) { [weak self] in self?.show($0) },
            Observing(reading: { voice.permissionHelp }) { count in
                if count != asked, count > 0 { state.open() }
                asked = count
            },
            Observing(reading: { voice.desktop.failed }) { failed in if failed, voice.liveControl { state.open() } },
        ]
    }
    isolated deinit { observing.forEach { $0.end() } }

    private func show(_ shown: Bool) {
        guard shown != (card != nil), let over else { return }
        let still = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        /// It grows out of the microphone, at the footer's end, and goes back into it.
        func corner(_ card: NSView) -> NSPoint { NSPoint(x: card.frame.maxX, y: over.isFlipped ? card.frame.maxY + 10 : card.frame.minY - 10) }
        if let card {
            self.card = nil
            card.vanish(to: still ? 1 : 0.8, about: corner(card)) { card.removeFromSuperview() }
        } else {
            let card = VoiceCard(voice: voice) { [state] in state.close() }
            card.translatesAutoresizingMaskIntoConstraints = false
            over.addSubview(card)
            NSLayoutConstraint.activate([card.leadingAnchor.constraint(equalTo: over.leadingAnchor, constant: 8), card.trailingAnchor.constraint(equalTo: over.trailingAnchor, constant: -8),
                                         card.bottomAnchor.constraint(equalTo: over.bottomAnchor, constant: -VoiceFooterButton.height - 4)])
            self.card = card
            over.layoutSubtreeIfNeeded()
            card.appear(from: still ? 1 : 0.8, about: corner(card), time: still ? 0.15 : 0.3)
        }
    }
}

/// What voice control hears and did last, on glass over the microphone: how loud it hears, the last
/// phrase with what came of it, the two before, what it works on by itself, and the tokens it has used.
/// Switched off, only that it is.
final class VoiceCard: NSView {
    private let voice: VoiceControl
    private let pressed: () -> Void
    private let column = ColumnStack(spacing: 12, insets: NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14))
    private let privacy = VoicePrivacyList()
    /// Made once: made with the rest, the whole card would be made again for each level.
    private let bars: VoiceLevelBars
    private var observing: Observing?
    private var heard: [any NSObjectProtocol] = []
    nonisolated static let identifier = "voice-card"

    init(voice: VoiceControl, pressed: @escaping () -> Void) {
        self.voice = voice
        self.pressed = pressed
        bars = VoiceLevelBars(voice: voice)
        super.init(frame: .zero)
        let glass = NSGlassEffectView()
        glass.cornerRadius = 18
        glass.fill(self)
        VoiceCardRegion().fill(self)
        column.pin(to: self)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(String(localized: "Voice Control"))
        setAccessibilityIdentifier(Self.identifier)
        observing = Observing { [weak self] in self?.show() }
        for name in [NSApplication.didBecomeActiveNotification, UserDefaults.didChangeNotification] {
            heard.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.showPrivacy() }
            })
        }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    isolated deinit {
        observing?.end()
        heard.forEach(NotificationCenter.default.removeObserver)
    }
    override var isFlipped: Bool { true }
    /// A click on it, off its buttons.
    override func mouseDown(with event: NSEvent) { if voice.enabled { pressed() } }

    private func showPrivacy() { privacy.isHidden = !privacy.refresh(voice) }

    private func show() {
        column.removeAll()
        let title = NSTextField.line(status, font: .systemFont(ofSize: 13, weight: .semibold), color: failed ? Theme.palette.danger.nsColor : .labelColor)
        if failed {
            column.add(note(status, font: .systemFont(ofSize: 13, weight: .semibold), color: Theme.palette.danger.nsColor, lines: 4))
        } else {
            column.add(NSStackView.bar([title], voice.enabled && !voice.liveControl ? [bars] : []))
        }
        column.add(privacy)
        showPrivacy()
        if voice.enabled { activity() }
        if voice.call.active || !voice.enabled { callControls() }
        if !voice.call.active, voice.tasks.isEmpty, !voice.prefersLive {
            rule()
            column.add(note(String(localized: "Stream your microphone to Codex for conversation and app actions until you hang up.")))
            let live = button(String(localized: "Live Voice Control"), "cursorarrow.rays") { [voice] in voice.startLiveControl() }
            live.isEnabled = ![.thinking, .speaking, .starting].contains(voice.status)
            column.add(live, wide: false)
        }
    }

    private func rule() { column.add(NSView.rule()) }
    private func note(_ text: String, font: NSFont = .systemFont(ofSize: 12), color: NSColor = .secondaryLabelColor, lines: Int = 0) -> NSTextField {
        let label = NSTextField.note(text, font: font, color: color)
        label.maximumNumberOfLines = lines
        label.cell?.truncatesLastVisibleLine = lines > 0
        return label
    }
    private func button(_ title: String, _ symbol: String? = nil, press: @escaping () -> Void) -> PressButton {
        let button = PressButton(title, press: press)
        if let symbol {
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            button.imagePosition = .imageLeading
            button.imageHugsTitle = true
        }
        return button
    }

    private func callControls() {
        guard voice.call.active else {
            column.add(note(String(localized: "Start a separate voice chat with Codex. Your screen and project stay private.")))
            let talk = button(String(localized: "Talk to Codex"), "waveform") { [voice] in voice.startCall() }
            talk.bezelColor = .controlAccentColor
            column.add(talk, wide: false)
            return
        }
        if voice.liveControl, voice.call.state == .connected, PreferenceSwitch.isOn(VoicePictures.key, standard: true) {
            rule()
            if voice.desktop.selection != nil {
                let shared = NSTextField.line(String(localized: "Screen shared on request"), font: .systemFont(ofSize: 12, weight: .medium))
                let icon = NSImageView(image: NSImage(systemSymbolName: "rectangle.inset.filled.on.rectangle", accessibilityDescription: nil)!)
                column.add(NSStackView.bar([icon, shared]))
                column.add(button(String(localized: "Stop Sharing")) { [voice] in voice.desktop.stop() }, wide: false)
            } else if voice.desktop.choosing {
                column.add(button(String(localized: "Cancel")) { [voice] in voice.desktop.stop() }, wide: false)
            } else {
                column.add(note(String(localized: "Choose a window or display. Codex gets one image each time you ask about your screen.")))
                column.add(button(String(localized: "Share Screen…"), "rectangle.on.rectangle") { [voice] in voice.desktop.choose() }, wide: false)
                if voice.desktop.failed {
                    column.add(note(String(localized: "Couldn’t read the shared screen."), font: .preferredFont(forTextStyle: .caption1), color: Theme.palette.danger.nsColor))
                }
            }
        }
        let end = button(String(localized: "End Codex Call"), "phone.down.fill") { [voice] in voice.call.end() }
        end.hasDestructiveAction = true
        column.add(end, wide: false)
    }

    private func activity() {
        if case .failed(let message) = voice.speaker.state {
            column.add(note(message, font: .preferredFont(forTextStyle: .caption1), color: Theme.palette.danger.nsColor, lines: 3))
        }
        if let last = voice.exchanges.last {
            let plate = PaintedView(.wash(0.06))
            plate.radius = 12
            plate.layer?.cornerCurve = .continuous
            line(last, size: 14, weight: .semibold, lines: 2).pin(to: plate, insets: NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12))
            column.add(plate)
        } else {
            column.add(note(String(localized: "Ask a question or say what to do.")))
        }
        voice.exchanges.dropLast().reversed().forEach { column.add(line($0, size: 12, weight: .medium, lines: 1)) }
        if !voice.tasks.open.isEmpty {
            rule()
            for task in voice.tasks.open {
                let title = NSTextField.line(task.title, font: .systemFont(ofSize: 12, weight: .medium))
                title.toolTip = task.title
                let stop = button(String(localized: "Stop")) { [voice] in voice.stopTask(task.id) }
                stop.controlSize = .small
                column.add(NSStackView.bar([title], [stop]))
            }
        }
        // Voice control's own, since it was switched on: the plan's share counts every use of Codex.
        if !voice.liveControl, voice.tally.totalTokens > 0 {
            rule()
            let figures = ColumnStack(spacing: 4)
            figures.add(usage(String(localized: "Voice usage"), String(localized: "\(UsageStats.compact(Double(voice.tally.totalTokens))) tokens")))
            figures.add(usage(String(localized: "At this rate"), String(localized: "\(UsageStats.compact(voice.tally.perHour())) an hour")))
            column.add(figures)
        }
    }

    private func usage(_ title: String, _ value: String) -> NSView {
        .bar([.line(title, font: .systemFont(ofSize: 12), color: .secondaryLabelColor)] as [NSTextField], [NSTextField.line(value, font: .systemFont(ofSize: 12, weight: .semibold))]) as NSStackView
    }

    private var failed: Bool {
        if case .failed = voice.call.state { return true }
        if case .failed = voice.status { return true }
        return false
    }

    private var status: String {
        if voice.call.isMuted { return String(localized: "Microphone muted") }
        if voice.liveControl, voice.call.state == .connecting { return String(localized: "Connecting…") }
        if voice.liveControl, voice.status == .listening { return String(localized: "Live Voice Control") }
        return switch voice.status {
        case .off:
            switch voice.call.state {
            case .idle: String(localized: "Voice control is off")
            case .connecting: String(localized: "Connecting…")
            case .connected: String(localized: "Connected")
            case .failed(let reason): reason
            }
        case .starting: String(localized: "Starting…")
        case .listening, .speaking: String(localized: "Listening")
        case .thinking: String(localized: "Thinking")
        case .failed(let reason): reason
        }
    }

    private func line(_ exchange: VoiceControl.Exchange, size: CGFloat, weight: NSFont.Weight, lines: Int) -> NSView {
        let words = ColumnStack(spacing: 2)
        // With no words heard, the title is why it failed.
        words.add(note(exchange.title, font: .systemFont(ofSize: size, weight: weight),
                       color: exchange.heard.isEmpty && exchange.state == .failed ? Theme.palette.danger.nsColor : .labelColor, lines: lines))
        if !exchange.detail.isEmpty {
            let ink: NSColor = switch exchange.state {
            case .done: Theme.palette.success.nsColor
            case .failed: Theme.palette.danger.nsColor
            case .doing, .nothing: .secondaryLabelColor
            }
            words.add(note(exchange.detail, color: ink, lines: lines))
        }
        words.toolTip = [exchange.title, exchange.detail].filter { !$0.isEmpty }.joined(separator: "\n")
        return words
    }
}

/// The microphone's level as a few bars, each its own share of it. It follows the level by itself, so a level
/// told many times a second redraws the bars alone.
private final class VoiceLevelBars: NSView {
    private static let shares: [CGFloat] = [0.35, 0.55, 0.85, 0.65, 1, 0.5, 0.75, 0.4]
    private let bars = shares.map { _ in PaintedView(Theme.palette.accent.nsColor) }
    private var observing: Observing?

    init(voice: VoiceControl) {
        super.init(frame: .zero)
        bars.forEach { $0.radius = 1.5; addSubview($0) }
        setAccessibilityElement(false)
        observing = Observing { [weak self] in self?.show(CGFloat(voice.level)) }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    isolated deinit { observing?.end() }
    override var intrinsicContentSize: NSSize { NSSize(width: CGFloat(bars.count) * 5 - 2, height: 18) }

    private func show(_ level: CGFloat) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.1
            context.allowsImplicitAnimation = true
            for (index, bar) in bars.enumerated() {
                let tall = 3 + 15 * min(1, max(0, level)) * Self.shares[index]
                bar.frame = NSRect(x: CGFloat(index) * 5, y: 9 - tall / 2, width: 3, height: tall)
            }
        }
    }
}
