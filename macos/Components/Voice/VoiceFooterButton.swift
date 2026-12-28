import AppKit

/// Voice control's switch, at the footer's end beside Settings. Off, a circular waveform.
/// Starting, a spinner. Listening in phrase mode, a light blue mic with a level meter, so it is plain
/// the app hears; it pulses while the model reads a phrase. Then for a moment a check when something
/// was done, or a dash when nothing was. A failure is a crossed-out microphone whose tooltip says why;
/// what to say instead of a phrase nothing could be done for is said under the AI's pointer
/// (`FakeCursor.say`). A click only switches it, and a right click does nothing: its card (`VoiceCard`)
/// opens by itself, when a permission or the shared screen needs the person.
///
/// In a call, the red phone that ends it stands there, with the captions' and the microphone's buttons before it.
final class VoiceFooterButton: NSView {
    private let voice: VoiceControl
    /// The footer's height, which the card floats above.
    static let height: CGFloat = 42

    private let captions = VoiceIconButton(identifier: "voice-call-captions")
    private let sharing = VoiceIconButton()
    private let microphone = VoiceIconButton(identifier: "voice-call-microphone")
    private let end = VoiceIconButton(ignoresRightClick: true)
    private let control = VoiceIconButton(identifier: VoiceControl.footerIdentifier, ignoresRightClick: true)
    private let glyph: VoiceGlyph
    private let badge = PaintedView(Theme.palette.accent.nsColor), count = NSTextField(labelWithString: "")
    private lazy var wide = widthAnchor.constraint(equalToConstant: 0)
    private var inCall = false
    private var observing: Observing?
    private var preferences: (any NSObjectProtocol)?

