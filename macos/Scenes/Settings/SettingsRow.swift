import AppKit

// The parts Settings' sections are made of, beside the forms' own (`Components/Controls.swift`).

extension NSTextField {
    /// A small line that explains, in a row of its own.
    static func caption(_ text: String = "", color: NSColor = Theme.palette.textSecondary.nsColor, selectable: Bool = false) -> NSTextField {
        row(text, font: .preferredFont(forTextStyle: .caption1), color: color, selectable: selectable)
    }
    /// What went wrong, in a row of its own.
    static func problem(_ color: NSColor = Theme.palette.danger.nsColor) -> NSTextField { row("", color: color, selectable: true) }
    /// Wrapped text that takes the width it is given.
    static func row(_ text: String = "", font: NSFont = .systemFont(ofSize: NSFont.systemFontSize), color: NSColor = .labelColor, selectable: Bool = false) -> NSTextField {
        let label = NSTextField.note(text, font: font, color: color, selectable: selectable)
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return label
    }
    func named(_ identifier: String) -> Self { setAccessibilityIdentifier(identifier); return self }
}

extension NSButton {
    func named(_ identifier: String) -> Self { describe(title, identifier: identifier); return self }
}

extension FormSection {
    /// A section that is there only while there is something wrong to tell.
    static func problem(_ read: @escaping () -> String?, then more: [NSView] = []) -> FormSection {
        let label = NSTextField.problem(), section = FormSection(rows: [label] + more)
        section.follow { [weak section] in
            let text = read()
            label.stringValue = text ?? ""
            section?.isHidden = text == nil
        }
        return section
    }
}

/// A row's status and what can be done about it: the name, its pill in the middle of the row, and the buttons at the end.
final class StatusRow: NSView {
    private let pill: StatusTag
    private let spinner = NSProgressIndicator.small()

    init(_ name: String, identifier: String, _ actions: [NSView] = []) {
        pill = StatusTag(identifier: identifier)
        super.init(frame: .zero)
        let title = NSTextField.line(name), status = NSStackView(views: [pill, spinner]), buttons = NSStackView(views: actions)
        for bar in [status, buttons] { bar.orientation = .horizontal; bar.spacing = 8; bar.detachesHiddenViews = true; bar.setHuggingPriority(.defaultHigh, for: .horizontal) }
        spinner.turn(false)
        for part in [title, status, buttons] { part.translatesAutoresizingMaskIntoConstraints = false; addSubview(part) }
        // In the middle where it fits, else as near as the buttons leave it.
        let middle = NSLayoutConstraint(item: status, attribute: .leading, relatedBy: .equal, toItem: self, attribute: .trailing, multiplier: 0.45, constant: 0)
        middle.priority = .init(200)
        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: leadingAnchor), title.centerYAnchor.constraint(equalTo: centerYAnchor),
            status.leadingAnchor.constraint(greaterThanOrEqualTo: title.trailingAnchor, constant: 12), middle,
            status.trailingAnchor.constraint(lessThanOrEqualTo: buttons.leadingAnchor, constant: -8), status.centerYAnchor.constraint(equalTo: centerYAnchor),
            buttons.trailingAnchor.constraint(equalTo: trailingAnchor), buttons.centerYAnchor.constraint(equalTo: centerYAnchor),
            buttons.topAnchor.constraint(greaterThanOrEqualTo: topAnchor), title.topAnchor.constraint(greaterThanOrEqualTo: topAnchor), status.topAnchor.constraint(greaterThanOrEqualTo: topAnchor)])
        if actions.isEmpty { buttons.widthAnchor.constraint(equalToConstant: 0).isActive = true }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func show(_ status: String, tone: ThemeTone, busy: Bool = false) { pill.show(status, tone: tone); spinner.turn(busy) }
}

