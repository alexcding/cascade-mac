import AppKit

/// The message box that starts something, a chat's or New Task's: the message with its files as chips, "+",
/// the agent and the arrow. Files paste and drop into it; Return starts, and with a modifier a new line.
final class StartBox: NSView {
    struct State: Equatable { var enabled = false, busy = false, placeholder = "" }

    let suggestions: ComposerSuggestions
    private let model: any ChatComposing
    private let state: () -> State
    private let label: String
    /// The accessibility identifiers of "+" and the arrow begin with it.
    private let name: String
    private let coordinator = ChatComposerField.Coordinator()
    private let field = ComposerScrollView(frame: .zero)
    private let sheet: ComposerSheet
    private let failure: DictationFailureLine
    private let plus = ComposerDisc(), start = ComposerDisc()
    private let mic: DictationButton
    private let agent: ComposerAgentButton
    private var strip: DictationStrip?
    private var observing: [Observing] = []

    init(_ model: any ChatComposing, name: String, field identifier: String, label: String, agent: ComposerAgentButton, below: [NSView] = [], state: @escaping () -> State) {
        self.model = model
        self.name = name
        self.label = label
        self.agent = agent
        self.state = state
        suggestions = ComposerSuggestions(highlight: { model.completion.highlight($0) }, pick: { model.complete(with: $0) })
        failure = DictationFailureLine { model.dictation.clearFailure() }
        mic = DictationButton { model.dictation.start(in: model) }
        sheet = ComposerSheet(field: field, below: below + [failure])
        super.init(frame: .zero)
        sheet.translatesAutoresizingMaskIntoConstraints = false
        addSubview(sheet)
        NSLayoutConstraint.activate([sheet.topAnchor.constraint(equalTo: topAnchor), sheet.bottomAnchor.constraint(equalTo: bottomAnchor),
                                     sheet.leadingAnchor.constraint(equalTo: leadingAnchor), sheet.trailingAnchor.constraint(equalTo: trailingAnchor)])
        sheet.accepts = { model.canAttach && ChatAttachmentReader.takesDrop($0) }
        sheet.dropped = { ChatAttachmentReader.drop($0, into: model) }
        let text = field.textView
        text.delegate = coordinator
        text.composer = coordinator
        text.setAccessibilityIdentifier(identifier)
        text.setTextFont(.systemFont(ofSize: ComposerMetrics.font))
        coordinator.textView = text
        coordinator.chat = model
        coordinator.targeted = { [weak sheet] in sheet?.ringed = $0 }
        coordinator.reported = { [weak self] in self?.showMenu() }
        plus.press = { [weak self] in
            guard let self else { return }
            pickFiles(over: self) { urls in
                model.attach(ChatAttachmentReader.files(urls))
                model.requestFocus()
            }
        }
        sheet.row.show(leading: [plus], agent: [agent, mic], start: [start])
        observing = [
            Observing(changed: { model.dictation.active && (!model.canEdit || DictationButton.microphoneInUse) }) { if $0 { model.dictation.drop() } },
            Observing { [weak self] in self?.show() },
            Observing { [weak self] in self?.showMenu() },
            Observing(reading: { model.focusRequest }) { [weak self] _ in self?.takeKeyboard() },
        ]
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    isolated deinit { observing.forEach { $0.end() } }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Dictation ends with the box it writes in. What was said stays written.
        if window == nil { model.dictation.drop() } else { takeKeyboard() }
    }

    private func showMenu() {
        suggestions.show(model.completion.menu)
        field.textView.hint = model.completion.hint
    }