    init(voice: VoiceControl) {
        self.voice = voice
        glyph = VoiceGlyph(voice: voice)
        super.init(frame: .zero)
        wantsLayer = true
        // Under the button's region, which takes a right click and a Control-click.
        control.addSubview(glyph, positioned: .below, relativeTo: nil)
        badge.radius = 6.5
        badge.addSubview(count)
        count.font = .systemFont(ofSize: 9, weight: .bold)
        count.textColor = .white
        count.setAccessibilityElement(false)
        control.addSubview(badge, positioned: .above, relativeTo: glyph)
        [captions, sharing, microphone, control, end].forEach { $0.wantsLayer = true; addSubview($0) }
        captions.press = {
            UserDefaults.standard.set(!PreferenceSwitch.isOn(FakeCursor.captionsKey, standard: true), forKey: FakeCursor.captionsKey)
            FakeCursor.shared.captionsChanged()
        }
        sharing.press = { voice.desktop.stop() }
        microphone.press = { voice.call.toggleMute() }
        end.press = { voice.call.end() }
        control.press = { voice.toggle() }
        wide.isActive = true
        setContentHuggingPriority(.required, for: .horizontal)
        observing = Observing { [weak self] in self?.show() }
        preferences = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.show() }
        }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    isolated deinit {
        observing?.end()
        preferences.map(NotificationCenter.default.removeObserver)
    }
    override var isFlipped: Bool { true }

    private var help: String {
        let agent = voice.agent.title
        return switch voice.status {
        case .off: String(localized: "Turn On Voice Control (\(agent))")
        case .starting: String(localized: "Starting \(agent) for voice control…")
        case .thinking: String(localized: "\(agent) is reading what you said…")
        case .listening, .speaking:
            if !voice.tasks.open.isEmpty {
                String(localized: "Voice control is on (\(agent)). Working on its own: \(voice.tasks.open.map(\.title).joined(separator: "; ")). Say “stop” to end it.")
            } else if let last = voice.lastCommand { String(localized: "Voice control is on (\(agent)). Last: \(last)") }
            else { String(localized: "Voice control is on (\(agent)). Ask a question or say what to do.") }
        case .failed(let reason): reason
        }
    }

    private func show() {
        let call = voice.call, calling = call.active
        let captioned = PreferenceSwitch.isOn(FakeCursor.captionsKey, standard: true)
        captions.show(captioned ? "captions.bubble.fill" : "captions.bubble",
                      title: captioned ? String(localized: "Hide text under the pointer") : String(localized: "Show text under the pointer"),
                      lit: captioned ? Theme.palette.accent.nsColor : nil)
        microphone.show(call.isMuted ? "mic.slash.fill" : "mic.fill",
                        title: call.isMuted ? String(localized: "Unmute microphone") : String(localized: "Mute microphone"),
                        lit: call.isMuted ? Theme.palette.danger.nsColor : nil)
        sharing.show("rectangle.inset.filled.on.rectangle", title: String(localized: "Stop Sharing"), size: 13, ink: Theme.palette.accent.nsColor)
        end.show("phone.down.fill", title: String(localized: "End Codex Call"), size: 13, ink: Theme.palette.danger.nsColor)
        end.say(call.state == .connecting ? String(localized: "Connecting…") : String(localized: "Connected"))
        end.pulses = call.state == .connecting
        // While it works on its own, how many things it works on, so nothing it does is a surprise.
        let working = voice.enabled ? voice.tasks.open.count : 0
        badge.isHidden = working == 0
        count.stringValue = working.formatted()
        control.name(String(localized: "Voice Control"), help: help)
        control.say(!voice.enabled ? String(localized: "Off") : working == 0 ? String(localized: "On") : String(localized: "On, \(working) tasks"))

        let shown: [NSView] = calling ? [captions] + (voice.desktop.selection == nil ? [] : [sharing]) + [microphone, end]
            : PreferenceSwitch.isOn(VoiceControl.buttonKey, standard: true) || voice.enabled ? [control] : []
        place(shown, moved: calling != inCall)
        inCall = calling
    }

    /// From the leading edge, in the order they stand. The parts that come at a call's start grow out of the waveform's place.
    private func place(_ shown: [NSView], moved: Bool) {
        let before = subviews.filter { !$0.isHidden }
        guard shown != before else { return }
        var x: CGFloat = 0
        for part in subviews { part.isHidden = !shown.contains(part) }
        for part in shown {
            let width: CGFloat = part === end || part === control ? 42 : part === sharing ? 26 : 30
            part.frame = NSRect(x: x, y: 0, width: width, height: Self.height)
            x += width
        }
        glyph.frame = NSRect(x: 6, y: 6, width: 30, height: 30)
        let size = count.fittingSize, side = max(13, size.width + 4)
        badge.frame = NSRect(x: 36 - side + 3, y: 5, width: side, height: 13)
        count.frame = NSRect(x: (side - size.width) / 2, y: (13 - size.height) / 2, width: size.width, height: size.height)
        wide.constant = x
        guard moved || !before.isEmpty, window != nil else { return }
        let still = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let middle = NSPoint(x: x - 21, y: Self.height / 2)
        for part in shown where !before.contains(part) {
            part.appear(from: still ? 1 : part === end || part === control || part === sharing ? 0.55 : 0.08,
                        about: part === end || part === control || part === sharing ? NSPoint(x: part.frame.midX, y: middle.y) : middle)
        }
    }
}

extension NSView {
    /// Fades in while it grows from a part of its size about `point`, in its superview.
    func appear(from scale: CGFloat, about point: NSPoint, time: TimeInterval = 0.24) {
        wantsLayer = true
        guard let layer else { return }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        let grow = CABasicAnimation(keyPath: "transform")
        grow.fromValue = NSValue(caTransform3D: Self.shrunk(layer, to: scale, about: point))
        grow.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        for step in [fade, grow] {
            step.duration = time
            step.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.3, 1.1)
            layer.add(step, forKey: "appear " + (step.keyPath ?? ""))
        }
    }
    /// The way it came, back: then `done`.
    func vanish(to scale: CGFloat, about point: NSPoint, time: TimeInterval = 0.16, done: @escaping @MainActor () -> Void) {
        guard let layer else { return done() }
        CATransaction.begin()
        CATransaction.setCompletionBlock { MainActor.assumeIsolated { done() } }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.toValue = 0
        let shrink = CABasicAnimation(keyPath: "transform")
        shrink.toValue = NSValue(caTransform3D: Self.shrunk(layer, to: scale, about: point))
        for step in [fade, shrink] {
            step.duration = time
            step.timingFunction = CAMediaTimingFunction(name: .easeIn)
            step.fillMode = .forwards
            step.isRemovedOnCompletion = false
            layer.add(step, forKey: "vanish " + (step.keyPath ?? ""))
        }
        CATransaction.commit()
    }
    private static func shrunk(_ layer: CALayer, to scale: CGFloat, about point: NSPoint) -> CATransform3D {
        // A transform is about the layer's own position.
        let x = point.x - layer.position.x, y = point.y - layer.position.y
        return CATransform3DTranslate(CATransform3DScale(CATransform3DMakeTranslation(x, y, 0), scale, scale, 1), -x, -y, 0)
    }
}