/// A secret to type in, hidden until its eye is pressed.
final class SecretField: NSStackView, NSTextFieldDelegate {
    var typed: (String) -> Void = { _ in }
    var text: String { get { shown ? plain.text : secret.stringValue } set { if text != newValue { plain.text = newValue; secret.stringValue = newValue } } }
    var isEnabled = true { didSet { plain.isEnabled = isEnabled; secret.isEnabled = isEnabled; eye.isEnabled = isEnabled } }
    private let plain: LineField
    private let secret = NSSecureTextField()
    private let eye = PressButton("", press: {})
    private var shown = false

    init(_ placeholder: String, identifier: String) {
        plain = LineField(placeholder, identifier: identifier).bare()
        super.init(frame: .zero)
        orientation = .horizontal
        spacing = 6
        detachesHiddenViews = true
        secret.placeholderString = placeholder
        secret.isBezeled = false
        secret.isBordered = false
        secret.drawsBackground = false
        secret.alignment = .right
        secret.delegate = self
        secret.setAccessibilityLabel(placeholder)
        secret.setAccessibilityIdentifier(identifier)
        plain.typed = { [unowned self] in typed($0) }
        eye.isBordered = false
        eye.imagePosition = .imageOnly
        eye.contentTintColor = .secondaryLabelColor
        eye.press = { [unowned self] in
            let text = text
            shown.toggle()
            plain.text = text
            secret.stringValue = text
            draw()
        }
        [plain, secret, eye].forEach(addArrangedSubview)
        for field in [plain, secret] { field.setContentHuggingPriority(.init(1), for: .horizontal) }
        draw()
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func draw() {
        plain.isHidden = !shown
        secret.isHidden = shown
        eye.image = NSImage(systemSymbolName: shown ? "eye.slash" : "eye", accessibilityDescription: nil)
        eye.toolTip = shown ? String(localized: "Hide") : String(localized: "Reveal")
        eye.describe(shown ? String(localized: "Hide token") : String(localized: "Reveal token"))
    }
    func controlTextDidChange(_ notification: Notification) { typed(secret.stringValue) }
}

/// A slider over whole numbers, with a small mark under its default.
final class DefaultSlider: NSView {
    private final class Mark: NSView {
        var place: CGFloat = 0
        override func draw(_ dirtyRect: NSRect) {
            let middle = 10 + (bounds.width - 20) * place, path = NSBezierPath()
            path.move(to: NSPoint(x: middle - 3, y: 3))
            path.line(to: NSPoint(x: middle + 3, y: 3))
            path.line(to: NSPoint(x: middle, y: 8))
            path.close()
            Theme.palette.textTertiary.nsColor.setFill()
            path.fill()
        }
    }
    private let slider = NSSlider()
    private let standard: Int
    private let moved: (Int) -> Void
    var value: Int {
        get { Int(slider.doubleValue.rounded()) }
        set {
            if value != newValue { slider.doubleValue = Double(newValue) }
            slider.setAccessibilityValueDescription(String(localized: "\(newValue), default \(standard)"))
        }
    }

