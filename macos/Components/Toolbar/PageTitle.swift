import AppKit

/// The page name at the toolbar's leading edge, drawn flat with no glass capsule, in the size and
/// colour a unified toolbar sets its own title (measured from an `NSWindow` with
/// `titleVisibility = .visible`) and a lighter weight. The window's own title
/// is hidden, so every screen names itself in its toolbar. An optional icon (the session's IDE,
/// say) sits before the title. It starts where AppKit starts a visible title, `leadingInset` in from
/// where the toolbar puts a first item after the sidebar's divider (measured the same way).
final class PageTitle: NSView {
    /// The text of a visible title starts 21.5 points past the sidebar's divider; a first item, 5.5.
    static let leadingInset: CGFloat = 16
    /// The longest a title is drawn, before it is cut.
    static let maxWidth: CGFloat = 400
    /// Every screen's title, a session's too: 15 points in the label colour, unblended, as `NSWindow` draws its visible title
    /// in a unified toolbar (measured on macOS 27), but regular where that is semibold. Blended with the toolbar's material it
    /// came out grey.
    static let font = NSFont.systemFont(ofSize: 15, weight: .regular)

    struct Icon {
        var image: NSImage?
        /// Tinted as a symbol is; a picture keeps its colours.
        var symbol = false
        var help: String?
        var enabled = true
        var press: (() -> Void)?
    }
    var title = "" { didSet { if title != oldValue { label.stringValue = title } } }
    /// The project a session is in, quiet before its name.
    var project: String? { didSet { if project != oldValue { before.show(project) } } }
    var icon: Icon? { didSet { showIcon() } }
    /// What it takes shown whole.
    var wholeWidth: CGFloat { Self.leadingInset + min(ceil(label.intrinsicContentSize.width), Self.maxWidth) + (icon == nil ? 0 : 26) + before.wholeWidth }

    private let label = TitleLabel(labelWithString: "")
    private let picture = IconButton()
    private let before = TitleProject()

    init() {
        super.init(frame: .zero)
        label.font = Self.font
        label.lineBreakMode = .byTruncatingTail
        label.allowsExpansionToolTips = true
        // Under what the toolbar measures an item's least width at, or that is the whole title.
        label.setContentCompressionResistancePriority(.init(2), for: .horizontal)
        picture.isHidden = true
        let row = NSStackView(views: [picture, before, label])
        row.spacing = 8
        row.setCustomSpacing(TitleProject.gap, after: before)
        row.detachesHiddenViews = true
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.leadingInset), row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: topAnchor), row.bottomAnchor.constraint(equalTo: bottomAnchor),
            label.widthAnchor.constraint(lessThanOrEqualToConstant: Self.maxWidth),
            picture.widthAnchor.constraint(equalToConstant: 18), picture.heightAnchor.constraint(equalToConstant: 18)])
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func showIcon() {
        picture.isHidden = icon == nil
        guard let icon else { return }
        if picture.image !== icon.image { picture.image = icon.image }
        picture.contentTintColor = icon.symbol ? .secondaryLabelColor : nil
        picture.press = icon.press
        picture.isEnabled = icon.enabled
        picture.toolTip = icon.help
        picture.setAccessibilityElement(icon.press != nil)
        picture.describe(icon.help ?? "")
    }

    private final class IconButton: NSButton {
        var press: (() -> Void)?
        init() {
            super.init(frame: .zero)
            isBordered = false
            imagePosition = .imageOnly
            imageScaling = .scaleProportionallyUpOrDown
            refusesFirstResponder = true
            target = self
            action = #selector(pressed)
        }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        @objc private func pressed() { press?() }
        /// One that opens nothing is a picture.
        override func hitTest(_ point: NSPoint) -> NSView? { press == nil ? nil : super.hitTest(point) }
    }
}

/// The project a session is in, quiet before its name with a slash between. Short of room, it gives way first.
final class TitleProject: NSStackView {
    static let gap: CGFloat = 6, maxWidth: CGFloat = 160
    private let name = NSTextField(labelWithString: ""), slash = NSTextField(labelWithString: "/")
    /// What a press on it does, where the title is a button.
    var press: (() -> Void)?
    /// What it takes shown whole, with the gap after it.
    var wholeWidth: CGFloat { isHidden ? 0 : min(ceil(name.intrinsicContentSize.width), Self.maxWidth) + ceil(slash.intrinsicContentSize.width) + Self.gap * 2 }

    init() {
        super.init(frame: .zero)
        spacing = Self.gap
        for label in [name, slash] { label.font = PageTitle.font; addArrangedSubview(label) }
        name.textColor = Theme.palette.textSecondary.nsColor
        slash.textColor = Theme.palette.textTertiary.nsColor
        slash.setAccessibilityElement(false)
        name.lineBreakMode = .byTruncatingTail
        name.allowsExpansionToolTips = true
        // No wider than its words, or the title would stand apart from it.
        setHuggingPriority(.init(900), for: .horizontal)
        // Before the title it precedes, and as that is, under what the toolbar measures an item's least width at.
        name.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        name.widthAnchor.constraint(lessThanOrEqualToConstant: Self.maxWidth).isActive = true
        isHidden = true
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ project: String?) {
        name.stringValue = project ?? ""
        isHidden = project == nil
    }
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : press == nil ? super.hitTest(point) : self }
    override func mouseDown(with event: NSEvent) { if let press { press() } else { super.mouseDown(with: event) } }
}

/// A title's words, which the toolbar's material does not blend, as the system's own title is not.
final class TitleLabel: NSTextField {
    override var allowsVibrancy: Bool { false }
}
