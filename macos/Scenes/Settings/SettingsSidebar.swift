import AppKit

/// The Settings window's section list, drawn as the main window's sidebar is (`CocoaSidebar`): a
/// medium source list of the same rows (`SidebarRowView`, `SidebarCellView`), so a section reads as
/// the Dashboard's row does — its height and type, its icon in the sidebar's grey, and the quiet grey
/// selection whether or not the list has the keyboard.
///
/// Both sidebars use the same material under the title bar and start the list below it.
@MainActor final class SettingsSidebar: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    static let sections = SettingsSection.allCases
    let table = NSTableView()
    private let chosen: (SettingsSection) -> Void
    private var updating = false

    init(chosen: @escaping (SettingsSection) -> Void) {
        self.chosen = chosen
        super.init(nibName: nil, bundle: nil)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        table.identifier = .init("settings-sidebar")
        table.setAccessibilityIdentifier("settings-sidebar")
        table.setAccessibilityLabel(String(localized: "Settings"))
        SidebarList.configure(table)
        table.allowsEmptySelection = false
        table.dataSource = self
        table.delegate = self
        let backdrop = SidebarBackdropView(), list = SidebarList.scrollView(table)
        list.translatesAutoresizingMaskIntoConstraints = false
        backdrop.addSubview(list)
        NSLayoutConstraint.activate([
            list.leadingAnchor.constraint(equalTo: backdrop.leadingAnchor), list.trailingAnchor.constraint(equalTo: backdrop.trailingAnchor),
            list.topAnchor.constraint(equalTo: backdrop.safeAreaLayoutGuide.topAnchor), list.bottomAnchor.constraint(equalTo: backdrop.bottomAnchor)])
        view = backdrop
    }

    /// Selects the section's row without reporting it back: the model chose it.
    func show(_ section: SettingsSection) {
        loadViewIfNeeded()
        guard let row = Self.sections.firstIndex(of: section), table.selectedRow != row else { return }
        updating = true
        defer { updating = false }
        table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        table.scrollRowToVisible(row)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { Self.sections.count }
    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat { SidebarMetrics.rowHeight }
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let view = SidebarRowView()
        view.hoverable = Self.sections[row].entry.hoverable
        return view
    }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let identifier = NSUserInterfaceItemIdentifier("settings-section")
        let cell = tableView.makeView(withIdentifier: identifier, owner: self) as? SidebarCellView ?? {
            let cell = SidebarCellView()
            cell.identifier = identifier
            return cell
        }()
        cell.configure(Self.sections[row].entry)
        return cell
    }
    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !updating, Self.sections.indices.contains(table.selectedRow) else { return }
        chosen(Self.sections[table.selectedRow])
    }
}

extension SettingsSection {
    /// The section's row: its symbol and title, set as the main sidebar's Dashboard row is.
    var entry: SidebarEntry { SidebarEntry(id: "settings-section-\(self)", title: title, symbol: symbol) }
    var title: String { String(localized: String.LocalizationValue(rawValue)) }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .notifications: "bell.badge"
        case .terminal: "terminal"
        case .editor: "doc.plaintext"
        case .worktrees: "arrow.triangle.branch"
        case .voice: "waveform"
        case .shortcuts: "keyboard"
        case .remote: "desktopcomputer"
        case .testRunners: "checkmark.diamond"
        case .clis: "puzzlepiece.extension"
        case .accounts: "person.2"
        case .system: "cpu"
        case .activity: "clock"
        }
    }
}
