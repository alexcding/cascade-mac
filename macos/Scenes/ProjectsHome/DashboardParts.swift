import AppKit

/// Words and the fill behind them.
typealias TagTint = (text: NSColor, fill: NSColor)

/// The Projects page's own colours: the priority ramp, the stage chips and the status pills, built
/// on its own types. The text steps and rules every page shares are the theme's (`ink2`…).
/// Bars and usage take the menu bar tray's colours, so the two read alike.
@MainActor enum ProjectsHomePalette {
    /// A stage's chip: its words on a soft fill of its colour, clearing 4.5:1 in both appearances,
    /// in the ticket status pills' fills.
    static func stageChip(_ stage: DashboardSessionStage) -> TagTint {
        switch stage {
        case .needsYou: (ThemeColor(light: 0x6A4200, dark: 0xF5C45C).nsColor, ThemeColor(light: 0xFCF0D6, dark: 0x382C14).nsColor)
        case .working: (ThemeColor(light: 0x135E3C, dark: 0x6FD49C).nsColor, ThemeColor(light: 0xDEF3E8, dark: 0x15302A).nsColor)
        case .inReview: (ThemeColor(light: 0x1C4F8F, dark: 0x9EC5F4).nsColor, ThemeColor(light: 0xE6F0FC, dark: 0x1B2B42).nsColor)
        case .idle: (Theme.palette.ink2.nsColor, ThemeColor(light: 0xEEEDE8, dark: 0x2A2A28).nsColor)
        }
    }

    /// A failure's tag: red words on a soft red fill, as a failing check's.
    static let criticalChip: TagTint = (ThemeColor(light: 0x9E2626, dark: 0xF08A8A).nsColor, ThemeColor(light: 0xFBE5E5, dark: 0x3A1A1A).nsColor)

    /// Priority runs warm to cool: red, orange, amber, then a calm blue for Low, so urgency reads
    /// at a glance; the level's arrow glyph carries it without the colour.
    static func priority(_ level: TicketPriority) -> NSColor {
        switch level {
        case .urgent: ThemeColor(light: 0xE5484D, dark: 0xEC5D5E).nsColor
        case .high: ThemeColor(light: 0xF5803A, dark: 0xF28A48).nsColor
        case .medium: ThemeColor(light: 0xC98A0A, dark: 0xE0AE35).nsColor
        case .low: ThemeColor(light: 0x7FB0EE, dark: 0x5A92DE).nsColor
        }
    }

    /// A status pill's text and fill; the text clears 4.5:1 on its own fill in both appearances.
    static func pill(_ stage: TicketStage) -> TagTint {
        switch stage {
        case .toDo: (ThemeColor(light: 0x1C4F8F, dark: 0x9EC5F4).nsColor, ThemeColor(light: 0xE6F0FC, dark: 0x1B2B42).nsColor)
        case .inProgress: (ThemeColor(light: 0x6A4200, dark: 0xF5C45C).nsColor, ThemeColor(light: 0xFCF0D6, dark: 0x382C14).nsColor)
        case .pendingRelease: (ThemeColor(light: 0x135E3C, dark: 0x6FD49C).nsColor, ThemeColor(light: 0xDEF3E8, dark: 0x15302A).nsColor)
        case .blocked: (ThemeColor(light: 0xA12626, dark: 0xF08A8A).nsColor, ThemeColor(light: 0xFBE5E5, dark: 0x3A1C1C).nsColor)
        }
    }
}

// MARK: - Words

extension NSImage {
    static func glyph(_ symbol: String, size: CGFloat, weight: NSFont.Weight = .regular, label: String? = nil) -> NSImage? {
        NSImage(systemSymbolName: symbol, accessibilityDescription: label)?.withSymbolConfiguration(.init(pointSize: size, weight: weight))
    }
    /// An agent's own mark, to be tinted its colour. A shell has none.
    @MainActor static func agentMark(_ cli: String, size: CGFloat) -> NSImage? {
        guard let asset = PageSessionMark(cli: cli).asset,
              let image = Bundle(for: SidebarCellView.self).image(forResource: asset)?.copy() as? NSImage, image.size.height > 0 else { return nil }
        let scale = size / max(image.size.width, image.size.height)
        image.size = NSSize(width: image.size.width * scale, height: image.size.height * scale)
        image.isTemplate = true
        return image
    }
    /// A project's icon as the sidebar draws it: its chosen SF Symbol, or the sidebar's folder for
    /// `ProjectDraft.defaultIcon`. A template.
    @MainActor static func project(_ symbol: String, size: CGFloat) -> NSImage? {
        symbol == ProjectDraft.defaultIcon ? SidebarIcons.mark(symbol, size: size) : .glyph(symbol, size: size - 1)
    }
}

