import AppKit

/// Saved quotas are snapshots. The default login is probed separately and may
/// also be one of the saved accounts. Neither source can attribute local spend.
final class AccountUsageTable: ColumnStack {
    init(_ usage: AgentAccountUsage, defaultLimits: UsageSnapshot.Limits? = nil) {
        let insets = defaultLimits == nil ? NSEdgeInsets() : NSEdgeInsets(top: 10, left: 40, bottom: 8, right: 16)
        super.init(spacing: 7, insets: insets)
        setAccessibilityIdentifier("account-usage-table")
        let caption = NSFont.systemFont(ofSize: 11, weight: .medium)
        func heading(_ text: String) -> NSTextField { .line(text, font: caption, color: .secondaryLabelColor) }
        add(row(heading(String(localized: "Account")), heading(String(localized: "5h left")), heading(String(localized: "7d left"))))
        let entries = usage.rows
        if let limits = defaultLimits, !limits.fromSessionLog, !entries.contains(where: \.active), limits.session != nil || limits.weekly != nil {
            add(account(String(localized: "Default login"), session: limits.session.map { Int($0.remaining.rounded()) },
                        week: limits.weekly.map { Int($0.remaining.rounded()) }))
        }
        for entry in entries {
            let title = entry.active ? String(localized: "\(entry.title) · Default") : entry.title
            add(account(title, session: entry.session, week: entry.week))
        }
        let refresh = GlyphButton("arrow.clockwise", size: 11, side: 18, label: String(localized: "Refresh saved accounts"),
                                  identifier: "account-usage-refresh") { [weak usage] in usage?.refresh() }
        refresh.isEnabled = !usage.loading
        refresh.toolTip = usage.provider == .codex
            ? String(localized: "Check saved Codex accounts and quotas online.")
            : String(localized: "Refresh saved accounts. This may request Keychain access.")
        let status: String
        if usage.loading { status = String(localized: "Refreshing accounts…") }
        else if let checked = usage.checked {
            let time = checked.formatted(date: .abbreviated, time: .shortened)
            status = entries.isEmpty ? String(localized: "No selectable accounts") : String(localized: "Saved accounts · \(time)")
        } else { status = String(localized: "Refresh to see saved accounts") }
        add(NSStackView.bar([heading(status)], [refresh]))
        if let error = usage.error {
            let message = NSTextField.note(error, font: caption, color: .systemOrange)
            message.preferredMaxLayoutWidth = UsagePanel.textWidth
            add(message)
        }
    }

    private func row(_ title: NSTextField, _ short: NSTextField, _ week: NSTextField) -> NSView {
        for field in [short, week] {
            field.alignment = .right
            field.widthAnchor.constraint(equalToConstant: 52).isActive = true
        }
        let bar = NSStackView.bar([title], [short, week])
        bar.alignment = .firstBaseline
        return bar
    }

    private func account(_ title: String, session: Int?, week: Int?) -> NSView {
        func value(_ percent: Int?) -> NSTextField {
            guard let percent else { return .line("—", color: .secondaryLabelColor) }
            return .line("\(percent)%", font: .monospacedDigitSystemFont(ofSize: 12, weight: .medium),
                         color: percent <= 10 ? Theme.palette.warn.nsColor : .labelColor)
        }
        let name = NSTextField.line(title, font: .systemFont(ofSize: 12), cut: .byTruncatingMiddle)
        name.toolTip = title
        return row(name, value(session), value(week))
    }
}
