import AppKit
import SwiftUI

/// The icon opens the same menu with or without a GitHub account.
struct SidebarAccountButton: View {
    let shell: ShellStore
    let settings: () -> Void
    var sidebarWidth = MainWindowMetrics.sidebarIdeal
    @State private var open = false

    var body: some View {
        let profile = shell.githubProfile
        let title = profile?.displayName ?? String(localized: "Settings")
        Button(action: openMenu) {
            HStack(spacing: SidebarMetrics.iconGap) {
                accountIcon(profile)
                    .accessibilityHidden(true)
                    .frame(width: SidebarMetrics.iconSlot)
                if let profile {
                    ViewThatFits(in: .horizontal) {
                        Text(verbatim: profile.displayName)
                            .font(Font(SidebarMetrics.accountFont))
                            .foregroundStyle(Color(nsColor: SidebarPalette.quiet))
                            .lineLimit(1)
                            .frame(minWidth: 32, idealWidth: 36, maxWidth: .infinity, alignment: .leading)
                            .padding(.leading, 4)
                        Color.clear.frame(width: 0, height: 0)
                    }
                }
            }
            // Match the source list's 10 pt selection inset and 5 pt cell inset.
            .padding(.leading, 5 + SidebarMetrics.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: SidebarMetrics.rowHeight)
            .floatingPanel(isPresented: $open, style: .glass) {
                SidebarAccountMenu(shell: shell, settings: settings,
                                   sidebarWidth: sidebarWidth, dismiss: { open = false })
            }
            .padding(.leading, SidebarAccountMenu.inset)
            .frame(height: VoiceFooterButton.height)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .help(title)
        .accessibilityLabel(Text(verbatim: title))
        .accessibilityHint(Text("Settings"))
        .accessibilityIdentifier("sidebar-account")
    }

    @ViewBuilder private func accountIcon(_ profile: GitHubProfile?) -> some View {
        if let profile {
            Group {
                if let image = shell.githubAvatar {
                    Image(nsImage: image).resizable().scaledToFill()
                } else {
                    Text(verbatim: String(profile.displayName.prefix(1)).uppercased())
                        .font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.accent)
                }
            }
            .frame(width: 22, height: 22)
            .background(Theme.accentBackground)
            .clipShape(Circle())
        } else {
            Image(systemName: "gearshape")
                .font(.system(size: 17))
                .foregroundStyle(Theme.textSecondary)
        }
    }

    private func openMenu() {
        open.toggle()
        guard open else { return }
        shell.refreshProfile(look: true)
        shell.refreshUsage()
    }
}

struct SidebarAccountMenu: View {
    let shell: ShellStore
    let settings: () -> Void
    var sidebarWidth = MainWindowMetrics.sidebarIdeal
    var dismiss: () -> Void = {}
    var openURL: (URL) -> Void = { NSWorkspace.shared.open($0) }
    @State private var highlighted: Action?
    @FocusState private var focused: Bool

    static let inset = SidebarRowView.plateInset

    enum Action: String, CaseIterable {
        case settings, mobile

        var title: String {
            switch self {
            case .settings: String(localized: "Settings…")
            case .mobile: String(localized: "Get the mobile app")
            }
        }

