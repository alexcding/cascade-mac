import AppKit

/// A bare symbol to press, `side` points square, which never takes the keyboard.
final class GlyphButton: NSButton {
    private let press: () -> Void
    private let side: CGFloat

    init(_ symbol: String, size: CGFloat, weight: NSFont.Weight = .semibold, side: CGFloat = ComposerMetrics.control,
         label: String, identifier: String? = nil, press: @escaping () -> Void) {
        self.press = press
        self.side = side
        super.init(frame: NSRect(x: 0, y: 0, width: side, height: side))
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
            .withSymbolConfiguration(.init(pointSize: size, weight: weight))
        imagePosition = .imageOnly
        isBordered = false
        refusesFirstResponder = true
        toolTip = label
        describe(label, identifier: identifier)
        target = self
        action = #selector(pressed)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var intrinsicContentSize: NSSize { NSSize(width: side, height: side) }
    @objc private func pressed() { press() }
}

extension NSButton {
    /// Names the button for VoiceOver and voice control, which read its cell and not the view.
    func describe(_ label: String, identifier: String? = nil) {
        for element in [self, cell].compactMap({ $0 as? any NSAccessibilityProtocol }) {
            element.setAccessibilityLabel(label)
            if let identifier { element.setAccessibilityIdentifier(identifier) }
        }
    }
}

/// A system button that runs a closure.
final class PressButton: NSButton {
    var press: () -> Void

    init(_ title: String, symbol: String? = nil, press: @escaping () -> Void) {
        self.press = press
        super.init(frame: .zero)
        self.title = title
        bezelStyle = .push
        if let symbol {
            image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
            imagePosition = .imageOnly
            toolTip = title
            describe(title)
        }
        target = self
        action = #selector(pressed)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    @objc private func pressed() { press() }
}

/// A checkbox that tells a closure what it was turned to.
final class Checkbox: NSButton {
    var turned: (Bool) -> Void
    init(_ title: String, turned: @escaping (Bool) -> Void) {
        self.turned = turned
        super.init(frame: .zero)
        setButtonType(.switch)
        self.title = title
        target = self
        action = #selector(pressed)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    @objc private func pressed() { turned(state == .on) }
}

/// A tile to press: whatever is laid over it, on a face that fills under the pointer.
class HoverTile: NSButton {
    private let face = PaintedView()
    private(set) var hovering = false
    /// Its fill with no pointer over it.
    var rest: NSColor? { didSet { if !hovering { face.color = rest } } }
    var outline: NSColor? { didSet { face.border = outline } }
    /// Its fill under the pointer.
    var over: NSColor? = Theme.palette.surfaceHover.nsColor { didSet { if hovering { face.color = over } } }

    init(radius: CGFloat, border: NSColor? = nil) {
        super.init(frame: .zero)
        title = ""
        isBordered = false
        imagePosition = .noImage
        setButtonType(.momentaryChange)
        face.radius = radius
        face.border = border
        face.layer?.cornerCurve = .continuous
        face.fill(self)
        target = self
        action = #selector(pressed)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override var isHighlighted: Bool { didSet { alphaValue = isHighlighted ? 0.7 : 1 } }
    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: face.radius, yRadius: face.radius).fill() }
    /// What is on the tile is the tile's to press.
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    override func mouseEntered(with event: NSEvent) { hover(true) }
    override func mouseExited(with event: NSEvent) { hover(false) }

    func hover(_ on: Bool) {
        // Only for a pointer that comes or goes: one being made would fade in, outline and all.
        let moves = window != nil && on != hovering
        hovering = on
        guard moves else { face.color = on ? over : rest; return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.12
            context.allowsImplicitAnimation = true
            face.color = on ? over : rest
            face.displayIfNeeded()
        }
    }
    @objc private func pressed() { press() }
    func press() {}
}
