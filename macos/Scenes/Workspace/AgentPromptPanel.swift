import AppKit

/// Whose agent asks, and takes the answer.
@MainActor protocol ChatAsking: AnyObject {
    var agentName: String { get }
    var permission: AgentPermissionPrompt? { get }
    /// Its agent runs in a terminal, which asks there what is passed on.
    var hasTerminal: Bool { get }
    /// `accept`, `acceptForSession` or `decline`.
    func decide(_ prompt: AgentPermissionPrompt, _ decision: String) async throws
    func reply(to prompt: AgentPermissionPrompt, answers: [String: [String]]) async throws
    /// What did not go through, over the box until it is dismissed.
    var error: String? { get }
    func dismissError()
    /// What is picked and written for the question up, kept while its view is not on screen.
    var promptDraft: AgentPromptDraft { get }
}

@MainActor @Observable final class AgentPromptDraft {
    private var id: String?
    var at = 0
    var picked: [String: Set<String>] = [:]
    var written: [String: String] = [:]
    /// Another prompt starts empty.
    func open(_ id: String) {
        guard self.id != id else { return }
        self.id = id
        at = 0; picked = [:]; written = [:]
    }
}

/// What stands in the message box's place: its own glass, and its parts one under another.
class BoxPanel: NSView {
    let parts = NSStackView()
    /// Off while an answer is on its way.
    var isEnabled = true { didSet { alphaValue = isEnabled ? 1 : 0.6 } }

    init(top: CGFloat, identifier: String) {
        super.init(frame: .zero)
        let glass = ComposerGlass()
        glass.fill(self)
        parts.orientation = .vertical
        parts.alignment = .leading
        parts.spacing = 10
        parts.detachesHiddenViews = true
        parts.translatesAutoresizingMaskIntoConstraints = false
        addSubview(parts)
        let inset = ComposerMetrics.inset
        NSLayoutConstraint.activate([
            parts.topAnchor.constraint(equalTo: topAnchor, constant: top), parts.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -inset),
            parts.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset), parts.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -inset)])
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityIdentifier(identifier)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point).map { isEnabled ? $0 : self } }

    /// As wide as the panel, or `inset` from its sides, as words are.
    @discardableResult func add<Part: NSView>(_ part: Part, inset: CGFloat = 0) -> Part {
        guard inset > 0 else {
            parts.addArrangedSubview(part)
            part.widthAnchor.constraint(equalTo: parts.widthAnchor).isActive = true
            return part
        }
        let holder = NSView()
        part.translatesAutoresizingMaskIntoConstraints = false
        holder.addSubview(part)
        NSLayoutConstraint.activate([part.leadingAnchor.constraint(equalTo: holder.leadingAnchor, constant: inset), part.trailingAnchor.constraint(equalTo: holder.trailingAnchor, constant: -inset),
                                     part.topAnchor.constraint(equalTo: holder.topAnchor), part.bottomAnchor.constraint(equalTo: holder.bottomAnchor)])
        parts.addArrangedSubview(holder)
        holder.widthAnchor.constraint(equalTo: parts.widthAnchor).isActive = true
        return part
    }
    func clear() { parts.arrangedSubviews.forEach { $0.removeFromSuperview() } }

    /// Words of several lines, as wide as they are given.
    static func words(_ text: String, size: CGFloat = 12, weight: NSFont.Weight = .regular, color: NSColor = .secondaryLabelColor) -> NSTextField {
        let label = NSTextField.note(text, font: .systemFont(ofSize: size, weight: weight), color: color)
        label.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        return label
    }
    static func stack(_ views: [NSView], spacing: CGFloat = 2) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = spacing
        return stack
    }
    static func button(_ title: String, prominent: Bool = false, identifier: String? = nil, press: @escaping () -> Void) -> PressButton {
        let button = PressButton(title, press: press)
        button.controlSize = .large
        if prominent { button.bezelColor = .controlAccentColor }
        if let identifier { button.describe(title, identifier: identifier) }
        return button
    }
}

/// What the agent asks before it goes on, on the message box's own glass and in its place: a tool to allow or not, or its
/// questions, one at a time. What is too long to show whole, and a plan, are approved in the terminal, which shows it all.
final class AgentPromptPanel: BoxPanel {
    let prompt: AgentPermissionPrompt
    private let session: any ChatAsking
    private var draft: AgentPromptDraft { session.promptDraft }
    private var questions: [AgentPrompt.Question] { prompt.prompt.kind == "question" ? prompt.prompt.questions ?? [] : [] }
    private let failure = BoxPanel.words("", color: Theme.palette.warn.nsColor)
    private var asked: Int?
    private var options: [(label: String, row: OptionRow)] = []
    private var own: PlainTextBox?
    private var send: PressButton?
    private var observing: Observing?