        @MainActor var icon: NSImage? {
            let name = switch self {
            case .settings: "gearshape"
            case .mobile: "iphone"
            }
            // Clear the phone's screen layer to keep the outline.
            let ink = SidebarPalette.text2
            let config = NSImage.SymbolConfiguration(pointSize: SidebarMetrics.glyphSide, weight: .regular)
                .applying(.init(paletteColors: self == .mobile ? [ink, .clear] : [ink]))
            return SidebarIcons.symbol(name)?.withSymbolConfiguration(config)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Action.allCases, id: \.self) { action in
                Button { choose(action) } label: {
                    HStack(spacing: SidebarMetrics.iconGap) {
                        if let icon = action.icon {
                            Image(nsImage: icon).renderingMode(.original)
                                .frame(width: SidebarMetrics.iconSlot).accessibilityHidden(true)
                        }
                        Text(verbatim: action.title)
                            .font(Font(SidebarMetrics.navigationFont))
                            .lineLimit(1).minimumScaleFactor(0.85)
                    }
                    .padding(.horizontal, 5 + SidebarMetrics.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: SidebarMetrics.rowHeight)
                    .background(highlighted == action ? Color(nsColor: SidebarPalette.selection) : .clear,
                                in: RoundedRectangle(cornerRadius: SidebarMetrics.radius))
                    .contentShape(Rectangle())
                }
                .padding(.horizontal, 5)
                .buttonStyle(.plain).focusable(false)
                .accessibilityLabel(Text(verbatim: action == .mobile ? MobileAppLink.title : action.title))
                .accessibilityIdentifier(action == .mobile ? "mobile-app-testflight" : "sidebar-\(action.rawValue)")
                .onHover { inside in
                    if inside { highlighted = action }
                    else if highlighted == action { highlighted = nil }
                }
            }
            Divider().padding(.horizontal, 12).padding(.vertical, 4)
            SidebarUsageRow(shell: shell)
        }
        .padding(.vertical, 5)
        .frame(width: sidebarWidth - 2 * Self.inset)
        .focusable().focused($focused).focusEffectDisabled()
        .onAppear { focused = true }
        .onKeyPress(.upArrow) { move(-1); return .handled }
        .onKeyPress(.downArrow) { move(1); return .handled }
        .onKeyPress(.return) {
            guard let highlighted else { return .ignored }
            choose(highlighted)
            return .handled
        }
        .onKeyPress(characters: .letters) { key in
            guard let match = Action.allCases.first(where: { $0.title.lowercased().hasPrefix(key.characters.lowercased()) }) else { return .ignored }
            highlighted = match
            return .handled
        }
    }

    private func move(_ step: Int) {
        let rows = Action.allCases
        let current = highlighted.flatMap { rows.firstIndex(of: $0) } ?? (step > 0 ? -1 : 0)
        highlighted = rows[(current + step + rows.count) % rows.count]
    }

    func choose(_ action: Action) {
        dismiss()
        switch action {
        case .settings: settings()
        case .mobile: openURL(MobileAppLink.destination)
        }
    }
}

/// Both usage indicators share one compact row.
struct SidebarUsageRow: View {
    let shell: ShellStore

    var rings: [SidebarUsageRing] {
        AgentDrivers.all.map { SidebarUsageRing(shell: shell, agent: $0) }
    }

    var body: some View {
        HStack(spacing: 6) {
            ForEach(rings, id: \.agent.cli) { ring in
                ring.frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 5)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .contain)
    }
}

struct SidebarUsageRing: View {
    let shell: ShellStore
    let agent: any AgentDriver

    struct Allowance {
        let title: String
        let remaining: Double
    }

    var allowances: [Allowance] {
        guard let limits = shell.usage?.limits(of: agent.cli) else { return [] }
        var result: [Allowance] = []
        if let session = limits.session {
            result.append(Allowance(title: String(localized: "Session"), remaining: session.remaining))
        }
        if let week = limits.weekly {
            result.append(Allowance(title: String(localized: "Week"), remaining: week.remaining))
        }
        if !result.isEmpty { return result }
        return (limits.scoped ?? []).map {
            Allowance(title: $0.label ?? String(localized: "Model"), remaining: $0.remaining)
        }
    }

    private static let strokeWidth: CGFloat = 2.5

    var ringPercentage: Double? { allowances.first?.remaining }

    var details: String {
        var parts = [agent.shortName]
        parts += allowances.map { String(localized: "\($0.title) \(Int($0.remaining.rounded()))% left") }
        if let usage = shell.usage?.usage(of: agent.cli) {
            parts.append(String(localized: "\(UsageStats.money(usage.cost)) today"))
        } else if parts.count == 1 {
            parts.append(DashboardUsage.loading(shell) ? String(localized: "Loading usage…") : String(localized: "Usage is unavailable"))
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        HStack(spacing: 7) {
            if let ringPercentage {
                ZStack {
                    Circle().stroke(agent.tint.opacity(0.2), lineWidth: Self.strokeWidth)
                    Circle().trim(from: 0, to: ringPercentage / 100)
                        .stroke(ringPercentage <= 10 ? Theme.warn : agent.tint,
                                style: StrokeStyle(lineWidth: Self.strokeWidth, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                .frame(width: 18, height: 18)
            }
            VStack(alignment: .leading, spacing: 0) {
                Text(verbatim: agent.shortName).font(.system(size: 12, weight: .medium))
                Group {
                    if let window = allowances.first {
                        Text(verbatim: "\(Int(window.remaining.rounded()))% \(window.title)")
                    } else if let usage = shell.usage?.usage(of: agent.cli) {
                        Text("\(UsageStats.money(usage.cost)) today")
                    } else {
                        Text(verbatim: "—")
                    }
                }
                .font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary)
                .minimumScaleFactor(0.85)
            }
            .lineLimit(1)
        }
        .frame(height: 26)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: details))
    }
}