/// A symbol and the words after it.
final class IconWords: NSStackView {
    let icon = NSImageView()
    let words = NSTextField.line()

    init(gap: CGFloat = 5, font: NSFont = .systemFont(ofSize: 12), color: NSColor = .labelColor) {
        super.init(frame: .zero)
        orientation = .horizontal
        spacing = gap
        detachesHiddenViews = true
        clips()
        words.font = font
        words.textColor = color
        addArrangedSubview(icon)
        addArrangedSubview(words)
        icon.setContentHuggingPriority(.required, for: .horizontal)
        icon.setContentCompressionResistancePriority(.required, for: .horizontal)
        icon.setAccessibilityElement(false)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ image: NSImage?, _ text: String, tint: NSColor) {
        icon.image = image
        icon.contentTintColor = tint
        icon.isHidden = image == nil
        words.stringValue = text
    }
    /// The agent's mark, in its own colour, and its short name.
    func show(agent cli: String?) {
        show(cli.flatMap { .agentMark($0, size: 12) }, cli.flatMap { AgentDrivers.of($0)?.shortName } ?? String(localized: "Agent"),
             tint: AgentDrivers.driver(for: cli ?? "").sidebarTint)
        words.textColor = Theme.palette.ink2.nsColor
    }
    /// A symbol and words in one colour: how something went.
    func tell(_ symbol: String?, _ text: String, _ color: NSColor) {
        show(symbol.flatMap { .glyph($0, size: words.font?.pointSize ?? 12) }, text, tint: color)
        words.textColor = color
    }
}

/// A short word on a soft fill of its colour: a stage on the board and in the tables, and what a
/// total or a warning needs.
final class TintTag: PaintedView {
    private let label = NSTextField.line()

    init(size: CGFloat = 11.5, weight: NSFont.Weight = .medium, radius: CGFloat = 6) {
        super.init(nil)
        self.radius = radius
        layer?.cornerCurve = .continuous
        label.font = .systemFont(ofSize: size, weight: weight)
        addSubview(label)
    }
    func show(_ text: String, _ tint: TagTint) {
        label.stringValue = text
        label.textColor = tint.text
        color = tint.fill
        invalidateIntrinsicContentSize()
        needsLayout = true
    }
    /// The label keeps 2 points of its own at each side.
    override var intrinsicContentSize: NSSize { NSSize(width: ceil(label.fittingSize.width) + 10, height: 20) }
    override func layout() {
        super.layout()
        let height = ceil(label.fittingSize.height)
        label.frame = NSRect(x: 5, y: (bounds.height - height) / 2, width: max(0, bounds.width - 10), height: height)
    }
}

// MARK: - Controls

/// One choice in a tab's row of controls: its name and how many it leaves, a soft grey capsule and
/// full ink when chosen, quiet grey otherwise.
/// Whose and which filter share this one face, so the row reads as one set of controls.
final class ChipButton: HoverTile {
    private let select: () -> Void
    private let label = NSTextField.line()
    private(set) var active = false
    private let identifier_: String

