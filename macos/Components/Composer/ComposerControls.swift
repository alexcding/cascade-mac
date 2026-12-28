import AppKit

// The composer, in pieces: one sheet of Liquid Glass with the text on it, and at its foot one row of
// "+", the agent and its model, and the round arrow, with what New Task starts in on a tray over it
// (`ComposerTray`). New Task's Start and a pane's Chat tab (`StartBox`) and every chat's message box
// (`ChatBox`) are built from them.

enum ComposerMetrics {
    static let radius: CGFloat = 24
    /// The sheet's rim around the row.
    static let inset: CGFloat = 10
    /// "+" and the arrow.
    static let control: CGFloat = 32
    /// The row's other controls: their height and side padding.
    static let rowControl: CGFloat = 28
    static let rowPadding: CGFloat = 10
    static let font: CGFloat = 15
    /// The widest a sheet is, in every chat, New Task and a pane's form. With one line in it, it is 110 high. The conversation over it is as wide
    /// (`chat.rs` `row`).
    static let width: CGFloat = 810
    /// The margin of a page a sheet stands on, and the message line beside the sheet with the gap between.
    static let page: CGFloat = 28
    static let messageGap: CGFloat = 6
    static let messageLine: CGFloat = 16
    /// Under a sheet at the foot of its page, a chat's and New Task's alike: close to it, as ChatGPT's is.
    static let foot: CGFloat = 16
}

