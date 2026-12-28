import AppKit

/// A form's parts one under another, each as wide as the form, on a sheet or in a popover sized by what it holds.
final class FormStack: NSStackView {
    let inner: CGFloat

    init(width: CGFloat, inset: CGFloat, spacing: CGFloat) {
        inner = width - 2 * inset
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        self.spacing = spacing
        detachesHiddenViews = true
        edgeInsets = NSEdgeInsets(top: inset, left: inset, bottom: inset, right: inset)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: width).isActive = true
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @discardableResult func add<Part: NSView>(_ part: Part, after: CGFloat? = nil) -> Part {
        addArrangedSubview(part)
        part.widthAnchor.constraint(equalToConstant: inner).isActive = true
        if let label = part as? NSTextField, !label.isEditable { label.preferredMaxLayoutWidth = inner }
        if let after { setCustomSpacing(after, after: part) }
        return part
    }

    /// Parts side by side: those in `leading` at the start, the others at the end.
    @discardableResult func row(_ leading: [NSView], _ trailing: [NSView] = [], spacing: CGFloat = 8) -> NSStackView {
        add(NSStackView.bar(leading, trailing, spacing: spacing))
    }
}

extension NSStackView {
    static func bar(_ leading: [NSView], _ trailing: [NSView] = [], spacing: CGFloat = 8) -> NSStackView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.distribution = .gravityAreas
        row.spacing = spacing
        row.detachesHiddenViews = true
        leading.forEach { row.addView($0, in: .leading) }
        trailing.forEach { row.addView($0, in: .trailing) }
        return row
    }
}

extension NSTextField {
    /// Text to read, wrapped.
    static func note(_ text: String = "", font: NSFont = .systemFont(ofSize: NSFont.systemFontSize), color: NSColor = .labelColor, selectable: Bool = false) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = font
        label.textColor = color
        label.isSelectable = selectable
        return label
    }
    /// Text on one line, cut where there is no room.
    static func line(_ text: String = "", font: NSFont = .systemFont(ofSize: NSFont.systemFontSize), color: NSColor = .labelColor,
                     cut: NSLineBreakMode = .byTruncatingTail) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = font
        label.textColor = color
        label.lineBreakMode = cut
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return label
    }
}

extension NSProgressIndicator {
    static func small() -> NSProgressIndicator {
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        return spinner
    }
    func turn(_ on: Bool) { isHidden = !on; if on { startAnimation(nil) } else { stopAnimation(nil) } }
}

/// Words on a tinted face, a symbol ahead of them: how something went.
final class NoteBanner: PaintedView {
    private let label: NSTextField
    private let ink: NSColor
    var text: String? { didSet { label.stringValue = text ?? ""; isHidden = text == nil } }

    init(symbol: String, tint: NSColor, width: CGFloat) {
        ink = tint
        label = .note(font: .preferredFont(forTextStyle: .callout), selectable: true)
        super.init(tint.withAlphaComponent(0.1))
        radius = 8
        let icon = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil)!)
        icon.contentTintColor = tint
        icon.setAccessibilityElement(false)
        label.preferredMaxLayoutWidth = width - 44
        for view in [icon, label] { view.translatesAutoresizingMaskIntoConstraints = false; addSubview(view) }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10), icon.widthAnchor.constraint(equalToConstant: 16),
            icon.centerYAnchor.constraint(equalTo: label.firstBaselineAnchor, constant: -4),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8), label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 10), label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10)])
        isHidden = true
    }
}

/// The one sheet a view has up, held to what its model asks: shown for a new request, taken away with it. Closing a sheet is the
/// model's to say, so its own buttons answer the model and nothing else.
@MainActor final class SheetSlot {
    private var up: (id: AnyHashable, window: NSWindow)?
    /// Its page gone, nothing is left to answer the sheet's buttons.
    isolated deinit { if let window = up?.window { window.sheetParent?.endSheet(window) } }

    /// Call again as the view comes into a window: a request waits for one.
    func show(_ id: AnyHashable?, over view: NSView, make: () -> NSViewController?) {
        guard up?.id != id else { return }
        if let window = up?.window { up = nil; window.sheetParent?.endSheet(window) }
        guard let id, let parent = view.window, let controller = make() else { return }
        let window = NSWindow(contentViewController: controller)
        // No bigger or smaller than what it holds.
        window.styleMask = [.titled]
        up = (id, window)
        parent.beginSheet(window)
    }
}
