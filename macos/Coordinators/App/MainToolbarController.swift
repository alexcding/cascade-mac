import AppKit
import Observation

/// Draws the main window's toolbar from the description the screen on show gives
/// (`AppCoordinator.windowToolbar`). The toolbar is split where the window is: the sidebar's
/// section, the screen's, and beside a terminal the context pane's, each tracking its divider in
/// `MainSplitViewController`. The description is read under
/// observation, so anything it reads redraws the toolbar, and an item's content is told how things
/// are on every pass rather than only when the set of items changes.
///
/// A changed set of items is edited in place (`edit(to:)`): only the run of items that changed is
/// taken out and put in, so the rest — the title, the agent's controls — keep their places as the
/// pane's section adds or drops its tabs. A new toolbar is made only when the window holds another. Items whose set stays the same are updated in place,
/// never rebuilt, so the state inside them (a focused field, an open menu) survives.
@MainActor final class MainToolbarController: NSObject, NSToolbarDelegate {
    /// The window the toolbar is installed in; each new toolbar replaces the last in it.
    weak var window: NSWindow? {
        didSet { window?.toolbar = toolbar }
    }
    private(set) var toolbar = NSToolbar()
    private let describe: () -> WindowToolbar
    private var current = WindowToolbar.empty
    private var identifiers: [NSToolbarItem.Identifier] = []
    private var hosts: [String: ItemHost] = [:]
    /// Each native button's item, and what a press does: updated in place as the toolbar is described.
    private var buttons: [String: (item: NSToolbarItem, symbol: String, press: (NSToolbarItem) -> Void)] = [:]

    init(describe: @escaping () -> WindowToolbar) {
        self.describe = describe
        super.init()
        observe()
    }

    private func observe() {
        let next = withObservationTracking { describe() } onChange: { [weak self] in
            Task { @MainActor in self?.observe() }
        }
        apply(next)
    }

    private func apply(_ next: WindowToolbar) {
        current = next
        let identifiers = Self.identifiers(for: next)
        if identifiers != self.identifiers, !canEdit {
            self.identifiers = identifiers
            install()
            return
        }
        if identifiers != self.identifiers { edit(to: identifiers) }
        for item in allItems(next) { refresh(item) }
    }

    /// Whether the toolbar on the window holds the items this controller last described, so a
    /// change can be made to it in place.
    private var canEdit: Bool { window?.toolbar === toolbar && toolbar.items.map(\.itemIdentifier) == identifiers }

    /// Takes out and puts in only the run of items that changed, keeping every item either side.
    /// A new toolbar re-lays out every item: the pane opening or shutting, which adds or drops its
    /// tabs, jolted the whole bar, title and agent controls included.
    private func edit(to next: [NSToolbarItem.Identifier]) {
        let old = identifiers
        var prefix = 0
        while prefix < min(old.count, next.count), old[prefix] == next[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < min(old.count, next.count) - prefix, old[old.count - 1 - suffix] == next[next.count - 1 - suffix] { suffix += 1 }
        // Allowed before they are asked for: the toolbar only inserts what its delegate allows.
        identifiers = next
        for index in stride(from: old.count - suffix - 1, through: prefix, by: -1) {
            forget(toolbar.items[index].itemIdentifier)
            toolbar.removeItem(at: index)
        }
        for index in prefix..<(next.count - suffix) { toolbar.insertItem(withItemIdentifier: next[index], at: index) }
    }

    /// Drops what this controller kept for an item taken out of the toolbar.
    private func forget(_ identifier: NSToolbarItem.Identifier) {
        let id = identifier.rawValue
        hosts[id] = nil
        buttons[id] = nil
    }

    /// A fresh toolbar with the current items, made by the delegate from `current`.
    private func install() {
        hosts = [:]
        buttons = [:]
        // Its own identifier: toolbars sharing one keep their items in step, and the old one may
        // not be gone yet.
        let toolbar = NSToolbar(identifier: "CascadeMain.\(UUID().uuidString)")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        self.toolbar = toolbar
        window?.toolbar = toolbar
    }

    /// The sidebar's section, then the screen's — its leading items, a flexible space, its trailing items — then the pane's. Two glass items side
    /// by side get a space between them, or AppKit would draw them in one capsule, unless the second
    /// `joinsPrevious`; the sidebar's toggle and its first leading item (Search) always share one.
    /// Anything else sits at the toolbar's own spacing. A title takes its section's slack itself.
    private static func identifiers(for toolbar: WindowToolbar) -> [NSToolbarItem.Identifier] {
        func run(_ items: [WindowToolbarItem]) -> [NSToolbarItem.Identifier] {
            items.enumerated().flatMap { index, item in
                (index > 0 && item.glass && items[index - 1].glass && !item.joinsPrevious ? [.space] : []) + [NSToolbarItem.Identifier(item.id)]
            }
        }
        // The sidebar's section holds its toggle after the traffic lights, its leading items beside the
        // toggle in the one capsule (two bordered items side by side share one), and its other items
        // at its trailing edge, against the divider, the same over every screen.
        var identifiers: [NSToolbarItem.Identifier] = [.sidebarToggle] + run(toolbar.sidebarLeading)
        identifiers += [.flexibleSpace] + run(toolbar.sidebar) + [.sidebarTrackingSeparator]
        identifiers += run(toolbar.leading)
        // A title takes the room its section has left, so nothing is needed after it.
        if !toolbar.leading.contains(where: \.takesRoom) { identifiers.append(.flexibleSpace) }
        identifiers += run(toolbar.trailing)
        if let pane = toolbar.pane {
            identifiers.append(.inspectorTrackingSeparator)
            identifiers.append(.flexibleSpace)
            // The pane's items, its own toggle among them at the window's edge (`SessionWorkspaceToolbar`).
            identifiers += run(pane)
        }
        return identifiers
    }

    private func allItems(_ toolbar: WindowToolbar) -> [WindowToolbarItem] {
        toolbar.sidebarLeading + toolbar.sidebar + toolbar.leading + toolbar.trailing + (toolbar.pane ?? [])
    }

    private func refresh(_ item: WindowToolbarItem) {
        switch item.style {
        case .button(let label, let symbol, let help, let press):
            guard let button = buttons[item.id] else { break }
            Self.configure(button.item, label: label, symbol: button.symbol == symbol ? nil : symbol, help: help)
            if button.item.isEnabled != item.enabled { button.item.isEnabled = item.enabled }
            buttons[item.id] = (button.item, symbol, press)
        case .glass, .plain, .title: item.content.map { hosts[item.id]?.show($0) }
        }
    }

    /// A native button's label and tooltip, and its symbol when it is a new one; each set only when
    /// changed, so the item does not redraw for nothing.
    private static func configure(_ item: NSToolbarItem, label: String, symbol: String?, help: String) {
        if item.label != label { item.label = label }
        if item.toolTip != help { item.toolTip = help }
        if let symbol { item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label) }
    }