    private func show() {
        let now = state(), text = field.textView, dictation = model.dictation
        text.placeholder = now.placeholder
        if text.isEditable != model.canEdit { text.isEditable = model.canEdit }
        coordinator.show(text: model.draft, files: model.attachments, caret: model.caret)
        failure.show(dictation.failure)
        plus.plus(enabled: model.canAttach, label: String(localized: "Attach"),
                  help: String(localized: "Attach files or folders. Images go with the message; other files are named by their path."), identifier: "\(name)-attach")
        mic.show(enabled: model.canEdit && !now.busy)
        if dictation.active != (strip != nil) {
            strip = dictation.active ? DictationStrip(dictation) : nil
            sheet.row.show(leading: [plus], agent: strip.map { [$0] } ?? [agent, mic], start: [start])
        }
        if dictation.active { start.dictating(dictation.capture) } else {
            start.start(enabled: now.enabled, busy: now.busy, label: label, identifier: "\(name)-create")
            start.press = { [model] in
                model.dictation.clearFailure()
                Task { await model.submit() }
            }
        }
        sheet.row.changed()
    }

    private func takeKeyboard() {
        guard window != nil, model.focusRequest != model.focusTaken else { return }
        model.focusTaken = model.focusRequest
        // Once this is drawn: a field still hidden cannot take the keyboard.
        DispatchQueue.main.async { [weak self] in
            guard let self, let window else { return }
            window.makeFirstResponder(field.textView)
        }
    }
}

/// The line kept over the sheet of New Task and New Chat, so a message in it moves nothing.
final class ComposerMessage: NSView {
    struct Look: Equatable {
        var text = "", symbol: String?, failed = false, identifier: String?
        /// Words to copy, as a failure's are.
        var selectable = false
    }
    var look = Look() { didSet { if look != oldValue { show() } } }
    private let icon = NSImageView(), words = NSTextField.note(font: .systemFont(ofSize: 12))

    init() {
        super.init(frame: .zero)
        words.maximumNumberOfLines = 2
        words.cell?.truncatesLastVisibleLine = true
        words.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        icon.setAccessibilityElement(false)
        icon.setContentHuggingPriority(.required, for: .horizontal)
        let row = NSStackView(views: [icon, words])
        row.spacing = 5
        row.detachesHiddenViews = true
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10), row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            row.topAnchor.constraint(equalTo: topAnchor), row.bottomAnchor.constraint(equalTo: bottomAnchor),
            heightAnchor.constraint(greaterThanOrEqualToConstant: ComposerMetrics.messageLine)])
        show()
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    private func show() {
        let ink = look.failed ? Theme.palette.danger.nsColor : .secondaryLabelColor
        words.stringValue = look.text
        words.textColor = ink
        words.isSelectable = look.selectable
        words.setAccessibilityIdentifier(look.identifier)
        icon.image = look.symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }?.withSymbolConfiguration(.init(pointSize: 11, weight: .regular))
        icon.contentTintColor = ink
        icon.isHidden = look.symbol == nil
    }
}

/// A page that starts something: the question in the middle, and at its foot the message line and the box.
class StartPage: ComposerPage {
    let message = ComposerMessage()
    private let box: NSView?

    /// `foot` is the box, on its tray or alone; `above` stands over the message line.
    init(head: [NSView], above: NSView? = nil, foot: NSView, box: StartBox?, margin: CGFloat) {
        self.box = box
        super.init(suggestions: box?.suggestions ?? ComposerSuggestions(highlight: { _ in }, pick: { _ in }))
        let top = NSStackView(views: head), area = NSLayoutGuide()
        top.orientation = .vertical
        top.spacing = 16
        addLayoutGuide(area)
        let parts = (above.map { [$0] } ?? []) + [message, foot]
        for view in [top] + parts { view.translatesAutoresizingMaskIntoConstraints = false; addSubview(view) }
        addSubview(suggestions)
        keep(foot, margin: margin)
        let middle = top.centerYAnchor.constraint(equalTo: area.centerYAnchor)
        middle.priority = .init(700)
        NSLayoutConstraint.activate([
            foot.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -ComposerMetrics.foot),
            message.bottomAnchor.constraint(equalTo: foot.topAnchor, constant: -ComposerMetrics.messageGap),
            message.leadingAnchor.constraint(equalTo: foot.leadingAnchor), message.trailingAnchor.constraint(equalTo: foot.trailingAnchor),
            area.topAnchor.constraint(equalTo: topAnchor), area.bottomAnchor.constraint(equalTo: parts[0].topAnchor), middle,
            top.centerXAnchor.constraint(equalTo: centerXAnchor), top.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -2 * margin),
            top.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 24)])
        head[0].widthAnchor.constraint(equalTo: widthAnchor, constant: -2 * margin).isActive = true
        if let above {
            NSLayoutConstraint.activate([above.bottomAnchor.constraint(equalTo: message.topAnchor, constant: -14),
                                         above.leadingAnchor.constraint(equalTo: foot.leadingAnchor), above.trailingAnchor.constraint(equalTo: foot.trailingAnchor),
                                         above.topAnchor.constraint(greaterThanOrEqualTo: top.bottomAnchor, constant: 20)])
        }
    }
    override var sheet: NSView? { box }
}

