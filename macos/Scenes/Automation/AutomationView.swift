import SwiftUI

/// Automation: every pipeline as a row of a table across the page, in a section per category under
/// tabs by state and a search, or the open one as a page of its own. The toolbar
/// (`Destination.windowToolbar`) carries the page's name, the way back from a pipeline and New. Webhook forwarding is under Settings → Integrations.
struct AutomationView: View {
    @Bindable var model: AutomationViewModel

    var body: some View {
        Group {
            if model.draft?.kind == .schedule {
                AutomationScheduleEditorView(model: model)
            } else if model.draft != nil {
                AutomationEditorView(model: model)
            } else if model.loading {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                AutomationTablePage(model: model)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // No ground of its own: it stands on the screen column's, as New Session and a project do.
        .accessibilityIdentifier("automation-screen")
        .onAppear { model.setVisible(true) }
        .onDisappear { model.setVisible(false) }
    }
}

/// Back to the table from an open pipeline, its unsaved work kept.
struct AutomationBackButton: View {
    let model: AutomationViewModel
    var body: some View {
        Button { model.close() } label: {
            Label("Automations", systemImage: "chevron.left")
        }
        .help(String(localized: "Back to all automations"))
        .accessibilityIdentifier("automation-back")
    }
}

/// Create a project run, a terminal schedule or an event pipeline.
struct AutomationNewMenu: View {
    let model: AutomationViewModel
    var body: some View {
        let templates = model.catalog?.templates ?? []
        Menu {
            Button("Project Automation", systemImage: "checklist") { model.create(.project) }
                .help("Run a task in a new worktree, test the changes and repair failures.")
                .accessibilityIdentifier("automation-new-project")
            Button("Scheduled Automation", systemImage: "clock") { model.create(.schedule) }
                .help("Start a terminal session on a schedule.")
            Button("Event Automation", systemImage: "bolt") { model.create(.event) }
            ForEach([Automation.Kind.schedule, .event], id: \.self) { kind in
                let matching = templates.filter { $0.automation.kind == kind }
                if !matching.isEmpty {
                    Divider()
                    Section(kind == .schedule ? String(localized: "Scheduled Templates") : String(localized: "Event Templates")) {
                        ForEach(matching) { template in
                            Button(template.localizedName) { model.create(from: template) }
                        }
                    }
                }
            }
        } label: {
            Label("New Automation", systemImage: "plus").labelStyle(.titleAndIcon)
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(String(localized: "New automation"))
        .accessibilityIdentifier("automation-new")
    }
}

/// The table's tabs, above its search: the automations that are on, those that are off, or every
/// one. The chosen tab stands on a soft plate; the others are its quieter text.
private struct AutomationStateTabs: View {
    @Bindable var model: AutomationViewModel

    var body: some View {
        HStack(spacing: 4) {
            ForEach(AutomationStateFilter.allCases, id: \.self) { tab in
                AutomationStateTab(title: tab.title, selected: model.stateFilter == tab) { model.stateFilter = tab }
                    .accessibilityIdentifier("automation-state-\(tab.rawValue)")
            }
        }
        .accessibilityElement(children: .contain)
    }
}

private struct AutomationStateTab: View {
    let title: String
    let selected: Bool
    let select: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: select) {
            Text(title)
                .font(.system(size: 14))
                .foregroundStyle(selected ? Color.primary : hovering ? Theme.ink2 : Theme.ink3)
                .padding(.horizontal, 12).frame(height: 30)
                .background(selected ? Color.primary.opacity(0.06) : .clear, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Every pipeline as a row: what it is called, what sets it off, where, how it last ran and
/// whether it is on. A row opens the pipeline; its menu switches it or deletes it.
private struct AutomationTablePage: View {
    @Bindable var model: AutomationViewModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                AutomationStateTabs(model: model)
                AutomationSearchField(text: Bindable(model).query)
                if model.settings?.paused == true { AutomationPausedNotice(model: model) }
                if let error = model.error {
                    Text(error).font(.system(size: 12.5)).foregroundStyle(Theme.warn).textSelection(.enabled)
                }
                if model.automations.isEmpty && model.newKeys.isEmpty {
                    AutomationEmptyState(model: model)
                } else {
                    table
                }
            }
            .padding(.horizontal, 20).padding(.top, 16).padding(.bottom, 40)
        }
    }

    private var table: some View {
        VStack(spacing: 0) {
            AutomationTableHeader()
            ForEach(model.sections) { section in
                Divider().overlay(Theme.hairline)
                AutomationSectionHeader(title: section.title, count: section.rows.count)
                    .accessibilityIdentifier("automation-section-\(section.id)")
                // A new pipeline is last in its section, where it lands once saved.
                ForEach(section.rows) { row in
                    Divider().overlay(Theme.hairline)
                    AutomationTableRow(model: model, automation: row.automation, newKey: row.isNew ? row.key : nil)
                        .accessibilityIdentifier("automation-row-\(row.key)")
                }
            }
            if model.sections.isEmpty {
                Divider().overlay(Theme.hairline)
                Text(model.query.isEmpty ? model.stateFilter.emptyHint : String(localized: "No automations match “\(model.query)”."))
                    .font(Theme.Typography.emptyHint).foregroundStyle(Theme.ink3)
                    .frame(maxWidth: .infinity).padding(.vertical, 24)
            }
        }
        .background(Color.primary.opacity(0.015), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 1))
        .accessibilityIdentifier("automation-list")
    }
}

/// A category's band across the table: its name and how many of its automations are shown.
private struct AutomationSectionHeader: View {
    let title: String
    let count: Int
    var body: some View {
        HStack(spacing: 6) {
            Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.ink2)
            Text(count, format: .number).font(.system(size: 12)).foregroundStyle(Theme.ink3).monospacedDigit()
            Spacer()
        }
        .padding(.horizontal, 16).frame(height: 30)
        .background(Color.primary.opacity(0.015))
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// The search over the table, under its tabs and across the page.
private struct AutomationSearchField: View {
    @Binding var text: String
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").font(.system(size: 13)).foregroundStyle(Theme.ink3)
            TextField("Search automations", text: $text)
                .textFieldStyle(.plain).font(.system(size: 13)).focused($focused)
                .accessibilityIdentifier("automation-search")
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.ink3)
                }
                .buttonStyle(.plain).help(String(localized: "Clear search"))
            }
        }
        .padding(.horizontal, 12).frame(maxWidth: .infinity).frame(height: 34)
        .background(Color.primary.opacity(0.02), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
            .strokeBorder(focused ? Theme.accent.opacity(0.6) : Theme.hairline, lineWidth: 1))
        .onExitCommand { text = "" }
    }
}

