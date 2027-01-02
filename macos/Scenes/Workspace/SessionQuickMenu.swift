import AppKit

/// A thin strip of icons down the top right of a session's chat, each named by its tooltip: its worktree in the IDE, Run, its changes, its pull
/// request and each kind of thing its pane has open, all but the first two shown in the pane. It stands in the margin beside the conversation, and is not there
/// when the margin has no room for it (`fits`).
final class SessionQuickMenu: NSView {
    static let width: CGFloat = 40
    /// Its Run and Stop, which only a person or their spoken phrase may press (`AppControl.runsBuild`).
    static let buildIdentifiers: Set<String> = ["session-quick-run", "session-quick-stop"]
    /// Under the toolbar's pane toggle (`sidebar.right`), its middle under the icon's as far as it stays `trailing` from the chat's edge, clear
    /// of the scroll bar's thumb (`place`); with the pane open, the toggle standing over the pane, at that edge. Always `top` from the page's top,
    /// `below` under where the toolbar's buttons end, `under` over the page (measured, macOS 27.3); where the toggle cannot be found, at the edge.
    /// Clear of the conversation.
    static let trailing: CGFloat = 13, below: CGFloat = 13, under: CGFloat = 8, top = below - under, gap: CGFloat = 8
    private static let inset: CGFloat = 4, ruled: CGFloat = 9

    /// Whether a chat this wide has room for the strip beside the conversation, which stands in its middle: `right` is how far the strip's
    /// leading edge is from the chat's trailing one.
    static func fits(_ chat: CGFloat, right: CGFloat = width + trailing) -> Bool {
        (chat - ComposerMetrics.width) / 2 >= right + gap
    }

    /// Its frame over a chat page `page` of this size, in that page's coordinates: under the toolbar's pane toggle where the window shows it.
    static func place(_ size: NSSize, in page: NSView) -> NSRect { place(size, in: page, at: anchor(in: page)) }

    /// Where the pane toggle is over a page, kept as its middle's distance from the page's right edge and its foot: the button
    /// stands that far from the column's trailing edge whatever the window's width, so a page being resized places the strip
    /// from what was measured, in the same pass. Measured then, it would be a frame late, as the toolbar lays out after the page.
    struct Anchor: Equatable { var fromRight: CGFloat, foot: CGFloat }
    static func anchor(in page: NSView) -> Anchor? {
        guard page.isFlipped, let window = page.window,
              let item = window.toolbar?.items.first(where: { $0.itemIdentifier.rawValue == "pane-controls" })?.view, item.window === window,
              let toggle = toggleIn(item), !toggle.isHiddenOrHasHiddenAncestor else { return nil }
        let under = page.convert(toggle.convert(toggle.bounds, to: nil), from: nil)
        return Anchor(fromRight: page.bounds.width - under.midX, foot: under.maxY)
    }
    static func place(_ size: NSSize, in page: NSView, at anchor: Anchor?) -> NSRect {
        guard let anchor else { return NSRect(x: page.bounds.width - trailing - size.width, y: top, width: size.width, height: size.height) }
        let x = min((page.bounds.width - anchor.fromRight - size.width / 2).rounded(), page.bounds.width - trailing - size.width)
        // The toggle's own frame is its glass's, taller than the symbol's: the strip keeps the toolbar's line whichever button is over it.
        return NSRect(x: x, y: top, width: size.width, height: size.height)
    }
    static let toggleIdentifier = "pane-visibility"
    private static func toggleIn(_ view: NSView) -> NSView? {
        view.accessibilityIdentifier() == toggleIdentifier ? view : view.subviews.lazy.compactMap(toggleIn).first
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
        model.watchChanges(false)
        model = next
        watch()
        observing = Observing { [weak self] in self?.update() }
    }
    /// The model reads the changes only while the strip is in the window. Hidden for want of room it goes on, so a column that slides
    /// past the width does not read them again at each step.
    private func watch() { model.watchChanges(window != nil) }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); watch() }
    override var isFlipped: Bool { true }

    private func update() {
        let model = model, build = model.build
        var launch: [QuickRow.Look] = [], work: [QuickRow.Look] = []
        if let title = model.editorLabel {
            launch.append(.init(id: "editor", title: title, symbol: "arrow.up.forward.app", enabled: model.canOpenExternal, editor: model.editorID ?? ""))
        }
        if model.showsBuildActions {
            launch.append(build?.running == true
                ? .init(id: "stop", title: String(localized: "Stop"), symbol: "stop.fill")
                : .init(id: "run", title: String(localized: "Run \(model.runScheme)"), symbol: "play.fill",
                        enabled: model.canRun && build?.starting != true && build?.preparing != true))
        }
        if model.hasChanges {
            work.append(.init(id: "changes", title: String(localized: "Changes"), symbol: WorkspaceTool.changes.symbol, enabled: model.canShowChanges))
        }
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

    /// Nothing to offer, no strip: it stays in the window, at no size, so it goes on asking whether there are changes.
    override var intrinsicContentSize: NSSize {
        if rows.isEmpty { return .zero }
        return NSSize(width: Self.width, height: Self.inset * 2 + CGFloat(rows.count) * QuickRow.height + (launches > 0 ? Self.ruled : 0))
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
    /// `editor`: the row opens the worktree in that editor, and shows the editor's own icon, as the toolbar's title does (`EditorIcon`).
    struct Look: Equatable { var id: String, title: String, symbol: String, detail: String? = nil, enabled = true, editor: String? = nil }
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
        icon.image = look.editor.map { EditorIcon.image($0.isEmpty ? nil : $0, side: 16) }
            ?? NSImage(systemSymbolName: look.symbol, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 14, weight: .regular))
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
