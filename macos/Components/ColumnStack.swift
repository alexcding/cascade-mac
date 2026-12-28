import AppKit

/// Parts one under another, each as wide as the column, which is as wide as the place it is given.
class ColumnStack: NSStackView {
    override var isFlipped: Bool { true }

    init(spacing: CGFloat = 0, insets: NSEdgeInsets = NSEdgeInsets()) {
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        self.spacing = spacing
        detachesHiddenViews = true
        edgeInsets = insets
        translatesAutoresizingMaskIntoConstraints = false
        setHuggingPriority(.defaultHigh, for: .vertical)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// `wide` is off for a part as wide as what it holds.
    @discardableResult func add<Part: NSView>(_ part: Part, after: CGFloat? = nil, wide: Bool = true) -> Part {
        part.translatesAutoresizingMaskIntoConstraints = false
        addArrangedSubview(part)
        let inset = edgeInsets.left + edgeInsets.right
        if wide {
            // The column's width is its place's to say, not its words'.
            part.setContentHuggingPriority(.init(1), for: .horizontal)
            (part as? NSStackView)?.setHuggingPriority(.init(1), for: .horizontal)
            part.widthAnchor.constraint(equalTo: widthAnchor, constant: -inset).belowRequired.isActive = true
        } else {
            part.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -inset).belowRequired.isActive = true
        }
        if let after { setCustomSpacing(after, after: part) }
        wrap(part)
        return part
    }
    func removeAll() { arrangedSubviews.forEach { $0.removeFromSuperview() } }

    /// Wrapped text is as tall as it is at the column's width.
    private func wrap(_ part: NSView) {
        guard let label = part as? NSTextField, !label.isEditable, label.lineBreakMode == .byWordWrapping || label.maximumNumberOfLines > 1 else { return }
        let width = frame.width - edgeInsets.left - edgeInsets.right
        if width > 0, label.preferredMaxLayoutWidth != width { label.preferredMaxLayoutWidth = width }
    }
    override func setFrameSize(_ size: NSSize) {
        let changed = size.width != frame.width
        super.setFrameSize(size)
        if changed { arrangedSubviews.forEach(wrap) }
    }
}

/// A page scrolled as one column: `content` holds its parts. The insets are the column's, so the scroller runs down the page's edge.
class ColumnPage: NSView {
    let content: ColumnStack
    private let scroll = NSScrollView()
    override var isFlipped: Bool { true }