    init(_ prompt: AgentPermissionPrompt, session: any ChatAsking) {
        self.prompt = prompt
        self.session = session
        super.init(top: 14, identifier: "agent-prompt")
        draft.open(prompt.id)
        observing = Observing { [weak self] in self?.update() }
    }
    isolated deinit { observing?.end() }

    private func update() {
        let at = questions.indices.contains(draft.at) ? draft.at : -1
        if at != asked {
            asked = at
            clear()
            options = []
            own = nil
            send = nil
            if at >= 0 { ask(questions[at]) } else { approval() }
            add(failure, inset: 10)
            failure.superview?.isHidden = failure.stringValue.isEmpty
        }
        guard at >= 0 else { return }
        let question = questions[at]
        for (label, row) in options { row.picked = draft.picked[question.id]?.contains(label) == true }
        own?.text = draft.written[question.id] ?? ""
        send?.isEnabled = !said(question).isEmpty
    }

    private func answer(_ body: @escaping () async throws -> Void) {
        guard isEnabled else { return }
        isEnabled = false
        fail(nil)
        Task { [weak self] in
            do { try await body() } catch { self?.fail(error.localizedDescription) }
            self?.isEnabled = true
        }
    }
    private func fail(_ message: String?) {
        failure.stringValue = message ?? ""
        failure.superview?.isHidden = message == nil
    }

    // MARK: A tool

    /// The page's "Always allow" too is offered only where it lasts for this session alone.
    private var lasts: Bool { prompt.prompt.kind == "approval" && prompt.prompt.choices.contains { $0.allows && $0.sessionOnly == true } }
    private var whole: Bool { !prompt.truncated && prompt.prompt.kind != "plan" }

    private func approval() {
        let title = prompt.prompt.kind == "plan" ? String(localized: "\(session.agentName) has a plan to approve") : String(localized: "\(session.agentName) wants to use \(prompt.tool)")
        add(Self.stack([Self.words(title, size: 14, weight: .semibold, color: .labelColor)] + (prompt.reason.isEmpty ? [] : [Self.words(prompt.reason)])), inset: 10)
        if !shown.isEmpty { add(Detail(shown)) }
        if !whole, !session.hasTerminal {
            add(Self.words(String(localized: "It is too long to show whole, so it cannot be allowed here."), color: Theme.palette.warn.nsColor), inset: 10)
        }
        func decide(_ decision: String) { answer { [prompt, session] in try await session.decide(prompt, decision) } }
        var trailing = [Self.button(String(localized: "Decline"), identifier: "agent-prompt-decline") { decide("decline") }]
        if whole {
            if lasts { trailing.append(Self.button(String(localized: "Always allow this session")) { decide("acceptForSession") }) }
            trailing.append(Self.button(String(localized: "Allow"), prominent: true, identifier: "agent-prompt-allow") { decide("accept") })
        }
        add(NSStackView.bar(!whole && session.hasTerminal ? [Self.button(String(localized: "Open Terminal")) { decide("accept") }] : [], trailing))
    }

    /// What is asked for: a plan's text, a change's two sides, else the command or the file.
    private var shown: String {
        if let plan = prompt.prompt.plan { return plan }
        let sides = [prompt.old.map { Self.marked($0, "-") }, prompt.new.map { Self.marked($0, "+") }].compactMap(\.self)
        return ([prompt.detail] + sides).filter { !$0.isEmpty }.joined(separator: "\n")
    }
    private static func marked(_ text: String, _ mark: String) -> String {
        text.isEmpty ? "" : text.split(separator: "\n", omittingEmptySubsequences: false).map { "\(mark) \($0)" }.joined(separator: "\n")
    }

    // MARK: Questions

    private func ask(_ question: AgentPrompt.Question) {
        let words = Self.stack((question.header.isEmpty ? [] : [Self.words(question.header)]) + [Self.words(question.question, size: 14, weight: .semibold, color: .labelColor)])
        let head = NSStackView(views: [words])
        head.alignment = .firstBaseline
        if questions.count > 1 {
            let place = NSTextField(labelWithString: "\(draft.at + 1)/\(questions.count)")
            place.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            place.textColor = .secondaryLabelColor
            place.setContentHuggingPriority(.required, for: .horizontal)
            head.addArrangedSubview(place)
        }
        add(head, inset: 10)
        options = question.options.map { option in
            (option.label, OptionRow(option, many: question.multiSelect) { [weak self] in self?.pick(option.label, of: question) })
        }
        if !options.isEmpty {
            let list = Self.stack(options.map(\.row), spacing: 1)
            options.forEach { $0.row.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true }
            add(list)
        }
        let field = PlainTextBox(placeholder: String(localized: "Your own answer"), font: .systemFont(ofSize: 14), lines: 1...5, label: String(localized: "Your own answer"), identifier: "agent-prompt-text")
        field.color = Theme.palette.composerFill.nsColor
        field.border = nil
        field.radius = 8
        field.changed = { [draft] text in
            draft.written[question.id] = text
            // One answer: the words, or the choice.
            if !question.multiSelect, !text.isEmpty { draft.picked[question.id] = nil }
        }
        field.submitted = { [weak self] in self?.go(on: question) }
        own = add(field)
        let next = Self.button(draft.at + 1 < questions.count ? String(localized: "Continue") : String(localized: "Send"), prominent: true, identifier: "agent-prompt-send") { [weak self] in
            self?.go(on: question)
        }
        send = next
        add(NSStackView.bar([Self.button(String(localized: "Cancel")) { [weak self] in
            guard let self else { return }
            answer { [prompt, session] in try await session.reply(to: prompt, answers: [:]) }
        }], (draft.at > 0 ? [Self.button(String(localized: "Back")) { [draft] in draft.at -= 1 }] : []) + [next]))
    }

