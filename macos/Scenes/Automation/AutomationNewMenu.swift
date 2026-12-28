import AppKit

/// Create a project run, a terminal schedule or an event pipeline.
final class AutomationNewMenu: NSMenu {
    @MainActor init(model: AutomationViewModel) {
        super.init(title: "")
        autoenablesItems = false
        func add(_ title: String, _ symbol: String, _ kind: AutomationViewModel.NewAutomation, help: String? = nil, identifier: String? = nil) {
            let item = MenuCommand(title, symbol: symbol) { model.create(kind) }
            item.toolTip = help
            item.setAccessibilityIdentifier(identifier)
            addItem(item)
        }
        add(String(localized: "Project Automation"), "checklist", .project, help: String(localized: "Run a task in a new worktree, test the changes and repair failures."), identifier: "automation-new-project")
        add(String(localized: "Scheduled Automation"), "clock", .schedule, help: String(localized: "Start a terminal session on a schedule."))
        add(String(localized: "Event Automation"), "bolt", .event)
        for kind in [Automation.Kind.schedule, .event] {
            let matching = (model.catalog?.templates ?? []).filter { $0.automation.kind == kind }
            guard !matching.isEmpty else { continue }
            addItem(.separator())
            addItem(.sectionHeader(title: kind == .schedule ? String(localized: "Scheduled Templates") : String(localized: "Event Templates")))
            matching.forEach { template in addItem(MenuCommand(template.localizedName) { model.create(from: template) }) }
        }
    }
    @available(*, unavailable) required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}