/// The question a start page asks, on one line that shrinks to fit. A part of it may be a button of its own.
final class StartQuestion: NSView {
    private let size: CGFloat, least: CGFloat
    private var parts: [(text: String, view: NSView)] = []
    private(set) var link: NSButton?
    private let chosen: () -> Void
    override var isFlipped: Bool { true }

    /// `name`, where there is one, stands in place of the mark in `sentence`, underlined.
    init(_ sentence: String, name: String? = nil, size: CGFloat = 32, least: CGFloat = 0.6, chosen: (() -> Void)? = nil) {
        self.size = size
        self.least = least
        self.chosen = chosen ?? {}
        super.init(frame: .zero)
        let pieces = sentence.components(separatedBy: Self.mark)
        for (index, piece) in pieces.enumerated() {
            if index > 0, let name {
                if chosen != nil {
                    let button = NSButton(title: name, target: self, action: #selector(pressed))
                    button.isBordered = false
                    button.setButtonType(.momentaryChange)
                    link = button
                    parts.append((name, button))
                } else { parts.append((name, NSTextField.line(cut: .byTruncatingMiddle))) }
            }
            if !piece.isEmpty { parts.append((piece, NSTextField.line())) }
        }
        named = name
        parts.forEach { addSubview($0.view) }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    static let mark = "\u{FFFC}"
    private var named: String?
    @objc private func pressed() { chosen() }

    private func words(_ text: String, _ size: CGFloat) -> NSAttributedString {
        var look: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: size), .kern: -size * 0.019, .foregroundColor: NSColor.labelColor]
        if text == named { look[.underlineStyle] = NSUnderlineStyle.single.rawValue | NSUnderlineStyle.patternDot.rawValue }
        return NSAttributedString(string: text, attributes: look)
    }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: ceil(NSFont.systemFont(ofSize: size).boundingRectForFont.height * 0.8)) }
    override func layout() {
        super.layout()
        let whole = parts.reduce(0) { $0 + words($1.text, size).size().width }
        let scale = whole > bounds.width ? max(least, bounds.width / whole) : 1
        let widths = parts.map { ceil(words($0.text, size * scale).size().width) + ($0.view is NSButton ? 0 : 4) }
        var over = max(0, widths.reduce(0, +) - CGFloat(parts.count - 1) * 2 - bounds.width)
        var x = max(0, (bounds.width - widths.reduce(0, +)) / 2)
        for (part, width) in zip(parts, widths) {
            let text = words(part.text, size * scale), tall = ceil(text.size().height)
            // What still has no room is taken from the name.
            let given = part.text == named ? max(40, width - over) : width
            if part.text == named { over = 0 }
            if let button = part.view as? NSButton { if button.attributedTitle != text { button.attributedTitle = text } } else if let label = part.view as? NSTextField, label.attributedStringValue != text {
                label.attributedStringValue = text
            }
            part.view.frame = NSRect(x: x, y: (bounds.height - tall) / 2, width: given, height: tall)
            x += given
        }
    }
}