/// The table's columns, shared by its header and every row so they line up.
private enum AutomationColumn {
    static let projects: CGFloat = 130
    static let nextRun: CGFloat = 140
    static let lastRun: CGFloat = 150
    static let status: CGFloat = 90
    static let menu: CGFloat = 28
    static let spacing: CGFloat = 16
}

private struct AutomationTableHeader: View {
    var body: some View {
        HStack(spacing: AutomationColumn.spacing) {
            title("Name").frame(maxWidth: .infinity, alignment: .leading)
            title("Runs").frame(maxWidth: .infinity, alignment: .leading)
            title("Project").frame(width: AutomationColumn.projects, alignment: .leading)
            title("Next Run").frame(width: AutomationColumn.nextRun, alignment: .leading)
            title("Last Run").frame(width: AutomationColumn.lastRun, alignment: .leading)
            title("Status").frame(width: AutomationColumn.status, alignment: .leading)
            Color.clear.frame(width: AutomationColumn.menu, height: 1)
        }
        .padding(.horizontal, 16).frame(height: 36)
        .background(Color.primary.opacity(0.025))
    }

    private func title(_ text: LocalizedStringKey) -> some View {
        Text(text).textCase(.uppercase)
            .font(.system(size: 10.5, weight: .medium)).tracking(0.5)
            .foregroundStyle(Theme.ink3).lineLimit(1)
    }
}

