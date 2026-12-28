import AppKit

/// A choice of one in one grey pill, the chosen one a raised thumb that slides to the next.
/// To VoiceOver and voice control it is a group of radio buttons, each named `<identifier>-<its id>`.
final class PillBar: NSView {
    struct Segment: Equatable {
        let id: String
        let title: String
        /// Drawn in place of the title, which is then its tooltip.
        var symbol: String?
        /// How many it lists, beside its title.
        var count: Int?
        /// Lines added and taken out, beside its title.
        var added: Int?
        var removed: Int?
    }
    var select: (String) -> Void = { _ in }
    private(set) var segments: [Segment] = []
    private(set) var selection = ""
    private let name: String
    private let track = PaintedView(Theme.palette.surfaceHover.nsColor)
    private let thumb: NSView
    private var parts: [Part] = []
    /// The symbols once more, in the glass thumb. A toolbar draws its items' glass over all else in them and keeps only what the glass
    /// holds clear, so the symbol under the thumb is this one, and its button's own is not drawn. They stand still as the thumb goes by.
    private var inGlass: NSView?
    private static let inset: CGFloat = 2
    private let height: CGFloat, padding: CGFloat, fontSize: CGFloat, soft: Bool

    /// `glass` draws the thumb as the pane strip's selected tab, in Liquid Glass. `soft` is for a menu: the parts share the bar's whole
    /// width, and track and thumb only tint the menu's own material.
    init(label: String, identifier: String, glass: Bool = false, height: CGFloat = Theme.Size.toolbarControl, padding: CGFloat = 12, fontSize: CGFloat = 13,
         fill: NSColor = Theme.palette.surfaceHover.nsColor, soft: Bool = false) {
        name = identifier
        self.height = height
        self.padding = padding
        self.fontSize = fontSize
        self.soft = soft
        if glass {
            let raised = NSGlassEffectView()
            raised.cornerRadius = (height - Self.inset * 2) / 2
            raised.setAccessibilityElement(false)
            let content = NSView(), symbols = NSView()
            content.addSubview(symbols)
            raised.contentView = content
            inGlass = symbols
            thumb = raised
        } else if soft {
            let tint = PaintedView(.wash(0.12))
            tint.radius = (height - Self.inset * 2) / 2
            thumb = tint
        } else {
            thumb = Thumb()
        }
        super.init(frame: .zero)
        track.border = Theme.palette.border.nsColor
        track.fine = glass
        track.radius = height / 2
        track.color = soft ? .wash(0.06) : fill
        if soft { track.border = .wash(0.08) }
        [track, thumb].forEach(addSubview)
        setAccessibilityElement(true)
        setAccessibilityRole(.radioGroup)
        setAccessibilityLabel(label)
        setAccessibilityIdentifier(identifier)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }

    func show(_ segments: [Segment], selection: String) {
        let moved = self.selection != selection && !self.segments.isEmpty && window != nil
        guard segments != self.segments || selection != self.selection else { return }
        if segments.map(\.id) != self.segments.map(\.id) {
            parts.forEach { $0.removeFromSuperview() }
            parts = segments.map { segment in Part { [weak self] in self?.select(segment.id) } }
            parts.forEach(addSubview)
        }
        self.segments = segments
        self.selection = selection
        for (part, segment) in zip(parts, segments) { part.show(segment, size: fontSize, chosen: segment.id == selection, covered: inGlass != nil && segment.id == selection, identifier: "\(name)-\(segment.id)") }
        if let inGlass {
            inGlass.subviews = zip(parts, segments).filter { $0.1.symbol != nil }.map { part, _ in
                let copy = Symbol(of: part)
                copy.image = part.image
                copy.contentTintColor = .labelColor
                return copy
            }
        }
        invalidateIntrinsicContentSize()
        place(sliding: moved && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: parts.reduce(Self.inset * 2) { $0 + $1.textWidth + padding * 2 }, height: height)
    }
    override func layout() { super.layout(); if !sliding { place(sliding: false) } }

