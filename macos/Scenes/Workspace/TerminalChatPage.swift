import AppKit

/// A conversation on screen: the shared view edge to edge, the message box over its foot, and in the box's place what the agent
/// asks. What it shows is the chat's, which outlives it. It can go on to another chat (`show`).
class TerminalChatPage: ComposerPage {
    private(set) var chat: TerminalChat
    private var session: any ChatAsking
    /// Nothing can be written to it: a subagent's thread, another Mac's chat. What its agent asks is asked all the same.
    private let readOnly: Bool
    /// The panel of the list its CLI has up in the terminal.
    private var menuPanel: () -> AgentMenuPanel?
    private lazy var foot = column.bottomAnchor.constraint(equalTo: bottomAnchor)
    /// Whether it has one up.
    private var menuUp: () -> Bool

    private let surface = ChatSurfaceHost()
    private let fade = FootFade()
    /// The page's colour behind the box's lower corners, where the blur fades out and the text would show past the curve.
    private let corners = PaintedView(.windowBackgroundColor)
    private let column = ClearStack()
    private let toEnd = ToEndButton()
    private let failure = ChatFailure()
    private let place = ClearView()
    private let box: ChatBox
    private enum Asked: Equatable { case prompt(String), menu }
    private var asked: Asked?
    private var panel: BoxPanel?
    private var observing: [Observing] = []
    /// The width of the conversation's own scroll bar, at its right (`bar.rs` `TRACK`).
    private static let scrollBar: CGFloat = 15

    init(_ chat: TerminalChat, session: any ChatAsking, readOnly: Bool = false, terminal: @escaping () -> ChatBox.Terminal? = { nil },
         menuUp: @escaping () -> Bool = { false }, menu: @escaping () -> AgentMenuPanel? = { nil }) {
        self.chat = chat
        self.session = session
        self.readOnly = readOnly
        menuPanel = menu
        self.menuUp = menuUp
        box = ChatBox(chat.box, terminal: terminal)
        super.init(suggestions: box.suggestions)
        surface.fill(self)
        addSubview(fade)
        addSubview(corners)
        column.orientation = .vertical
        column.spacing = 8
        column.detachesHiddenViews = true
        for view in [toEnd, failure, place] as [NSView] { column.addArrangedSubview(view) }
        column.translatesAutoresizingMaskIntoConstraints = false
        addSubview(column)
        addSubview(suggestions)
        keep(column, margin: 24)
        let none = place.heightAnchor.constraint(equalToConstant: 0)
        none.priority = .defaultLow
        foot.constant = readOnly ? 0 : -ComposerMetrics.foot
        NSLayoutConstraint.activate([
            foot,
            place.widthAnchor.constraint(equalTo: column.widthAnchor), failure.widthAnchor.constraint(equalTo: column.widthAnchor), none])
        if !readOnly { stand(box) }
        toEnd.press = { [weak self] in self?.chat.toEnd() }
        failure.dismiss = { [weak self] in self?.session.dismissError() }
        follow()
    }

    /// Another chat, in the same box and at the same size: only what is that chat's own is changed.
    func show(_ next: TerminalChat, session: any ChatAsking, terminal: @escaping () -> ChatBox.Terminal?,
              menuUp: @escaping () -> Bool, menu: @escaping () -> AgentMenuPanel?) {
        guard next !== chat else { return }
        observing.forEach { $0.end() }
        // The last chat's to the end: what an input method is still composing is written in its draft, and no key goes to the next unasked.
        if let window, let responder = window.firstResponder as? NSView, responder.isDescendant(of: self) { window.makeFirstResponder(nil) }
        panel?.removeFromSuperview()
        (panel, asked) = (nil, nil)
        (chat, self.session, self.menuUp, menuPanel) = (next, session, menuUp, menu)
        box.show(next.box, terminal: terminal)
        box.isEnabled = true
        box.isHidden = false
        toEnd.show(!next.atEnd, animated: false)
        follow()
        needsLayout = true
    }