/// What a message box, what stands in its place, or the session's glass menu is made of, behind its content, so the text and
/// marks on it keep their own colours. The system's clear glass, lightly in the page's own colour, as clear glass alone is grey on
/// a plain page, with a soft shadow round it and, on a light page, a line for the edges that page hides (`GlassRim`). How frosted
/// it is, is the person's own (System Settings, Appearance, Liquid Glass). `faint`: what is behind it is faint in the glass's own
/// shape, so nothing of that shows past its corners.
final class ComposerGlass: NSView {
    init(radius: CGFloat = ComposerMetrics.radius, faint: Bool = true) {
        super.init(frame: .zero)
        GlassShadow(radius: radius).fill(self)
        if faint {
            let page = PaintedView(NSColor.windowBackgroundColor.faded(0.7))
            page.radius = radius
            page.layer?.cornerCurve = .continuous
            page.fill(self)
        }
        let glass = NSGlassEffectView()
        glass.style = .clear
        glass.tintColor = NSColor.windowBackgroundColor.faded(0.3)
        glass.cornerRadius = radius
        glass.fill(self)
        GlassRim(radius: radius).fill(self)
        setAccessibilityElement(false)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// A soft shadow round a sheet of clear glass. Only outside the shape: under it, it would show through the glass and grey it.
private final class GlassShadow: NSView {
    private let radius: CGFloat
    private let hole = CAShapeLayer()
    init(radius: CGFloat) {
        self.radius = radius
        super.init(frame: .zero)
        wantsLayer = true
        hole.fillRule = .evenOdd
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var wantsUpdateLayer: Bool { true }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func setFrameSize(_ size: NSSize) { super.setFrameSize(size); needsDisplay = true }
    override func updateLayer() {
        guard let layer else { return }
        let shape = CGPath.sheet(bounds, radius: radius), round = CGMutablePath()
        round.addRect(bounds.insetBy(dx: -40, dy: -40))
        round.addPath(shape)
        hole.path = round
        layer.mask = hole
        layer.masksToBounds = false
        layer.shadowPath = shape
        layer.shadowColor = Theme.palette.glassShadow.nsColor.withAlphaComponent(1).cgColor
        layer.shadowOpacity = Float(Theme.palette.glassShadow.nsColor.usingColorSpace(.sRGB)?.alphaComponent ?? 0)
        layer.shadowRadius = 12
        layer.shadowOffset = CGSize(width: 0, height: 4)
    }
}

/// The top and bottom edge of a sheet of glass on a light page. Glass lights them white, which a white page hides, while its
/// sides show: a fine line stands in for them, gone by the end of the corners, where the glass's own edge goes on.
private final class GlassRim: NSView {
    private let radius: CGFloat
    private let line = CAShapeLayer(), fade = CAGradientLayer()
    init(radius: CGFloat) {
        self.radius = radius
        super.init(frame: .zero)
        wantsLayer = true
        line.fillColor = nil
        line.lineWidth = 0.5
        line.mask = fade
        layer?.addSublayer(line)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var wantsUpdateLayer: Bool { true }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func setFrameSize(_ size: NSSize) { super.setFrameSize(size); needsDisplay = true }
    override func updateLayer() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        line.isHidden = effectiveAppearance.isDark || bounds.height < 1
        guard !line.isHidden else { return }
        // Out over the glass's white rim, which is just outside its shape and would show as a white line round this one.
        line.frame = bounds.insetBy(dx: 0, dy: -0.5)
        line.path = .sheet(line.bounds.insetBy(dx: 0.25, dy: 0.25), radius: radius)
        line.strokeColor = Theme.palette.glassRim.nsColor.cgColor
        // The glass draws less of its own edge the further round a corner, as measured on the page.
        fade.frame = line.bounds
        let corner = min(0.5, radius / line.bounds.height), stops: [(CGFloat, CGFloat)] = [(0, 1), (0.12, 0.6), (0.5, 0.36), (1, 0)]
        fade.locations = (stops.map { $0.0 * corner } + stops.reversed().map { 1 - $0.0 * corner }).map { NSNumber(value: Double($0)) }
        fade.colors = (stops + stops.reversed()).map { CGColor(gray: 0, alpha: $0.1) }
    }
}

private extension CGPath {
    static func sheet(_ rect: CGRect, radius: CGFloat) -> CGPath {
        let round = max(0, min(radius, rect.width / 2, rect.height / 2))
        return CGPath(roundedRect: rect, cornerWidth: round, cornerHeight: round, transform: nil)
    }
}

/// The sheet: the `field`, anything the message needs `below` it, and the row of controls. Files and pictures dropped anywhere
/// on it are its owner's, and it is ringed while they are over it.
final class ComposerSheet: NSView {
    let row = ComposerRow()
    private let words = NSStackView()
    private let ring = Ring()
    var accepts: (NSPasteboard) -> Bool = { _ in false }
    var dropped: (NSPasteboard) -> Bool = { _ in false }
    var ringed = false { didSet { ring.isHidden = !ringed } }

    init(above: [NSView] = [], field: NSView, below: [NSView] = []) {
        super.init(frame: .zero)
        let glass = ComposerGlass()
        glass.fill(self)
        words.orientation = .vertical
        words.alignment = .leading
        words.spacing = 10
        words.detachesHiddenViews = true
        for view in [words, row] { view.translatesAutoresizingMaskIntoConstraints = false; addSubview(view) }
        for view in above + [field] + below {
            words.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: words.widthAnchor).isActive = true
        }
        if !below.isEmpty { words.setCustomSpacing(8, after: field) }
        ring.border = Theme.palette.accent.nsColor
        ring.thick = 2
        ring.radius = ComposerMetrics.radius
        ring.layer?.cornerCurve = .continuous
        ring.isHidden = true
        ring.fill(self)
        let inset = ComposerMetrics.inset
        NSLayoutConstraint.activate([
            words.topAnchor.constraint(equalTo: topAnchor, constant: 18),
            words.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset + 8), words.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -inset - 8),
            row.topAnchor.constraint(equalTo: words.bottomAnchor, constant: 14), row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -inset),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset), row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -inset)])
        registerForDraggedTypes([.fileURL, .tiff, .png])
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Drawn over everything, and presses nothing.
    private final class Ring: PaintedView { override func hitTest(_ point: NSPoint) -> NSView? { nil } }
    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard accepts(sender.draggingPasteboard) else { return [] }
        ringed = true
        return .copy
    }
    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation { ringed ? .copy : [] }
    override func draggingExited(_ sender: (any NSDraggingInfo)?) { ringed = false }
    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool { ringed = false; return dropped(sender.draggingPasteboard) }
}

/// The sheet's controls: `leading`, `chips`, then at its end `agent` and `start`. Too narrow for them all, as a pane may be, the
/// chips take a row of their own. A control with no width of its own takes what is left.
final class ComposerRow: NSView {
    private var leading: [NSView] = [], chips: [NSView] = [], agent: [NSView] = [], start: [NSView] = []
    private var wraps = false
    private static let gap: CGFloat = 4, apart: CGFloat = 8, least: CGFloat = 140
    override var isFlipped: Bool { true }