/// A symbol to press in the footer, which never takes the keyboard.
private final class VoiceIconButton: NSButton {
    var press: () -> Void = {}
    private let icon = NSImageView(), disc = PaintedView()
    private let identity: String?
    private var symbolShown: String?
    var pulses = false {
        didSet {
            guard pulses != oldValue else { return }
            if pulses { icon.addSymbolEffect(.pulse, options: .repeating) } else { icon.removeAllSymbolEffects() }
        }
    }

    init(identifier: String? = nil, ignoresRightClick: Bool = false) {
        identity = identifier
        super.init(frame: .zero)
        title = ""
        isBordered = false
        imagePosition = .noImage
        setButtonType(.momentaryChange)
        refusesFirstResponder = true
        disc.radius = 12
        icon.setAccessibilityElement(false)
        [disc, icon].forEach(addSubview)
        let region = VoiceCardRegion()
        region.ignoresRightClick = ignoresRightClick
        region.fill(self)
        target = self
        action = #selector(pressed)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }
    override var isHighlighted: Bool { didSet { alphaValue = isHighlighted ? 0.7 : 1 } }
    /// What is on it is its own to press, but a right click, which its region takes.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        return hit is VoiceCardRegion ? hit : self
    }
    @objc private func pressed() { press() }

    /// `lit` colours it, on a disc of the same; `ink` colours the symbol alone.
    func show(_ symbol: String, title: String, lit: NSColor? = nil, size: CGFloat = 14, ink: NSColor? = nil) {
        if symbol != symbolShown {
            symbolShown = symbol
            icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: size, weight: ink == nil ? .medium : .regular))
        }
        icon.contentTintColor = lit ?? ink ?? SidebarPalette.text2
        disc.color = lit?.faded(0.12)
        name(title, help: title)
    }
    func name(_ name: String, help: String) {
        toolTip = help
        describe(name, identifier: identity)
    }
    func say(_ value: String) {
        for element in [self, cell].compactMap({ $0 as? any NSAccessibilityProtocol }) { element.setAccessibilityValue(value) }
    }
    override func layout() {
        super.layout()
        icon.frame = bounds
        disc.frame = NSRect(x: bounds.midX - 12, y: bounds.midY - 12, width: 24, height: 24)
    }
}

/// The button's face, by what voice control is doing.
private final class VoiceGlyph: NSView {
    private enum Face: Equatable { case waveform, spinner, meter, symbol(String, NSColor) }
    private let voice: VoiceControl
    private var face: Face?
    private var part: NSView?
    private var observing: Observing?

