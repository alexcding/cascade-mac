import AppKit
import SwiftUI
import Testing

@MainActor @Suite struct SidebarAccountTests {
    @Test func mobileAppOpensTestFlightWithoutAGitHubAccount() throws {
        _ = NSApplication.shared
        let suite = "mobile-menu-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var opened: URL?
        var dismissed = false
        let menu = SidebarAccountMenu(shell: ShellStore(preferences: defaults), settings: {},
                                      dismiss: { dismissed = true }, openURL: { opened = $0 })
        #expect(SidebarAccountMenu.Action.mobile.title == String(localized: "Get the mobile app"))
        for action in SidebarAccountMenu.Action.allCases {
            let image = try #require(action.icon)
            let glyph = try #require(SidebarIcons.glyphSize(image))
            #expect((14...16).contains(max(glyph.width, glyph.height)), "\(action) covers \(glyph)")
        }
        menu.choose(.mobile)
        #expect(dismissed)
        #expect(opened?.absoluteString == "https://testflight.apple.com/join/439fh7Tj")
    }

    @Test func accountMenuFollowsSidebarInsets() {
        _ = NSApplication.shared
        for width: CGFloat in [MainWindowMetrics.sidebarMin, 300, MainWindowMetrics.sidebarMax] {
            let menu = SidebarAccountMenu(shell: ShellStore(), settings: {}, sidebarWidth: width)
            let size = NSHostingView(rootView: menu).fittingSize
            #expect(size.width == width - 20)
            #expect((122...124).contains(size.height))
            let panel = FloatingPanelChrome(style: .glass) { menu }
            let margin = 2 * FloatingPanelChrome<SidebarAccountMenu>.margin
            #expect(NSHostingView(rootView: panel).fittingSize == CGSize(width: size.width + margin, height: size.height + margin))
        }
    }

    private struct AccountService: ShellDataServing {
        let profile: GitHubProfile
        func reviews() async throws -> [TrayPR] { [] }
        func acknowledgeReview(repo: String, number: Int) async throws {}
        func githubProfile(look: Bool) async throws -> GitHubProfile? { look ? profile : nil }
        func usage() throws -> UsageSnapshot {
            let plans = AgentDrivers.choices.map { choice in
                let session = UsageSnapshot.Window(usedPct: 32, resetsAt: nil, label: nil)
                let week = UsageSnapshot.Window(usedPct: 73, resetsAt: nil, label: nil)
                let limits = UsageSnapshot.Limits(session: session, weekly: week, scoped: nil)
                let today = UsageSnapshot.Agent(tokens: 1000, cost: 3.25)
                return (choice.key, UsageSnapshot.AgentUsage(usage: today, limits: limits))
            }
            return UsageSnapshot(agents: Dictionary(uniqueKeysWithValues: plans), asOf: "now")
        }
    }

    @Test func profileUsesGitHubNameAndOnlyLoadsTrustedAvatarHosts() throws {
        let raw = #"{"login":"alex","name":" Alex Chen ","html_url":"https://github.com/alex","avatar_url":"https://avatars.githubusercontent.com/u/1?v=4"}"#
        let profile = try JSONDecoder().decode(GitHubProfile.self, from: Data(raw.utf8))
        #expect(profile.displayName == "Alex Chen")
        #expect(profile.page?.absoluteString == "https://github.com/alex")
        #expect(profile.avatar?.absoluteString == "https://avatars.githubusercontent.com/u/1?v=4&s=80")
        let other = #"{"login":"alex","name":"  ","html_url":"https://github.com/other","avatar_url":"https://avatars.githubusercontent.com.example.org/u/1"}"#
        let fallback = try JSONDecoder().decode(GitHubProfile.self, from: Data(other.utf8))
        #expect(fallback.displayName == "alex")
        #expect(fallback.avatar == nil && fallback.page == nil)
    }

    @Test(.timeLimit(.minutes(1))) func accountMenuHasBothAgentsAndRestoresTheAccountBeforeConnecting() async throws {
        _ = NSApplication.shared
        let raw = #"{"login":"alex","name":"Alex Chen","html_url":"https://github.com/alex","avatar_url":"https://avatars.githubusercontent.com/u/1"}"#
        let profile = try JSONDecoder().decode(GitHubProfile.self, from: Data(raw.utf8))
        let suite = "account-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let shell = ShellStore(preferences: defaults)
        let photo = try #require(NSImage(systemSymbolName: "person.circle", accessibilityDescription: nil)?.tiffRepresentation)
        shell.loadAccountPhoto = { _ in photo }
        shell.connect(AccountService(profile: profile))
        shell.refreshUsage()
        for _ in 0..<100 where shell.githubAvatar == nil || shell.usageLoading { try await Task.sleep(for: .milliseconds(10)) }
        #expect(shell.githubProfile == profile)
        let restored = ShellStore(preferences: defaults)
        #expect(restored.githubProfile == profile && restored.githubAvatar != nil)
        #expect(shell.usage?.agents?.count == AgentDrivers.choices.count)
        var openedSettings = false
        let menu = SidebarAccountMenu(shell: shell, settings: { openedSettings = true })
        #expect(SidebarAccountMenu.Action.allCases == [.settings, .mobile])
        let view = NSHostingView(rootView: SidebarUsageRow(shell: shell))
        #expect(view.fittingSize.height == 36)
        #expect(view.rootView.rings.map(\.agent.cli) == AgentDrivers.choices.map(\.key))
        for ring in view.rootView.rings {
            #expect(ring.ringPercentage == 68)
            #expect(ring.details.contains("68") && ring.details.contains("27"))
        }
        menu.choose(.settings)
        #expect(openedSettings)
        let button = NSHostingView(rootView: SidebarAccountButton(shell: shell, settings: {}).frame(width: 200))
        #expect(button.fittingSize == CGSize(width: 200, height: VoiceFooterButton.height))
        let compact = NSHostingView(rootView: SidebarAccountButton(shell: shell, settings: {}).frame(width: 44))
        #expect(compact.fittingSize == CGSize(width: 44, height: VoiceFooterButton.height))
        shell.refreshProfile()
        for _ in 0..<100 where shell.githubProfile != nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(shell.githubProfile == nil && shell.githubAvatar == nil)
        #expect(button.fittingSize == CGSize(width: 200, height: VoiceFooterButton.height))
        #expect(ShellStore(preferences: defaults).githubProfile == nil)
        await shell.stop()
    }
}
