import AppKit

/// A pop-up menu of choices, each named by its value.
final class ChoiceButton<Value: Hashable>: NSPopUpButton {
    var chosen: (Value) -> Void
    private var values: [Value] = []

    /// `quiet` draws the choice as a form's row does: bare words, and arrows on a small disc.
    init(label: String, identifier: String? = nil, quiet: Bool = false, chosen: @escaping (Value) -> Void = { _ in }) {
        self.chosen = chosen
        super.init(frame: .zero, pullsDown: false)
        if quiet { isBordered = false; (cell as? NSPopUpButtonCell)?.arrowPosition = .noArrow; addArrows() }
        describe(label, identifier: identifier)
        target = self
        action = #selector(picked)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// The choices, with `selection` picked. The menu is made again only when they changed: an open one is left alone.
    func show(_ choices: [(value: Value, title: String)], selection: Value?, image: (Value) -> NSImage? = { _ in nil }) {
        if choices.map(\.value) != values || choices.map(\.title) != itemArray.map(\.title) {
            values = choices.map(\.value)
            removeAllItems()
            for choice in choices {
                // By item, not `addItem(withTitle:)`, which takes away another of the same title.
                let item = NSMenuItem(title: choice.title, action: nil, keyEquivalent: "")
                item.image = image(choice.value)
                menu?.addItem(item)
            }
        }
        selectItem(at: selection.flatMap(values.firstIndex) ?? -1)
        if disc != nil { invalidateIntrinsicContentSize() }
    }
    private var disc: PaintedView?
    private func addArrows() {
        let disc = PaintedView(.secondarySystemFill), arrows = NSImageView()
        disc.radius = 10
        arrows.image = NSImage(systemSymbolName: "chevron.up.chevron.down", accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 9, weight: .semibold))
        arrows.contentTintColor = .labelColor
        arrows.setAccessibilityElement(false)
        for (view, holder) in [(disc as NSView, self as NSView), (arrows, disc)] { view.translatesAutoresizingMaskIntoConstraints = false; holder.addSubview(view) }
        NSLayoutConstraint.activate([disc.widthAnchor.constraint(equalToConstant: 20), disc.heightAnchor.constraint(equalToConstant: 20),
                                     disc.centerYAnchor.constraint(equalTo: centerYAnchor), disc.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
                                     arrows.centerXAnchor.constraint(equalTo: disc.centerXAnchor), arrows.centerYAnchor.constraint(equalTo: disc.centerYAnchor)])
        self.disc = disc
    }
    override var intrinsicContentSize: NSSize {
        guard disc != nil else { return super.intrinsicContentSize }
        let words = (selectedItem?.title ?? "") as NSString
        return NSSize(width: ceil(words.size(withAttributes: [.font: font ?? .systemFont(ofSize: NSFont.systemFontSize)]).width) + 44, height: 24)
    }
    /// The arrows are the button's to press.
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    override var isEnabled: Bool { didSet { disc?.alphaValue = isEnabled ? 1 : 0.4 } }
    @objc private func picked() { if values.indices.contains(indexOfSelectedItem) { chosen(values[indexOfSelectedItem]) } }
}

/// The system's switch.
final class SwitchButton: NSSwitch {
    var turned: (Bool) -> Void
    var isOn: Bool { get { state == .on } set { state = newValue ? .on : .off } }

    init(label: String, identifier: String? = nil, turned: @escaping (Bool) -> Void) {
        self.turned = turned
        super.init(frame: .zero)
        controlSize = .mini
        setAccessibilityLabel(label)
        if let identifier { setAccessibilityIdentifier(identifier) }
        target = self
        action = #selector(pressed)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    @objc private func pressed() { turned(isOn) }
}

/// A line to type in. `typed` hears each change, `submitted` Return, `left` the keyboard going elsewhere.
final class LineField: NSTextField, NSTextFieldDelegate {
    var typed: (String) -> Void
    var submitted: (() -> Void)?
    var left: () -> Void = {}
    var entered: () -> Void = {}
    var escaped: (() -> Void)?
    /// Any other key that is a command: true when it was taken.
    var keys: (Selector) -> Bool = { _ in false }
    /// Set only from outside: rewriting what is being typed would move the caret.
    var text: String { get { stringValue } set { if stringValue != newValue { stringValue = newValue } } }

