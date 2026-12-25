import SwiftUI

/// The agents the user has a plan with, each with its quota windows and usage, for the Overview's
/// usage card. An agent with no plan is left out. Built from the usage the shell store already
/// watches for the menu bar (`ShellStore.watchUsage`): the card fetches nothing of its own.
@MainActor enum DashboardUsage {
    struct Plan: Identifiable {
        let key: String, title: String
        let limits: UsageSnapshot.Limits
        let agent: UsageSnapshot.Agent?
        var id: String { key }
    }

    static func plans(_ usage: UsageSnapshot?) -> [Plan] {
        AgentDrivers.choices.compactMap { agent in
            guard let limits = usage?.limits(of: agent.key),
                  limits.session != nil || limits.weekly != nil || !(limits.scoped ?? []).isEmpty else { return nil }
            return Plan(key: agent.key, title: AgentDrivers.driver(for: agent.key).name, limits: limits, agent: usage?.usage(of: agent.key))
        }
    }

    /// The backend answers its first request at once with an empty snapshot (no `asOf`) while it
    /// gathers the figures, so that still counts as loading.
    static func loading(_ shell: ShellStore) -> Bool {
        plans(shell.usage).isEmpty && shell.usage?.asOf == nil && shell.usageError == nil
    }
}

/// The Overview's AI usage: one card, a row per agent, its session's and week's share left as percentages, and the day's and the month's cost. Nothing shows while no agent reports a plan.
struct DashboardUsageSection: View {
    let shell: ShellStore

    var body: some View {
        let plans = DashboardUsage.plans(shell.usage)
        let loading = DashboardUsage.loading(shell)
        if loading || !plans.isEmpty {
            // Titled and boxed as Sessions below it is: the title over the box, the box Automation's table.
            VStack(alignment: .leading, spacing: 16) {
                Text("AI usage").font(.system(size: 14, weight: .medium))
                VStack(spacing: 0) {
                    if loading {
                        Text("Loading usage…").font(.system(size: 12)).foregroundStyle(Theme.ink3)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 16).frame(height: 44)
                            .accessibilityIdentifier("dashboard-usage-loading")
                    } else {
                        ForEach(Array(plans.enumerated()), id: \.element.id) { index, plan in
                            if index > 0 { Divider().overlay(Theme.hairline) }
                            DashboardUsageRow(plan: plan)
                        }
                    }
                }
                .background(Color.primary.opacity(0.015), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 1))
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("dashboard-usage")
        }
    }
}

/// One agent on one line: its logo and name, its session and weekly percentages, and
/// the day's and the month's cost. Each model's own week is in the menu bar's panel.
private struct DashboardUsageRow: View {
    let plan: DashboardUsage.Plan

    var body: some View {
        HStack(spacing: 24) {
            HStack(spacing: 8) {
                AgentMark(key: plan.key, size: 16)
                Text(plan.title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
            }
            .frame(width: 150, alignment: .leading)
            if let session = plan.limits.session { UsagePercentage(title: String(localized: "Session"), left: session.remaining) }
            if let weekly = plan.limits.weekly { UsagePercentage(title: String(localized: "Week"), left: weekly.remaining) }
            Spacer(minLength: 12)
            if let agent = plan.agent { spend(agent) }
        }
        .padding(.horizontal, 16).padding(.vertical, 11)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(plan.title)
        .accessibilityIdentifier("dashboard-usage-\(plan.key)")
    }

    /// "$34.72 today · $2,363 30 days"; only the day's, until there is a history to total.
    private func spend(_ agent: UsageSnapshot.Agent) -> some View {
        let history = agent.history ?? []
        let today = Text(verbatim: UsageStats.money(agent.cost)).fontWeight(.semibold).foregroundStyle(.primary)
        let line = history.isEmpty
            ? Text("\(today) today", comment: "An agent's spend today.")
            : Text("\(today) today · \(Text(verbatim: UsageStats.money(history.reduce(0) { $0 + $1.cost }, whole: true)).fontWeight(.semibold).foregroundStyle(.primary)) 30 days",
                   comment: "An agent's spend today, then over the last 30 days.")
        return line.font(.system(size: 13).monospacedDigit()).foregroundStyle(Theme.ink3).lineLimit(1)
    }
}

private struct UsagePercentage: View {
    let title: String
    let left: Double

    var body: some View {
        let said = Text("\(title) \(Int(left.rounded()))% left")
        HStack(spacing: 7) {
            Text(verbatim: "\(Int(left.rounded()))%").fontWeight(.medium)
                .foregroundStyle(left <= 10 ? Theme.warn : Color.primary)
            Text(title).foregroundStyle(Theme.ink3)
        }
        .font(.system(size: 13).monospacedDigit()).lineLimit(1).fixedSize()
        .frame(minWidth: 96, alignment: .leading)
        .help(said)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(said)
    }
}
