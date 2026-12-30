import AppKit

/// The person's face and name at the sidebar's foot, or a gear without a GitHub account. Either opens the same menu.
final class SidebarAccountButton: NSButton {
    private let shell: ShellStore
    private let settings: () -> Void
    private let drop = DropPanel()
    /// What the menu hangs from: a list row's height, in from the edge as a row's plate is.
    private let anchor = NSView()
    private let face = PaintedView(Theme.palette.accentBackground.nsColor)
    private let photo = NSImageView(), letter = NSTextField(labelWithString: ""), gear = NSImageView()
    private let name = NSTextField(labelWithString: "")
    private var observing: Observing?

    init(shell: ShellStore, settings: @escaping () -> Void) {
        self.shell = shell
        self.settings = settings
        super.init(frame: .zero)
        title = ""
        isBordered = false
        imagePosition = .noImage
        setButtonType(.momentaryChange)
        refusesFirstResponder = true
        face.layer?.masksToBounds = true
        face.radius = 11
        photo.imageScaling = .scaleAxesIndependently
        photo.fill(face)
        letter.font = .systemFont(ofSize: 13, weight: .medium)
        letter.textColor = Theme.palette.accent.nsColor
        face.addSubview(letter)
        gear.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 17, weight: .regular))
        gear.contentTintColor = Theme.palette.textSecondary.nsColor
        name.font = SidebarMetrics.accountFont
        name.textColor = SidebarPalette.quiet
        name.lineBreakMode = .byTruncatingTail
        [photo, letter, gear, name].forEach { $0.setAccessibilityElement(false) }
        [anchor, face, gear, name].forEach(addSubview)
        setContentHuggingPriority(.init(1), for: .horizontal)
        setContentCompressionResistancePriority(.init(1), for: .horizontal)
        target = self
        action = #selector(pressed)
        for element in [self, cell].compactMap({ $0 as? any NSAccessibilityProtocol }) { element.setAccessibilityHelp(String(localized: "Settings")) }
        observing = Observing { [weak self] in self?.show() }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    isolated deinit { observing?.end() }
    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: VoiceFooterButton.height) }
    /// What is on it is its own to press.
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    override var isHighlighted: Bool { didSet { alphaValue = isHighlighted ? 0.7 : 1 } }

    private func show() {
        let profile = shell.githubProfile, title = profile?.displayName ?? String(localized: "Settings")
        toolTip = title
        describe(title, identifier: "sidebar-account")
        name.stringValue = profile?.displayName ?? ""
        gear.isHidden = profile != nil
        face.isHidden = profile == nil
        photo.image = shell.githubAvatar
        letter.stringValue = shell.githubAvatar == nil ? String((profile?.displayName ?? "").prefix(1)).uppercased() : ""
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let inset = SidebarAccountMenu.inset, middle = bounds.midY
        anchor.frame = NSRect(x: inset, y: middle - SidebarMetrics.rowHeight / 2, width: max(0, bounds.width - inset), height: SidebarMetrics.rowHeight)
        // Match the source list's 10 pt selection inset and 5 pt cell inset.
        let slot = inset + 5 + SidebarMetrics.leading
        face.frame = NSRect(x: slot + (SidebarMetrics.iconSlot - 22) / 2, y: middle - 11, width: 22, height: 22)
        let size = letter.fittingSize
        letter.frame = NSRect(x: 11 - size.width / 2, y: 11 - size.height / 2, width: size.width, height: size.height)
        gear.frame = NSRect(x: slot, y: middle - 12, width: SidebarMetrics.iconSlot, height: 24)
        let words = slot + SidebarMetrics.iconSlot + SidebarMetrics.iconGap + 2, tall = ceil(name.fittingSize.height), room = bounds.width - words
        name.isHidden = room < 34 || name.stringValue.isEmpty
        name.frame = NSRect(x: words, y: middle - tall / 2, width: max(0, room), height: tall)
    }

    @objc private func pressed() {
        if drop.isOpen { return drop.close() }
        drop.open(SidebarAccountMenu(shell: shell, settings: settings, sidebarWidth: superview?.bounds.width ?? bounds.width,
                                     dismiss: { [weak self] in self?.drop.close() }), under: anchor, style: .glass)
        shell.refreshProfile(look: true)
        shell.refreshUsage()
    }
}

final class SidebarAccountMenu: NSView {
    private let settings: () -> Void
    private let dismiss: () -> Void
    private let openURL: (URL) -> Void
    private var rows: [Row] = []
    private var highlighted: Action? { didSet { for row in rows { row.lit = row.shows == highlighted } } }

    static let inset = SidebarRowView.plateInset

    enum Action: String, CaseIterable {
        case settings, mobile

        var title: String {
            switch self {
            case .settings: String(localized: "Settings…")
            case .mobile: String(localized: "Get the mobile app")
            }
        }

