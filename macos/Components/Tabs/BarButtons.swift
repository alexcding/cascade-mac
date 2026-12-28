import AppKit

/// The capsule a bar's shapes are drawn in: the pane's own colour with a one-pixel outline, no glass. A grey fill read as disabled.
final class BarCapsule: PaintedView {
    init() {
        super.init(.windowBackgroundColor)
        border = Theme.palette.border.nsColor
        fine = true
    }
    override func setFrameSize(_ size: NSSize) { super.setFrameSize(size); radius = size.height / 2 }
}

/// One control of a bar: a 32-point disc that tints under the pointer, as Safari's do.
final class BarButton: NSButton {
    var press: () -> Void
    private let disc = PaintedView()
    private let glyph = NSImageView()
    private var symbol = ""
    /// A dot on it: something waits to be done with it.
    var marked = false { didSet { dot.isHidden = !marked } }
    private let dot = PaintedView(Theme.palette.warn.nsColor)
    static let side = Theme.Size.largeControl

    init(_ label: String, symbol: String, identifier: String? = nil, press: @escaping () -> Void = {}) {
        self.press = press
        super.init(frame: NSRect(x: 0, y: 0, width: Self.side, height: Self.side))
        title = ""
        isBordered = false
        imagePosition = .noImage
        refusesFirstResponder = true
        disc.radius = Self.side / 2
        glyph.setAccessibilityElement(false)
        disc.fill(self)
        glyph.fill(self)
        dot.radius = 3.5
        dot.frame = NSRect(x: Self.side - 13, y: 6, width: 7, height: 7)
        dot.isHidden = true
        addSubview(dot)
        if let identifier { describe(label, identifier: identifier) }
        target = self
        action = #selector(pressed)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
        show(label, symbol: symbol, enabled: true)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: Self.side, height: Self.side) }
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    @objc private func pressed() { press() }
    override func mouseEntered(with event: NSEvent) { light(true) }
    override func mouseExited(with event: NSEvent) { light(false) }
    private func light(_ on: Bool) { disc.color = on && isEnabled ? Theme.palette.border.nsColor.withAlphaComponent(0.6) : nil }

    /// `tint` is the glyph's colour where it says something: a page already bookmarked. A symbol the system lacks is the app's own artwork.
    func show(_ label: String, symbol: String, enabled: Bool, hint: String? = nil, tint: NSColor? = nil) {
        if symbol != self.symbol {
            self.symbol = symbol
            glyph.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 15, weight: .medium)) ?? artwork(symbol)
        }
        isEnabled = enabled
        glyph.contentTintColor = enabled ? tint ?? Theme.palette.textSecondary.nsColor : Theme.palette.textTertiary.nsColor.withAlphaComponent(0.6)
        if !enabled { light(false) }
        toolTip = hint ?? label
        describe(label)
    }
}

/// The app's own glyph, at the symbols' size.
@MainActor private func artwork(_ name: String) -> NSImage? {
    let image = NSImage(named: name)?.copy() as? NSImage
    image?.size = NSSize(width: 17, height: 17)
    image?.isTemplate = true
    return image
}

/// Words with a symbol ahead of them, as one of a bar's buttons.
final class BarWords: NSButton {
    private let press: () -> Void
    init(_ words: String, symbol: String, identifier: String, press: @escaping () -> Void) {
        self.press = press
        super.init(frame: .zero)
        title = words
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
        imagePosition = .imageLeading
        imageHugsTitle = true
        font = .systemFont(ofSize: 13, weight: .medium)
        isBordered = false
        refusesFirstResponder = true
        describe(words, identifier: identifier)
        target = self
        action = #selector(pressed)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var intrinsicContentSize: NSSize { NSSize(width: ceil(cell?.cellSize.width ?? 0) + 20, height: BarButton.side) }
    @objc private func pressed() { press() }
}

/// Buttons in a capsule of their own, a hairline between each, always there so the row never shifts.
final class BarCluster: NSView {
    private let capsule = BarCapsule()
    private let buttons: [NSButton]
    private let height: CGFloat, inset: CGFloat
    private var rules: [PaintedView] = []

    init(_ buttons: [NSButton], height: CGFloat = CompactTabMetrics.pillHeight, inset: CGFloat = 6) {
        self.buttons = buttons
        self.height = height
        self.inset = inset
        super.init(frame: .zero)
        capsule.fill(self)
        buttons.forEach(addSubview)
        rules = buttons.map { _ in PaintedView(.separatorColor) }
        rules.forEach(addSubview)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }
    private var shown: [NSButton] { buttons.filter { !$0.isHidden } }
    override var intrinsicContentSize: NSSize {
        let shown = shown
        return NSSize(width: 2 * inset + shown.reduce(-1) { $0 + $1.intrinsicContentSize.width + 1 }, height: height)
    }
    override func layout() {
        super.layout()
        var x = inset, first = true
        for (button, rule) in zip(buttons, rules) {
            rule.isHidden = first || button.isHidden
            guard !button.isHidden else { continue }
            if !first { rule.frame = NSRect(x: x - 1, y: (bounds.height - 16) / 2, width: 1, height: 16) }
            let size = button.intrinsicContentSize
            button.frame = NSRect(x: x, y: (bounds.height - size.height) / 2, width: size.width, height: size.height)
            x += size.width + 1
            first = false
        }
    }
}
