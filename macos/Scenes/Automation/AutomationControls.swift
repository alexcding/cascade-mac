import AppKit

// Automation's form controls, in the app's own look rather than the system's: a choice on a field's
// face, tags in place of a segmented control, and lists for adding one of many.

/// The face a field has: the text background and a hairline edge.
private extension PaintedView {
    func faced() {
        color = .textBackgroundColor
        border = Theme.palette.border.nsColor
        radius = Theme.Size.fieldRadius
        layer?.cornerCurve = .continuous
    }
}

/// A line to type in on a field's face.
final class FaceField: PaintedView {
    let field: LineField
    init(_ placeholder: String, label: String, code: CGFloat? = nil, identifier: String? = nil, typed: @escaping (String) -> Void) {
        field = LineField(placeholder, label: label, identifier: identifier, typed: typed).plain()
        super.init(nil)
        faced()
        field.font = code.map { .monospacedSystemFont(ofSize: $0, weight: .regular) } ?? .systemFont(ofSize: 13)
        addSubview(field)
    }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: Theme.Size.field) }
    override func layout() {
        super.layout()
        let height = ceil(field.fittingSize.height)
        field.frame = NSRect(x: 8, y: (bounds.height - height) / 2, width: max(0, bounds.width - 16), height: height)
    }
}

extension PlainTextBox {
    /// On a field's face.
    static func faced(_ placeholder: String, label: String, code: CGFloat? = nil, lines: ClosedRange<Int>, identifier: String? = nil, typed: @escaping (String) -> Void) -> PlainTextBox {
        let box = PlainTextBox(placeholder: placeholder, font: code.map { .monospacedSystemFont(ofSize: $0, weight: .regular) } ?? .systemFont(ofSize: 13),
                               lines: lines, label: label, identifier: identifier)
        box.faced()
        box.changed = typed
        return box
    }
}

/// A choice on a field's face, its value and a chevron; a click hangs the options under it, the
/// chosen one ticked.
final class FaceChoice<Value: Hashable>: HoverTile {
    typealias Option = (value: Value, label: String)
    private let title_: String
    private let identifier_: String?
    private let chosen: (Value) -> Void
    private var options: [Option] = []
    private var selection: Value?
    private let label = NSTextField.line(font: .systemFont(ofSize: 13))
    private let chevron = NSImageView()

    init(_ title: String, identifier: String? = nil, chosen: @escaping (Value) -> Void) {
        title_ = title
        identifier_ = identifier
        self.chosen = chosen
        super.init(radius: Theme.Size.fieldRadius, border: Theme.palette.border.nsColor)
        rest = .textBackgroundColor
        chevron.image = .glyph("chevron.down", size: 9, weight: .semibold)
        chevron.contentTintColor = Theme.palette.textTertiary.nsColor
        [label, chevron].forEach { $0.setAccessibilityElement(false); addSubview($0) }
        setAccessibilityRole(.popUpButton)
    }
    /// `placeholder` shows when the selection is none of the options.
    func show(_ options: [Option], selection: Value?, placeholder: String = "") {
        self.options = options
        self.selection = selection
        let current = options.first { $0.value == selection }?.label
        label.stringValue = current ?? placeholder
        label.textColor = current == nil ? Theme.palette.textTertiary.nsColor : .labelColor
        describe(title_, identifier: identifier_)
        cell?.setAccessibilityValue(label.stringValue)
        setAccessibilityValue(label.stringValue)
    }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: Theme.Size.field) }
    override func layout() {
        super.layout()
        let height = ceil(label.fittingSize.height), mark = chevron.image?.size ?? .zero
        label.frame = NSRect(x: 8, y: (bounds.height - height) / 2, width: max(0, bounds.width - 30), height: height)
        chevron.frame = NSRect(x: bounds.width - 10 - mark.width, y: (bounds.height - mark.height) / 2, width: mark.width, height: mark.height)
    }
    override func press() {
        let menu = NSMenu(items: options.map { option in MenuCommand(option.label, on: option.value == selection) { [chosen] in chosen(option.value) } })
        menu.minimumWidth = bounds.width
        menu.drop(under: self)
    }
}