    init(voice: VoiceControl) {
        self.voice = voice
        super.init(frame: .zero)
        setAccessibilityElement(false)
        observing = Observing { [weak self] in self?.show() }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    isolated deinit { observing?.end() }

    private func show() {
        let next: Face = if let outcome = voice.outcome, voice.status != .off {
            outcome == .acted ? .symbol("checkmark.circle.fill", Theme.palette.accent.nsColor) : .symbol("minus.circle", SidebarPalette.text2)
        } else {
            switch voice.status {
            case .off: .waveform
            case .starting: .spinner
            case .listening, .speaking, .thinking: .meter
            case .failed: .symbol("mic.slash", Theme.palette.danger.nsColor)
            }
        }
        guard next != face else { return }
        let first = face == nil
        face = next
        part?.removeFromSuperview()
        let view: NSView, side: CGFloat
        switch next {
        case .waveform: (view, side) = (Waveform(), 22)
        case .spinner:
            let wheel = NSProgressIndicator()
            wheel.style = .spinning
            wheel.controlSize = .mini
            wheel.startAnimation(nil)
            (view, side) = (wheel, 12)
        case .meter: (view, side) = (VoiceMeterMic(voice: voice), VoiceMeterMic.side)
        case .symbol(let name, let ink):
            let icon = NSImageView()
            icon.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: SidebarMetrics.nameSize, weight: .regular))
            icon.contentTintColor = ink
            (view, side) = (icon, 24)
        }
        view.setAccessibilityElement(false)
        view.frame = NSRect(x: 15 - side / 2, y: 15 - side / 2, width: side, height: side)
        addSubview(view)
        part = view
        if !first, window != nil { view.appear(from: 0.6, about: NSPoint(x: 15, y: 15), time: 0.2) }
    }

    /// The five rounded bars are cut out of the disc so they follow the sidebar material.
    private final class Waveform: NSView {
        override func draw(_ dirty: NSRect) {
            let path = NSBezierPath(ovalIn: bounds), unit = bounds.width / 28
            path.windingRule = .evenOdd
            for (i, height) in [6, 14, 10, 12, 6].enumerated() {
                let h = CGFloat(height) * unit, x = bounds.midX + CGFloat(i - 2) * 3.5 * unit
                path.appendRoundedRect(NSRect(x: x - unit, y: bounds.midY - h / 2, width: 2 * unit, height: h), xRadius: unit, yRadius: unit)
            }
            SidebarPalette.text.setFill()
            path.fill()
        }
    }
}

/// The microphone while voice control is on: the same one in light blue, its capsule filled from the
/// bottom up as loud as the microphone hears, and empty in silence. While the model reads a phrase the
/// fill pulses on its own, so it is plain something is going on.
private final class VoiceMeterMic: NSView {
    static let side: CGFloat = 18
    /// Where the symbol's capsule is in that square, from its top, measured: only it is filled, never the stand.
    private static let capsule = NSRect(x: 6.3, y: 1.6, width: 5.9, height: 10)
    private let outline = NSImageView(), filled = NSImageView(), mask = CALayer()
    private var thinking = false
    private var observing: Observing?

    init(voice: VoiceControl) {
        super.init(frame: NSRect(x: 0, y: 0, width: Self.side, height: Self.side))
        for (view, symbol) in [(outline, "mic"), (filled, "mic.fill")] {
            view.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: SidebarMetrics.nameSize, weight: .regular))
            view.contentTintColor = Theme.palette.accentLight.nsColor
            view.setAccessibilityElement(false)
            view.fill(self)
        }
        filled.wantsLayer = true
        mask.backgroundColor = NSColor.black.cgColor
        mask.anchorPoint = .zero
        filled.layer?.mask = mask
        observing = Observing { [weak self] in self?.show(voice.status == .thinking, level: CGFloat(voice.level)) }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    isolated deinit { observing?.end() }

    private func show(_ thinking: Bool, level: CGFloat) {
        let room = Self.capsule
        // An image view is flipped or not as AppKit likes: the mask goes by its layer's own geometry.
        let down = filled.layer?.isGeometryFlipped ?? false
        func fill(_ part: CGFloat) -> CGRect { CGRect(x: 0, y: 0, width: room.width, height: room.height * max(0, min(1, part))) }
        mask.anchorPoint = CGPoint(x: 0, y: down ? 1 : 0)
        mask.position = CGPoint(x: room.minX, y: down ? room.maxY : Self.side - room.maxY)
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.1)
        mask.bounds = fill(thinking ? 0.3 : level)
        CATransaction.commit()
        guard thinking != self.thinking else { return }
        self.thinking = thinking
        mask.removeAnimation(forKey: "pulse")
        guard thinking else { return }
        let pulse = CABasicAnimation(keyPath: "bounds")
        pulse.fromValue = NSValue(rect: fill(0.3))
        pulse.toValue = NSValue(rect: fill(0.9))
        pulse.duration = 0.6
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        mask.add(pulse, forKey: "pulse")
    }
}
