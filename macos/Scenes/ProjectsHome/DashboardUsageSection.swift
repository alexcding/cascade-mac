import AppKit

/// Show saved accounts even if the default login has no plan of its own.
@MainActor enum DashboardUsage {
    struct Plan: Identifiable, Equatable {
        let key: String, title: String
        let limits: UsageSnapshot.Limits
        let agent: UsageSnapshot.Agent?
        let accounts: AgentAccountUsage.Snapshot?
        var id: String { key }
    }

    static func plans(_ shell: ShellStore) -> [Plan] {
        AgentDrivers.choices.compactMap { agent in
            let limits = shell.usage?.limits(of: agent.key) ?? .init(session: nil, weekly: nil, scoped: nil)
            let accounts = shell.accountUsage(for: agent.key)?.snapshot
            guard accounts != nil || limits.session != nil || limits.weekly != nil || !(limits.scoped ?? []).isEmpty else { return nil }
            return Plan(key: agent.key, title: AgentDrivers.driver(for: agent.key).name, limits: limits,
                        agent: shell.usage?.usage(of: agent.key), accounts: accounts)
        }
    }

    /// The backend answers its first request at once with an empty snapshot (no `asOf`) while it
    /// gathers the figures, so that still counts as loading.
    static func loading(_ shell: ShellStore) -> Bool {
        plans(shell).isEmpty && shell.usage?.asOf == nil && shell.usageError == nil
    }
}

/// A single spend total per agent, plus the quota windows for its accounts.
final class DashboardUsageSection: ColumnStack {
    private let box = RuledBox()
    private var shown: (plans: [DashboardUsage.Plan], loading: Bool)?
    private var observing: Observing?

    init(shell: ShellStore) {
        // Titled and boxed as Sessions below it is: the title over the box, the box Automation's table.
        super.init(spacing: 16)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityIdentifier("dashboard-usage")
        add(NSTextField.line(String(localized: "AI usage"), font: .systemFont(ofSize: 14, weight: .medium)))
        add(box)
        observing = Observing { [weak self] in self?.show(DashboardUsage.plans(shell), loading: DashboardUsage.loading(shell), shell: shell) }
    }
    isolated deinit { observing?.end() }

    private func show(_ plans: [DashboardUsage.Plan], loading: Bool, shell: ShellStore) {
        isHidden = plans.isEmpty && !loading
        guard shown?.plans != plans || shown?.loading != loading else { return }
        shown = (plans, loading)
        box.removeAll()
        if loading {
            let words = NSTextField.line(String(localized: "Loading usage…"), font: .systemFont(ofSize: 12), color: Theme.palette.ink3.nsColor)
            words.setAccessibilityIdentifier("dashboard-usage-loading")
            let row = NSStackView.bar([words])
            row.edgeInsets = NSEdgeInsets(top: 0, left: 16, bottom: 0, right: 16)
            box.add(row).heightAnchor.constraint(equalToConstant: 44).isActive = true
        } else {
            for plan in plans {
                box.add(row(plan))
                if let usage = shell.accountUsage(for: plan.key) {
                    box.add(AccountUsageTable(usage, defaultLimits: plan.limits))
                }
            }
        }
    }

    /// One agent on one line: its logo and name, its session and weekly percentages, and
    /// the day's and the month's cost. Each model's own week is in the menu bar's panel.
    private func row(_ plan: DashboardUsage.Plan) -> NSView {
        let name = IconWords(gap: 8, font: .systemFont(ofSize: 13, weight: .semibold))
        name.show(.agentMark(plan.key, size: 16), plan.title, tint: AgentDrivers.driver(for: plan.key).sidebarTint)
        name.widthAnchor.constraint(equalToConstant: 150).isActive = true
        var leading: [NSView] = [name]
        if plan.accounts != nil {
            if plan.agent != nil { leading.append(NSTextField.line(String(localized: "All accounts"), font: .systemFont(ofSize: 12), color: .secondaryLabelColor)) }
        } else if let session = plan.limits.session { leading.append(percentage(String(localized: "Session"), session.remaining)) }
        if plan.accounts == nil, let weekly = plan.limits.weekly { leading.append(percentage(String(localized: "Week"), weekly.remaining)) }
        let row = NSStackView.bar(leading, plan.agent.map { [spend($0)] } ?? [], spacing: 24)
        row.edgeInsets = NSEdgeInsets(top: 0, left: 16, bottom: 0, right: 16)
        row.heightAnchor.constraint(equalToConstant: 38).isActive = true
        row.setAccessibilityElement(true)
        row.setAccessibilityRole(.group)
        row.setAccessibilityLabel(plan.title)
        row.setAccessibilityIdentifier("dashboard-usage-\(plan.key)")
        return row
    }

    private func percentage(_ title: String, _ left: Double) -> NSView {
        let share = Int(left.rounded()), said = String(localized: "\(title) \(share)% left")
        let words = NSTextField.line(), text = NSMutableAttributedString(string: "\(share)%", attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium), .foregroundColor: left <= 10 ? Theme.palette.warn.nsColor : NSColor.labelColor])
        text.append(NSAttributedString(string: "  \(title)", attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: Theme.palette.ink3.nsColor]))
        words.attributedStringValue = text
        words.toolTip = said
        words.cell?.setAccessibilityLabel(said)
        words.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        words.widthAnchor.constraint(greaterThanOrEqualToConstant: 96).isActive = true
        return words
    }

    /// "$34.72 today · $2,363 30 days"; only the day's, until there is a history to total.
    private func spend(_ agent: UsageSnapshot.Agent) -> NSView {
        let history = agent.history ?? [], today = UsageStats.money(agent.cost)
        let month = UsageStats.money(history.reduce(0) { $0 + $1.cost }, whole: true)
        let text = history.isEmpty ? String(localized: "\(today) today", comment: "An agent's spend today.")
            : String(localized: "\(today) today · \(month) 30 days", comment: "An agent's spend today, then over the last 30 days.")
        let words = NSTextField.line()
        words.attributedStringValue = .marked(text, font: .monospacedDigitSystemFont(ofSize: 13, weight: .regular), color: Theme.palette.ink3.nsColor,
                                              parts: history.isEmpty ? [today] : [today, month],
                                              [.font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold), .foregroundColor: NSColor.labelColor])
        return words
    }
}