/// An outlined tag, filled in the text's colour when chosen: the Dashboard's filter tags.
final class FilledTag: HoverTile {
    private let label: NSTextField
    private let act: () -> Void
    private let height: CGFloat, padding: CGFloat
    private let idle: NSColor
    var active = false { didSet { show() } }

    init(_ title: String, said: String? = nil, height: CGFloat = 30, padding: CGFloat = 12, radius: CGFloat = 8, font: NSFont = .systemFont(ofSize: 12.5, weight: .semibold),
         idle: NSColor = Theme.palette.buttonBorder.nsColor, identifier: String? = nil, act: @escaping () -> Void) {
        label = .line(title, font: font)
        self.act = act
        self.height = height
        self.padding = padding
        self.idle = idle
        super.init(radius: radius)
        label.setAccessibilityElement(false)
        label.alignment = .center
        addSubview(label)
        describe(said ?? title, identifier: identifier)
        show()
    }
    private func show() {
        rest = active ? .labelColor : nil
        over = rest ?? .clear
        outline = active ? .labelColor : idle
        label.textColor = active ? .windowBackgroundColor : .labelColor
        cell?.setAccessibilitySelected(active)
    }
    override var intrinsicContentSize: NSSize { NSSize(width: ceil(label.fittingSize.width) + 2 * padding - 4, height: height) }
    override func layout() {
        super.layout()
        let tall = ceil(label.fittingSize.height)
        label.frame = NSRect(x: 0, y: (bounds.height - tall) / 2, width: bounds.width, height: tall)
    }
    override func press() { act() }
}

/// An outlined button that offers what can be added.
final class AddButton: HoverTile {
    private let words = IconWords(gap: 4, font: .systemFont(ofSize: 12.5, weight: .medium))
    private let act: (NSView) -> Void

    init(_ title: String, identifier: String, act: @escaping (NSView) -> Void) {
        self.act = act
        super.init(radius: 8, border: Theme.palette.buttonBorder.nsColor)
        over = .clear
        words.tell("plus", title, Theme.palette.ink2.nsColor)
        words.translatesAutoresizingMaskIntoConstraints = true
        addSubview(words)
        describe(title, identifier: identifier)
    }
    override var intrinsicContentSize: NSSize { NSSize(width: ceil(words.fittingSize.width) + 22, height: 30) }
    override func layout() {
        super.layout()
        words.frame = NSRect(x: 12, y: 0, width: max(0, bounds.width - 22), height: bounds.height)
    }
    override func press() { act(self) }

    /// The catalogue's nodes under a header per group.
    static func items(_ nodes: [AutomationCatalog.Node], add: @escaping (String) -> Void) -> [NSMenuItem] {
        AutomationCatalog.grouped(nodes).flatMap { group in
            (group.group.isEmpty ? [] : [NSMenuItem.sectionHeader(title: group.group)]) + group.nodes.map { node in MenuCommand(node.localizedLabel) { add(node.type) } }
        }
    }
}