    func show(leading: [NSView] = [], chips: [NSView] = [], agent: [NSView] = [], start: [NSView] = []) {
        let next = leading + chips + agent + start
        for view in subviews where !next.contains(view) { view.removeFromSuperview() }
        for view in next where view.superview !== self { addSubview(view) }
        (self.leading, self.chips, self.agent, self.start) = (leading, chips, agent, start)
        changed()
    }
    /// A control has another size, or came or went.
    func changed() {
        wraps = needsTwo(bounds.width)
        invalidateIntrinsicContentSize()
        needsLayout = true
    }
    private func shown(_ views: [NSView]) -> [NSView] { views.filter { !$0.isHidden && $0.superview === self } }
    private func width(_ views: [NSView]) -> CGFloat {
        views.reduce(0) { $0 + ($1.intrinsicContentSize.width < 0 ? Self.least : $1.intrinsicContentSize.width) } + Self.gap * CGFloat(max(0, views.count - 1))
    }
    private func needsTwo(_ width: CGFloat) -> Bool {
        let chips = shown(chips)
        guard width > 0, !chips.isEmpty else { return false }
        return self.width(shown(leading) + chips) + Self.gap * 2 + Self.apart + self.width(shown(agent) + shown(start)) > width
    }
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: wraps ? ComposerMetrics.rowControl + 6 + ComposerMetrics.control : ComposerMetrics.control)
    }
    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        if needsTwo(size.width) != wraps { changed() }
    }
    override func layout() {
        super.layout()
        if wraps {
            place([], shown(chips), in: NSRect(x: 0, y: 0, width: bounds.width, height: ComposerMetrics.rowControl))
            place(shown(leading), shown(agent) + shown(start),
                  in: NSRect(x: 0, y: ComposerMetrics.rowControl + 6, width: bounds.width, height: ComposerMetrics.control), end: true)
        } else {
            place(shown(leading) + shown(chips), shown(agent) + shown(start), in: bounds, end: true)
        }
    }
    /// `first` from the start, and `last` after it, or up against the end. What does not fit is taken from the widest.
    private func place(_ first: [NSView], _ last: [NSView], in area: NSRect, end: Bool = false) {
        let views = first + last
        var widths = views.map(\.intrinsicContentSize.width)
        let gaps = Self.gap * CGFloat(max(0, views.count - 1)) + (first.isEmpty || last.isEmpty ? 0 : Self.apart)
        let room = area.width - gaps - widths.filter { $0 >= 0 }.reduce(0, +)
        if let open = widths.firstIndex(where: { $0 < 0 }) { widths[open] = max(Self.least, room) } else if room < 0, let widest = widths.indices.max(by: { widths[$0] < widths[$1] }) {
            widths[widest] = max(ComposerMetrics.control, widths[widest] + room)
        }
        var x = area.minX
        for (index, view) in views.enumerated() {
            if end, index == first.count { x = max(x + (first.isEmpty ? 0 : Self.apart), area.maxX - widths[index...].reduce(0, +) - Self.gap * CGFloat(views.count - index - 1)) }
            let tall = view.intrinsicContentSize.height
            view.frame = NSRect(x: x, y: area.midY - tall / 2, width: widths[index], height: tall)
            x += widths[index] + Self.gap
        }
    }
}

/// What a new task or chat starts in, on a grey tray that comes out from behind the sheet's top.
final class ComposerTray: NSView {
    static let height: CGFloat = 44
    private static let inset: CGFloat = 14, behind: CGFloat = 24
    let row = ComposerRow()
    override var isFlipped: Bool { true }

