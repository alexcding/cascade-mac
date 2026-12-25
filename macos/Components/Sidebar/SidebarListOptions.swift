import AppKit

/// How Tasks and each paired Mac's section list their sessions and chats, chosen in the menu beside a heading.
/// One for them all, but for the projects picked, which are each Mac's own (`SidebarOrder.remoteOnly`). The window's own
/// preferences stay in `SidebarOrder`. The backend receives the resulting row IDs for paired devices.
struct SidebarListOptions: Codable, Equatable {
    enum Sort: String, Codable, CaseIterable {
        /// As dragged, then as created.
        case manual
        /// Waiting on the person, then at work, then the rest by when they were last active.
        case priority
        case created

        /// "activity" was an order of its own once, which Priority's is but for what comes first.
        init(from decoder: any Decoder) throws {
            let value = try decoder.singleValueContainer().decode(String.self)
            self = Self(rawValue: value) ?? (value == "activity" ? .priority : .manual)
        }
    }

    /// Each project a folder of its sessions, and the chats in one of their own; otherwise listed as they are.
    var groupsProjects = true, groupsChats = true
    var sort = Sort.manual
    /// Projects by their last activity rather than as dragged.
    var projectsByActivity = false
    /// The projects listed, by id, the chats as `SidebarEntry.chatsID`; nil for all of them.
    var only: Set<String>?
    /// Only this agent's.
    var cli: String?
    /// Only what was active in as many days.
    var days: Int?
    var hidesEmptyProjects = false
    /// A session's name with what it is at under it, rather than its name alone.
    var twoLines = false

    /// Some may be left out, which the heading's button says for as long as it is so.
    var filters: Bool { only != nil || cli != nil || days != nil }
    /// Whether anything may be missing from the list, which the row shown never is.
    var leavesOut: Bool { filters || hidesEmptyProjects }
    /// Whether when each was last active is needed to list them.
    var readsActivity: Bool { sort == .priority || projectsByActivity || days != nil }

    /// The earliest activity `days` lists.
    func since(_ now: Date) -> Date? { days.map { now.addingTimeInterval(-Double($0) * 86_400) } }
    func allows(_ id: String) -> Bool { only?.contains(id) ?? true }

    /// With `id` picked or let go: the first picked leaves the others out, and with none left all are listed.
    func toggling(_ id: String) -> Self {
        var next = self
        var ids = only ?? []
        if ids.remove(id) == nil { ids.insert(id) }
        next.only = ids.isEmpty ? nil : ids
        return next
    }

    func with(_ change: (inout Self) -> Void) -> Self { var next = self; change(&next); return next }
}

/// The menu beside the Tasks heading, or a paired Mac's. Each item holds the options as they are once it is chosen.
@MainActor final class SidebarListMenu: NSObject {
    private let options: SidebarListOptions
    private let onChoose: (SidebarListOptions) -> Void

    init(_ options: SidebarListOptions, onChoose: @escaping (SidebarListOptions) -> Void) {
        self.options = options
        self.onChoose = onChoose
    }

    /// `projects`: those the section can list. The menu keeps its maker, which its items report to.
    func menu(projects: [(id: String, name: String)]) -> NSMenu {
        let menu = NSMenu()
        submenu(String(localized: "Group By"), "folder", in: menu) { group in
            add(String(localized: "Projects"), options.groupsProjects, to: group) { $0.groupsProjects.toggle() }
            add(String(localized: "Chats"), options.groupsChats, to: group) { $0.groupsChats.toggle() }
        }
        submenu(String(localized: "Sort By"), "arrow.up.arrow.down", in: menu) { sort in
            sort.addItem(.sectionHeader(title: String(localized: "Sessions")))
            for (value, title) in [(SidebarListOptions.Sort.manual, String(localized: "Manual Order")), (.priority, String(localized: "Priority")),
                                   (.created, String(localized: "Date Created"))] {
                let item = add(title, options.sort == value, to: sort) { $0.sort = value }
                if value == .priority { item.subtitle = String(localized: "Waiting for you, working, then the most recent") }
            }
            if options.groupsProjects {
                sort.addItem(.sectionHeader(title: String(localized: "Projects")))
                add(String(localized: "Manual Order"), !options.projectsByActivity, to: sort) { $0.projectsByActivity = false }
                add(String(localized: "Last Activity"), options.projectsByActivity, to: sort) { $0.projectsByActivity = true }
            }
        }
        menu.addItem(.separator())
        submenu(String(localized: "Filter"), "line.3.horizontal.decrease", in: menu) { filter in
            submenu(String(localized: "Project"), nil, in: filter) { list in
                add(String(localized: "All Projects"), options.only == nil, to: list) { $0.only = nil }
                list.addItem(.separator())
                for (id, name) in projects + [(SidebarEntry.chatsID, String(localized: "Chats"))] { add(name, options.only?.contains(id) == true, to: list) { $0 = $0.toggling(id) } }
            }
            submenu(String(localized: "Agent"), nil, in: filter) { agents in
                add(String(localized: "All Agents"), options.cli == nil, to: agents) { $0.cli = nil }
                agents.addItem(.separator())
                for agent in SessionAgent.allCases {
                    guard let driver = agent.driver else { continue }
                    add(driver.name, options.cli == agent.rawValue, to: agents) { $0.cli = agent.rawValue }
                }
            }
            filter.addItem(.sectionHeader(title: String(localized: "Last Activity")))
            for (days, title) in [(nil, String(localized: "Any Time")), (1, String(localized: "Past Day")), (3, String(localized: "Past 3 Days")),
                                  (7, String(localized: "Past 7 Days")), (30, String(localized: "Past 30 Days"))] as [(Int?, String)] {
                add(title, options.days == days, to: filter) { $0.days = days }
            }
            filter.addItem(.separator())
            let clear = add(String(localized: "Clear Filters"), false, to: filter) { $0.only = nil; $0.cli = nil; $0.days = nil }
            if !options.filters { clear.action = nil }
        }
        if options.groupsProjects {
            add(String(localized: "Hide Empty Projects"), options.hidesEmptyProjects, to: menu) { $0.hidesEmptyProjects.toggle() }
        }
        menu.addItem(.separator())
        add(String(localized: "Single Line"), !options.twoLines, to: menu) { $0.twoLines = false }
        add(String(localized: "Two Lines"), options.twoLines, to: menu) { $0.twoLines = true }
        return menu
    }

    private func submenu(_ title: String, _ symbol: String?, in menu: NSMenu, fill: (NSMenu) -> Void) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.image = symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
        let child = NSMenu(title: title)
        fill(child)
        item.submenu = child
        menu.addItem(item)
    }

    @discardableResult
    private func add(_ title: String, _ on: Bool, to menu: NSMenu, change: (inout SidebarListOptions) -> Void) -> NSMenuItem {
        let item = Item(title: title, action: #selector(choose(_:)), keyEquivalent: "")
        item.target = self
        item.maker = self
        item.options = options.with(change)
        item.state = on ? .on : .off
        menu.addItem(item)
        return item
    }

    @objc private func choose(_ sender: NSMenuItem) {
        guard let next = (sender as? Item)?.options, next != options else { return }
        onChoose(next)
    }

    /// Holds its target, which a menu item does not.
    private final class Item: NSMenuItem {
        var options: SidebarListOptions?
        var maker: SidebarListMenu?
    }
}