/// The triggers, under a header per group, the ones already in ticked. It stays open, to choose another.
final class TriggerList: NSViewController {
    private final class Row: HoverTile {
        private let act: () -> Void
        private let label: NSTextField
        private let tick = NSImageView()
        var on = false { didSet { tick.isHidden = !on; cell?.setAccessibilityValue(on ? 1 : 0) } }
        init(_ title: String, act: @escaping () -> Void) {
            self.act = act
            label = .line(title, font: .systemFont(ofSize: 13))
            super.init(radius: 7)
            tick.image = .glyph("checkmark", size: 11, weight: .semibold)
            tick.isHidden = true
            [label, tick].forEach { $0.setAccessibilityElement(false); addSubview($0) }
            describe(title)
        }
        override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 32) }
        override func layout() {
            super.layout()
            label.frame = NSRect(x: 8, y: (bounds.height - 17) / 2, width: max(0, bounds.width - 40), height: 17)
            tick.frame = NSRect(x: bounds.width - 26, y: (bounds.height - 16) / 2, width: 16, height: 16)
        }
        override func press() { act() }
    }
    private let model: AutomationViewModel
    private var rows: [(type: String, row: Row)] = []
    private var observing: Observing?

    init(model: AutomationViewModel) {
        self.model = model
        super.init(nibName: nil, bundle: nil)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    isolated deinit { observing?.end() }

    override func loadView() {
        let page = ColumnPage(spacing: 1, insets: NSEdgeInsets(top: 6, left: 6, bottom: 6, right: 6)), model = model
        for (index, group) in AutomationCatalog.grouped(model.catalog?.triggers ?? []).enumerated() {
            if index > 0 { page.content.add(NSView.rule(), after: 4) }
            if !group.group.isEmpty {
                let title = AutomationSectionLabel(group.group, inset: 8)
                page.content.add(title, after: 2)
            }
            for node in group.nodes {
                rows.append((node.type, page.content.add(Row(node.localizedLabel) { model.toggleTrigger(node.type) })))
            }
        }
        page.layoutSubtreeIfNeeded()
        view = page
        preferredContentSize = NSSize(width: 280, height: min(page.content.fittingSize.height, 380))
        observing = Observing { [weak self] in
            let chosen = model.draft?.trigger.types ?? []
            self?.rows.forEach { $0.row.on = chosen.contains($0.type) }
        }
    }
}