    private var sliding = false
    private func place(sliding: Bool) {
        track.frame = bounds
        var x = Self.inset, chosen = NSRect.zero
        for (part, segment) in zip(parts, segments) {
            part.frame = NSRect(x: x, y: Self.inset, width: soft ? (bounds.width - Self.inset * 2) / CGFloat(parts.count) : part.textWidth + padding * 2, height: bounds.height - Self.inset * 2)
            if segment.id == selection { chosen = part.frame }
            x = part.frame.maxX
        }
        for copy in inGlass?.subviews ?? [] { if let part = (copy as? Symbol)?.part { copy.frame = part.frame } }
        let still = NSRect(x: -chosen.minX, y: -chosen.minY, width: bounds.width, height: bounds.height)
        guard sliding else { thumb.frame = chosen; inGlass?.frame = still; return }
        self.sliding = true
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.22
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.3, 1)
            thumb.animator().frame = chosen
            inGlass?.animator().frame = still
        } completionHandler: {
            MainActor.assumeIsolated { self.sliding = false; self.needsLayout = true }
        }
    }

    private final class Thumb: PaintedView {
        init() {
            super.init(Theme.palette.segmentSelected.nsColor)
            border = Theme.palette.border.nsColor
        }
        override func setFrameSize(_ size: NSSize) { super.setFrameSize(size); radius = size.height / 2 }
        override func updateLayer() {
            super.updateLayer()
            layer?.shadowColor = Theme.palette.segmentThumbShadow.nsColor.cgColor
            layer?.shadowOpacity = 1
            layer?.shadowRadius = 1
            layer?.shadowOffset = CGSize(width: 0, height: 1)
        }
    }

    private final class Symbol: NSImageView {
        private(set) weak var part: Part?
        init(of part: Part) {
            self.part = part
            super.init(frame: .zero)
            imageScaling = .scaleNone
            setAccessibilityElement(false)
        }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    private final class Part: NSButton {
        private let press: () -> Void
        private(set) var textWidth: CGFloat = 0

        init(press: @escaping () -> Void) {
            self.press = press
            super.init(frame: .zero)
            isBordered = false
            setButtonType(.momentaryChange)
            target = self
            action = #selector(pressed)
        }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        @objc private func pressed() { press() }
        override var focusRingMaskBounds: NSRect { bounds }
        override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill() }

        func show(_ segment: Segment, size: CGFloat, chosen: Bool, covered: Bool, identifier: String) {
            let font = NSFont.monospacedDigitSystemFont(ofSize: size, weight: .regular), ink = Theme.palette
            if let symbol = segment.symbol {
                image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 16, weight: .regular))
                imagePosition = .imageOnly
                contentTintColor = covered ? .clear : chosen ? .labelColor : ink.textSecondary.nsColor
                toolTip = segment.title
                // 43 points a side, as the native segmented control's were.
                textWidth = 19
                name(segment.title, chosen: chosen, identifier: identifier)
                return
            }
            let text = NSMutableAttributedString(string: segment.title, attributes: [
                .font: NSFont.systemFont(ofSize: size, weight: .medium), .foregroundColor: chosen ? NSColor.labelColor : ink.ink2.nsColor])
            func add(_ words: String, _ color: NSColor) { text.append(NSAttributedString(string: "  " + words, attributes: [.font: font, .foregroundColor: color])) }
            if let count = segment.count { add(count.formatted(), chosen ? ink.ink2.nsColor : ink.ink3.nsColor) }
            if let added = segment.added { add("+" + added.formatted(), ink.success.nsColor) }
            if let removed = segment.removed { add("−" + removed.formatted(), ink.danger.nsColor) }
            attributedTitle = text
            textWidth = ceil(text.size().width)
            name(text.string, chosen: chosen, identifier: identifier)
        }

        private func name(_ words: String, chosen: Bool, identifier: String) {
            describe(words, identifier: identifier)
            for element in [self, cell].compactMap({ $0 as? any NSAccessibilityProtocol }) {
                element.setAccessibilityRole(.radioButton)
                element.setAccessibilityValue(chosen ? 1 : 0)
            }
        }
    }
}