    init(_ placeholder: String = "", label: String? = nil, identifier: String? = nil, typed: @escaping (String) -> Void = { _ in }) {
        self.typed = typed
        super.init(frame: .zero)
        placeholderString = placeholder
        bezelStyle = .roundedBezel
        isBezeled = true
        usesSingleLineMode = true
        cell?.isScrollable = true
        cell?.wraps = false
        delegate = self
        setAccessibilityLabel(label ?? placeholder)
        if let identifier { setAccessibilityIdentifier(identifier) }
        setContentHuggingPriority(.defaultLow, for: .horizontal)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// As a form's row shows a value: bare, at the row's end.
    func bare() -> Self {
        isBezeled = false
        isBordered = false
        drawsBackground = false
        alignment = .right
        return self
    }
    /// No bezel of its own: it stands in a shape drawn round it.
    func plain() -> Self {
        isBezeled = false
        isBordered = false
        drawsBackground = false
        focusRingType = .none
        return self
    }
    func controlTextDidChange(_ notification: Notification) { typed(stringValue) }
    func controlTextDidEndEditing(_ notification: Notification) { left() }
    override func becomeFirstResponder() -> Bool {
        let taken = super.becomeFirstResponder()
        if taken { entered() }
        return taken
    }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
        if command == #selector(NSResponder.cancelOperation), let escaped { escaped(); return true }
        guard command == #selector(NSResponder.insertNewline), let submitted else { return keys(command) }
        submitted()
        return true
    }
}

/// The semantic tint pairs of badges and pills.
extension ThemeTone {
    @MainActor var ink: (text: NSColor, fill: NSColor) {
        let palette = Theme.palette
        return switch self {
        case .neutral: (palette.textSecondary.nsColor, palette.surfaceHover.nsColor)
        case .success: (palette.success.nsColor, palette.successBackground.nsColor)
        case .warning: (palette.warn.nsColor, palette.warnBackground.nsColor)
        case .danger: (palette.danger.nsColor, palette.dangerBackground.nsColor)
        case .accent: (palette.accent.nsColor, palette.accentBackground.nsColor)
        case .merged: (palette.merged.nsColor, palette.mergedBackground.nsColor)
        }
    }
}

/// A bordered status pill; a tinted tone drops the border.
final class StatusTag: PaintedView {
    private let label = NSTextField(labelWithString: "")

    init(_ text: String = "", tone: ThemeTone = .neutral, identifier: String? = nil) {
        super.init(nil)
        label.font = .systemFont(ofSize: 11.5)
        label.translatesAutoresizingMaskIntoConstraints = false
        if let identifier { label.setAccessibilityIdentifier(identifier) }
        addSubview(label)
        NSLayoutConstraint.activate([label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 7), label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -7),
                                     label.topAnchor.constraint(equalTo: topAnchor, constant: 2), label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2)])
        setContentHuggingPriority(.required, for: .horizontal)
        show(text, tone: tone)
    }
    func show(_ text: String, tone: ThemeTone) {
        label.stringValue = text
        label.textColor = tone.ink.text
        color = tone.ink.fill
        border = tone == .neutral ? Theme.palette.border.nsColor : nil
    }
    override func layout() { super.layout(); radius = bounds.height / 2 }
}

/// Rows in rounded cards under their headings, scrolled as one page: what the system's grouped forms look like. Each section and row
/// may be hidden, and closes up.
final class GroupedForm: NSView {
    private final class Page: NSStackView { override var isFlipped: Bool { true } }
    private let page = Page()
    private let scroll = NSScrollView()
    static let inset: CGFloat = 20
    /// The widest a card gets: nil follows the window; a number holds the cards to it, centred, as a project's page is held.
    private let widest: CGFloat?