/// A small uppercase label over a group of fields, with an info mark when it has more to say.
final class AutomationSectionLabel: NSStackView {
    init(_ text: String, help: String? = nil, inset: CGFloat = 0) {
        super.init(frame: .zero)
        spacing = 3
        edgeInsets = NSEdgeInsets(top: 0, left: inset, bottom: 0, right: inset)
        let label = NSTextField.line()
        label.attributedStringValue = NSAttributedString(string: text.localizedUppercase, attributes: [
            .font: NSFont.systemFont(ofSize: 10.5, weight: .semibold), .foregroundColor: Theme.palette.ink3.nsColor, .kern: 0.5])
        addArrangedSubview(label)
        guard let help else { return }
        let info = NSImageView()
        info.image = .glyph("info.circle", size: 10.5, label: help)
        info.contentTintColor = Theme.palette.ink3.nsColor
        info.toolTip = help
        addArrangedSubview(info)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// The parts an automation's page has whatever starts it: its name, its switch, its tabs, and the bar along the bottom.
class AutomationPage: NSView {
    let model: AutomationViewModel
    let name = LineField(String(localized: "Name"), label: String(localized: "Name"), identifier: "automation-name").plain()
    let mode = NSTextField.line(font: .systemFont(ofSize: 13, weight: .medium))
    private(set) lazy var live = SwitchButton(label: String(localized: "On"), identifier: "automation-mode") { [weak self] on in
        // Refused, it goes back to what the automation says.
        Task { @MainActor [weak self] in
            await self?.model.setMode(on ? .live : .off)
            self?.showMode()
        }
    }
    private(set) var tabs: [FilledTag] = []
    let status = IconWords(gap: 6, font: .systemFont(ofSize: 12.5))
    let spinner = NSProgressIndicator.small()
    private(set) lazy var remove = PressButton("") { [weak self] in self?.discard() }
    private(set) lazy var revert = PressButton(String(localized: "Revert")) { [model] in model.revert() }
    private(set) lazy var save = PressButton(String(localized: "Save")) { [model] in Task { await model.save() } }
    override var isFlipped: Bool { true }
    /// What is said before it is deleted.
    var parting: String { String(localized: "Existing Activity entries are kept.") }

    init(model: AutomationViewModel, editor: String) {
        self.model = model
        super.init(frame: .zero)
        name.font = .systemFont(ofSize: 28, weight: .bold)
        name.typed = { model.draft?.name = $0 }
        live.controlSize = .regular
        mode.setAccessibilityElement(false)
        mode.alignment = .right
        // As wide as the wider word, so switching it moves nothing around it.
        mode.widthAnchor.constraint(equalToConstant: [String(localized: "On"), String(localized: "Off")].map { word in
            let label = NSTextField.line(word, font: .systemFont(ofSize: 13, weight: .medium))
            return ceil(label.fittingSize.width)
        }.max() ?? 30).isActive = true
        tabs = AutomationViewModel.Panel.allCases.map { panel in
            FilledTag(panel == .editor ? editor : panel.label, identifier: "automation-panel-\(panel.id)") { model.panel = panel }
        }
        status.words.isSelectable = true
        status.words.lineBreakMode = .byWordWrapping
        status.words.maximumNumberOfLines = 2
        remove.hasDestructiveAction = true
        save.bezelColor = .controlAccentColor
        save.keyEquivalent = "s"
        save.keyEquivalentModifierMask = .command
        save.setAccessibilityIdentifier("automation-save")
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// The bar along the bottom: how it stands, then what can be done.
    func foot(_ buttons: [NSButton]) -> NSView {
        let bar = NSView(), all = [remove, revert] + buttons + [spinner, save], row = NSStackView.bar([status], all, spacing: 10)
        for case let button as NSButton in all { button.controlSize = .large; button.setContentCompressionResistancePriority(.required, for: .horizontal) }
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let line = NSView.rule()
        bar.addSubview(line)
        NSLayoutConstraint.activate([line.leadingAnchor.constraint(equalTo: bar.leadingAnchor), line.trailingAnchor.constraint(equalTo: bar.trailingAnchor), line.topAnchor.constraint(equalTo: bar.topAnchor)])
        row.pin(to: bar, insets: NSEdgeInsets(top: 12, left: 28, bottom: 12, right: 28))
        return bar
    }
    /// `body` over the bar, and in its place while it is hidden.
    func stand(_ body: NSView, over foot: NSView) {
        let stack = ColumnStack()
        stack.distribution = .fill
        stack.add(body)
        stack.add(foot)
        stack.pin(to: self)
        body.setContentHuggingPriority(.init(1), for: .vertical)
        foot.setContentHuggingPriority(.required, for: .vertical)
    }
    private func showMode() {
        let on = model.draft?.mode == .live
        live.isOn = on
        mode.stringValue = on ? String(localized: "On") : String(localized: "Off")
        mode.textColor = on ? Theme.palette.success.nsColor : Theme.palette.ink3.nsColor
    }
    func showCommon() {
        showMode()
        name.text = model.draft?.name ?? ""
        for (tab, panel) in zip(tabs, AutomationViewModel.Panel.allCases) { tab.active = model.panel == panel }
        remove.title = model.isNew ? String(localized: "Discard") : String(localized: "Delete…")
        remove.isEnabled = !model.saving
        revert.isHidden = model.isNew
        revert.isEnabled = model.dirty && !model.saving
        save.isEnabled = model.canSave
    }
    /// The last thing to say: saved, or not yet.
    func showSaved(new: (symbol: String?, text: String)) {
        let quiet = Theme.palette.ink3.nsColor
        status.words.setAccessibilityIdentifier(nil)
        if model.saved && !model.dirty {
            status.tell("checkmark.circle.fill", String(localized: "Saved"), Theme.palette.success.nsColor)
            status.words.setAccessibilityIdentifier("automation-saved")
        } else if model.isNew {
            status.tell(new.symbol, new.text, quiet)
        } else {
            status.tell(nil, model.dirty ? String(localized: "Unsaved changes") : "", quiet)
        }
    }
    private func discard() {
        if model.isNew { return model.revert() }
        NSAlert.ask(String(localized: "Delete this automation?"), parting, confirm: String(localized: "Delete"), over: self) { [model] in Task { await model.delete() } }
    }
}
