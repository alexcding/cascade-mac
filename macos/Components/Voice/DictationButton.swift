import AppKit

/// The mic of a message box. What is said is written in the box itself (`ComposerDictation`), and while
/// it listens `DictationStrip` stands in the row: nothing opens over the box.
final class DictationButton: NSButton {
    /// Every control of dictation's has an identifier that begins with this: they are the person's alone.
    static let name = "dictate-text"
    /// Voice control or a call has the microphone.
    static var microphoneInUse: Bool { DictationService.shared.localMicrophoneInUse }
    private let start: () -> Void

    init(start: @escaping () -> Void) {
        self.start = start
        super.init(frame: .zero)
        image = NSImage(systemSymbolName: "mic", accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 15, weight: .medium))
        imagePosition = .imageOnly
        isBordered = false
        refusesFirstResponder = true
        describe(String(localized: "Dictate text"), identifier: Self.name)
        target = self
        action = #selector(pressed)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var intrinsicContentSize: NSSize { NSSize(width: ComposerMetrics.control, height: ComposerMetrics.control) }
    @objc private func pressed() { if !VoiceGuard.actingUnattended { start() } }

    func show(enabled: Bool) {
        let taken = Self.microphoneInUse
        isEnabled = enabled && !taken
        toolTip = taken ? String(localized: "End the call or turn off Voice Control in the sidebar to dictate.") : String(localized: "Dictate text")
    }
}

/// What stands in the row while the microphone is on: a cross that takes the words back, the voice as a
/// wave, and a check that keeps them.
final class DictationStrip: NSView {
    private let capture: DictationCapture
    private let cancel: GlyphButton, keep: GlyphButton
    private let wave = DictationWaveView()
    private let spinner = NSProgressIndicator.small()
    private var observing: Observing?

    init(_ dictation: ComposerDictation) {
        capture = dictation.capture
        let name = DictationButton.name
        cancel = GlyphButton("xmark", size: 13, label: String(localized: "Cancel dictation"), identifier: "\(name)-cancel") { dictation.cancel() }
        keep = GlyphButton("checkmark", size: 13, label: String(localized: "Stop and keep the text"), identifier: "\(name)-keep") { [capture] in capture.finish() }
        super.init(frame: .zero)
        [cancel, wave, keep, spinner].forEach(addSubview)
        observing = Observing { [weak self] in
            guard let self else { return }
            let listening = capture.phase == .listening
            keep.isHidden = !listening
            spinner.turn(!listening)
            spinner.toolTip = capture.phase == .finishing ? String(localized: "Transcribing…") : String(localized: "Preparing dictation…")
            wave.show(capture.wave, listening: listening)
        }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    isolated deinit { observing?.end() }
    /// It takes what room the row has.
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: ComposerMetrics.control) }
    override func layout() {
        super.layout()
        let side = ComposerMetrics.control, y = (bounds.height - side) / 2
        cancel.frame = NSRect(x: 0, y: y, width: side, height: side)
        keep.frame = NSRect(x: bounds.width - side, y: y, width: side, height: side)
        spinner.frame = keep.frame.insetBy(dx: 8, dy: 8)
        wave.frame = NSRect(x: side + 4, y: bounds.midY - 11, width: max(0, bounds.width - 2 * side - 8), height: 22)
    }
}

/// The voice as it is said, the newest at the trailing edge and moving off to the leading one.
private final class DictationWaveView: NSView {
    private var wave = DictationWave(), listening = false
    private var link: CADisplayLink?
    private static let bar: CGFloat = 2, step: CGFloat = 4
    private var still: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    init() {
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityIdentifier("\(DictationButton.name)-wave")
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ wave: DictationWave, listening: Bool) {
        self.wave = wave
        self.listening = listening
        alphaValue = listening ? 1 : 0.4
        setAccessibilityLabel(listening ? String(localized: "Listening") : String(localized: "Transcribing…"))
        run()
        needsDisplay = true
    }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); run() }
    private func run() {
        let moves = listening && !still && window != nil
        guard moves != (link != nil) else { return }
        link?.invalidate()
        link = moves ? displayLink(target: self, selector: #selector(step)) : nil
        link?.add(to: .main, forMode: .common)
    }
    @objc private func step() { needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        // A piece of sound brings several bars: each comes in at its own time.
        let behind = listening && !still ? wave.behind(at: .now) : 0
        let hidden = Int(behind.rounded(.up)), part = CGFloat(behind.rounded(.up) - behind)
        for place in 0...Int(bounds.width / Self.step) + 1 {
            let index = wave.bars.count - 1 - hidden - place, level = wave.bars.indices.contains(index) ? CGFloat(wave.bars[index]) : 0
            let height = max(Self.bar, level * bounds.height)
            (level > 0 ? NSColor.labelColor : .tertiaryLabelColor).setFill()
            NSBezierPath(roundedRect: NSRect(x: bounds.width - Self.bar - (CGFloat(place) + part) * Self.step, y: (bounds.height - height) / 2, width: Self.bar, height: height),
                         xRadius: Self.bar / 2, yRadius: Self.bar / 2).fill()
        }
    }
}

/// Why a dictation ended short, under the text it was for. It is there only while there is something to say.
final class DictationFailureLine: NSStackView {
    private let words = NSTextField.note(font: .systemFont(ofSize: 12), color: Theme.palette.danger.nsColor, selectable: true)

    init(_ dictation: ComposerDictation) {
        super.init(frame: .zero)
        words.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let close = GlyphButton("xmark", size: 9, side: 16, label: String(localized: "Dismiss")) { dictation.clearFailure() }
        close.contentTintColor = .secondaryLabelColor
        spacing = 6
        addView(words, in: .leading)
        addView(close, in: .leading)
        isHidden = true
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func show(_ failure: String?) {
        words.stringValue = failure ?? ""
        isHidden = failure == nil
    }
}

extension ComposerDisc {
    /// The arrow while dictating: stops, and sends what was said once its last words are written.
    func dictating(_ capture: DictationCapture) {
        let sending = capture.phase == .finishing && capture.shouldSend
        start(enabled: capture.phase != .preparing && capture.sendable && !sending, busy: sending, label: String(localized: "Send"), identifier: "\(DictationButton.name)-send")
        press = { capture.finish(send: true) }
    }
}

/// What a paired phone is dictating here, to correct as it comes.
final class MobileDictationField: NSStackView {
    private let field: PlainTextBox

    init(_ recording: Recognition) {
        field = PlainTextBox(placeholder: String(localized: "Dictating on mobile…"), lines: 1...5, label: String(localized: "Mobile dictation"))
        super.init(frame: .zero)
        let icon = NSImageView(image: NSImage(systemSymbolName: "iphone", accessibilityDescription: nil)!)
        icon.setAccessibilityElement(false)
        icon.setContentHuggingPriority(.required, for: .horizontal)
        spacing = 8
        addArrangedSubview(icon)
        addArrangedSubview(field)
        field.changed = { recording.text = $0 }
        observing = Observing { [weak self] in
            self?.field.text = recording.text
            self?.field.isEnabled = recording.ready
        }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    private var observing: Observing?
    isolated deinit { observing?.end() }
}
