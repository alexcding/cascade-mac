import AppKit
import SwiftUI
import Testing

@MainActor @Suite struct SidebarAccountTests {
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

    @Test(.timeLimit(.minutes(1))) func nativeMenuHasBothAgentsAndRestoresTheAccountBeforeConnecting() async throws {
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
        var openedSettings = false, openedActivity = false
        let menu = SidebarAccountMenu(shell: shell, settings: { openedSettings = true }, activity: { openedActivity = true }).make()
        #expect(menu.items.first?.title == "Alex Chen" && menu.items.first?.subtitle == "@alex")
        #expect(menu.items.allSatisfy { $0.view == nil })
        for agent in AgentDrivers.choices {
            let row = try #require(menu.items.first { $0.title.hasPrefix(agent.title) })
            #expect(row.subtitle?.contains("68") == true && row.subtitle?.contains("27") == true)
            #expect(row.image?.size == NSSize(width: 28, height: 28))
        }
        #expect(menu.item(withTitle: String(localized: "Appearance")) == nil)
        menu.performActionForItem(at: menu.indexOfItem(withTitle: String(localized: "Settings…")))
        menu.performActionForItem(at: menu.indexOfItem(withTitle: String(localized: "Activity")))
        #expect(openedSettings && openedActivity)
        let button = NSHostingView(rootView: SidebarAccountButton(shell: shell, settings: {}, activity: {}).frame(width: 42))
        #expect(button.fittingSize == CGSize(width: 42, height: VoiceFooterButton.height))
        shell.refreshProfile()
        for _ in 0..<100 where shell.githubProfile != nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(shell.githubProfile == nil && shell.githubAvatar == nil)
        #expect(ShellStore(preferences: defaults).githubProfile == nil)
        await shell.stop()
    }
}