    init(_ sheet: NSView) {
        super.init(frame: .zero)
        row.translatesAutoresizingMaskIntoConstraints = false
        sheet.translatesAutoresizingMaskIntoConstraints = false
        [row, sheet].forEach(addSubview)
        let side = Self.inset + 8
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: side), row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -side),
            row.centerYAnchor.constraint(equalTo: topAnchor, constant: Self.height / 2),
            sheet.topAnchor.constraint(equalTo: topAnchor, constant: Self.height), sheet.bottomAnchor.constraint(equalTo: bottomAnchor),
            sheet.leadingAnchor.constraint(equalTo: leadingAnchor), sheet.trailingAnchor.constraint(equalTo: trailingAnchor)])
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func setFrameSize(_ size: NSSize) { super.setFrameSize(size); needsDisplay = true }

    /// It meets the sheet's round corners and stops there: under the glass it would show through.
    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext, bounds.width > 2 * Self.inset + 40 else { return }
        let tray = CGPath(roundedRect: CGRect(x: Self.inset, y: 0, width: bounds.width - 2 * Self.inset, height: Self.height + Self.behind + 18),
                          cornerWidth: 18, cornerHeight: 18, transform: nil)
        let sheet = CGPath(roundedRect: CGRect(x: 0, y: Self.height, width: bounds.width, height: 110),
                           cornerWidth: ComposerMetrics.radius, cornerHeight: ComposerMetrics.radius, transform: nil)
        context.addPath(tray.subtracting(sheet))
        context.setFillColor(Theme.palette.composerFill.nsColor.cgColor)
        context.fillPath()
    }
}

/// A round button of the sheet: "+", and the arrow that starts.
final class ComposerDisc: NSButton {
    var press: () -> Void = {}
    private let face = PaintedView()
    private let icon = NSImageView()
    private let spinner = NSProgressIndicator.small()
    private var shown: (symbol: String, busy: Bool, enabled: Bool, active: Bool)?

    init() {
        super.init(frame: .zero)
        title = ""
        isBordered = false
        imagePosition = .noImage
        setButtonType(.momentaryChange)
        refusesFirstResponder = true
        face.radius = ComposerMetrics.control / 2
        face.fill(self)
        for view in [icon, spinner] { view.setAccessibilityElement(false); addSubview(view) }
        target = self
        action = #selector(pressed)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    @objc private func pressed() { press() }
    override var intrinsicContentSize: NSSize { NSSize(width: ComposerMetrics.control, height: ComposerMetrics.control) }
    override var isFlipped: Bool { true }
    override var isHighlighted: Bool { didSet { alphaValue = isHighlighted ? 0.7 : 1 } }
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }

    /// Start's own colour is the text's, not the accent: black on a light page, white on a dark one. `busy` puts a spinner in the arrow's place.
    func start(_ symbol: String = "arrow.up", enabled: Bool, busy: Bool = false, label: String, identifier: String) {
        // Stop's square is drawn as large as the "+".
        let size: CGFloat = switch symbol { case "arrow.up": 15; case "stop.fill": 14; default: 12 }
        show(symbol, size: size, weight: .semibold, ink: .windowBackgroundColor, fill: enabled ? .labelColor : .tertiaryLabelColor, busy: busy, label: label, identifier: identifier)
        isEnabled = enabled
    }
    func plus(active: Bool = false, enabled: Bool, label: String, help: String, identifier: String) {
        show("plus", size: 14, weight: .medium, ink: Theme.palette.textSecondary.nsColor,
             fill: active ? Theme.palette.surfaceHover.nsColor : Theme.palette.composerFill.nsColor, busy: false, label: label, identifier: identifier)
        toolTip = help
        isEnabled = enabled
        icon.alphaValue = enabled ? 1 : 0.5
    }
    private func show(_ symbol: String, size: CGFloat, weight: NSFont.Weight, ink: NSColor, fill: NSColor, busy: Bool, label: String, identifier: String) {
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: size, weight: weight))
        icon.contentTintColor = ink
        icon.isHidden = busy
        face.color = busy ? nil : fill
        spinner.turn(busy)
        toolTip = label
        describe(label, identifier: identifier)
        needsLayout = true
    }
    override func layout() {
        super.layout()
        let size = icon.image?.size ?? .zero
        icon.frame = NSRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2, width: size.width, height: size.height)
        spinner.frame = NSRect(x: bounds.midX - 8, y: bounds.midY - 8, width: 16, height: 16)
    }
}

