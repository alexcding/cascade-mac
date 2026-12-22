import Foundation
import SwiftUI

/// Projects' home. A tab bar (`PillTabs`) at the top of the page picks what the page lists: Overview,
/// the totals across every project and a table with one row per project, whose name opens that
/// project's page; Tickets, every ticket; Board, the picked project's Jira sprint board.
struct ProjectsHomeView: View {
    @Bindable var model: ProjectsHomeViewModel
    let shell: ShellStore
    /// Below this width the totals pair up.
    private static let splitWidth: CGFloat = 900
    @State private var width: CGFloat = 1200

    var body: some View {
        Group {
            if model.tab == .board {
                // The board fills the page rather than scrolling with it: each column scrolls on its own.
                VStack(alignment: .leading, spacing: 0) {
                    tabBar
                    boardPage
                }
                .padding(.horizontal, 28).padding(.top, 12).padding(.bottom, 20)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        tabBar
                        if let error = model.navigation.error { warning(error) }
                        if model.tab == .tickets {
                            DashboardTicketsPage(model: model)
                        } else {
                            if let error = model.prs.error { warning(error, retry: true) }
                            if model.prs.unreachable { warning(String(localized: "GitHub is not answering. Showing saved pull requests.")) }
                            ForEach(Array(model.prs.warnings.enumerated()), id: \.offset) { _, value in warning(value) }
                            if model.prs.updated == nil {
                                Text(model.prs.loading ? String(localized: "Loading pull requests…") : String(localized: "Connect to load pull requests.")).foregroundStyle(.secondary)
                            } else {
                                overview
                            }
                        }
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
                    // The page inset lives inside the scroll view, so its scroller runs down the window's edge.
                    .padding(.horizontal, 28).padding(.top, 12).padding(.bottom, 40)
                }
            }
        }
        .accessibilityIdentifier("native-dashboard")
        .onDisappear(perform: model.cancelActions)
    }

    /// The tabs, and at their end the project every tab narrows to.
    private var tabBar: some View {
        PillTabs(values: model.tabs, selection: model.tab,
                 title: \.title, id: "dashboard-tabs") { model.selectTab($0) } trailing: {
            DashboardProjectTag(projects: model.prs.projects, selection: model.project,
                                id: "dashboard-project") { model.selectProject($0) }
                .disabled(model.prs.projects.isEmpty)
        }
        .padding(.bottom, 20)
    }

    // MARK: Board

    /// The picked project's sprint board, the whole team's, to move and assign; with no project
    /// picked, or one without a board, the projects that have one.
    @ViewBuilder private var boardPage: some View {
        if let board = model.board {
            HStack(alignment: .center, spacing: 12) {
                BoardFilters(board: board)
                Spacer(minLength: 12)
                if let sprint = board.sprintTitle {
                    Text(sprint).font(.system(size: 12)).foregroundStyle(Theme.ink3).lineLimit(1)
                }
                DashboardRefreshButton(name: String(localized: "Sprint board"), id: "board", busy: board.loading, action: board.reload)
            }
            .padding(.bottom, 20)
            WebBoardView(model: board).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .accessibilityIdentifier("dashboard-board")
                .onDisappear(perform: board.cancelActions)
        } else {
            let projects = model.prs.projects.filter { model.boardProjectIDs.contains($0.id) }
            VStack(alignment: .leading, spacing: 12) {
                Text(model.projectShowsBoard ? String(localized: "Connect to load the board.")
                     : model.project != nil ? String(localized: "This project has no sprint board. Turn on Show board in its Settings.")
                     : String(localized: "Pick a project to see its sprint board."))
                    .font(.system(size: 13)).foregroundStyle(Theme.ink3)
                if !model.projectShowsBoard {
                    FlowRow(spacing: 4, lineSpacing: 6) {
                        ForEach(projects) { project in
                            DashboardChip(title: project.name, count: nil, active: false,
                                          id: "dashboard-board-project-\(project.id)") { model.selectProject(project.id) }
                        }
                    }
                }
            }
            .padding(.top, 4)
        }
    }

    // MARK: Overview

    /// Every project at a glance: the totals across them, then one row each.
    @ViewBuilder private var overview: some View {
        let all = model.projectSummaries
        let projects = model.project.map { id in all.filter { $0.id == id } } ?? all
        if all.isEmpty {
            // Usage is the agents', not a project's: it shows before there is a project too.
            VStack(alignment: .leading, spacing: 24) {
                DashboardUsageSection(shell: shell)
                noProjects
            }
        } else {
            VStack(alignment: .leading, spacing: 24) {
                totals(projects)
                DashboardUsageSection(shell: shell)
                DashboardSessionsSection(model: model, wide: width >= Self.splitWidth)
            }
        }
    }

    /// The headline numbers, each the size of the list it opens: the user's own pull requests, the
    /// ones waiting on them, their own failing, and their tickets once a tracker answers. One ruled
    /// strip, a cell each; a narrow page puts them two to a row.
    private func totals(_ projects: [DashboardProjectSummary]) -> some View {
        let mine = model.prs.mine.filter { model.project == nil || $0.projectID == model.project }
        var cells = [
            DashboardTotal(title: String(localized: "Your open pull requests"), value: mine.count, critical: false,
                           id: "dashboard-total-open") { model.showPullRequests(.authored) },
            DashboardTotal(title: String(localized: "Waiting on you"), value: model.prs.count(.review), critical: false, waiting: true,
                           id: "dashboard-total-waiting") { model.showPullRequests(.reviewRequested) },
            DashboardTotal(title: String(localized: "Your failing checks"), value: mine.filter { $0.checks == .failing }.count,
                           critical: true, id: "dashboard-total-failing") { model.showPullRequests(.authored) },
        ]
        if model.tickets.available {
            cells.append(DashboardTotal(title: String(localized: "Tickets assigned"),
                                        value: model.project == nil ? model.tickets.rows.count : projects.reduce(0) { $0 + $1.tickets },
                                        critical: false, id: "dashboard-total-tickets") { model.showTickets() })
        }
        let perRow = width >= Self.splitWidth ? cells.count : 2
        let rows = stride(from: 0, to: cells.count, by: perRow).map { Array(cells[$0 ..< min($0 + perRow, cells.count)]) }
        return VStack(spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                if index > 0 { Theme.hairline.frame(height: 1) }
                HStack(spacing: 0) {
                    ForEach(Array(row.enumerated()), id: \.element.id) { index, cell in
                        if index > 0 { Theme.hairline.frame(width: 1) }
                        cell
                    }
                    // A short last row keeps its cells the width of the ones above.
                    ForEach(row.count ..< perRow, id: \.self) { _ in
                        Theme.hairline.frame(width: 1)
                        Color.clear.frame(maxWidth: .infinity)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        // Automation's table: a lightly filled box with a hairline edge.
        .background(Color.primary.opacity(0.015), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 1))
    }

    private var noProjects: some View {
        VStack(spacing: 5) {
            Image(systemName: "folder").imageScale(.large).foregroundStyle(Theme.ink2)
                .frame(width: 44, height: 44)
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 1))
                .padding(.bottom, 9)
                .accessibilityHidden(true)
            Text("No projects yet").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.ink2)
            Text("Add one with New Project to track its pull requests and tickets.")
                .font(.system(size: 12)).foregroundStyle(Theme.ink3).multilineTextAlignment(.center)
        }
        .frame(maxWidth: 260)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
    }

    // MARK: States

    private func warning(_ text: String, retry: Bool = false) -> some View {
        // Needs you's amber, as the tags draw it, rather than the system's orange.
        let tint = ProjectsHomePalette.stageChip(.needsYou)
        return HStack(spacing: 8) {
            Label(text, systemImage: "exclamationmark.triangle.fill"); Spacer()
            if retry { Button("Retry") { model.prs.refresh(look: true) } }
        }.font(.system(size: 12.5)).foregroundStyle(tint.text).padding(.horizontal, 14).padding(.vertical, 10)
            .background(tint.fill, in: RoundedRectangle(cornerRadius: 10, style: .continuous)).padding(.bottom, 12)
    }
}

