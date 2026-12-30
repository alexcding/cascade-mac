import AppKit

/// A menu item that runs a closure.
final class MenuCommand: NSMenuItem {
    private let run: () -> Void

    init(_ title: String, symbol: String? = nil, image: NSImage? = nil, on: Bool = false, enabled: Bool = true, run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(chosen), keyEquivalent: "")
        target = self
        self.image = image ?? symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
        state = on ? .on : .off
        isEnabled = enabled
    }
    @available(*, unavailable) required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    @objc private func chosen() { run() }
}

extension NSMenu {
    /// Items as they are told: nothing asks whether each is enabled.
    convenience init(items: [NSMenuItem]) {
        self.init()
        autoenablesItems = false
        self.items = items
    }
    /// Drops the menu under `view`.
    func drop(under view: NSView) {
        popUp(positioning: nil, at: NSPoint(x: 0, y: view.isFlipped ? view.bounds.maxY + 6 : -6), in: view)
    }
}

/// A capsule to press: a symbol, its words where there is room, or both. `leading` and `trailing` are the halves of one split in
/// two, what it does and the menu beside it. One that cannot be pressed now says why where the pointer rests.
final class CapsuleButton: NSButton {
    enum Part { case whole, leading, trailing }
    var press: () -> Void = {}
    var words = "" { didSet { if words != oldValue { show() } } }
    var symbol: String? { didSet { if symbol != oldValue { show() } } }
    var showsWords = true { didSet { if showsWords != oldValue { show() } } }
    /// The one that leads: in the text's colour, its words in the window's.
    var prominent = false { didSet { if prominent != oldValue { show() } } }
    /// On the page's own colour with a line round it, for one that stands alone.
    var outlined = false { didSet { if outlined != oldValue { show() } } }
    /// Why it cannot be pressed.
    var blocked: String? { didSet { if blocked != oldValue { show() } } }
    var hint: String? { didSet { if hint != oldValue { show() } } }
    override var isEnabled: Bool { didSet { show() } }

    private let part: Part
    private let face = PaintedView()
    private let divider = PaintedView()
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private var hovering = false
    private let fontSize: CGFloat
    static let height: CGFloat = 32

    init(_ words: String, symbol: String? = nil, part: Part = .whole, fontSize: CGFloat = 13, identifier: String? = nil) {
        self.part = part
        self.words = words
        self.symbol = symbol
        self.fontSize = fontSize
        super.init(frame: .zero)
        title = ""
        isBordered = false
        imagePosition = .noImage
        setButtonType(.momentaryChange)
        refusesFirstResponder = true
        face.fill(self)
        [icon, label, divider].forEach { $0.setAccessibilityElement(false); addSubview($0) }
        divider.isHidden = part != .trailing
        label.lineBreakMode = .byTruncatingTail
        if let identifier { describe(words, identifier: identifier) }
        target = self
        action = #selector(pressed)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
        show()
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    override func mouseEntered(with event: NSEvent) { hovering = true; show() }
    override func mouseExited(with event: NSEvent) { hovering = false; show() }
    override var isHighlighted: Bool { didSet { alphaValue = isHighlighted ? 0.7 : 1 } }
    @objc private func pressed() { if blocked == nil { press() } }

    private func show() {
        let idle = !isEnabled || blocked != nil
        let ink: NSColor = prominent ? .windowBackgroundColor : .labelColor
        icon.image = symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }?
            .withSymbolConfiguration(.init(pointSize: part == .trailing ? fontSize - 3 : fontSize, weight: .medium))
        icon.contentTintColor = ink
        icon.isHidden = symbol == nil
        label.stringValue = words
        label.font = .systemFont(ofSize: fontSize, weight: .medium)
        label.textColor = ink
        label.isHidden = !(showsWords || symbol == nil) || part == .trailing
        let lit = hovering && !idle
        face.color = prominent ? .labelColor : outlined ? (lit ? Theme.palette.surfaceHover.nsColor : .windowBackgroundColor)
            : lit ? Theme.palette.border.nsColor : Theme.palette.surfaceHover.nsColor
        face.border = outlined ? Theme.palette.border.nsColor : nil
        divider.color = prominent ? NSColor.windowBackgroundColor.withAlphaComponent(0.25) : Theme.palette.buttonBorder.nsColor
        for view in [icon, label, face] as [NSView] { view.alphaValue = idle ? 0.5 : 1 }
        let corners: CACornerMask = switch part {
        case .whole: [.layerMinXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMinYCorner, .layerMaxXMaxYCorner]
        case .leading: [.layerMinXMinYCorner, .layerMinXMaxYCorner]
        case .trailing: [.layerMaxXMinYCorner, .layerMaxXMaxYCorner]
        }
        face.layer?.maskedCorners = corners
        toolTip = blocked ?? hint ?? (label.isHidden ? words : nil)
        describe([words, blocked].compactMap { $0 }.joined(separator: ", "))
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    private var iconSize: NSSize { icon.isHidden ? .zero : icon.image?.size ?? .zero }
    /// By the fitting size: the intrinsic one leaves out the margins a field keeps inside its frame, and the words would be cut.
    private var labelSize: NSSize { label.isHidden ? .zero : NSSize(width: ceil(label.fittingSize.width), height: ceil(label.fittingSize.height)) }
    private var gap: CGFloat { icon.isHidden || label.isHidden ? 0 : 4 }
    override var intrinsicContentSize: NSSize {
        let side: CGFloat = label.isHidden ? (part == .trailing ? 8 : 9) : 11
        return NSSize(width: ceil(iconSize.width + gap + labelSize.width) + side * 2, height: Self.height)
    }
    override func layout() {
        super.layout()
        face.radius = bounds.height / 2
        let icon = iconSize, label = labelSize
        var x = max(0, (bounds.width - icon.width - gap - label.width) / 2)
        self.icon.frame = NSRect(x: x, y: (bounds.height - icon.height) / 2, width: icon.width, height: icon.height)
        x += icon.width + gap
        self.label.frame = NSRect(x: x, y: (bounds.height - label.height) / 2, width: min(label.width, bounds.width - x), height: label.height)
        divider.frame = NSRect(x: 0, y: 0, width: 1, height: bounds.height)
    }
}

/// A person's picture, round, once it has come (`SidebarAvatars`).
final class FaceView: NSImageView {
    var login: String? { didSet { if login != oldValue { show() } } }
    nonisolated(unsafe) private var watching: (any NSObjectProtocol)?

    init() {
        super.init(frame: .zero)
        imageScaling = .scaleProportionallyUpOrDown
        wantsLayer = true
        layer?.masksToBounds = true
        setAccessibilityElement(false)
        watching = NotificationCenter.default.addObserver(forName: SidebarAvatars.loaded, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.show() }
        }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    deinit { watching.map(NotificationCenter.default.removeObserver) }

    private func show() {
        image = login.flatMap { SidebarAvatars.image(login: $0, frozen: nil) }
            ?? NSImage(systemSymbolName: "person.crop.circle.fill", accessibilityDescription: nil)
        contentTintColor = Theme.palette.textTertiary.nsColor
    }
    override func layout() { super.layout(); layer?.cornerRadius = bounds.height / 2 }
}