/// One of the quiet controls on New Task's tray and in a box's row: a symbol or an agent's mark and a name, on a soft fill under
/// the pointer or while what it opens is open.
class ComposerPill: NSButton {
    struct Look: Equatable {
        var symbol: String?
        var agent: SessionAgent?
        var title: String
        var detail: String?
        var chevron = false
        var active = false
        /// It opens or does something: one that only tells has no fill.
        var interactive = true
        /// A choice to keep an eye on, as full access is; the row's own quiet ink otherwise.
        var tint: NSColor?
        /// The title in the second ink, as words that stand in for it are.
        var muted = false
    }
    var press: () -> Void = {}
    var look: Look { didSet { if look != oldValue { show() } } }
    override var isEnabled: Bool { didSet { alphaValue = isEnabled ? 1 : 0.5 } }
    private let face = PaintedView()
    private let icon = NSImageView(), words = NSTextField(labelWithString: ""), chevron = NSImageView()
    private var hovering = false { didSet { fill() } }
    private static let widest: CGFloat = 220

    init(_ look: Look, identifier: String? = nil) {
        self.look = look
        super.init(frame: .zero)
        title = ""
        isBordered = false
        imagePosition = .noImage
        setButtonType(.momentaryChange)
        refusesFirstResponder = true
        face.radius = ComposerMetrics.rowControl / 2
        face.fill(self)
        chevron.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 9, weight: .semibold))
        chevron.contentTintColor = .tertiaryLabelColor
        for view in [icon, words, chevron] { view.setAccessibilityElement(false); addSubview(view) }
        describe(look.title, identifier: identifier)
        target = self
        action = #selector(pressed)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
        show()
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    @objc private func pressed() { if look.interactive { press() } }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    private func fill() { face.color = look.interactive && (look.active || hovering) ? Theme.palette.composerFill.nsColor : nil }

    private func show() {
        if let agent = look.agent {
            icon.showMark(agent.rawValue, shell: 13)
        } else {
            icon.image = look.symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }?.withSymbolConfiguration(.init(pointSize: 12, weight: .regular))
            icon.contentTintColor = look.tint ?? Theme.palette.textSecondary.nsColor
        }
        let ink: NSColor = look.muted ? .secondaryLabelColor : look.tint ?? (look.agent == nil ? NSColor.labelColor.faded(0.7) : .labelColor)
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = look.agent == nil ? .byTruncatingMiddle : .byTruncatingTail
        let font = NSFont.systemFont(ofSize: 13)
        let text = NSMutableAttributedString(string: look.title, attributes: [.font: font, .foregroundColor: ink, .paragraphStyle: style])
        if let detail = look.detail { text.append(NSAttributedString(string: "  " + detail, attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: style])) }
        words.attributedStringValue = text
        chevron.isHidden = !look.chevron
        setAccessibilityLabel([look.title, look.detail].compactMap(\.self).joined(separator: " "))
        cell?.setAccessibilityLabel(accessibilityLabel())
        fill()
        invalidateIntrinsicContentSize()
        needsLayout = true
        (superview as? ComposerRow)?.changed()
    }

    private var iconSide: CGFloat { icon.image == nil ? 0 : 16 }
    private var wordsWidth: CGFloat {
        let width = ceil(words.fittingSize.width)
        return look.agent == nil ? min(width, Self.widest) : width
    }
    override var intrinsicContentSize: NSSize {
        NSSize(width: ComposerMetrics.rowPadding * 2 + (iconSide > 0 ? iconSide + 6 : 0) + wordsWidth + (look.chevron ? 15 : 0), height: ComposerMetrics.rowControl)
    }
    override func layout() {
        super.layout()
        var x = ComposerMetrics.rowPadding
        icon.frame = NSRect(x: x, y: bounds.midY - 8, width: iconSide, height: 16)
        if iconSide > 0 { x += iconSide + 6 }
        let end = bounds.width - ComposerMetrics.rowPadding - (look.chevron ? 15 : 0), tall = ceil(words.fittingSize.height)
        words.frame = NSRect(x: x, y: bounds.midY - tall / 2, width: max(0, min(wordsWidth, end - x)), height: tall)
        chevron.frame = NSRect(x: words.frame.maxX + 5, y: bounds.midY - 5, width: 10, height: 10)
    }
}

