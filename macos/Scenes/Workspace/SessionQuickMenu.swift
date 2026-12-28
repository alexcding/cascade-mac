import AppKit

/// A glass card at the top right of a session's chat: its worktree in the IDE, Run, its changes and its pull
/// request, the last two opened in the pane. It stands in the margin beside the conversation, and is not there
/// when the margin has no room for it (`fits`).
final class SessionQuickMenu: NSView {
    static let width: CGFloat = 204
    /// Its Run and Stop, which only a person or their spoken phrase may press (`AppControl.runsBuild`).
    static let buildIdentifiers: Set<String> = ["session-quick-run", "session-quick-stop"]
    /// Clear of the conversation's scroll bar, and of the conversation.
    static let trailing: CGFloat = 18, gap: CGFloat = 8, top: CGFloat = 12
    private static let inset: CGFloat = 6, ruled: CGFloat = 11

    /// Whether a chat this wide has room for the card beside the conversation, which stands in its middle.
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
        ComposerGlass(radius: 18, faint: false).fill(self)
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
        let looks = launch + work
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
        default: model.openPullRequest()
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
                rule.frame = NSRect(x: Self.inset + 8, y: y + 5, width: bounds.width - (Self.inset + 8) * 2, height: 1)
                y += Self.ruled
            }
            row.frame = NSRect(x: Self.inset, y: y, width: bounds.width - Self.inset * 2, height: QuickRow.height)
            y += QuickRow.height
        }
    }
}

/// One line of the card: a symbol and a name, on a soft fill under the pointer.
private final class QuickRow: HoverTile {
    struct Look: Equatable { var id: String, title: String, symbol: String, detail: String? = nil, enabled = true }
    static let height: CGFloat = 28
    var look: Look { didSet { if look != oldValue { show() } } }
    private let act: () -> Void
    private let icon = NSImageView()
    private let words = NSTextField.line(font: .systemFont(ofSize: 13)), detail = NSTextField.line(font: .systemFont(ofSize: 13), color: Theme.palette.textSecondary.nsColor)

    init(_ look: Look, act: @escaping () -> Void) {
        self.look = look
        self.act = act
        super.init(radius: 12)
        over = Theme.palette.composerFill.nsColor
        refusesFirstResponder = true
        words.lineBreakMode = .byTruncatingMiddle
        icon.contentTintColor = Theme.palette.textSecondary.nsColor
        for part in [icon, words, detail] { part.setAccessibilityElement(false); addSubview(part) }
        show()
    }
    override func press() { act() }
    override func mouseEntered(with event: NSEvent) { if isEnabled { super.mouseEntered(with: event) } }

    private func show() {
        icon.image = NSImage(systemSymbolName: look.symbol, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 12, weight: .regular))
        words.stringValue = look.title
        detail.stringValue = look.detail ?? ""
        detail.isHidden = look.detail == nil
        isEnabled = look.enabled
        for part in [icon, words, detail] { part.alphaValue = look.enabled ? 1 : 0.5 }
        if !look.enabled, hovering { hover(false) }
        toolTip = look.title
        describe([look.title, look.detail].compactMap { $0 }.joined(separator: " "), identifier: "session-quick-\(look.id)")
        needsLayout = true
    }
    override func layout() {
        super.layout()
        icon.frame = NSRect(x: 8, y: 0, width: 18, height: bounds.height)
        let end = detail.isHidden ? 0 : ceil(detail.fittingSize.width), tall = ceil(words.fittingSize.height), y = (bounds.height - tall) / 2
        detail.frame = NSRect(x: bounds.width - 8 - end, y: y, width: end, height: tall)
        words.frame = NSRect(x: 32, y: y, width: max(0, bounds.width - 40 - (end > 0 ? end + 8 : 0)), height: tall)
    }
}