    init(_ title: String, identifier: String, select: @escaping () -> Void) {
        self.select = select
        identifier_ = identifier
        super.init(radius: 14)
        label.setAccessibilityElement(false)
        addSubview(label)
        show(title, count: nil, active: false)
    }
    func show(_ title: String, count: Int?, active: Bool) {
        self.active = active
        let font = NSFont.systemFont(ofSize: 13), words = NSMutableAttributedString(string: title, attributes: [
            .font: font, .foregroundColor: active ? NSColor.labelColor : Theme.palette.ink3.nsColor])
        if let count {
            words.append(NSAttributedString(string: "\u{2004}\(count.formatted())", attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular), .foregroundColor: Theme.palette.ink3.nsColor]))
        }
        label.attributedStringValue = words
        rest = active ? Theme.palette.surfaceHover.nsColor : nil
        over = active ? Theme.palette.surfaceHover.nsColor : Theme.palette.surfaceHover.nsColor.faded(0.5)
        describe([title, count?.formatted()].compactMap { $0 }.joined(separator: ", "), identifier: identifier_)
        cell?.setAccessibilitySelected(active)
        setAccessibilitySelected(active)
        invalidateIntrinsicContentSize()
        needsLayout = true
    }
    override var intrinsicContentSize: NSSize { NSSize(width: ceil(label.fittingSize.width) + 20, height: 28) }
    override func layout() {
        super.layout()
        let height = ceil(label.fittingSize.height)
        label.frame = NSRect(x: 10, y: (bounds.height - height) / 2, width: max(0, bounds.width - 20), height: height)
    }
    override func press() { select() }
}

/// The outlined square icon button of a section or a card. A refresh turns while it is busy.
final class OutlineButton: HoverTile {
    private let act: () -> Void
    private let glyph = NSImageView()
    private let spinner = NSProgressIndicator.small()
    var busy = false { didSet { if busy != oldValue { show() } } }
    override var isEnabled: Bool { didSet { show() } }

    init(_ symbol: String, label: String, identifier: String? = nil, act: @escaping () -> Void) {
        self.act = act
        super.init(radius: 7, border: Theme.palette.buttonBorder.nsColor)
        over = .wash(0.04)
        glyph.image = .glyph(symbol, size: 11, weight: .semibold)
        glyph.contentTintColor = Theme.palette.ink2.nsColor
        spinner.controlSize = .mini
        [glyph, spinner].forEach { $0.setAccessibilityElement(false); addSubview($0) }
        toolTip = label
        describe(label, identifier: identifier)
        show()
    }
    static func refresh(_ name: String, id: String, act: @escaping () -> Void) -> OutlineButton {
        OutlineButton("arrow.clockwise", label: String(localized: "Refresh \(name)"), identifier: "dashboard-refresh-\(id)", act: act)
    }
    private func show() {
        spinner.turn(busy)
        glyph.isHidden = busy
        glyph.alphaValue = isEnabled ? 1 : 0.4
    }
    override var intrinsicContentSize: NSSize { NSSize(width: 26, height: 26) }
    override func layout() {
        super.layout()
        glyph.frame = bounds
        spinner.frame = NSRect(x: bounds.midX - 6, y: bounds.midY - 6, width: 12, height: 12)
    }
    override func press() { if !busy { act() } }
}

/// A section's title line: the name, a quiet count or summary, and its refresh button far right,
/// level with the rows' trailing edge; the page's own trailing inset keeps both clear of the scroller.
final class SectionHeader: NSView {
    private let title: NSTextField
    private let detail = NSTextField.line(font: .systemFont(ofSize: 12.5), color: Theme.palette.ink3.nsColor)
    private let trailing: NSView?
    override var isFlipped: Bool { true }

    init(_ name: String, detail words: String = "", trailing: NSView? = nil) {
        title = .line(name)
        self.trailing = trailing
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        title.attributedStringValue = NSAttributedString(string: name, attributes: [
            .font: NSFont.systemFont(ofSize: 17, weight: .semibold), .foregroundColor: NSColor.labelColor, .kern: -0.3])
        title.cell?.setAccessibilityRole(.init(rawValue: "AXHeading"))
        detail.stringValue = words
        [title, detail, trailing].compactMap { $0 }.forEach(addSubview)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func show(detail words: String) { detail.stringValue = words }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 26) }
    override func layout() {
        super.layout()
        let name = title.fittingSize, words = detail.fittingSize, end = trailing?.fittingSize ?? .zero
        title.frame = NSRect(x: -2, y: (bounds.height - name.height) / 2, width: ceil(name.width), height: name.height)
        let x = title.frame.maxX + 8
        detail.frame = NSRect(x: x, y: title.frame.minY + title.firstBaselineOffsetFromTop - detail.firstBaselineOffsetFromTop,
                              width: max(0, min(ceil(words.width), bounds.width - end.width - 12 - x)), height: words.height)
        trailing?.frame = NSRect(x: bounds.width - end.width, y: (bounds.height - end.height) / 2, width: end.width, height: end.height)
    }
}