    init(_ sections: [FormSection] = [], widest: CGFloat? = nil) {
        self.widest = widest
        super.init(frame: .zero)
        page.orientation = .vertical
        page.alignment = widest == nil ? .leading : .centerX
        page.spacing = 10
        page.detachesHiddenViews = true
        page.edgeInsets = NSEdgeInsets(top: Self.inset, left: Self.inset, bottom: Self.inset, right: Self.inset)
        page.translatesAutoresizingMaskIntoConstraints = false
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = page
        scroll.fill(self)
        NSLayoutConstraint.activate([page.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
                                     page.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
                                     page.topAnchor.constraint(equalTo: scroll.contentView.topAnchor)])
        sections.forEach { add($0) }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @discardableResult func add(_ section: FormSection) -> FormSection {
        // A heading stands clear of the card before it.
        if section.headed, let last = page.arrangedSubviews.last { page.setCustomSpacing(30, after: last) }
        page.addArrangedSubview(section)
        let full = section.widthAnchor.constraint(equalTo: page.widthAnchor, constant: -2 * Self.inset)
        if let widest {
            // Under the window's own hold on its size, or the cards would hold the window narrow.
            full.priority = .dragThatCannotResizeWindow
            section.widthAnchor.constraint(lessThanOrEqualToConstant: widest).isActive = true
        }
        full.isActive = true
        return section
    }
    func removeAll() { page.arrangedSubviews.forEach { $0.removeFromSuperview() } }
}

/// A row that reaches its card's edges, as a table does.
@MainActor protocol EdgeToEdgeRow {}

/// A heading, a card of rows with a hairline between each, and a note under it.
class FormSection: NSStackView {
    private let card = PaintedView(FormSection.fill)
    private let rows = NSStackView()
    private var holders: [FormRowHolder] = []
    private var observing: [Observing] = []
    private var heard: [(token: any NSObjectProtocol, apply: () -> Void)] = []
    let headed: Bool
    /// The system's own forms' tint and lines, which no named colour matches.
    static let fill = NSColor(name: nil) { $0.isDark ? NSColor(white: 1, alpha: 0.03) : NSColor(white: 0, alpha: 0.03) }
    static let hairline = NSColor(name: nil) { $0.isDark ? NSColor(white: 1, alpha: 0.08) : NSColor(white: 0, alpha: 0.06) }
    var parts: [NSView] { holders.map(\.row) }

    /// `trailing` sits at the heading's end: a Refresh button, a spinner.
    init(_ heading: String? = nil, trailing: [NSView] = [], footer: NSView? = nil, rows parts: [NSView] = []) {
        headed = heading != nil || !trailing.isEmpty
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 8
        detachesHiddenViews = true
        if headed {
            let title = NSTextField.line(heading ?? "", font: .boldSystemFont(ofSize: NSFont.systemFontSize))
            title.setAccessibilityRole(.staticText)
            stretch(NSStackView.bar([title], trailing), inset: 10)
        }
        card.radius = 12
        card.layer?.masksToBounds = true
        rows.orientation = .vertical
        rows.alignment = .leading
        rows.spacing = 0
        rows.detachesHiddenViews = true
        rows.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(rows)
        NSLayoutConstraint.activate([rows.leadingAnchor.constraint(equalTo: card.leadingAnchor), rows.trailingAnchor.constraint(equalTo: card.trailingAnchor),
                                     rows.topAnchor.constraint(equalTo: card.topAnchor), rows.bottomAnchor.constraint(equalTo: card.bottomAnchor)])
        stretch(card, inset: 0)
        if let footer { stretch(footer, inset: 10) }
        set(parts)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    isolated deinit {
        observing.forEach { $0.end() }
        heard.forEach { NotificationCenter.default.removeObserver($0.token) }
    }

    private func stretch(_ view: NSView, inset: CGFloat) {
        addArrangedSubview(view)
        view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([view.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset), view.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -inset)])
    }

    /// Keeps the section as its models say, for as long as it lives. `apply` holds the section weakly, if at all.
    func follow(_ apply: @escaping () -> Void) { observing.append(Observing(apply)) }
    /// Runs `apply` now and at each `name`.
    func hear(_ name: Notification.Name, _ apply: @escaping () -> Void) {
        apply()
        let place = heard.count
        heard.append((NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.heard[place].apply() } }, apply))
    }

    @discardableResult func add<Row: NSView>(_ row: Row) -> Row {
        set(parts + [row])
        return row
    }
    /// Shows these rows, in this order. Those already here stay as they are, the keyboard in them included.
    func set(_ next: [NSView]) {
        guard !next.elementsEqual(parts, by: ===) else { return }
        for holder in holders where !next.contains(where: { $0 === holder.row }) { holder.removeFromSuperview() }
        let kept = holders
        holders = next.enumerated().map { place, row in
            let holder = kept.first { $0.row === row } ?? FormRowHolder(row)
            guard !rows.arrangedSubviews.indices.contains(place) || rows.arrangedSubviews[place] !== holder else { return holder }
            rows.insertArrangedSubview(holder, at: place)
            if !kept.contains(where: { $0 === holder }) { holder.widthAnchor.constraint(equalTo: rows.widthAnchor).isActive = true }
            return holder
        }
        tidy()
    }
    /// Hides or shows a row and closes up its place.
    func hide(_ row: NSView, _ hidden: Bool) {
        guard let holder = holders.first(where: { $0.row === row }), holder.isHidden != hidden else { return }
        holder.isHidden = hidden
        tidy()
    }
    /// What a row of text says; with nothing to say it is not there.
    func say(_ label: NSTextField, _ text: String?) {
        if label.stringValue != text ?? "" { label.stringValue = text ?? "" }
        hide(label, text == nil)
    }
    /// No line over the first row on show, nor over one that reaches the edges.
    private func tidy() {
        let first = holders.first { !$0.isHidden }
        for holder in holders { holder.line.isHidden = holder === first || holder.row is any EdgeToEdgeRow }
    }
}