    @objc private func buttonPressed(_ sender: NSToolbarItem) {
        buttons[sender.itemIdentifier.rawValue]?.press(sender)
    }

    // MARK: NSToolbarDelegate

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { identifiers }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { identifiers }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        if identifier == .sidebarToggle { return sidebarToggleItem() }
        guard let spec = allItems(current).first(where: { $0.id == identifier.rawValue }) else { return nil }
        let item: NSToolbarItem
        switch spec.style {
        case .button(let label, let symbol, let help, let press):
            item = NSToolbarItem(itemIdentifier: identifier)
            Self.configure(item, label: label, symbol: symbol, help: help)
            item.isBordered = true
            item.target = self
            item.action = #selector(buttonPressed(_:))
            // Enabled as the description says, not by AppKit's validation of the action.
            item.autovalidates = false
            item.isEnabled = spec.enabled
            buttons[spec.id] = (item, symbol, press)
        case .glass, .plain, .title:
            guard let content = spec.content else { return nil }
            item = NSToolbarItem(itemIdentifier: identifier)
            let host: ItemHost
            if case .title = spec.style { host = TitleRoom() } else { host = ItemHost() }
            host.show(content)
            item.view = host
            // Glass is the toolbar's own capsule; a plain item draws its own shapes.
            if case .glass = spec.style {} else { item.isBordered = false }
            hosts[spec.id] = host
        }
        item.visibilityPriority = spec.priority
        return item
    }

    /// The sidebar's toggle, as the system's item is but drawn in the capsule it shares with the
    /// items after it. It goes to the window's split view controller itself, whatever has the
    /// keyboard, and up the responder chain only before the window has one.
    private func sidebarToggleItem() -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: .sidebarToggle)
        item.label = String(localized: "Toggle Sidebar")
        item.toolTip = item.label
        item.target = window?.contentViewController as? NSSplitViewController
        item.image = NSImage(systemSymbolName: "sidebar.left", accessibilityDescription: item.label)
        item.action = #selector(NSSplitViewController.toggleSidebar(_:))
        item.isBordered = true
        item.visibilityPriority = .high
        return item
    }
}

/// An item's place in the toolbar, holding what it shows. Another workspace's toolbar can have the same items, and AppKit keeps an
/// item across the switch: content made for another key is a new view, and the last one's leaves with its models.
private class ItemHost: NSView {
    private var key: AnyHashable?
    private(set) var shown: NSView?

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ content: WindowToolbarItem.Content) {
        if key != content.key || shown == nil {
            key = content.key
            shown?.removeFromSuperview()
            let next = content.make()
            next.translatesAutoresizingMaskIntoConstraints = false
            addSubview(next)
            shown = next
            pin(next)
        }
        shown.map(content.update)
    }
    fileprivate func pin(_ view: NSView) {
        NSLayoutConstraint.activate([view.leadingAnchor.constraint(equalTo: leadingAnchor), view.trailingAnchor.constraint(equalTo: trailingAnchor),
                                     view.topAnchor.constraint(equalTo: topAnchor), view.bottomAnchor.constraint(equalTo: bottomAnchor)])
    }
}

/// A title's place in the toolbar: all the room its section has left, the title at its start as wide as it is and
/// cut only past the end. An item as wide as its title goes to the overflow menu when it does not fit, and one the
/// toolbar may squeeze shares the free room with the space after it, cut with half of that still empty.
private final class TitleRoom: ItemHost {
    override init() {
        super.init()
        NSLayoutConstraint.activate([widthAnchor.constraint(greaterThanOrEqualToConstant: 60), widthAnchor.constraint(lessThanOrEqualToConstant: 10_000)])
        setContentHuggingPriority(.init(1), for: .horizontal)
    }
    override func pin(_ title: NSView) {
        NSLayoutConstraint.activate([title.leadingAnchor.constraint(equalTo: leadingAnchor), title.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
                                     title.topAnchor.constraint(equalTo: topAnchor), title.bottomAnchor.constraint(equalTo: bottomAnchor)])
    }

    /// Past the title the toolbar is empty, and the window is dragged by it.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }
}

private extension NSToolbarItem.Identifier {
    static let sidebarToggle = Self("sidebar-toggle")
}

private extension WindowToolbarItem {
    /// Whether it takes the room its section has left, so no space is needed after it.
    var takesRoom: Bool { if case .title = style { true } else { false } }
    /// Drawn in the toolbar's own capsule.
    var glass: Bool {
        switch style {
        case .glass, .button: true
        case .plain, .title: false
        }
    }
}