        @MainActor var icon: NSImage? {
            let name = switch self {
            case .settings: "gearshape"
            case .mobile: "iphone"
            }
            // Clear the phone's screen layer to keep the outline.
            let ink = SidebarPalette.text2
            let config = NSImage.SymbolConfiguration(pointSize: SidebarMetrics.glyphSide, weight: .regular)
                .applying(.init(paletteColors: self == .mobile ? [ink, .clear] : [ink]))
            return SidebarIcons.symbol(name)?.withSymbolConfiguration(config)
        }
    }

    init(shell: ShellStore, settings: @escaping () -> Void, sidebarWidth: CGFloat = MainWindowMetrics.sidebarIdeal,
         dismiss: @escaping () -> Void = {}, openURL: @escaping (URL) -> Void = { NSWorkspace.shared.open($0) }) {
        self.settings = settings
        self.dismiss = dismiss
        self.openURL = openURL
        super.init(frame: .zero)
        let column = ColumnStack(insets: NSEdgeInsets(top: 5, left: 0, bottom: 5, right: 0))
        rows = Action.allCases.map { action in
            Row(action, hover: { [weak self] inside in
                if inside { self?.highlighted = action } else if self?.highlighted == action { self?.highlighted = nil }
            }, press: { [weak self] in self?.choose(action) })
        }
        rows.forEach { column.add($0) }
        let gap = NSView(), line = NSBox()
        line.boxType = .separator
        line.pin(to: gap, insets: NSEdgeInsets(top: 4, left: 12, bottom: 4, right: 12))
        column.add(gap).heightAnchor.constraint(equalToConstant: 9).isActive = true
        column.add(SidebarUsageRow(shell: shell))
        column.pin(to: self)
        widthAnchor.constraint(equalToConstant: sidebarWidth - 2 * Self.inset).isActive = true
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var acceptsFirstResponder: Bool { true }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); window?.makeFirstResponder(self) }
    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 125: move(1)
        case 126: move(-1)
        case 36, 76: if let highlighted { choose(highlighted) }
        default:
            guard let typed = event.charactersIgnoringModifiers?.lowercased(), !typed.isEmpty, typed.allSatisfy(\.isLetter),
                  let match = Action.allCases.first(where: { $0.title.lowercased().hasPrefix(typed) }) else { return super.keyDown(with: event) }
            highlighted = match
        }
    }

    private func move(_ step: Int) {
        let all = Action.allCases
        let current = highlighted.flatMap { all.firstIndex(of: $0) } ?? (step > 0 ? -1 : 0)
        highlighted = all[(current + step + all.count) % all.count]
    }

    func choose(_ action: Action) {
        dismiss()
        switch action {
        case .settings: settings()
        case .mobile: openURL(MobileAppLink.destination)
        }
    }

    private final class Row: NSButton {
        let shows: Action
        private let hover: (Bool) -> Void, press: () -> Void
        private let plate = PaintedView(), icon = NSImageView(), words: NSTextField
        var lit = false { didSet { plate.color = lit ? SidebarPalette.selection : nil } }

        init(_ action: Action, hover: @escaping (Bool) -> Void, press: @escaping () -> Void) {
            shows = action
            self.hover = hover
            self.press = press
            words = .line(action.title, font: SidebarMetrics.navigationFont)
            super.init(frame: .zero)
            title = ""
            isBordered = false
            imagePosition = .noImage
            setButtonType(.momentaryChange)
            refusesFirstResponder = true
            plate.radius = SidebarMetrics.radius
            icon.image = action.icon
            [icon, words].forEach { $0.setAccessibilityElement(false) }
            [plate, icon, words].forEach(addSubview)
            describe(action == .mobile ? MobileAppLink.title : action.title, identifier: action == .mobile ? "mobile-app-testflight" : "sidebar-\(action.rawValue)")
            target = self
            self.action = #selector(pressed)
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
        }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override var isFlipped: Bool { true }
        // The menu's rows keep their own height; the sidebar's are Finder's.
        override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 34) }
        override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
        override func mouseEntered(with event: NSEvent) { hover(true) }
        override func mouseExited(with event: NSEvent) { hover(false) }
        @objc private func pressed() { press() }
        override func layout() {
            super.layout()
            plate.frame = bounds.insetBy(dx: 5, dy: 0)
            let slot = 10 + SidebarMetrics.leading, tall = ceil(words.fittingSize.height), x = slot + SidebarMetrics.iconSlot + SidebarMetrics.iconGap - 2
            icon.frame = NSRect(x: slot, y: 0, width: SidebarMetrics.iconSlot, height: bounds.height)
            words.frame = NSRect(x: x, y: (bounds.height - tall) / 2, width: max(0, bounds.width - x - 10), height: tall)
        }
    }
}

/// Both usage indicators share one compact row.
final class SidebarUsageRow: NSView {
    let rings: [SidebarUsageRing]