private final class FormRowHolder: NSView {
    let row: NSView
    let line = PaintedView(FormSection.hairline)
    init(_ row: NSView) {
        self.row = row
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        for view in [row, line] { view.translatesAutoresizingMaskIntoConstraints = false; addSubview(view) }
        let edges = row is any EdgeToEdgeRow, side: CGFloat = edges ? 0 : 10, above: CGFloat = edges ? 0 : 10
        // No taller than its row asks, or the least a row is.
        let close = heightAnchor.constraint(equalTo: row.heightAnchor, constant: 2 * above)
        close.priority = .init(400)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: side), row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -side),
            row.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: above), row.centerYAnchor.constraint(equalTo: centerYAnchor), close,
            line.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10), line.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            line.topAnchor.constraint(equalTo: topAnchor), line.heightAnchor.constraint(equalToConstant: Theme.Size.hairline),
            heightAnchor.constraint(greaterThanOrEqualToConstant: 36)])
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// A row of a form: its name, a line about it under that, and its controls at the end, level with the name.
final class FormRow: NSView {
    let title: NSTextField
    let caption: NSTextField
    /// Closes up when empty.
    var about: String? { didSet { caption.stringValue = about ?? ""; caption.isHidden = about?.isEmpty != false } }

    /// `wide` gives the controls the row's larger half, for a slider or a line to type in; `centred` puts them at the middle of its height.
    init(_ name: String, about: String? = nil, _ controls: [NSView] = [], wide: Bool = false, centred: Bool = false) {
        title = .line(name)
        caption = .note(about ?? "", font: .preferredFont(forTextStyle: .subheadline), color: .secondaryLabelColor)
        self.about = about
        super.init(frame: .zero)
        caption.isHidden = about?.isEmpty != false
        caption.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let words = NSStackView(views: [title, caption])
        words.orientation = .vertical
        words.alignment = .leading
        words.spacing = 2
        words.detachesHiddenViews = true
        words.setHuggingPriority(.init(1), for: .horizontal)
        let bar = NSStackView(views: controls)
        bar.orientation = .horizontal
        bar.spacing = 8
        bar.detachesHiddenViews = true
        bar.setHuggingPriority(wide ? .defaultLow : .defaultHigh, for: .horizontal)
        for part in [words, bar] { part.translatesAutoresizingMaskIntoConstraints = false; addSubview(part) }
        let snug = [words.topAnchor.constraint(equalTo: topAnchor), words.bottomAnchor.constraint(equalTo: bottomAnchor)]
        snug.forEach { $0.priority = .init(490) }
        NSLayoutConstraint.activate(snug + [
            words.leadingAnchor.constraint(equalTo: leadingAnchor), words.trailingAnchor.constraint(equalTo: bar.leadingAnchor, constant: controls.isEmpty ? 0 : -8),
            words.topAnchor.constraint(greaterThanOrEqualTo: topAnchor), words.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor),
            bar.trailingAnchor.constraint(equalTo: trailingAnchor), bar.topAnchor.constraint(greaterThanOrEqualTo: topAnchor), bar.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor),
            bar.centerYAnchor.constraint(equalTo: centred ? words.centerYAnchor : title.centerYAnchor)])
        if wide { bar.widthAnchor.constraint(equalTo: widthAnchor, multiplier: 0.55).isActive = true }
        if controls.isEmpty { bar.widthAnchor.constraint(equalToConstant: 0).isActive = true }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}