    /// `widest` caps the column, which then stands at the page's leading edge.
    init(spacing: CGFloat = 0, insets: NSEdgeInsets, widest: CGFloat? = nil) {
        content = ColumnStack(spacing: spacing, insets: insets)
        super.init(frame: .zero)
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.automaticallyAdjustsContentInsets = false
        scroll.documentView = content
        scroll.fill(self)
        let clip = scroll.contentView
        let width = content.widthAnchor.constraint(equalTo: clip.widthAnchor)
        // Under the window's own hold on its size, or a capped column would draw the window in to it.
        width.priority = .dragThatCannotResizeWindow
        NSLayoutConstraint.activate([content.leadingAnchor.constraint(equalTo: clip.leadingAnchor), content.topAnchor.constraint(equalTo: clip.topAnchor),
                                     content.widthAnchor.constraint(lessThanOrEqualTo: clip.widthAnchor), width])
        if let widest { content.widthAnchor.constraint(lessThanOrEqualToConstant: widest + insets.left + insets.right).isActive = true }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// A view as tall as its parts come to at its width: `place` puts them, and says how tall that is.
class WidthPlaced: PaintedView {
    private lazy var tall = heightAnchor.constraint(equalToConstant: 0)

    init() {
        super.init(nil)
        translatesAutoresizingMaskIntoConstraints = false
        tall.priority = .required - 1
        tall.isActive = true
    }
    func place(in width: CGFloat) -> CGFloat { 0 }
    override func layout() {
        super.layout()
        let height = place(in: bounds.width)
        if tall.constant != height { tall.constant = height }
    }
}

/// Lays its parts out left to right, on another line where one is full.
final class FlowBar: WidthPlaced {
    private let gap: CGFloat, lineGap: CGFloat
    private(set) var parts: [NSView] = []

    init(gap: CGFloat, lineGap: CGFloat) {
        self.gap = gap
        self.lineGap = lineGap
        super.init()
    }
    func show(_ next: [NSView]) {
        parts.forEach { $0.removeFromSuperview() }
        parts = next
        // By hand from here: `place` sets their frames.
        for part in parts { part.translatesAutoresizingMaskIntoConstraints = true; addSubview(part) }
        needsLayout = true
    }
    override func place(in width: CGFloat) -> CGFloat {
        var x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0
        for part in parts where !part.isHidden {
            let size = part.fittingSize
            if x > 0, x + size.width > width { y += line + lineGap; x = 0; line = 0 }
            part.frame = NSRect(x: x, y: y, width: min(ceil(size.width), max(width, 1)), height: ceil(size.height))
            x += ceil(size.width) + gap
            line = max(line, ceil(size.height))
        }
        return y + line
    }
}

/// A lightly filled box with a hairline edge, its rows ruled apart: a page's tables.
final class RuledBox: PaintedView {
    private let rows = ColumnStack()

    init(identifier: String? = nil) {
        super.init(.wash(0.015))
        radius = 10
        border = Theme.palette.hairline.nsColor
        layer?.masksToBounds = true
        layer?.cornerCurve = .continuous
        translatesAutoresizingMaskIntoConstraints = false
        rows.pin(to: self)
        if let identifier {
            setAccessibilityElement(true)
            setAccessibilityRole(.group)
            setAccessibilityIdentifier(identifier)
        }
    }
    @discardableResult func add<Row: NSView>(_ row: Row) -> Row {
        if !rows.arrangedSubviews.isEmpty { rows.add(NSView.rule()) }
        return rows.add(row)
    }
    func removeAll() { rows.removeAll() }
}

extension NSView {
    /// A hairline across, or down.
    static func rule(vertical: Bool = false) -> NSView {
        let line = PaintedView(Theme.palette.hairline.nsColor)
        line.translatesAutoresizingMaskIntoConstraints = false
        (vertical ? line.widthAnchor : line.heightAnchor).constraint(equalToConstant: Theme.Size.hairline).isActive = true
        line.setAccessibilityElement(false)
        return line
    }
    /// Stands in `view`, held to its edges.
    func pin(to view: NSView, insets: NSEdgeInsets = NSEdgeInsets()) {
        translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(self)
        NSLayoutConstraint.activate([
            leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: insets.left),
            view.trailingAnchor.constraint(equalTo: trailingAnchor, constant: insets.right).belowRequired,
            topAnchor.constraint(equalTo: view.topAnchor, constant: insets.top),
            view.bottomAnchor.constraint(equalTo: bottomAnchor, constant: insets.bottom).belowRequired])
    }
}

extension NSStackView {
    /// Placed by hand: it may be smaller than what it holds, as before its first layout.
    func clips() {
        setClippingResistancePriority(.defaultLow, for: .horizontal)
        setClippingResistancePriority(.defaultLow, for: .vertical)
    }
    /// A row whose `part` takes the room the others leave.
    func give(_ part: NSView) {
        distribution = .fill
        part.setContentHuggingPriority(.init(1), for: .horizontal)
        (part as? NSStackView)?.setHuggingPriority(.init(1), for: .horizontal)
    }
}

extension NSColor {
    /// The text's colour, so faint it only tints what it is over.
    static func wash(_ part: CGFloat) -> NSColor { NSColor.labelColor.faded(part) }
}

extension NSAttributedString {
    /// `text` with each of `parts` in it, first found first, given `marks`.
    static func marked(_ text: String, font: NSFont, color: NSColor, parts: [String], _ marks: [NSAttributedString.Key: Any]) -> NSAttributedString {
        let words = NSMutableAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
        var from = text.startIndex
        for part in parts where !part.isEmpty {
            guard let range = text.range(of: part, range: from ..< text.endIndex) else { continue }
            words.addAttributes(marks, range: NSRange(range, in: text))
            from = range.upperBound
        }
        return words
    }
}

extension NSAlert {
    /// Asks before something that cannot be undone. Return does not press it.
    @MainActor static func ask(_ title: String, _ message: String, confirm: String, over view: NSView, then act: @escaping () -> Void) {
        guard let window = view.window else { return }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        let button = alert.addButton(withTitle: confirm)
        button.hasDestructiveAction = true
        button.keyEquivalent = ""
        alert.addButton(withTitle: String(localized: "Cancel")).keyEquivalent = "\u{1b}"
        alert.beginSheetModal(for: window) { if $0 == .alertFirstButtonReturn { act() } }
    }
}