    init(shell: ShellStore) {
        rings = AgentDrivers.all.map { SidebarUsageRing(shell: shell, agent: $0) }
        super.init(frame: .zero)
        let row = NSStackView(views: rings)
        row.spacing = 6
        row.distribution = .fillEqually
        row.pin(to: self, insets: NSEdgeInsets(top: 5, left: 16, bottom: 5, right: 16))
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// What is left of an agent's plan: a ring for its session, and the figure beside it.
final class SidebarUsageRing: NSView {
    let agent: any AgentDriver
    private let shell: ShellStore
    private let ring = Ring()
    private let title = NSTextField.line(font: .systemFont(ofSize: 12, weight: .medium))
    private let figure = NSTextField.line(font: .monospacedDigitSystemFont(ofSize: 11, weight: .regular), color: .secondaryLabelColor)
    private var observing: Observing?

    struct Allowance {
        let title: String
        let remaining: Double
    }

    init(shell: ShellStore, agent: any AgentDriver) {
        self.shell = shell
        self.agent = agent
        super.init(frame: .zero)
        let words = NSStackView(views: [title, figure])
        words.orientation = .vertical
        words.alignment = .leading
        words.spacing = 0
        words.setClippingResistancePriority(.init(1), for: .vertical)
        let row = NSStackView(views: [ring, words])
        row.spacing = 7
        row.detachesHiddenViews = true
        row.pin(to: self)
        heightAnchor.constraint(equalToConstant: 26).isActive = true
        ring.widthAnchor.constraint(equalToConstant: 18).isActive = true
        ring.heightAnchor.constraint(equalToConstant: 18).isActive = true
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        observing = Observing { [weak self] in self?.show() }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    isolated deinit { observing?.end() }
    override func accessibilityChildren() -> [Any]? { [] }

    var allowances: [Allowance] {
        guard let limits = shell.usage?.limits(of: agent.cli) else { return [] }
        var result: [Allowance] = []
        if let session = limits.session {
            result.append(Allowance(title: String(localized: "Session"), remaining: session.remaining))
        }
        if let week = limits.weekly {
            result.append(Allowance(title: String(localized: "Week"), remaining: week.remaining))
        }
        if !result.isEmpty { return result }
        return (limits.scoped ?? []).map {
            Allowance(title: $0.label ?? String(localized: "Model"), remaining: $0.remaining)
        }
    }

    var ringPercentage: Double? { allowances.first?.remaining }

    var details: String {
        let shared = shell.accountUsage(for: agent.cli) != nil
        var parts = [shell.quotaLabel(for: agent.cli)]
        parts += allowances.map { String(localized: "\($0.title) \(Int($0.remaining.rounded()))% left") }
        if let usage = shell.usage?.usage(of: agent.cli) {
            let cost = String(localized: "\(UsageStats.money(usage.cost)) today")
            parts.append(shared ? String(localized: "\(cost) across all accounts") : cost)
        } else if parts.count == 1 {
            parts.append(DashboardUsage.loading(shell) ? String(localized: "Loading usage…") : String(localized: "Usage is unavailable"))
        }
        return parts.joined(separator: " · ")
    }

    private func show() {
        let left = ringPercentage
        title.stringValue = left == nil && shell.accountUsage(for: agent.cli) != nil
            ? String(localized: "All accounts") : shell.quotaLabel(for: agent.cli, compact: true)
        toolTip = details
        ring.isHidden = left == nil
        ring.part = (left ?? 0) / 100
        ring.color = agent.sidebarTint
        ring.lit = (left ?? 100) <= 10 ? Theme.palette.warn.nsColor : agent.sidebarTint
        figure.stringValue = if let first = allowances.first { "\(Int(first.remaining.rounded()))% \(first.title)" }
            else if let usage = shell.usage?.usage(of: agent.cli) { String(localized: "\(UsageStats.money(usage.cost)) today") }
            else { "—" }
        setAccessibilityLabel(details)
    }

    private final class Ring: NSView {
        var part = 0.0 { didSet { needsDisplay = true } }
        var color = NSColor.clear { didSet { needsDisplay = true } }
        var lit = NSColor.clear { didSet { needsDisplay = true } }
        override func draw(_ dirty: NSRect) {
            let line: CGFloat = 2.5, centre = NSPoint(x: bounds.midX, y: bounds.midY), radius = bounds.width / 2 - line / 2
            let track = NSBezierPath(ovalIn: bounds.insetBy(dx: line / 2, dy: line / 2)), arc = NSBezierPath()
            track.lineWidth = line
            color.withAlphaComponent(0.2).setStroke()
            track.stroke()
            guard part > 0 else { return }
            arc.appendArc(withCenter: centre, radius: radius, startAngle: 90, endAngle: 90 - 360 * min(1, part), clockwise: true)
            arc.lineWidth = line
            arc.lineCapStyle = .round
            lit.setStroke()
            arc.stroke()
        }
    }
}