    private func pick(_ label: String, of question: AgentPrompt.Question) {
        if question.multiSelect {
            draft.picked[question.id, default: []].formSymmetricDifference([label])
        } else {
            draft.picked[question.id] = [label]
            draft.written[question.id] = nil
        }
    }

    /// The picks in the order they were offered, then what was written.
    private func said(_ question: AgentPrompt.Question) -> [String] {
        let picks = question.options.map(\.label).filter { draft.picked[question.id]?.contains($0) == true }
        let own = (draft.written[question.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return picks + (own.isEmpty ? [] : [own])
    }

    private func go(on question: AgentPrompt.Question) {
        guard isEnabled, !said(question).isEmpty else { return }
        guard draft.at + 1 == questions.count else { draft.at += 1; return }
        let answers = Dictionary(questions.map { ($0.id, said($0)) }) { first, _ in first }
        answer { [prompt, session] in try await session.reply(to: prompt, answers: answers) }
    }

    /// The command, the change or the plan, as tall as it is up to 220 points.
    private final class Detail: PaintedView {
        private let text: NSTextView
        private let scroll: NSScrollView
        private var tall: NSLayoutConstraint?

        init(_ shown: String) {
            scroll = NSTextView.scrollableTextView()
            text = scroll.documentView as! NSTextView
            super.init(Theme.palette.composerFill.nsColor)
            radius = 10
            scroll.drawsBackground = false
            scroll.autohidesScrollers = true
            text.drawsBackground = false
            text.isEditable = false
            text.textContainerInset = NSSize(width: 5, height: 10)
            text.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            text.textColor = .labelColor
            text.string = shown
            scroll.fill(self)
            tall = heightAnchor.constraint(equalToConstant: 34)
            tall?.isActive = true
        }
        override func layout() {
            super.layout()
            guard let container = text.textContainer, let manager = text.layoutManager else { return }
            manager.ensureLayout(for: container)
            let next = min(ceil(manager.usedRect(for: container).height) + 20, 220)
            if tall?.constant != next { tall?.constant = next }
        }
    }

    private final class OptionRow: HoverTile {
        private let chosen: () -> Void
        private let many: Bool
        private let icon = NSImageView()
        var picked = false { didSet { if picked != oldValue { show() } } }

        init(_ option: AgentPrompt.Option, many: Bool, chosen: @escaping () -> Void) {
            self.chosen = chosen
            self.many = many
            super.init(radius: 8)
            over = Theme.palette.composerFill.nsColor
            icon.setAccessibilityElement(false)
            icon.setContentHuggingPriority(.required, for: .horizontal)
            let words = BoxPanel.stack([BoxPanel.words(option.label, size: 14, color: .labelColor)] + (option.description.isEmpty ? [] : [BoxPanel.words(option.description)]), spacing: 1)
            let row = NSStackView(views: [icon, words])
            row.spacing = 8
            row.alignment = .top
            row.translatesAutoresizingMaskIntoConstraints = false
            addSubview(row)
            NSLayoutConstraint.activate([row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10), row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
                                         row.topAnchor.constraint(equalTo: topAnchor, constant: 7), row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -7),
                                         icon.widthAnchor.constraint(equalToConstant: 16)])
            describe([option.label, option.description].filter { !$0.isEmpty }.joined(separator: ", "))
            show()
        }
        override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric) }
        private func show() {
            let symbol = many ? (picked ? "checkmark.square.fill" : "square") : (picked ? "largecircle.fill.circle" : "circle")
            icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 13, weight: .regular))
            icon.contentTintColor = picked ? Theme.palette.accent.nsColor : .secondaryLabelColor
            rest = picked ? Theme.palette.accent.nsColor.faded(0.18) : nil
            over = picked ? rest : Theme.palette.composerFill.nsColor
            for element in [self, cell].compactMap({ $0 as? any NSAccessibilityProtocol }) { element.setAccessibilitySelected(picked) }
        }
        override func press() { chosen() }
    }
}
