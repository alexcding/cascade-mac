import AppKit

/// The main window's toolbar as the screen on show describes it; `MainToolbarController` draws it.
/// The toolbar is split where the window is: the sidebar's section, then the screen's, then the
/// context pane's while one is open, each tracking its divider. A screen names its items from its
/// models, and is described again as they change.
@MainActor struct WindowToolbar {
    /// The sidebar's section at its trailing edge, against the divider, the same over every screen while the sidebar is open: New Task.
    var sidebar: [WindowToolbarItem] = []
    /// The sidebar's section after its toggle, in one capsule with it, while the sidebar is open: Search.
    var sidebarLeading: [WindowToolbarItem] = []
    /// The leading edge of the screen's section: its title, or what stands in for one.
    var leading: [WindowToolbarItem] = []
    /// The trailing edge of the screen's section, against the pane's.
    var trailing: [WindowToolbarItem] = []
    /// The context pane's section, from its leading edge: nil on a screen with no pane; beside a
    /// terminal it is there whether the pane is open or collapsed, and always one item (`WindowToolbarItem.paneControls`).
    var pane: [WindowToolbarItem]?

    static var empty: WindowToolbar { WindowToolbar() }
}

@MainActor struct WindowToolbarItem: Identifiable {
    enum Style {
        /// In the toolbar's own glass capsule.
        case glass
        /// Drawn as it is, with no capsule: controls that carry their own shapes.
        case plain
        /// A screen's title: as `plain`, as wide as it asks to be, and cut shorter only where the window has no more room for it.
        case title
        /// The toolbar's own bordered button, a symbol in its capsule, drawn by AppKit in every state
        /// (dimmed while the window is in the background, as the sidebar's toggle beside it is).
        /// `press` is handed the item, for a popover to hang from.
        case button(label: String, symbol: String, help: String, press: (NSToolbarItem) -> Void)
    }
    /// What an item other than a button shows: made once for its `key`, and told how things are each time the toolbar is described.
    struct Content {
        let key: AnyHashable
        let make: @MainActor () -> NSView
        let update: @MainActor (NSView) -> Void
    }

    nonisolated let id: String
    let style: Style
    let content: Content?
    /// Kept when the toolbar is short of room; a title outlasts the controls beside it.
    var priority: NSToolbarItem.VisibilityPriority = .standard
    /// Dimmed and inert while false, as its menu command is.
    var enabled = true

    init<Shown: NSView>(_ id: String, style: Style = .glass, key: AnyHashable = 0, priority: NSToolbarItem.VisibilityPriority = .standard,
                        make: @escaping @MainActor () -> Shown, update: @escaping @MainActor (Shown) -> Void = { _ in }) {
        self.id = id
        self.style = style
        self.priority = priority
        content = Content(key: key, make: make) { if let shown = $0 as? Shown { update(shown) } }
    }

    /// Terminal / Chat: the same switch as the pane's kinds beside it.
    static func agentMode(showsChat: Bool, of owner: AnyHashable, select: @escaping (Bool) -> Void) -> Self {
        Self("agent-mode", style: IconSwitch.isSystems ? .glass : .plain) { AgentModeSwitch() } update: { control in
            control.bar.select = { select($0 == AgentView.chat.id) }
            control.bar.show(AgentView.allCases.map { .init(id: $0.id, title: $0.title, symbol: $0.symbol) }, selection: (showsChat ? AgentView.chat : .terminal).id, of: owner)
        }
    }

    /// A native button: see `Style.button`.
    static func button(_ id: String, label: String, symbol: String, help: String,
                       priority: NSToolbarItem.VisibilityPriority = .standard, press: @escaping (NSToolbarItem) -> Void) -> Self {
        Self(id, style: .button(label: label, symbol: symbol, help: help, press: press), priority: priority)
    }
    private init(_ id: String, style: Style, priority: NSToolbarItem.VisibilityPriority) {
        (self.id, self.style, self.priority, content) = (id, style, priority, nil)
    }

    /// A button that says what it does beside its symbol. `press` is handed it, for a menu to hang from.
    static func words(_ id: String, _ title: String, symbol: String, help: String? = nil, enabled: Bool = true,
                      priority: NSToolbarItem.VisibilityPriority = .standard, press: @escaping (NSView) -> Void) -> Self {
        Self(id, priority: priority) { ToolbarWords(title, symbol: symbol, identifier: id) } update: { button in
            button.press = press
            button.toolTip = help
            button.isEnabled = enabled
        }
    }

    /// The page name, flat at the leading edge: the window's own title is hidden. One view on every screen, told each one's words.
    static func title(_ title: String, project: String? = nil, icon: PageTitle.Icon? = nil, help: String? = nil) -> Self {
        Self("title", style: .title, priority: .high) { PageTitle() } update: { page in
            page.project = project
            page.title = title
            page.icon = icon
            page.toolTip = help
        }
    }

    /// The context pane's buttons, in one item: see `PaneControls`.
    static func paneControls(_ buttons: [PaneControls.Button]) -> Self {
        Self("pane-controls") { PaneControls() } update: { $0.show(buttons) }
    }
}

/// The switch. Our own, before macOS 27, is as far from the divider as the native control stands: 7.5pt, measured, to the item's 4.
private final class AgentModeSwitch: NSView {
    let bar = IconSwitch(label: String(localized: "Terminal / Chat"), identifier: "agent-mode")
    init() {
        super.init(frame: .zero)
        bar.translatesAutoresizingMaskIntoConstraints = false
        addSubview(bar)
        NSLayoutConstraint.activate([bar.leadingAnchor.constraint(equalTo: leadingAnchor), bar.trailingAnchor.constraint(equalTo: trailingAnchor, constant: IconSwitch.isSystems ? 0 : -3.5),
                                     bar.topAnchor.constraint(equalTo: topAnchor), bar.bottomAnchor.constraint(equalTo: bottomAnchor)])
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// A symbol and words in the toolbar's own capsule, the words in regular weight as a menu's are.
private final class ToolbarWords: NSButton {
    var press: (NSView) -> Void = { _ in }
    init(_ words: String, symbol: String, identifier: String) {
        super.init(frame: .zero)
        title = words
        font = .systemFont(ofSize: 13)
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 13, weight: .regular))
        imagePosition = .imageLeading
        imageHugsTitle = true
        bezelStyle = .toolbar
        target = self
        action = #selector(pressed)
        describe(words, identifier: identifier)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    @objc private func pressed() {
        // From the run loop, not from the press: an open menu holds its caller until it closes.
        RunLoop.main.perform(inModes: [.common]) { [weak self] in MainActor.assumeIsolated { if let self { self.press(self) } } }
    }
}

/// What a session's main column shows: its terminal, or its conversation as a chat.
enum AgentView: Hashable, Identifiable, CaseIterable {
    case terminal, chat
    var id: String { self == .terminal ? "terminal" : "chat" }
    var title: String { self == .terminal ? String(localized: "Terminal") : String(localized: "Chat") }
    var symbol: String { self == .terminal ? "terminal" : "bubble.left.and.bubble.right" }
}