/// One choice in a tab's row of controls: its name and how many it leaves, a soft grey capsule and
/// full ink when chosen, quiet grey otherwise.
/// Whose and which filter share this one face, so the row reads as one set of controls.
struct DashboardChip: View {
    let title: String
    let count: Int?
    let active: Bool
    let id: String
    let select: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: select) {
            HStack(spacing: 5) {
                Text(title).foregroundStyle(active ? Color.primary : Theme.ink3)
                if let count { Text(count, format: .number).monospacedDigit().foregroundStyle(Theme.ink3) }
            }
            .font(.system(size: 13))
            .padding(.horizontal, 12).frame(height: 28)
            .background(active ? Theme.surfaceHover : hovering ? Theme.surfaceHover.opacity(0.5) : .clear,
                        in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityIdentifier(id)
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

/// The gap between a row's whose and its filters.
struct DashboardChipDivider: View {
    var body: some View {
        Color.clear.frame(width: 12, height: 28).accessibilityHidden(true)
    }
}

/// An Overview total: what it counts and how many, a cell of the totals strip that opens that list,
/// washed under the pointer. A critical count above zero says it needs a look.
struct DashboardTotal: View, Identifiable {
    let title: String
    let value: Int
    let critical: Bool
    /// Whether a count above zero waits on the user, tagged as Needs you is.
    var waiting = false
    let id: String
    let open: () -> Void
    @State private var hovering = false

    /// What a count above zero is tagged with: a failure in red, a wait on the user in amber.
    private var tag: (text: String, tint: (text: Color, fill: Color))? {
        if critical { return (String(localized: "Failing"), ProjectsHomePalette.criticalChip) }
        if waiting { return (String(localized: "Needs you"), ProjectsHomePalette.stageChip(.needsYou)) }
        return nil
    }

    var body: some View {
        Button(action: open) {
            // Its name over a rounded figure; the strip draws the rules between cells.
            VStack(alignment: .leading, spacing: 6) {
                // A long translation wraps rather than truncating; the strip keeps a row one height.
                HStack(alignment: .top, spacing: 8) {
                    Text(title).font(.system(size: 12)).foregroundStyle(Theme.ink3).lineLimit(2)
                    Spacer(minLength: 0)
                    if value > 0, let tag { DashboardTag(text: tag.text, tint: tag.tint).fixedSize() }
                }
                Text(value, format: .number).font(.system(size: 26, weight: .semibold, design: .rounded)).monospacedDigit()
                    .tracking(-0.5).lineLimit(1)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(.horizontal, 20).padding(.vertical, 16)
            .background(hovering ? Theme.surfaceHover.opacity(0.6) : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier(id)
    }
}

// MARK: - Building blocks

/// The project a page narrows to, as an outlined tag that opens a menu, All Projects first.
struct DashboardProjectTag: View {
    let projects: [DashboardProject]
    let selection: String?
    let id: String
    let select: (String?) -> Void

    var body: some View {
        let selected = projects.first { $0.id == selection }
        Menu {
            Picker("Project", selection: Binding(get: { selection }, set: select)) {
                Text("All Projects").tag(String?.none)
                Divider()
                ForEach(projects) { Text($0.name).tag(Optional($0.id)) }
            }
            .pickerStyle(.inline).labelsHidden()
        } label: {
            // Drawn as the tab bar's titles are, in plain text, rather than as an outlined tag.
            HStack(spacing: 4) {
                Text(selected?.name ?? String(localized: "All Projects"))
                    .font(.system(size: 13, weight: selected != nil ? .semibold : .regular))
                    .foregroundStyle(selected != nil ? Color.primary : Theme.ink2)
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Theme.ink3)
            }
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .accessibilityIdentifier(id)
    }
}

/// One tag's face: its name, then a count or a symbol; filled when selected.
/// A tag's words in the tag face: its title, then its count and symbol, light on a filled tag.
struct DashboardTagText: View {
    let title: String
    var count: Int?
    var symbol: String?
    let filled: Bool

    var body: some View {
        HStack(spacing: 7) {
            Text(title).fontWeight(.semibold)
            if let count { Text("\(count)").monospacedDigit().opacity(0.7) }
            if let symbol { Image(systemName: symbol).font(.system(size: 9, weight: .bold)).opacity(0.7) }
        }
        .font(.system(size: 12.5))
        .foregroundStyle(filled ? Color(nsColor: .windowBackgroundColor) : Color.primary)
    }
}

struct DashboardTagLabel: View {
    let title: String
    var count: Int?
    var symbol: String?
    let active: Bool
    /// The page header's scope tags (whose, which project): selected is a heavier ring, never a
    /// fill, so they read apart from the filled filter tags below them.
    var outlined = false

    var body: some View {
        let filled = active && !outlined
        DashboardTagText(title: title, count: count, symbol: symbol, filled: filled)
            .padding(.horizontal, 12).frame(height: 30)
        .background(filled ? Color.primary : .clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
            .strokeBorder(active ? Color.primary : Theme.buttonBorder, lineWidth: active && outlined ? 1.5 : 1))
        .contentShape(Rectangle())
    }
}

/// A list row's resting and hover state, as tall as the Tickets tab's rows: full-width hairlines above
/// a group's first row and under every row, so each group reads as one ruled list; a square wash
/// under the pointer that fills the band between the rules.
struct DashboardHoverRow: ViewModifier {
    var first = false
    @State private var hovering = false
    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 8).frame(height: 44)
            .background(hovering ? Color.primary.opacity(0.04) : .clear)
            .overlay(alignment: .top) { if first { rule } }
            .overlay(alignment: .bottom) { rule }
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
    }

    private var rule: some View {
        Rectangle().fill(Theme.hairline).frame(height: 1).accessibilityHidden(true)
    }
}

/// The session's agent as a tag: its colour as the dot, its name as the text.
struct AgentChip: View {
    let mark: PageSessionMark
    var body: some View {
        HStack(spacing: 4) {
            Circle().fill(tint).frame(width: 5, height: 5)
            Text(mark.shortName).lineLimit(1).font(.system(size: 11, weight: .semibold)).foregroundStyle(tint)
        }
        .fixedSize()
        .padding(.horizontal, 6).padding(.vertical, 1.5)
        .overlay(Capsule().strokeBorder(tint.opacity(0.35), lineWidth: Theme.Size.hairline))
        .help(mark.label).accessibilityLabel(mark.label)
    }
    private var tint: Color { mark.cli.isEmpty ? Theme.textSecondary : AgentDrivers.driver(for: mark.cli).tint }
}
