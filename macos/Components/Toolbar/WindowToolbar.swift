import SwiftUI

/// The main window's toolbar as the screen on show describes it; `MainToolbarController` draws it.
/// The toolbar is split where the window is: the sidebar's section, then the screen's, then the
/// context pane's while one is open, each tracking its divider. A screen names its items from its
/// models, so an item's content stays live without the description being rebuilt.
struct WindowToolbar {
    /// The sidebar's section at its trailing edge, against the divider, the same over every screen while the sidebar is open: New Task.
    var sidebar: [WindowToolbarItem] = []
    /// The sidebar's section after its toggle, in one capsule with it, while the sidebar is open: Search.
    var sidebarLeading: [WindowToolbarItem] = []
    /// The leading edge of the screen's section: its title, or what stands in for one.
    var leading: [WindowToolbarItem] = []
    /// The middle of the screen's section, centred in it however wide its leading and trailing
    /// items are, so it moves with the pane's divider rather than sitting at the window's centre.
    var center: [WindowToolbarItem] = []
    /// The trailing edge of the screen's section, against the pane's.
    var trailing: [WindowToolbarItem] = []
    /// The context pane's section, from its leading edge: nil on a screen with no pane; beside a
    /// terminal it is there whether the pane is open or collapsed, so toggling the pane changes no item.
    var pane: [WindowToolbarItem]?

    static var empty: WindowToolbar { WindowToolbar() }
}

struct WindowToolbarItem: Identifiable {
    enum Style {
        /// In the toolbar's own glass capsule.
        case glass
        /// Drawn as it is, with no capsule: a title, or controls that carry their own shapes.
        case plain
        /// A screen's title: as `plain`, as wide as it asks to be, and cut shorter only where the window has no more room for it.
        case title
        /// Takes whatever width its section leaves: a compact tab bar, which draws its own glass.
        case fill
        /// A choice of one as the system's toolbar item group: segments of symbols while the
        /// section has room, one pop-up button showing the chosen symbol when it is short of it.
        /// AppKit decides which, except for choices that toggle, which are always segments. `selected` and each choice's `enabled` are read as the toolbar is
        /// described. One choice is always selected — AppKit ignores -1 here — unless the choices
        /// `toggle`: then none is while `selected` is -1, and clicking the selected one reports it
        /// again rather than leaving it selected, so the caller can turn it off.
        case picker(label: String, choices: [Choice], selected: Int, toggles: Bool, select: (Int) -> Void)
        /// The toolbar's own bordered button, a symbol in its capsule, drawn by AppKit in every state
        /// (dimmed while the window is in the background, as the sidebar's toggle beside it is).
        /// `press` is handed the item, for a popover to hang from.
        case button(label: String, symbol: String, help: String, press: (NSToolbarItem) -> Void)
    }

    struct Choice {
        let title: String
        let symbol: String
        var enabled = true
        /// A toggling picker's symbol in this colour while selected, where the toolbar's own
        /// selected tint washes it out; nil keeps the toolbar's.
        var selectedColor: NSColor? = nil
    }

    let id: String
    let style: Style
    let content: AnyView
    /// Kept when the toolbar is short of room; a title outlasts the controls beside it.
    var priority: NSToolbarItem.VisibilityPriority = .standard
    /// A native button's: dimmed and inert while false, as its menu command is.
    var enabled = true
    /// Drawn in one glass capsule with the item before it, as a group of two buttons, rather than
    /// a capsule of its own.
    var joinsPrevious = false

    init<Content: View>(_ id: String, style: Style = .glass, priority: NSToolbarItem.VisibilityPriority = .standard,
                        @ViewBuilder content: () -> Content) {
        self.id = id
        self.style = style
        self.priority = priority
        self.content = AnyView(content())
    }

    /// Terminal / Chat: the same switch as the review bar's Changes / History, its chosen side glass.
    static func agentMode(showsChat: Bool, select: @escaping (Bool) -> Void) -> Self {
        Self("agent-mode", style: .plain) {
            SegmentedPicker(title: String(localized: "Terminal / Chat"), options: AgentView.allCases, label: \.title, symbol: \.symbol,
                            selection: Binding(get: { showsChat ? .chat : .terminal }, set: { select($0 == .chat) }))
                // As far from the divider as the native control stood: 7.5pt, measured, to the item's 4.
                .padding(.trailing, 3.5)
        }
    }

    /// A choice of one that collapses to a pop-up button when short of room. A different set of
    /// choices rebuilds the toolbar itself, so the id can stay the same.
    static func picker(_ id: String, label: String, choices: [Choice], selected: Int, toggles: Bool = false,
                       priority: NSToolbarItem.VisibilityPriority = .standard, select: @escaping (Int) -> Void) -> Self {
        Self(id, style: .picker(label: label, choices: choices, selected: selected, toggles: toggles, select: select),
             priority: priority) { EmptyView() }
    }

    /// A native button: see `Style.button`.
    static func button(_ id: String, label: String, symbol: String, help: String,
                       priority: NSToolbarItem.VisibilityPriority = .standard, press: @escaping (NSToolbarItem) -> Void) -> Self {
        Self(id, style: .button(label: label, symbol: symbol, help: help, press: press), priority: priority) { EmptyView() }
    }

    /// The page name, flat at the leading edge: the window's own title is hidden.
    static func title(_ title: String) -> Self {
        Self("title", style: .title, priority: .high) { PageTitle(title: title) }
    }
}

/// What a session's main column shows: its terminal, or its conversation as a chat.
enum AgentView: Hashable, Identifiable, CaseIterable {
    case terminal, chat
    var id: Self { self }
    var title: String { self == .terminal ? String(localized: "Terminal") : String(localized: "Chat") }
    var symbol: String { self == .terminal ? "terminal" : "bubble.left.and.bubble.right" }
}