    private func follow() {
        let chat = chat, session = session
        surface.show(chat.transcript)
        observing = [
            Observing { chat.transcript.setZoom(ChatPageZoom.current) },
            Observing { [weak self] in self?.toEnd.show(!chat.atEnd) },
            Observing { [weak self] in
                self?.failure.text = session.error
                self?.needsLayout = true
            },
            Observing { [weak self] in self?.ask() },
        ]
    }
    isolated deinit {
        observing.forEach { $0.end() }
        surface.show(nil)
    }
    override var sheet: NSView? { box.superview == nil ? nil : box }

    /// At the foot of the box's place, and that at least as tall.
    private func stand(_ view: NSView) {
        view.translatesAutoresizingMaskIntoConstraints = false
        place.addSubview(view)
        NSLayoutConstraint.activate([view.leadingAnchor.constraint(equalTo: place.leadingAnchor), view.trailingAnchor.constraint(equalTo: place.trailingAnchor),
                                     view.bottomAnchor.constraint(equalTo: place.bottomAnchor), view.topAnchor.constraint(greaterThanOrEqualTo: place.topAnchor)])
    }

    override func layout() {
        super.layout()
        let fadeHeight = ComposerMetrics.foot + FootFade.reach
        fade.frame = NSRect(x: 0, y: bounds.height - fadeHeight, width: max(0, bounds.width - Self.scrollBar), height: fadeHeight)
        // The box, or the panel in its place, stands on the column's foot, as wide as it.
        let column = column.frame, band = ComposerMetrics.radius
        corners.frame = NSRect(x: column.minX, y: isFlipped ? column.maxY - band : column.minY, width: column.width, height: band)
        corners.isHidden = fade.isHidden || place.subviews.allSatisfy(\.isHidden)
    }

    /// What stands over the conversation's foot, told once it is laid out: one gone back to stays as it was left until then, or it
    /// would drop behind the box and come up again.
    override func settled() {
        let foot = panel.map { $0.frame.height + ComposerMetrics.foot } ?? (readOnly ? 0 : box.frame.height + ComposerMetrics.foot)
        fade.isHidden = foot == 0
        // Not by laying out again: that tells `settled` once more, for ever.
        corners.isHidden = fade.isHidden || place.subviews.allSatisfy(\.isHidden)
        chat.transcript.setFoot(foot)
    }

    // MARK: What is asked in the box's place

    private func ask() {
        let next: Asked? = if let prompt = session.permission { .prompt(prompt.id) } else if menuUp() { .menu } else { nil }
        guard next != asked else { return }
        let prompted = if case .prompt = asked { true } else { false }
        asked = next
        // Kept under what is asked, with what is written in it. Though not seen it would go on taking what is typed.
        if next != nil, let field = chat.box.field, let window = field.window, window.firstResponder === field { window.makeFirstResponder(nil) }
        panel?.removeFromSuperview()
        panel = switch next {
        case .prompt: session.permission.map { AgentPromptPanel($0, session: session) }
        case .menu: menuPanel()
        case nil: nil
        }
        if let panel { stand(panel) }
        foot.constant = readOnly && panel == nil ? 0 : -ComposerMetrics.foot
        box.isEnabled = next == nil
        box.isHidden = next != nil
        needsLayout = true
        guard next == nil, prompted else { return }
        // It has the keyboard back once the panel is off the screen, unless the person took it elsewhere.
        DispatchQueue.main.async { [chat] in
            if let window = chat.box.field?.window, window.firstResponder === window { chat.box.takeKeyboard() }
        }
    }

