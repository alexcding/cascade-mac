import AppKit

/// The list or prompt an agent's CLI has up in its terminal, on the message box's own sheet and in its
/// place: its choices to click or go through with the arrow keys, its search, or its field to write in.
/// Escape goes back a list, as it does in the terminal.
final class AgentMenuPanel: BoxPanel {
    private let menus: AgentMenuModel
    private let agentName: String
    private let openTerminal: () -> Void

    private struct Screen: Equatable { let kind: AgentMenu.Kind, title: String, detail: String?, placeholder: String? }
    private var screen: Screen?
    private var shown: AgentMenu?
    private var acting = false
    private let rows = BoxPanel.stack([], spacing: 1)
    private var search: LineField?
    private var written: PlainTextBox?
    private let send = ComposerDisc()
    private let failure = BoxPanel.words("", color: Theme.palette.warn.nsColor)
    private var observing: Observing?

    init(menus: AgentMenuModel, agentName: String, openTerminal: @escaping () -> Void) {
        self.menus = menus
        self.agentName = agentName
        self.openTerminal = openTerminal
        super.init(top: 12, identifier: "agent-menu")
        send.press = { menus.submit(menus.text) }
        observing = Observing { [weak self] in self?.update() }
    }
    isolated deinit { observing?.end() }

    private func update() {
        // The list gone, the panel goes with it.
        guard let menu = menus.menu else { return }
        let next = Screen(kind: menu.kind, title: menu.title, detail: menu.detail, placeholder: menu.placeholder)
        let arrived = next != screen, freed = acting && !menus.acting
        if arrived {
            screen = next
            shown = nil
            build(menu)
        }
        if menu != shown { shown = menu; list(menu) }
        if let search, search.text != menus.text { search.text = menus.text }
        written?.text = menus.text
        acting = menus.acting
        isEnabled = !acting
        send.start(enabled: !menus.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, busy: acting, label: String(localized: "Send"), identifier: "agent-menu-send")
        failure.stringValue = menus.error ?? ""
        failure.superview?.isHidden = menus.error == nil
        if arrived || freed { takeKeyboard() }
    }

    private func build(_ menu: AgentMenu) {
        clear()
        search = nil
        written = nil
        let title = menu.kind == .other ? String(localized: "\(agentName) opened a screen that only its terminal can show.") : menu.title
        let words = Self.stack([Self.words(title, size: 14, weight: .semibold, color: .labelColor)] + (menu.detail.map { [Self.words($0)] } ?? []))
        let back = ComposerPill(.init(title: String(localized: "Back"), muted: true), identifier: "agent-menu-back")
        back.press = { [menus] in menus.back() }
        back.setContentHuggingPriority(.required, for: .horizontal)
        let head = NSStackView(views: [words, back])
        head.alignment = .top
        if menu.kind == .other { head.addArrangedSubview(Self.button(String(localized: "Open Terminal"), identifier: "agent-menu-terminal") { [openTerminal] in openTerminal() }) }
        add(head, inset: 10)
        switch menu.kind {
        case .choices:
            if let placeholder = menu.placeholder {
                let field = LineField(placeholder.isEmpty ? String(localized: "Search") : placeholder, identifier: "agent-menu-search").plain()
                field.font = .systemFont(ofSize: 14)
                field.typed = { [menus] in menus.text = $0; menus.search($0) }
                field.submitted = { [menus] in menus.pick() }
                field.keys = { [weak self] in self?.take($0) ?? false }
                search = field
                add(Face(field))
                parts.setCustomSpacing(6, after: parts.arrangedSubviews.last!)
            }
            add(rows)
        case .text:
            let field = PlainTextBox(placeholder: menu.placeholder ?? "", font: .systemFont(ofSize: ComposerMetrics.font), lines: 1...8, label: menu.title, identifier: "agent-menu-text")
            field.color = nil
            field.border = nil
            field.changed = { [menus] in menus.text = $0 }
            field.submitted = { [menus] in menus.submit(menus.text) }
            field.cancelled = { [menus] in menus.back() }
            written = field
            send.setContentHuggingPriority(.required, for: .horizontal)
            let line = NSStackView(views: [field, send])
            line.alignment = .bottom
            add(line)
        case .other: break
        }
        add(failure, inset: 10)
    }