private struct AutomationTableRow: View {
    let model: AutomationViewModel
    let automation: Automation
    /// Set for a new pipeline not saved yet: its row key in place of an id.
    var newKey: String?
    @State private var hovering = false
    @State private var confirmDelete = false

    private var key: String { newKey ?? automation.id }

    private var runType: (symbol: String, label: String) {
        if automation.isProjectRun { return ("checklist", String(localized: "Project automation")) }
        if automation.kind == .schedule { return ("clock", String(localized: "Scheduled terminal session")) }
        return ("bolt", String(localized: "Runs on an event"))
    }

    var body: some View {
        HStack(spacing: AutomationColumn.spacing) {
            HStack(spacing: 8) {
                Image(systemName: runType.symbol)
                    .font(.system(size: 11, weight: .medium)).foregroundStyle(Theme.ink3).frame(width: 14)
                    .help(runType.label).accessibilityLabel(runType.label)
                Text(automation.name.isEmpty ? String(localized: "Untitled automation") : automation.name)
                    .font(.system(size: 13, weight: .medium)).lineLimit(1).truncationMode(.tail)
                if newKey == nil && model.hasUnsavedEdits(automation.id) {
                    Circle().fill(Theme.accent).frame(width: 6, height: 6)
                        .help("Edited, not saved").accessibilityLabel("Edited, not saved")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            cell(automation.kind == .schedule ? automation.schedule.summary : automation.triggerSummary(model.catalog))
                .frame(maxWidth: .infinity, alignment: .leading)
            cell(projects).frame(width: AutomationColumn.projects, alignment: .leading)
            cell(nextRun).frame(width: AutomationColumn.nextRun, alignment: .leading)
            lastRun.frame(width: AutomationColumn.lastRun, alignment: .leading)
            status.frame(width: AutomationColumn.status, alignment: .leading)
            menu.frame(width: AutomationColumn.menu)
        }
        .padding(.horizontal, 16).frame(height: 44)
        .background(hovering ? Color.primary.opacity(0.04) : .clear)
        .contentShape(Rectangle())
        .onTapGesture { model.select(key) }
        .onHover { hovering = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isButton)
        .confirmationDialog("Delete this automation?", isPresented: $confirmDelete) {
            Button("Delete", role: .destructive) { Task { await model.delete(id: automation.id) } }
        } message: {
            Text("Existing Activity entries are kept.")
        }
    }

    private func cell(_ text: String) -> some View {
        Text(text).font(.system(size: 12.5)).foregroundStyle(Theme.ink2)
            .lineLimit(1).truncationMode(.tail)
    }

    /// When a scheduled one that is on runs next; an event one has no next run.
    private var nextRun: String {
        guard automation.kind == .schedule else { return "—" }
        guard let next = automation.nextRun else { return automation.mode == .live ? "—" : String(localized: "Off") }
        guard let date = backendTimestamp(next) else { return next }
        return date.formatted(.dateTime.weekday(.abbreviated).hour().minute())
    }

    private var projects: String {
        if automation.kind == .schedule {
            return model.projects.first { $0.id == automation.schedule.project }?.name ?? "—"
        }
        let ids = automation.trigger.projects
        if ids.isEmpty { return String(localized: "All projects") }
        let names = ids.compactMap { id in model.projects.first { $0.id == id }?.name }
        return names.isEmpty ? String(localized: "\(ids.count) projects") : names.joined(separator: ", ")
    }

    @ViewBuilder private var lastRun: some View {
        if let run = automation.lastRun {
            Label(AutomationStatus.relative(run.finishedAt), systemImage: AutomationStatus.symbol(run.status))
                .font(.system(size: 12.5)).foregroundStyle(AutomationStatus.tint(run.status)).lineLimit(1)
                .help(AutomationStatus.lastRun(run))
        } else {
            cell(newKey == nil ? String(localized: "Never") : "—")
        }
    }

    @ViewBuilder private var status: some View {
        if newKey != nil {
            StatusPill(text: String(localized: "Unsaved"), tone: .accent)
        } else {
            HStack(spacing: 6) {
                Circle().fill(automation.mode == .live ? Theme.success : Theme.ink3).frame(width: 6, height: 6)
                Text(automation.mode == .live ? String(localized: "On") : String(localized: "Off"))
                    .font(.system(size: 12.5)).foregroundStyle(Theme.ink2)
            }
        }
    }

    private var menu: some View {
        Menu {
            Button("Open") { model.select(key) }
            if let newKey {
                Divider()
                Button("Discard", role: .destructive) { model.discard(newKey) }
            } else {
                Button(automation.mode == .live ? String(localized: "Turn Off") : String(localized: "Turn On")) {
                    Task { await model.setMode(automation.mode == .live ? .off : .live, of: automation.id) }
                }
                Divider()
                Button("Delete…", role: .destructive) { confirmDelete = true }
            }
        } label: {
            Image(systemName: "ellipsis").foregroundStyle(Theme.ink3)
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .help(String(localized: "More"))
        .accessibilityIdentifier("automation-row-menu-\(key)")
    }
}

/// Automations were paused with the switch earlier versions had: say so, and offer the way back.
private struct AutomationPausedNotice: View {
    let model: AutomationViewModel
    var body: some View {
        HStack(spacing: 10) {
            Label("Automatic runs are paused. Manual runs are still available.", systemImage: "pause.circle.fill")
                .font(.system(size: 12.5)).foregroundStyle(Theme.warn)
            Spacer()
            Button("Resume") { Task { await model.setPaused(false) } }.controlSize(.small)
                .accessibilityIdentifier("automation-resume")
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(Theme.warn.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

/// No automations yet, under the tabs and the search: a line saying so, then the templates the
/// search matches under their own title, a section per category with its cards side by side. A blank one is New's, in the toolbar.
private struct AutomationEmptyState: View {
    let model: AutomationViewModel
    private let columns = [GridItem(.adaptive(minimum: 260), spacing: 12, alignment: .top)]

    var body: some View {
        let sections = model.templateSections
        VStack(alignment: .leading, spacing: 32) {
            // Only when the list loaded: after a failure the page's error says what happened.
            if model.error == nil {
                Text("No automations yet")
                    .font(Theme.Typography.emptyHint).foregroundStyle(Theme.ink3)
                    .accessibilityIdentifier("automation-empty")
            }
            // The templates are a part of their own, under their own title, not the empty list's.
            if !sections.isEmpty || (!model.query.isEmpty && !(model.catalog?.templates ?? []).isEmpty) {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Templates").font(.system(size: 15, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                    templates(sections)
                }
            }
        }
        .padding(.top, 8)
    }

    private func templates(_ sections: [(id: String, title: String, templates: [AutomationCatalog.Template])]) -> some View {
        VStack(alignment: .leading, spacing: 24) {
            ForEach(sections, id: \.id) { section in
                VStack(alignment: .leading, spacing: 10) {
                    Text(section.title).font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.ink2)
                        .accessibilityAddTraits(.isHeader)
                    LazyVGrid(columns: columns, alignment: .leading, spacing: 12) {
                        ForEach(section.templates) { template in
                            AutomationTemplateCard(category: model.category(of: template), name: template.localizedName,
                                                   summary: template.localizedSummary) {
                                model.create(from: template)
                            }
                            .accessibilityIdentifier("automation-template-\(template.id)")
                        }
                    }
                }
                .accessibilityIdentifier("automation-template-section-\(section.id)")
            }
            if sections.isEmpty {
                Text("No templates match “\(model.query)”.")
                    .font(Theme.Typography.emptyHint).foregroundStyle(Theme.ink3)
            }
        }
    }
}

/// A template as a card: what sets it off as a small kicker, its name, and what it does.
private struct AutomationTemplateCard: View {
    let category: String
    let name: String
    let summary: String
    let open: () -> Void

    var body: some View {
        AutomationCardButton(action: open) {
            VStack(alignment: .leading, spacing: 5) {
                if !category.isEmpty {
                    Text(category.uppercased())
                        .font(.system(size: 10.5, weight: .medium)).tracking(0.4)
                        .foregroundStyle(Theme.ink3).lineLimit(1)
                }
                Text(name).font(.system(size: 13.5, weight: .medium)).lineLimit(1)
                // Two lines kept whatever the summary's length, so the cards of a row are one height.
                Text(summary).font(.system(size: 12)).foregroundStyle(Theme.ink3)
                    .lineLimit(2, reservesSpace: true)
            }
            .padding(.horizontal, 14).padding(.vertical, 11)
        }
    }
}

/// A full-width card with a hairline border that lightens under the pointer.
private struct AutomationCardButton<Label: View>: View {
    let action: () -> Void
    @ViewBuilder let label: () -> Label
    @State private var hovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        Button(action: action) {
            label()
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(hovering ? Color.primary.opacity(0.04) : Color.primary.opacity(0.015), in: shape)
                .overlay(shape.strokeBorder(Theme.hairline, lineWidth: 1))
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

/// A node's kind as a small tinted square: the trigger, a filter or an action.
struct AutomationGlyph: View {
    let symbol: String
    let tone: ThemeTone
    var body: some View {
        Image(systemName: symbol).font(.system(size: 11, weight: .semibold))
            .foregroundStyle(tone.foreground)
            .frame(width: 26, height: 26)
            .background(tone.background, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// How modes, run and step statuses read and look, shared by the list, the dry run and history.
enum AutomationStatus {
    static func tone(_ mode: Automation.Mode) -> ThemeTone {
        switch mode {
        case .off: .neutral
        case .live: .success
        }
    }
    static func symbol(_ status: String) -> String {
        switch status {
        case "passed", "completed": "checkmark.circle.fill"
        case "done": "checkmark.seal.fill"
        case "planned": "arrow.right.circle"
        case "failed", "filtered": "line.3.horizontal.decrease.circle"
        case "skipped": "minus.circle"
        case "cancelled": "stop.circle"
        case "limited": "hourglass"
        case "launching", "running": "clock.arrow.circlepath"
        default: "exclamationmark.triangle.fill"
        }
    }
    static func tint(_ status: String) -> Color {
        switch status {
        case "passed", "completed", "done": Theme.success
        case "planned", "launching", "running": Theme.accent
        case "failed", "filtered", "skipped", "cancelled": Theme.ink3
        default: Theme.warn
        }
    }
    static func title(_ status: String) -> String {
        switch status {
        case "passed": String(localized: "Passed")
        case "failed": String(localized: "Stopped here")
        case "planned": String(localized: "Would run")
        case "done": String(localized: "Done")
        case "skipped": String(localized: "Skipped")
        case "completed": String(localized: "Completed")
        case "filtered": String(localized: "Filtered out")
        case "limited": String(localized: "Rate limited")
        case "launching": String(localized: "Starting the agent")
        case "running": String(localized: "Running")
        case "cancelled": String(localized: "Stopped")
        default: String(localized: "Error")
        }
    }
    static func lastRun(_ run: Automation.RunSummary) -> String {
        "\(title(run.status)) \(relative(run.finishedAt))"
    }
    static func relative(_ timestamp: String) -> String {
        guard let date = backendTimestamp(timestamp) else { return timestamp }
        return RelativeDateTimeFormatter().localizedString(for: date, relativeTo: Date())
    }
}
