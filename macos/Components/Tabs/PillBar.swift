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
    /// The parts share the bar's whole width, however wide it is (Code's panel).
    var fills = false { didSet { needsLayout = true } }
    private(set) var segments: [Segment] = []
    private(set) var selection = ""
    private let name: String
    private let track = PaintedView(Theme.palette.surfaceHover.nsColor)
    private let thumb: NSView
    private var parts: [Part] = []
    /// Whose choice it shows: another's is there at once, as nothing was picked.
    private var owner: AnyHashable?
    /// The symbols once more, in the glass thumb. A toolbar draws its items' glass over all else in them and keeps only what the glass
    /// holds clear, so the symbol under the thumb is this one, and its button's own is not drawn. They stand still as the thumb goes by.
    private var inGlass: NSView?
    private var copied: [String?] = []
    private let height: CGFloat, inset: CGFloat, padding: CGFloat, fontSize: CGFloat, soft: Bool

    /// `glass` draws the thumb in Liquid Glass: the toolbar's Terminal / Chat and the pane's kinds before macOS 27 (`IconSwitch`). `soft` is for a menu: the parts share the bar's whole
    /// width, and track and thumb only tint the menu's own material.
    /// `inset` is how much of the track shows round the thumb.
    init(label: String, identifier: String, glass: Bool = false, height: CGFloat = Theme.Size.toolbarControl, inset: CGFloat = 2, padding: CGFloat = 12, fontSize: CGFloat = 13,
         fill: NSColor = Theme.palette.surfaceHover.nsColor, soft: Bool = false) {
        name = identifier
        self.height = height
        self.inset = inset
        self.padding = padding
        self.fontSize = fontSize
        self.soft = soft
        if glass {
            let raised = NSGlassEffectView()
            raised.cornerRadius = (height - inset * 2) / 2
            raised.setAccessibilityElement(false)
            let content = NSView(), symbols = NSView()
            content.addSubview(symbols)
            raised.contentView = content
            inGlass = symbols
            thumb = raised
        } else if soft {
            let tint = PaintedView(.wash(0.12))
            tint.radius = (height - inset * 2) / 2
            thumb = tint
        } else {
            thumb = RaisedThumb()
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

    func show(_ segments: [Segment], selection: String, of owner: AnyHashable? = nil) {
        let moved = self.selection != selection && !self.segments.isEmpty && window != nil && owner == self.owner
        self.owner = owner
        guard segments != self.segments || selection != self.selection else { return }
        let same = segments.map(\.id) == self.segments.map(\.id)
        if !same {
            copied = []
            parts.forEach { $0.removeFromSuperview() }
            parts = segments.map { segment in Part { [weak self] in self?.select(segment.id) } }
            parts.forEach(addSubview)
        }
        self.segments = segments
        self.selection = selection
        // With a part come or gone the bar is given another width first, so there is no place to slide from.
        let sliding = moved && same && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        for (part, segment) in zip(parts, segments) {
            part.show(segment, size: fontSize, chosen: segment.id == selection, covered: inGlass != nil && !sliding && segment.id == selection, identifier: "\(name)-\(segment.id)")
        }
        // The glass's own, made again only with the parts: a choice made is the thumb gone to another.
        if let inGlass, copied != segments.map(\.symbol) {
            copied = segments.map(\.symbol)
            inGlass.subviews = zip(parts, segments).filter { $0.1.symbol != nil }.map { part, _ in
                let copy = Symbol(of: part)
                copy.image = part.image
                copy.contentTintColor = .labelColor
                return copy
            }
        }
        invalidateIntrinsicContentSize()
        place(sliding: sliding)
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: parts.reduce(inset * 2) { $0 + $1.textWidth + padding * 2 }, height: height)
    }
    override func layout() { super.layout(); if !sliding { place(sliding: false) } }

    private var sliding = false
    private func place(sliding: Bool) {
        track.frame = bounds
        var x = inset, chosen = NSRect.zero
        // Short of room, the parts share what there is.
        let shared = soft || fills || bounds.width < intrinsicContentSize.width - 0.5
        for (part, segment) in zip(parts, segments) {
            part.frame = NSRect(x: x, y: inset, width: shared ? max(0, bounds.width - inset * 2) / CGFloat(parts.count) : part.textWidth + padding * 2, height: bounds.height - inset * 2)
            if segment.id == selection { chosen = part.frame }
            x = part.frame.maxX
        }
        for copy in inGlass?.subviews ?? [] { if let part = (copy as? Symbol)?.part { copy.frame = part.frame } }
        guard sliding else {
            // One still on its way goes there at once, instead of on to where it was going.
            if self.sliding { NSAnimationContext.runAnimationGroup { $0.duration = 0; animator().thumbFrame = chosen } }
            self.sliding = false
            return thumbFrame = chosen
        }
        self.sliding = true
        slide += 1
        let slide = slide
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.22
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.3, 1)
            animator().thumbFrame = chosen
        } completionHandler: {
            MainActor.assumeIsolated {
                // Another pick since has a slide of its own.
                guard self.sliding, slide == self.slide else { return }
                self.sliding = false
                // The symbol under the glass is the glass's own from here on.
                if self.inGlass != nil { zip(self.parts, self.segments).first { $0.1.id == self.selection }?.0.cover() }
                self.needsLayout = true
            }
        }
    }
    private var slide = 0

    /// The thumb, and with it the symbols in it, which stand still: moved in one step, as two animations of their own drift apart.
    @objc private dynamic var thumbFrame: NSRect {
        get { thumb.frame }
        set {
            thumb.frame = newValue
            inGlass?.frame = NSRect(x: -newValue.minX, y: -newValue.minY, width: bounds.width, height: bounds.height)
        }
    }
    override class func defaultAnimation(forKey key: NSAnimatablePropertyKey) -> Any? {
        key == "thumbFrame" ? CABasicAnimation() : super.defaultAnimation(forKey: key)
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
        private var shown: (segment: Segment, chosen: Bool, covered: Bool)?

        init(press: @escaping () -> Void) {
            self.press = press
            super.init(frame: .zero)
            isBordered = false
            setButtonType(.momentaryChange)
            // One line, cut short where there is no room: a label never wraps onto a second.
            cell?.wraps = false
            cell?.usesSingleLineMode = true
            cell?.lineBreakMode = .byTruncatingTail
            target = self
            action = #selector(pressed)
        }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        @objc private func pressed() { press() }
        override var focusRingMaskBounds: NSRect { bounds }
        override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill() }

        func cover() { shown?.covered = true; contentTintColor = .clear }

        func show(_ segment: Segment, size: CGFloat, chosen: Bool, covered: Bool, identifier: String) {
            if let shown, shown == (segment, chosen, covered) { return }
            let drawn = shown?.segment.symbol
            shown = (segment, chosen, covered)
            let font = NSFont.monospacedDigitSystemFont(ofSize: size, weight: .regular), ink = Theme.palette
            if let symbol = segment.symbol {
                if symbol != drawn { image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 16, weight: .regular)) }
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
            defer { text.addAttribute(.paragraphStyle, value: Self.oneLine, range: NSRange(location: 0, length: text.length)); attributedTitle = text }
            func add(_ words: String, _ color: NSColor) { text.append(NSAttributedString(string: "  " + words, attributes: [.font: font, .foregroundColor: color])) }
            if let count = segment.count { add(count.formatted(), chosen ? ink.ink2.nsColor : ink.ink3.nsColor) }
            if let added = segment.added { add("+" + added.formatted(), ink.success.nsColor) }
            if let removed = segment.removed { add("−" + removed.formatted(), ink.danger.nsColor) }
            textWidth = ceil(text.size().width)
            name(text.string, chosen: chosen, identifier: identifier)
        }

        private static let oneLine: NSParagraphStyle = {
            let style = NSMutableParagraphStyle()
            style.alignment = .center
            style.lineBreakMode = .byTruncatingTail
            return style
        }()

        private func name(_ words: String, chosen: Bool, identifier: String) {
            describe(words, identifier: identifier)
            for element in [self, cell].compactMap({ $0 as? any NSAccessibilityProtocol }) {
                element.setAccessibilityRole(.radioButton)
                element.setAccessibilityValue(chosen ? 1 : 0)
            }
        }
    }
}

/// The chosen part of a track, raised on it: a lighter plate with a line round it.
final class RaisedThumb: PaintedView {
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