    private func list(_ menu: AgentMenu) {
        guard menu.kind == .choices else { return }
        rows.arrangedSubviews.forEach { $0.removeFromSuperview() }
        var views: [NSView] = []
        if menu.placeholder != nil, menu.choices.isEmpty {
            let none = NSView(), words = NSTextField.line(String(localized: "No matches"), font: .systemFont(ofSize: 13), color: .secondaryLabelColor)
            words.translatesAutoresizingMaskIntoConstraints = false
            none.addSubview(words)
            NSLayoutConstraint.activate([none.heightAnchor.constraint(equalToConstant: 32), words.leadingAnchor.constraint(equalTo: none.leadingAnchor, constant: 10), words.centerYAnchor.constraint(equalTo: none.centerYAnchor)])
            views.append(none)
        }
        if menu.before { views.append(MoreRow(down: false) { [menus] in menus.more(-1) }) }
        views += menu.choices.enumerated().map { index, choice in ChoiceTile(choice, marked: index == menu.marked) { [menus] in menus.pick(index) } }
        if menu.after { views.append(MoreRow(down: true) { [menus] in menus.more(1) }) }
        for view in views {
            rows.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: rows.widthAnchor).isActive = true
        }
    }

    // MARK: The keyboard

    /// A list with no field takes the keys itself.
    private var hasField: Bool { search != nil || written != nil }
    override var acceptsFirstResponder: Bool { !hasField }
    override var focusRingType: NSFocusRingType { get { .none } set {} }
    /// Once the list is drawn: what is not there yet cannot take it.
    private func takeKeyboard() {
        DispatchQueue.main.async { [weak self] in
            guard let self, let window, menus.menu != nil else { return }
            window.makeFirstResponder(search ?? written?.view ?? self)
        }
    }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); if window != nil { takeKeyboard() } }
    override func keyDown(with event: NSEvent) { interpretKeyEvents([event]) }
    override func doCommand(by command: Selector) { if !take(command) { super.doCommand(by: command) } }
    private func take(_ command: Selector) -> Bool {
        guard isEnabled else { return true }
        let picks = menus.menu?.kind == .choices
        switch command {
        case #selector(NSResponder.moveUp(_:)) where picks: menus.move(-1)
        case #selector(NSResponder.moveDown(_:)) where picks: menus.move(1)
        case #selector(NSResponder.insertNewline(_:)) where picks && !hasField: menus.pick()
        case #selector(NSResponder.cancelOperation(_:)): menus.back()
        default: return false
        }
        return true
    }

    /// The search's own face.
    private final class Face: PaintedView {
        init(_ field: NSView) {
            super.init(Theme.palette.composerFill.nsColor)
            radius = 8
            field.translatesAutoresizingMaskIntoConstraints = false
            addSubview(field)
            NSLayoutConstraint.activate([heightAnchor.constraint(equalToConstant: 32), field.centerYAnchor.constraint(equalTo: centerYAnchor),
                                         field.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8), field.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8)])
        }
    }

    /// A choice, with what the CLI says of it beside its name.
    private final class ChoiceTile: HoverTile {
        private let chosen: () -> Void
        init(_ choice: AgentMenu.Choice, marked: Bool, chosen: @escaping () -> Void) {
            self.chosen = chosen
            super.init(radius: 8)
            refusesFirstResponder = true
            rest = marked ? Theme.palette.accent.nsColor.faded(0.18) : nil
            over = marked ? rest : Theme.palette.composerFill.nsColor
            let name = NSTextField.line(choice.label, font: .systemFont(ofSize: 14), cut: .byTruncatingMiddle)
            var words = [name]
            if let detail = choice.detail {
                let note = NSTextField.line(detail, font: .systemFont(ofSize: 12), color: .secondaryLabelColor, cut: .byTruncatingMiddle)
                note.setContentCompressionResistancePriority(.init(200), for: .horizontal)
                words.append(note)
            }
            let row = NSStackView.bar(words)
            row.alignment = .firstBaseline
            row.translatesAutoresizingMaskIntoConstraints = false
            addSubview(row)
            NSLayoutConstraint.activate([heightAnchor.constraint(equalToConstant: 32), row.centerYAnchor.constraint(equalTo: centerYAnchor),
                                         row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10), row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10)])
            toolTip = choice.label
            describe([choice.label, choice.detail].compactMap(\.self).joined(separator: ", "))
            for element in [self, cell].compactMap({ $0 as? any NSAccessibilityProtocol }) { element.setAccessibilitySelected(marked) }
        }
        override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 32) }
        override func press() { chosen() }
    }

    private final class MoreRow: NSButton {
        private let press: () -> Void
        init(down: Bool, press: @escaping () -> Void) {
            self.press = press
            super.init(frame: .zero)
            image = NSImage(systemSymbolName: down ? "chevron.down" : "chevron.up", accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 11, weight: .semibold))
            contentTintColor = .secondaryLabelColor
            imagePosition = .imageOnly
            isBordered = false
            refusesFirstResponder = true
            toolTip = String(localized: "Show More")
            describe(String(localized: "Show More"))
            target = self
            action = #selector(pressed)
            heightAnchor.constraint(equalToConstant: 22).isActive = true
        }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        @objc private func pressed() { press() }
    }
}