/// What a menu under a page's control is picked from: the words chosen, and a chevron. Bare, or an outlined tag, filled while it narrows
/// what is shown.
final class MenuTag: HoverTile {
    enum Look { case bare, outlined }
    private let look: Look
    private let items: () -> [NSMenuItem]
    private let label = NSTextField.line()
    private let chevron = NSImageView()
    override var isEnabled: Bool { didSet { alphaValue = isEnabled ? 1 : 0.5 } }

    init(_ look: Look, identifier: String, items: @escaping () -> [NSMenuItem]) {
        self.look = look
        self.items = items
        super.init(radius: look == .bare ? 6 : 8)
        over = look == .bare ? .clear : .wash(0.04)
        [label, chevron].forEach { $0.setAccessibilityElement(false); addSubview($0) }
        describe("", identifier: identifier)
        setAccessibilityRole(.popUpButton)
    }
    func show(_ title: String, active: Bool) {
        let ink: NSColor = look == .outlined && active ? .windowBackgroundColor : active || look == .outlined ? .labelColor : Theme.palette.ink2.nsColor
        label.font = .systemFont(ofSize: look == .bare ? 13 : 12.5, weight: active || look == .outlined ? .semibold : .regular)
        label.textColor = ink
        label.stringValue = title
        chevron.image = .glyph("chevron.down", size: 9, weight: look == .bare ? .semibold : .bold)
        chevron.contentTintColor = look == .bare ? Theme.palette.ink3.nsColor : ink.faded(0.7)
        if look == .outlined {
            rest = active ? .labelColor : nil
            over = active ? .labelColor : .wash(0.04)
            outline = active ? .labelColor : Theme.palette.buttonBorder.nsColor
        }
        describe(title)
        invalidateIntrinsicContentSize()
        needsLayout = true
    }
    private var inset: CGFloat { look == .bare ? 0 : 10 }
    override var intrinsicContentSize: NSSize {
        NSSize(width: ceil(label.fittingSize.width) + (look == .bare ? 2 : 5) + 10 + 2 * inset, height: look == .bare ? 32 : 30)
    }
    override func layout() {
        super.layout()
        let height = ceil(label.fittingSize.height), mark = chevron.image?.size ?? .zero
        label.frame = NSRect(x: inset, y: (bounds.height - height) / 2, width: max(0, bounds.width - 2 * inset - 10), height: height)
        chevron.frame = NSRect(x: bounds.width - inset - mark.width, y: (bounds.height - mark.height) / 2, width: mark.width, height: mark.height)
    }
    override func press() { NSMenu(items: items()).drop(under: self) }
}

/// A line to type in, a symbol ahead of it, in an outline that darkens while it has the keyboard.
final class IconField: PaintedView {
    let field: LineField
    private let icon = NSImageView()
    private lazy var clear = GlyphButton("xmark.circle.fill", size: 12, weight: .regular, side: 18, label: String(localized: "Clear search")) { [weak self] in self?.empty() }
    private let clears: Bool
    private let lit: NSColor
    /// Whether it has the keyboard.
    var editing: (Bool) -> Void = { _ in }

    init(symbol: String, size: CGFloat, weight: NSFont.Weight = .regular, placeholder: String, font: CGFloat, identifier: String? = nil,
         height: CGFloat, lit: NSColor, idle: NSColor, clears: Bool = false) {
        field = LineField(placeholder, identifier: identifier).plain()
        self.clears = clears
        self.lit = lit
        super.init(nil)
        radius = 8
        layer?.cornerCurve = .continuous
        border = idle
        icon.image = .glyph(symbol, size: size, weight: weight)
        icon.contentTintColor = Theme.palette.ink3.nsColor
        icon.setAccessibilityElement(false)
        field.font = .systemFont(ofSize: font)
        clear.contentTintColor = Theme.palette.ink3.nsColor
        clear.isHidden = true
        [icon, field, clear].forEach(addSubview)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: height).isActive = true
        field.entered = { [weak self] in self?.border = lit; self?.editing(true) }
        field.left = { [weak self] in self?.border = idle; self?.editing(false) }
        if clears { field.escaped = { [weak self] in self?.empty() } }
    }
    private func empty() { field.text = ""; clear.isHidden = true; field.typed("") }
    func show(_ text: String) { field.text = text; clear.isHidden = !clears || text.isEmpty }
    override func layout() {
        super.layout()
        let mark = icon.image?.size ?? .zero, tall = ceil(field.fittingSize.height), end: CGFloat = clears ? 34 : 10
        icon.frame = NSRect(x: 12, y: (bounds.height - mark.height) / 2, width: mark.width, height: mark.height)
        let x = icon.frame.maxX + 4
        field.frame = NSRect(x: x, y: (bounds.height - tall) / 2, width: max(0, bounds.width - x - end), height: tall)
        clear.frame = NSRect(x: bounds.width - 28, y: (bounds.height - 18) / 2, width: 18, height: 18)
    }
}

