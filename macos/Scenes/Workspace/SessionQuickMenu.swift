import AppKit

/// A thin strip of icons down the top right of a session's chat, each named by its tooltip: its worktree in the IDE, Run, its changes, its pull
/// request and each kind of thing its pane has open, all but the first two shown in the pane. It stands in the margin beside the conversation, and is not there
/// when the margin has no room for it (`fits`).
final class SessionQuickMenu: NSView {
    static let width: CGFloat = 40
    /// Its Run and Stop, which only a person or their spoken phrase may press (`AppControl.runsBuild`).
    static let buildIdentifiers: Set<String> = ["session-quick-run", "session-quick-stop"]
    /// Right under the toolbar's Chat button, its middle under the icon's, and as far below the button as it is from the edge: the button ends
    /// `under` over the page. Clear of the conversation, and of its scroll bar's thumb.
    static let trailing: CGFloat = 13, under: CGFloat = 8, top = trailing - under, gap: CGFloat = 8
    private static let inset: CGFloat = 4, ruled: CGFloat = 9

    /// Whether a chat this wide has room for the strip beside the conversation, which stands in its middle.
    static func fits(_ chat: CGFloat) -> Bool {
        (chat - ComposerMetrics.width) / 2 >= width + trailing + gap
    }

    private(set) var model: SessionWorkspaceViewModel
    private let rule = PaintedView(.separatorColor)
    private var rows: [QuickRow] = []
    /// How many rows are over the rule: the IDE and Run.
    private var launches = 0
    private var observing: Observing?

    init(model: SessionWorkspaceViewModel) {
        self.model = model
        super.init(frame: .zero)
        RaisedSheet(flat: true).fill(self)
        addSubview(rule)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityIdentifier("session-quick-menu")
        observing = Observing { [weak self] in self?.update() }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    isolated deinit { observing?.end() }

    /// Another session's, in the same place.
    func show(_ next: SessionWorkspaceViewModel) {
        guard next !== model else { return }
        observing?.end()
        model = next
        observing = Observing { [weak self] in self?.update() }
    }
    override var isFlipped: Bool { true }

    private func update() {
        let model = model, build = model.build
        var launch: [QuickRow.Look] = [], work: [QuickRow.Look] = []
        if let title = model.editorLabel {
            launch.append(.init(id: "editor", title: title, symbol: "arrow.up.forward.app", enabled: model.canOpenExternal))
        }
        if model.showsBuildActions {
            launch.append(build?.running == true
                ? .init(id: "stop", title: String(localized: "Stop"), symbol: "stop.fill")
                : .init(id: "run", title: String(localized: "Run \(model.runScheme)"), symbol: "play.fill",
                        enabled: model.canRun && build?.starting != true && build?.preparing != true))
        }
        work.append(.init(id: "changes", title: String(localized: "Changes"), symbol: WorkspaceTool.changes.symbol, enabled: model.canShowChanges))
        if let number = model.pullRequestNumber {
            work.append(.init(id: "pull-request", title: String(localized: "Pull Request"), symbol: "arrow.triangle.pull", detail: number))
        }
        let looks = launch + work + model.openKinds.map { .init(id: $0.rawValue, title: $0.title, symbol: $0.symbol) }
        launches = launch.count
        rule.isHidden = launch.isEmpty
        if looks.map(\.id) != rows.map(\.look.id) {
            rows.forEach { $0.removeFromSuperview() }
            rows = looks.map { look in QuickRow(look) { [weak self] in self?.press(look.id) } }
            rows.forEach(addSubview)
            invalidateIntrinsicContentSize()
            superview?.needsLayout = true
        } else { zip(rows, looks).forEach { $0.look = $1 } }
        needsLayout = true
    }

    private func press(_ id: String) {
        switch id {
        case "editor": model.openEditor()
        case "stop": Task { [model] in await model.stopBuild() }
        case "run": model.run()
        case "changes": model.openChanges()
        case "pull-request": model.openPullRequest()
        default: PaneKind(rawValue: id).map(model.showOpen)
        }
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: Self.width, height: Self.inset * 2 + CGFloat(rows.count) * QuickRow.height + (launches > 0 ? Self.ruled : 0))
    }
    override func layout() {
        super.layout()
        var y = Self.inset
        for (index, row) in rows.enumerated() {
            if index == launches, launches > 0 {
                rule.frame = NSRect(x: Self.inset + 6, y: y + 4, width: bounds.width - (Self.inset + 6) * 2, height: 1)
                y += Self.ruled
            }
            row.frame = NSRect(x: Self.inset, y: y, width: bounds.width - Self.inset * 2, height: QuickRow.height)
            y += QuickRow.height
        }
    }
}

/// One button of the strip: a symbol, on a soft round fill under the pointer. Its name is its tooltip and what VoiceOver says.
private final class QuickRow: HoverTile {
    struct Look: Equatable { var id: String, title: String, symbol: String, detail: String? = nil, enabled = true }
    static let height: CGFloat = 32
    var look: Look { didSet { if look != oldValue { show() } } }
    private let act: () -> Void
    private let icon = NSImageView()

    init(_ look: Look, act: @escaping () -> Void) {
        self.look = look
        self.act = act
        super.init(radius: Self.height / 2)
        over = Theme.palette.composerFill.nsColor
        refusesFirstResponder = true
        icon.contentTintColor = Theme.palette.textSecondary.nsColor
        icon.setAccessibilityElement(false)
        addSubview(icon)
        show()
    }
    override func press() { act() }
    override func mouseEntered(with event: NSEvent) { if isEnabled { super.mouseEntered(with: event) } }

    private func show() {
        icon.image = NSImage(systemSymbolName: look.symbol, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 14, weight: .regular))
        isEnabled = look.enabled
        icon.alphaValue = look.enabled ? 1 : 0.5
        if !look.enabled, hovering { hover(false) }
        let name = [look.title, look.detail].compactMap { $0 }.joined(separator: " ")
        toolTip = name
        describe(name, identifier: "session-quick-\(look.id)")
    }
    override func layout() {
        super.layout()
        icon.frame = bounds
    }
}