    init(_ range: ClosedRange<Int>, standard: Int, label: String, identifier: String, moved: @escaping (Int) -> Void) {
        self.standard = standard
        self.moved = moved
        super.init(frame: .zero)
        slider.minValue = Double(range.lowerBound)
        slider.maxValue = Double(range.upperBound)
        // A mark a step, while there are few enough to tell apart.
        if range.count <= 20 { slider.numberOfTickMarks = range.count; slider.allowsTickMarkValuesOnly = true }
        slider.target = self
        slider.action = #selector(slid)
        for element in [slider, slider.cell].compactMap({ $0 as? any NSAccessibilityProtocol }) { element.setAccessibilityLabel(label); element.setAccessibilityIdentifier(identifier) }
        let mark = Mark()
        mark.place = CGFloat(standard - range.lowerBound) / CGFloat(range.count - 1)
        for view in [slider, mark] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
            NSLayoutConstraint.activate([view.leadingAnchor.constraint(equalTo: leadingAnchor), view.trailingAnchor.constraint(equalTo: trailingAnchor)])
        }
        // The mark hangs in the row's margin: a row lines its name up with the slider.
        NSLayoutConstraint.activate([slider.topAnchor.constraint(equalTo: topAnchor), slider.bottomAnchor.constraint(equalTo: bottomAnchor),
                                     mark.topAnchor.constraint(equalTo: slider.bottomAnchor), mark.heightAnchor.constraint(equalToConstant: 9)])
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    @objc private func slid() { moved(value) }
}

/// A link that opens in the browser.
final class LinkButton: NSButton {
    private let destination: URL
    init(_ title: String, symbol: String, to destination: URL, identifier: String) {
        self.destination = destination
        super.init(frame: .zero)
        isBordered = false
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        imagePosition = .imageLeading
        imageHugsTitle = true
        contentTintColor = .linkColor
        attributedTitle = NSAttributedString(string: " " + title, attributes: [.foregroundColor: NSColor.linkColor, .font: NSFont.systemFont(ofSize: NSFont.systemFontSize)])
        describe(title, identifier: identifier)
        target = self
        action = #selector(open)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
    @objc private func open() { NSWorkspace.shared.open(destination) }
}

/// Settings kept in the app's preferences, on until switched off where `standard` says so.
@MainActor enum PreferenceSwitch {
    static func isOn(_ key: String, standard: Bool) -> Bool { UserDefaults.standard.object(forKey: key) == nil ? standard : UserDefaults.standard.bool(forKey: key) }
    static func make(_ key: String, standard: Bool, label: String, identifier: String? = nil, turned: @escaping (Bool) -> Void = { _ in }) -> SwitchButton {
        let button = SwitchButton(label: label, identifier: identifier) { UserDefaults.standard.set($0, forKey: key); turned($0) }
        button.isOn = isOn(key, standard: standard)
        return button
    }
}

/// Integrations' Polling and Jira, and Worktrees, all edit one `AppConfigDraft` and share one Save: a save sends every changed key
/// from every group.
@MainActor enum SaveRow {
    static func add(to section: FormSection, _ model: SettingsViewModel) {
        let problem = NSTextField.problem()
        let revert = PressButton(String(localized: "Revert")) { [weak model] in model?.revert() }.named("settings-revert")
        let saved = NSTextField.line(String(localized: "Settings saved"), color: Theme.palette.textSecondary.nsColor), spinner = NSProgressIndicator.small()
        let save = PressButton(String(localized: "Save")) { [weak model] in Task { await model?.save() } }.named("settings-save")
        section.add(problem)
        section.add(NSStackView.bar([revert], [saved, spinner, save]))
        section.follow { [weak section] in
            section?.say(problem, model.draft.validationError)
            revert.isEnabled = model.dirty && !model.saving
            saved.isHidden = !model.saved || model.dirty
            spinner.turn(model.saving)
            save.isEnabled = model.canSave
        }
    }
}

/// A row for one item of a list that comes and goes.
@MainActor struct LiveRow<Item> {
    let view: NSView
    let show: (Item) -> Void
}

/// A list's rows, each kept for as long as its item is listed, so what is being typed or pressed in one stays.
@MainActor final class LiveRows<Item: Identifiable> {
    private let make: (Item) -> LiveRow<Item>
    private var made: [Item.ID: LiveRow<Item>] = [:]
    init(_ make: @escaping (Item) -> LiveRow<Item>) { self.make = make }

    func views(_ items: [Item]) -> [NSView] {
        let known = made
        made = [:]
        return items.map { item in
            let row = known[item.id] ?? make(item)
            made[item.id] = row
            row.show(item)
            return row.view
        }
    }
}

extension PressButton {
    /// One that takes something away.
    func destructive() -> Self { hasDestructiveAction = true; return self }
}