    private final class ClearView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { let hit = super.hitTest(point); return hit === self ? nil : hit }
    }
    /// The conversation is blurred and gone at the foot of the margin under the box, and the box covers what
    /// is behind it (`RaisedSheet`). The blur reaches up behind the box's rounded corners, where the text would show past
    /// them, and fades out there. It ends where the scroll bar starts, which goes to the foot of the page.
    private final class FootFade: NSView {
        /// How far over the margin it reaches: the box's corners.
        static let reach = ComposerMetrics.radius
        private let blur = NSVisualEffectView()
        private let wash = Wash()

        override init(frame: NSRect) {
            super.init(frame: frame)
            blur.blendingMode = .withinWindow
            // Of the materials a window's own content can show, the header's is the one that blurs what is behind it; the
            // window background's is a flat fill.
            blur.material = .headerView
            blur.state = .active
            blur.autoresizingMask = [.width, .height]
            wash.autoresizingMask = [.width, .height]
            addSubview(blur)
            addSubview(wash)
        }
        required init?(coder: NSCoder) { fatalError() }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func layout() {
            super.layout()
            blur.frame = bounds
            wash.frame = NSRect(x: 0, y: 0, width: bounds.width, height: max(0, bounds.height - Self.reach))
            // Whole under the box, fading out over its corners.
            let size = bounds.size, whole = size.height > 0 ? (size.height - Self.reach) / size.height : 1
            blur.maskImage = NSImage(size: size, flipped: false) { rect in
                NSGradient(colors: [.black, .black, .clear], atLocations: [0, whole, 1], colorSpace: .sRGB)?.draw(in: rect, angle: 90)
                return true
            }
        }

        /// The window's colour at the page's foot, clear at the box's.
        private final class Wash: NSView {
            override func hitTest(_ point: NSPoint) -> NSView? { nil }
            override func draw(_ dirtyRect: NSRect) {
                NSGradient(starting: .windowBackgroundColor, ending: NSColor.windowBackgroundColor.faded(0))?.draw(in: bounds, angle: 90)
            }
        }
    }
}

/// What did not go through, over the box until it is dismissed.
private final class ChatFailure: PaintedView {
    var dismiss: () -> Void = {}
    var text: String? { didSet { words.stringValue = text ?? ""; isHidden = text == nil } }
    private let words = NSTextField.note(font: .systemFont(ofSize: 12), color: Theme.palette.warn.nsColor, selectable: true)

    init() {
        super.init(Theme.palette.warnBackground.nsColor)
        radius = 12
        layer?.cornerCurve = .continuous
        isHidden = true
        words.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        words.setAccessibilityIdentifier("chat-error")
        let icon = NSImageView(image: NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: nil)!)
        icon.contentTintColor = Theme.palette.warn.nsColor
        icon.setAccessibilityElement(false)
        icon.setContentHuggingPriority(.required, for: .horizontal)
        let close = GlyphButton("xmark", size: 12, weight: .regular, side: 20, label: String(localized: "Dismiss")) { [weak self] in self?.dismiss() }
        close.contentTintColor = Theme.palette.warn.nsColor
        let row = NSStackView(views: [icon, words, close])
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12), row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
                                     row.topAnchor.constraint(equalTo: topAnchor, constant: 8), row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8)])
    }
}

/// Down to the latest message, while the reader is away from it.
private final class ToEndButton: NSView {
    var press: () -> Void = {}
    private var shown = false

    init() {
        super.init(frame: .zero)
        RaisedSheet().fill(self)
        GlyphButton("arrow.down", size: 13, side: 32, label: String(localized: "Scroll to latest message")) { [weak self] in self?.press() }.fill(self)
        alphaValue = 0
        isHidden = true
        NSLayoutConstraint.activate([widthAnchor.constraint(equalToConstant: 32), heightAnchor.constraint(equalToConstant: 32)])
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ on: Bool, animated: Bool = true) {
        guard on != shown else { return }
        shown = on
        if on { isHidden = false }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = animated ? 0.2 : 0
            animator().alphaValue = on ? 1 : 0
        } completionHandler: { MainActor.assumeIsolated { if !self.shown { self.isHidden = true } } }
    }
}