extension NSImageView {
    /// An agent's own mark, in its colour; a shell's is the terminal symbol, `shell` points large.
    func showMark(_ cli: String, shell: CGFloat = 13) {
        let mark = PageSessionMark(cli: cli).asset.flatMap { NSImage(named: $0)?.copy() as? NSImage }
        mark?.isTemplate = true
        image = mark ?? NSImage(systemSymbolName: "terminal", accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: shell, weight: .regular))
        contentTintColor = mark == nil ? .secondaryLabelColor : AgentDrivers.driver(for: cli).sidebarTint
        imageScaling = mark == nil ? .scaleNone : .scaleProportionallyUpOrDown
        setAccessibilityElement(false)
    }
}

/// A row of the app's pickers: an icon and a name, what it means under that, filled under the pointer and when it is the one
/// picked. A check, or anything else, trails it.
final class PickRow: HoverTile {
    struct Look {
        var title: String
        var detail: String?
        var symbol: String?
        /// Its agent's mark in the symbol's place.
        var cli: String?
        var selected = false
        /// Marks the picked one with a check rather than a fill.
        var checks = false
        var size: CGFloat = 14
        var trailing: [NSView] = []
    }
    var chosen: () -> Void
    private let least: CGFloat

    init(_ look: Look, height: CGFloat = 34, identifier: String? = nil, chosen: @escaping () -> Void) {
        self.chosen = chosen
        least = height
        super.init(radius: 8)
        refusesFirstResponder = true
        rest = look.selected && !look.checks ? Theme.palette.surfaceHover.nsColor : nil
        let title = NSTextField.line(look.title, font: .systemFont(ofSize: look.size), cut: .byTruncatingMiddle)
        let words = NSStackView(views: [title])
        words.orientation = .vertical
        words.alignment = .leading
        words.spacing = 2
        if let detail = look.detail {
            let note = NSTextField.note(detail, font: .systemFont(ofSize: 12), color: .secondaryLabelColor)
            note.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            words.addArrangedSubview(note)
        }
        var leading: [NSView] = []
        if look.symbol != nil || look.cli != nil {
            let icon = NSImageView()
            if let cli = look.cli { icon.showMark(cli) } else {
                icon.image = look.symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }?.withSymbolConfiguration(.init(pointSize: look.size, weight: .regular))
                icon.contentTintColor = .secondaryLabelColor
            }
            icon.setAccessibilityElement(false)
            icon.widthAnchor.constraint(equalToConstant: 18).isActive = true
            icon.heightAnchor.constraint(equalToConstant: 16).isActive = true
            leading.append(icon)
        }
        var trailing = look.trailing
        if look.checks {
            let check = NSImageView(image: NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)!.withSymbolConfiguration(.init(pointSize: 11, weight: .semibold))!)
            check.alphaValue = look.selected ? 1 : 0
            check.setContentHuggingPriority(.required, for: .horizontal)
            trailing.append(check)
        }
        words.setHuggingPriority(.init(1), for: .horizontal)
        let row = NSStackView(views: leading + [words] + trailing)
        row.spacing = 10
        row.alignment = look.detail == nil ? .centerY : .top
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10), row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            row.centerYAnchor.constraint(equalTo: centerYAnchor), row.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 7),
            heightAnchor.constraint(greaterThanOrEqualToConstant: height)])
        // A line of one row is as tall as asked, one with more as tall as its words.
        let snug = heightAnchor.constraint(equalToConstant: height)
        snug.priority = .defaultLow
        snug.isActive = true
        describe(look.title, identifier: identifier)
        for element in [self, cell].compactMap({ $0 as? any NSAccessibilityProtocol }) { element.setAccessibilitySelected(look.selected) }
    }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric) }
    override func press() { chosen() }
}

/// Rows one under another in a panel of `width`.
func pickList(_ rows: [NSView], width: CGFloat, inset: CGFloat = 6) -> NSStackView {
    let list = NSStackView(views: rows)
    list.orientation = .vertical
    list.alignment = .leading
    list.spacing = 1
    list.edgeInsets = NSEdgeInsets(top: inset, left: inset, bottom: inset, right: inset)
    list.translatesAutoresizingMaskIntoConstraints = false
    list.widthAnchor.constraint(equalToConstant: width).isActive = true
    rows.forEach { $0.widthAnchor.constraint(equalToConstant: width - 2 * inset).isActive = true }
    return list
}