/// Something the page could not do, in Needs you's amber, as the tags draw it, rather than the system's orange.
final class WarningBar: PaintedView {
    init(_ text: String, retry: (() -> Void)? = nil) {
        let tint = ProjectsHomePalette.stageChip(.needsYou)
        super.init(tint.fill)
        radius = 10
        layer?.cornerCurve = .continuous
        let icon = NSImageView(), words = NSTextField.note(text, font: .systemFont(ofSize: 12.5), color: tint.text, selectable: true)
        icon.image = .glyph("exclamationmark.triangle.fill", size: 12.5)
        icon.contentTintColor = tint.text
        icon.setAccessibilityElement(false)
        icon.setContentHuggingPriority(.required, for: .horizontal)
        words.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let row = NSStackView(views: [icon, words] + (retry.map { [PressButton(String(localized: "Retry"), press: $0)] } ?? []))
        row.give(words)
        row.spacing = 8
        row.pin(to: self, insets: NSEdgeInsets(top: 10, left: 14, bottom: 10, right: 14))
    }
}

/// The row menu for a PR or ticket: Go to Session when the page has one, else New Session, which
/// opens its project's Start with the page filled in — where a click goes too, named — and Open in
/// Browser, the one way to reach the page outside Cascade.
@MainActor func pageRowItems(hasSession: Bool, url: URL?, open: @escaping () -> Void) -> [NSMenuItem] {
    [MenuCommand(hasSession ? String(localized: "Go to Session") : String(localized: "New Session"), run: open)]
        + (url.map { url in [MenuCommand(String(localized: "Open in Browser")) { NSWorkspace.shared.open(url) }] } ?? [])
}

/// Words to press, with nothing round them.
final class TextPress: HoverTile {
    private let act: () -> Void
    private let label: NSTextField

    init(_ text: String, font: NSFont, color: NSColor, identifier: String? = nil, act: @escaping () -> Void) {
        self.act = act
        label = .line(text, font: font, color: color)
        super.init(radius: 4)
        over = .clear
        label.setAccessibilityElement(false)
        label.fill(self)
        describe(text, identifier: identifier)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }
    override var intrinsicContentSize: NSSize { label.fittingSize }
    override func press() { act() }
}

/// A session's agent as a small outlined capsule: a dot and its short name, in its colour.
final class AgentTag: PaintedView {
    private let label = NSTextField.line()
    private let dot = PaintedView()
    init(_ mark: PageSessionMark) {
        super.init(nil)
        let tint = mark.cli.isEmpty ? Theme.palette.textSecondary.nsColor : AgentDrivers.driver(for: mark.cli).sidebarTint
        label.stringValue = mark.shortName
        label.font = .systemFont(ofSize: 11, weight: .semibold)
        label.textColor = tint
        dot.color = tint
        dot.radius = 2.5
        border = tint.faded(0.35)
        toolTip = mark.label
        label.cell?.setAccessibilityLabel(mark.label)
        [dot, label].forEach(addSubview)
    }
    override var intrinsicContentSize: NSSize { NSSize(width: 6 + 5 + 2 + ceil(label.fittingSize.width) + 4, height: 17) }
    override func layout() {
        super.layout()
        radius = bounds.height / 2
        let height = ceil(label.fittingSize.height)
        dot.frame = NSRect(x: 6, y: (bounds.height - 5) / 2, width: 5, height: 5)
        label.frame = NSRect(x: 13, y: (bounds.height - height) / 2, width: max(0, bounds.width - 17), height: height)
    }
}
