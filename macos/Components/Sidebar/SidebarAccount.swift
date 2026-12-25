import AppKit
import SwiftUI

/// The name yields space to the call controls. Even at minimum width the avatar fits.
struct SidebarAccountButton: View {
    let shell: ShellStore
    let settings: () -> Void
    let activity: () -> Void
    @State private var anchor = NSView()
    @State private var hovering = false

    var body: some View {
        let profile = shell.githubProfile
        let title = profile?.displayName ?? String(localized: "Settings")
        Button(action: openMenu) {
            HStack(spacing: 0) {
                avatar(profile)
                    .frame(width: 26, height: 26)
                    .background(Theme.accentBackground)
                    .clipShape(Circle())
                    .accessibilityHidden(true)
                    .layoutPriority(1)
                ViewThatFits(in: .horizontal) {
                    Text(verbatim: title)
                        .font(.system(size: 16, weight: .regular))
                        .lineLimit(1)
                        .frame(minWidth: 32, idealWidth: 36, maxWidth: .infinity, alignment: .leading)
                        .padding(.leading, 8)
                    Color.clear.frame(width: 0, height: 0)
                }
            }
            .foregroundStyle(Color(nsColor: SidebarPalette.text))
            .padding(.leading, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: 34)
            .background(hovering ? Color(nsColor: SidebarPalette.selection) : .clear,
                        in: RoundedRectangle(cornerRadius: 9))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .background(MenuAnchor(view: anchor))
        .padding(.leading, 6)
        .frame(height: VoiceFooterButton.height)
        .onHover { hovering = $0 }
        .help(title)
        .accessibilityLabel(Text(verbatim: title))
        .accessibilityHint(Text("Settings"))
        .accessibilityIdentifier("sidebar-account")
    }

    @ViewBuilder private func avatar(_ profile: GitHubProfile?) -> some View {
        if let image = shell.githubAvatar {
            Image(nsImage: image).resizable().scaledToFill()
        } else if let profile {
            Text(verbatim: String(profile.displayName.prefix(1)).uppercased())
                .font(.system(size: 15, weight: .medium)).foregroundStyle(Theme.accent)
        } else {
            Image(systemName: "person.crop.circle").resizable().foregroundStyle(Theme.textSecondary)
        }
    }

    private func openMenu() {
        shell.refreshProfile(look: true)
        shell.refreshUsage()
        let menu = SidebarAccountMenu(shell: shell, settings: settings, activity: activity).make()
        let y = anchor.isFlipped ? anchor.bounds.minY - menu.size.height - 4 : anchor.bounds.maxY + menu.size.height + 4
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: y), in: anchor)
        hovering = false
    }

    private struct MenuAnchor: NSViewRepresentable {
        let view: NSView
        func makeNSView(context: Context) -> NSView { view }
        func updateNSView(_ view: NSView, context: Context) {}
    }
}

/// Standard AppKit rows keep keyboard navigation, dismissal and highlighting native.
@MainActor struct SidebarAccountMenu {
    let shell: ShellStore
    let settings: () -> Void
    let activity: () -> Void

    func make() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        if let profile = shell.githubProfile {
            let item = row(profile.displayName, image: SidebarIcons.brand("github", size: 16)) {
                if let page = profile.page { NSWorkspace.shared.open(page) }
            }
            item.isEnabled = profile.page != nil
            item.subtitle = "@" + profile.login
            menu.addItem(item)
            menu.addItem(.separator())
        }
        menu.addItem(row(String(localized: "Settings…"), image: SidebarIcons.symbol("gearshape"), action: settings))
        menu.addItem(row(String(localized: "Activity"), image: SidebarIcons.symbol("clock.arrow.circlepath"), action: activity))
        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: String(localized: "AI usage")))
        for agent in AgentDrivers.all {
            menu.addItem(usage(agent))
        }
        return menu
    }

    private func usage(_ agent: any AgentDriver) -> NSMenuItem {
        let item = NSMenuItem(title: agent.shortName, action: nil, keyEquivalent: "")
        item.isEnabled = false
        let snapshot = shell.usage
        if let usage = snapshot?.usage(of: agent.cli) {
            let spent = String(localized: "\(UsageStats.money(usage.cost)) today")
            item.title += "   ·   " + spent
        }
        let limits = snapshot?.limits(of: agent.cli)
        item.image = Self.usageIcon(brand: NSImage(named: agent.asset), tint: agent.sidebarTint, limits: limits)
        var shares: [String] = []
        func add(_ title: String, _ window: UsageSnapshot.Window?) {
            guard let window else { return }
            shares.append(String(localized: "\(title) \(Int(window.remaining.rounded()))% left"))
        }
        add(String(localized: "Session"), limits?.session)
        add(String(localized: "Week"), limits?.weekly)
        if shares.isEmpty {
            for window in limits?.scoped ?? [] { add(window.label ?? String(localized: "Model"), window) }
        }
        if !shares.isEmpty {
            item.subtitle = shares.joined(separator: "   ·   ")
        } else if snapshot?.usage(of: agent.cli) == nil {
            item.subtitle = DashboardUsage.loading(shell) ? String(localized: "Loading usage…") : String(localized: "Usage is unavailable")
        }
        return item
    }

    /// The ring follows the first allowance shown in the subtitle. Without a limit,
    /// show the logo alone so missing data never looks like an exhausted plan.
    static func usageIcon(brand: NSImage?, tint: NSColor, limits: UsageSnapshot.Limits?) -> NSImage {
        let remaining = (limits?.session ?? limits?.weekly ?? limits?.scoped?.first)?.remaining
        return NSImage(size: NSSize(width: 28, height: 28), flipped: false) { rect in
            let mark = rect.insetBy(dx: 6, dy: 6)
            brand?.draw(in: mark, from: .zero, operation: .sourceOver, fraction: 1)
            tint.setFill()
            mark.fill(using: .sourceIn)
            guard let remaining else { return true }

            let track = NSBezierPath(ovalIn: rect.insetBy(dx: 1.5, dy: 1.5))
            track.lineWidth = 2.5
            tint.withAlphaComponent(0.22).setStroke()
            track.stroke()
            guard remaining > 0 else { return true }
            let arc = NSBezierPath()
            arc.appendArc(withCenter: NSPoint(x: rect.midX, y: rect.midY), radius: 12.5,
                          startAngle: 90, endAngle: 90 - 360 * remaining / 100, clockwise: true)
            arc.lineWidth = track.lineWidth
            arc.lineCapStyle = .round
            tint.setStroke()
            arc.stroke()
            return true
        }
    }

    private func row(_ title: String, image: NSImage? = nil, action: @escaping () -> Void) -> NSMenuItem {
        let item = Item(title: title, action: #selector(Item.choose), keyEquivalent: "")
        item.target = item
        item.image = image
        item.performChoice = action
        return item
    }

    private final class Item: NSMenuItem {
        var performChoice: (() -> Void)?
        @objc func choose() { performChoice?() }
    }
}