/// Asks for files and folders, over the view's window.
@MainActor func pickFiles(over view: NSView, then done: @escaping ([URL]) -> Void) {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.allowsMultipleSelection = true
    let answer = { (response: NSApplication.ModalResponse) in done(response == .OK ? panel.urls : []) }
    if let window = view.window { panel.beginSheetModal(for: window, completionHandler: answer) } else { panel.begin(completionHandler: answer) }
}

/// The row's agent menu: the agent's mark, its model and effort, opening the model panel under it.
final class ComposerAgentButton: ComposerPill {
    private let drop = DropPanel()
    private let content: (_ close: @escaping () -> Void) -> NSView
    /// Read in place of the title while the panel is open: the label does not change as the pick does.
    private let openLabel: String?
    /// Told as the panel opens and closes, for one that something besides the button opens too.
    var opened: (Bool) -> Void = { _ in }
    var isOpen: Bool { drop.isOpen }
    private var closedLook: Look

    init(help: String, identifier: String, openLabel: String? = nil, content: @escaping (_ close: @escaping () -> Void) -> NSView) {
        self.content = content
        self.openLabel = openLabel
        closedLook = Look(agent: .shell, title: "", chevron: true)
        super.init(closedLook, identifier: identifier)
        toolTip = help
        press = { [weak self] in if let self { open(!isOpen) } }
        drop.closed = { [weak self] in
            guard let self else { return }
            look = closedLook
            opened(false)
        }
    }
    func show(agent: SessionAgent, title: String, detail: String? = nil) {
        closedLook = Look(agent: agent, title: title, detail: detail, chevron: true)
        look = isOpen ? openLook : closedLook
    }
    private var openLook: Look {
        var look = closedLook
        look.active = true
        if let openLabel { look.title = openLabel; look.detail = nil; look.muted = true }
        return look
    }
    func open(_ on: Bool) {
        guard on != isOpen else { return }
        guard on else { return drop.close() }
        drop.open(content { [weak self] in self?.drop.close() }, under: self)
        guard isOpen else { return }
        look = openLook
        opened(true)
    }
    override func viewWillMove(toWindow window: NSWindow?) { super.viewWillMove(toWindow: window); if window == nil { drop.close() } }
}

/// A page with a message box on it: the `/` and `@` menu hangs over the box, and the page is told once a layout has settled where
/// the box came to stand.
class ComposerPage: PaintedView {
    let suggestions: ComposerSuggestions
    /// The sheet the menu hangs over.
    var sheet: NSView? { nil }
    private var settling = false

    init(suggestions: ComposerSuggestions) {
        self.suggestions = suggestions
        super.init(.windowBackgroundColor)
    }
    func settled() {}

    /// Keeps `column` in the middle, `margin` from each side and no wider than the box may be. Told by the page's own size rather than
    /// tied to it: a tie would hold the page, and its window, to the column's greatest width.
    func keep(_ column: NSView, margin: CGFloat) {
        let width = column.widthAnchor.constraint(equalToConstant: 0)
        width.priority = .init(999)
        kept = (width, margin)
        fitColumn()
        NSLayoutConstraint.activate([width, column.centerXAnchor.constraint(equalTo: centerXAnchor)])
    }
    private var kept: (width: NSLayoutConstraint, margin: CGFloat)?
    private func fitColumn() {
        guard let kept else { return }
        kept.width.constant = max(0, min(ComposerMetrics.width, bounds.width - 2 * kept.margin))
    }
    override func setFrameSize(_ size: NSSize) { super.setFrameSize(size); fitColumn() }

    override func layout() {
        super.layout()
        placeSuggestions()
        guard !settling else { return }
        settling = true
        // A field's own height follows its width, a pass later than its frame.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            settling = false
            guard window != nil, bounds.width > 0 else { return }
            placeSuggestions()
            settled()
        }
    }
    private func placeSuggestions() {
        guard !suggestions.isHidden, let sheet else { return }
        let box = sheet.convert(sheet.bounds, to: self), tall = min(suggestions.height, max(0, box.minY - 12))
        let frame = NSRect(x: box.minX, y: box.minY - 6 - tall, width: box.width, height: tall)
        if suggestions.frame != frame { suggestions.frame = frame }
    }
}

/// Views one over another that let through every click not on one of them.
final class ClearStack: NSStackView {
    override func hitTest(_ point: NSPoint) -> NSView? { let hit = super.hitTest(point); return hit === self ? nil : hit }
}
