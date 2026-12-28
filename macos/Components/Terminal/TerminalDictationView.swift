import AppKit

/// The mic at a terminal's bottom trailing corner. While it listens, in its place: a cross that takes the words back,
/// the voice as a wave, a check that keeps them and an arrow that sends them.
///
/// Glass is dear to make, and each session gone to shows one of these: the one the last session left is used again.
final class TerminalDictationView: NSView {
    private static var spare: TerminalDictationView?
    /// None while it is spare, which must not keep a session gone.
    private(set) weak var session: TerminalSession? { didSet { wave.capture = session?.dictation.capture; needsLayout = true } }
    private var dictation: TerminalDictation? { session?.dictation }

    static func over(_ session: TerminalSession) -> TerminalDictationView {
        let view = spare ?? TerminalDictationView()
        spare = nil
        view.session = session
        return view
    }
    /// The page it is on shows another terminal.
    func follow(_ session: TerminalSession) { self.session = session }
    /// Its terminal's page has gone.
    func leave() {
        removeFromSuperview()
        session = nil
        Self.spare = self
    }

    private let glass = NSGlassEffectView()
    private let content = NSView()
    private lazy var mic = GlyphButton("mic", size: 15, weight: .medium, label: String(localized: "Dictate text"), identifier: Self.name) { [weak self] in
        guard !VoiceGuard.actingUnattended else { return }
        self?.dictation?.start()
    }
    private lazy var cancel = GlyphButton("xmark", size: 13, label: String(localized: "Cancel dictation"), identifier: "\(Self.name)-cancel") { [weak self] in self?.dictation?.cancel() }
    private lazy var keep = GlyphButton("checkmark", size: 13, label: String(localized: "Stop and keep the text"), identifier: "\(Self.name)-keep") { [weak self] in self?.dictation?.capture.finish() }
    private lazy var send = GlyphButton("arrow.up", size: 15, label: String(localized: "Send"), identifier: "\(Self.name)-send") { [weak self] in self?.dictation?.capture.finish(send: true) }
    private static let name = DictationButton.name
    private let sendDisc = PaintedView(.labelColor)
    private let wave = DictationWaveNSView(capture: nil)
    private let waiting = TerminalDictationView.spinner(), sending = TerminalDictationView.spinner()

    private static func spinner() -> NSProgressIndicator {
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        return spinner
    }

    private init() {
        super.init(frame: .zero)
        send.contentTintColor = .windowBackgroundColor
        sendDisc.radius = ComposerMetrics.control / 2
        [mic, cancel, wave, keep, waiting, sendDisc, send, sending].forEach(content.addSubview)
        glass.contentView = content
        glass.fill(self)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var size: NSSize { dictation?.capture.active == true ? NSSize(width: 260, height: 36) : NSSize(width: 32, height: 32) }

    override func layout() {
        super.layout()
        glass.cornerRadius = bounds.height / 2
        guard let dictation else { return }
        let capture = dictation.capture, active = capture.active, listening = capture.phase == .listening
        let taken = DictationButton.microphoneInUse
        mic.isHidden = active
        mic.isEnabled = !taken && !dictation.mobile
        mic.toolTip = taken ? String(localized: "End the call or turn off Voice Control in the sidebar to dictate.") : String(localized: "Dictate text")
        let going = capture.phase == .finishing && capture.shouldSend
        [cancel, wave].forEach { $0.isHidden = !active }
        keep.isHidden = !listening
        spin(waiting, active && !listening)
        waiting.toolTip = capture.phase == .finishing ? String(localized: "Transcribing…") : String(localized: "Preparing dictation…")
        send.isHidden = !active || going
        sendDisc.isHidden = send.isHidden
        send.isEnabled = capture.phase != .preparing && capture.sendable
        sendDisc.color = send.isEnabled ? .labelColor : .tertiaryLabelColor
        spin(sending, active && going)
        content.frame = bounds
        let side = ComposerMetrics.control
        mic.frame = NSRect(x: 0, y: 0, width: side, height: side)
        cancel.frame = NSRect(x: 2, y: 2, width: side, height: side)
        wave.frame = NSRect(x: 38, y: 7, width: 148, height: 22)
        keep.frame = NSRect(x: 190, y: 2, width: side, height: side)
        waiting.frame = keep.frame.insetBy(dx: 8, dy: 8)
        send.frame = NSRect(x: 226, y: 2, width: side, height: side)
        sendDisc.frame = send.frame
        sending.frame = send.frame.insetBy(dx: 8, dy: 8)
    }

    private func spin(_ spinner: NSProgressIndicator, _ on: Bool) {
        spinner.isHidden = !on
        if on { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
    }
}

/// The voice as it is said, the newest at the trailing edge and moving off to the leading one.
final class DictationWaveNSView: NSView {
    var capture: DictationCapture? { didSet { needsDisplay = true } }
    private var link: CADisplayLink?
    private static let bar: CGFloat = 2, step: CGFloat = 4

    init(capture: DictationCapture?) {
        self.capture = capture
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityIdentifier("\(DictationButton.name)-wave")
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); if window == nil { stop() } else { needsDisplay = true } }
    private func stop() { link?.invalidate(); link = nil }
    @objc private func step(_ link: CADisplayLink) { needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        guard let capture else { return stop() }
        let wave = capture.wave, listening = capture.phase == .listening
        let moves = listening && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        setAccessibilityLabel(listening ? String(localized: "Listening") : String(localized: "Transcribing…"))
        if moves, window != nil, link == nil {
            link = displayLink(target: self, selector: #selector(step(_:)))
            link?.add(to: .main, forMode: .common)
        } else if !moves { stop() }
        // A piece of sound brings several bars: each comes in at its own time.
        let behind = moves ? wave.behind(at: .now) : 0
        let hidden = Int(behind.rounded(.up)), part = CGFloat(behind.rounded(.up) - behind)
        for place in 0...Int(bounds.width / Self.step) + 1 {
            let index = wave.bars.count - 1 - hidden - place
            let level = wave.bars.indices.contains(index) ? CGFloat(wave.bars[index]) : 0
            let height = max(Self.bar, level * bounds.height)
            let x = bounds.width - Self.bar - (CGFloat(place) + part) * Self.step
            let color: NSColor = level > 0 ? .labelColor : .tertiaryLabelColor
            color.withAlphaComponent(color.alphaComponent * (listening ? 1 : 0.4)).setFill()
            NSBezierPath(roundedRect: NSRect(x: x, y: (bounds.height - height) / 2, width: Self.bar, height: height),
                         xRadius: Self.bar / 2, yRadius: Self.bar / 2).fill()
        }
    }
}
