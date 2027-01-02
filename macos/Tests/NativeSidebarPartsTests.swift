import AppKit
import Observation
import Testing

/// The sidebar's foot, the tray's rows and Search, drawn and looked at, in light and dark.
@MainActor @Suite struct NativeSidebarPartsTests {
    private struct Usage: ShellDataServing {
        var source: String? = nil
        func reviews() async throws -> [TrayPR] { [] }
        func acknowledgeReview(repo: String, number: Int) async throws {}
        func githubProfile(look: Bool) async throws -> GitHubProfile? { nil }
        func usage() throws -> UsageSnapshot {
            let reset = ISO8601DateFormatter().string(from: Date(timeIntervalSinceNow: 9000)), later = ISO8601DateFormatter().string(from: Date(timeIntervalSinceNow: 300_000))
            let days = (1...20).map { UsageSnapshot.Day(date: String(format: "2026-12-%02d", $0), tokens: Double($0) * 90_000, cost: Double($0 % 7) * 4) }
            let plans = AgentDrivers.choices.map { choice in
                let limits = UsageSnapshot.Limits(session: .init(usedPct: 32, resetsAt: reset, label: nil), weekly: .init(usedPct: 73, resetsAt: later, label: nil), scoped: nil, source: source)
                return (choice.key, UsageSnapshot.AgentUsage(usage: UsageSnapshot.Agent(tokens: 1000, cost: 3.25, history: days, topModel: "Opus"), limits: limits))
            }
            return UsageSnapshot(agents: Dictionary(uniqueKeysWithValues: plans), asOf: "now")
        }
    }

    @Test func loggedQuotasUseTheSessionLogLabelInTheSidebarAndMenuBar() async {
        let defaults = TestDefaults.store("logged-quotas")
        AccountProvider.codex.setPicker(["work"], in: defaults)
        let shell = ShellStore(preferences: defaults), agent = CodexDriver()
        shell.accounts[.codex] = AgentAccountUsage(.codex, defaults: defaults)
        shell.connect(Usage(source: "sessionLog"))
        shell.refreshUsage()
        while shell.usageLoading { await Task.yield() }
        let label = String(localized: "Session log")
        #expect(shell.quotaLabel(for: agent.cli, compact: true) == label)
        #expect(shell.quotaLabel(for: agent.cli).contains(label))
        #expect(SidebarUsageLine(shell: shell, agent: agent).details.contains(label))
        await shell.stop()
    }

    private func picture(_ view: NSView, _ name: String) throws {
        for (look, dark) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: view.frame.size), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: dark)
            let ground = PaintedView(.windowBackgroundColor)
            ground.frame.size = view.frame.size
            window.contentView = ground
            ground.addSubview(view)
            view.frame.origin = .zero
            ground.layoutSubtreeIfNeeded()
            let bitmap = try #require(ground.bitmapImageRepForCachingDisplay(in: ground.bounds))
            ground.cacheDisplay(in: ground.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])?.write(to: FileManager.default.temporaryDirectory.appendingPathComponent("cascade-\(name)-\(look).png"))
            view.removeFromSuperview()
            window.close()
        }
    }

    @Test(.timeLimit(.minutes(1))) func accountQuotasUseOneExplicitReadingAcrossViews() async throws {
        _ = NSApplication.shared
        let defaults = TestDefaults.store("shared-account-usage")
        let shell = ShellStore(preferences: defaults), service = CLIFixture()
        let settings = CLISettingsViewModel(copy: { _ in }, openBrowser: { _ in true }, defaults: defaults)
        settings.connect(service)
        let usage = try #require(settings.accountUsage[.claude])
        shell.accounts = settings.accountUsage
        shell.setUsageAgent(ClaudeDriver().cli)
        settings.loadAccounts(.claude)
        while usage.loading { await Task.yield() }
        #expect(shell.accountUsage(for: shell.usageAgent) == nil)
        settings.setAccountPicker(true, for: .claude)
        _ = settings.cancelReads()
        let plan = try #require(DashboardUsage.plans(shell).first)
        #expect(plan.key == shell.usageAgent && plan.agent == nil)
        #expect(plan.accounts?.rows.count == 2)
        #expect(usage.rows.first?.active == true)
        #expect(usage.rows.first?.session == 68 && usage.rows.first?.week == 55)
        #expect(usage.rows.last?.session == nil && usage.rows.last?.week == nil)
        let picker = SessionAccountPicker(.claude, defaults: defaults, usage: usage)
        #expect(picker.menuTitle(.saved("dev@example.org")).contains("68% left"))
        #expect(picker.menuTitle(.saved("work")).contains("same@example.org"))
        let relaunched = AgentAccountUsage(.claude, defaults: defaults)
        #expect(relaunched.enabled && relaunched.rows.isEmpty && relaunched.checked == nil)
        shell.connect(Usage())
        shell.refreshUsage()
        while shell.usageLoading { await Task.yield() }
        #expect(shell.accountUsage(for: CodexDriver().cli) == nil)
        let panel = UsagePanel(shell: shell)
        #expect(panel.fittingSize.width == TrayMenuController.usageWidth)
        panel.frame.size = panel.fittingSize
        try picture(panel, "tray-accounts")
        let overview = DashboardUsageSection(shell: shell)
        overview.widthAnchor.constraint(equalToConstant: 760).isActive = true
        overview.frame.size = overview.fittingSize
        #expect(overview.frame.height > 120)
        try picture(overview, "overview-accounts")
        #expect(await service.accountReads == 1)
        await service.fail(true)
        usage.refresh()
        usage.refresh()
        while usage.loading { await Task.yield() }
        #expect(await service.accountReads == 2)
        #expect(usage.error != nil && usage.rows.count == 2 && usage.checked != nil)
        await service.fail(false)
        usage.refresh()
        while usage.loading { await Task.yield() }
        let codex = try #require(settings.accountUsage[.codex])
        settings.loadAccounts(.codex)
        while codex.loading { await Task.yield() }
        settings.setAccountPicker(true, for: .codex)
        let plans = DashboardUsage.plans(shell)
        #expect(plans.count == 2 && plans.allSatisfy { $0.accounts != nil })
        #expect(codex.rows.map(\.selector) == ["work", "personal"])
        #expect(codex.rows.last?.session == 8 && usage.rows.first?.session == 68)
        let both = DashboardUsageSection(shell: shell)
        both.widthAnchor.constraint(equalToConstant: 760).isActive = true
        both.frame.size = both.fittingSize
        try picture(both, "overview-both-accounts")
        settings.setAccountPicker(false, for: .claude)
        #expect(shell.accountUsage(for: CodexDriver().cli) === codex)
        #expect(shell.accountUsage(for: shell.usageAgent) == nil)
        #expect(picker.menuTitle(.saved("work")) == "work")
        _ = settings.cancelReads()
        #expect(usage.rows.isEmpty && usage.checked == nil)
        await shell.stop()
    }

    @Test(.timeLimit(.minutes(1))) func theTraysRowsAreAsTallAsWhatTheySay() async throws {
        _ = NSApplication.shared
        let shell = ShellStore(preferences: TestDefaults.store("tray-rows"))
        let empty = UsagePanel(shell: shell).fittingSize
        #expect(empty.width == TrayMenuController.usageWidth && empty.height > 20, "it says usage is unavailable")
        shell.connect(Usage())
        shell.refreshUsage()
        for _ in 0..<200 where shell.usage == nil || shell.usageLoading { try await Task.sleep(for: .milliseconds(10)) }
        let panel = UsagePanel(shell: shell)
        #expect(panel.fittingSize.width == TrayMenuController.usageWidth && panel.fittingSize.height > empty.height + 150)
        panel.frame.size = panel.fittingSize
        try picture(panel, "tray-usage")
        let agents = TrayAgentRow(shell: shell)
        agents.frame.size = agents.fittingSize
        #expect(agents.frame.width == TrayMenuController.usageWidth && (38...44).contains(agents.frame.height))
        try picture(agents, "tray-agent")
        let menu = SidebarAccountMenu(shell: shell, settings: {}, sidebarWidth: 260)
        menu.frame.size = menu.fittingSize
        try picture(menu, "account-menu")
        await shell.stop()
    }

    @Test func theVoiceCardAndButtonAreDrawnForWhatTheyDo() async throws {
        _ = NSApplication.shared
        let name = "voice-card-look", voice = VoiceControl(defaults: TestDefaults.store(name))
        let button = VoiceFooterButton(voice: voice)
        button.frame = NSRect(x: 0, y: 0, width: button.fittingSize.width, height: VoiceFooterButton.height)
        #expect(button.frame.width == 42)
        try picture(button, "voice-button")
        // Over a page, as the sidebar has it: as tall as all it says.
        let page = PaintedView(), state = VoiceCardState()
        page.frame.size = NSSize(width: 260, height: 300)
        let overlay = VoiceCardOverlay(voice: voice, state: state, over: page)
        defer { withExtendedLifetime(overlay) {} }
        state.open()
        defer { state.close() }
        for _ in 0..<100 where page.subviews.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        let card = try #require(page.subviews.first as? VoiceCard)
        page.layoutSubtreeIfNeeded()
        func labels(_ view: NSView) -> [NSTextField] { (view as? NSTextField).map { [$0] } ?? view.subviews.flatMap(labels) }
        let title = try #require(labels(card).first { $0.stringValue == String(localized: "Voice control is off") })
        #expect(card.frame.width == 244 && card.bounds.contains(title.convert(title.bounds, to: card)), "\(card.frame) \(title.frame)")
        try picture(page, "voice-card")
    }

    /// Search in its own window: as tall as what it lists, the lit row and the chips following the model, a pick opening its row.
    @Test func searchListsPicksAndIsWorkedWithTheKeys() async throws {
        _ = NSApplication.shared
        func item(_ id: String, _ title: String, days: Double, kind: ThreadSearchItem.Kind = .session) -> ThreadSearchItem {
            ThreadSearchItem(destination: .session(id), kind: kind, title: title, project: "Cascade", date: Date(timeIntervalSinceNow: -days * 86400))
        }
        let model = ThreadSearchViewModel(items: [item("a", "Fix toolbar", days: 0), item("b", "Toolbar chat", days: 1, kind: .chat), item("c", "Memory", days: 9)])
        let panel = ThreadSearchPanel(model: model)
        panel.frame.size = panel.fittingSize
        panel.layoutSubtreeIfNeeded()
        let tall = panel.fittingSize.height
        #expect(panel.fittingSize.width == ThreadSearchPanel.width + 2 * ThreadSearchPanel.shadowInset)
        try picture(panel, "search")
        var resized = 0
        panel.resized = { resized += 1 }
        model.query = "Memory"
        for _ in 0..<100 where resized == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(resized > 0 && panel.fittingSize.height < tall)
        func find<V: NSView>(_ type: V.Type, _ view: NSView) -> V? { view as? V ?? view.subviews.lazy.compactMap { find(type, $0) }.first }
        let field = try #require(find(LineField.self, panel)), table = try #require(find(NSTableView.self, panel))
        #expect(field.keys(#selector(NSResponder.insertTab(_:))) && model.scope != .all)
        model.scope = .all
        for _ in 0..<100 where table.numberOfRows == 0 { try await Task.sleep(for: .milliseconds(10)) }
        var opened: ThreadSearchViewModel.Action?
        model.onAction = { opened = $0 }
        let row = try #require((0..<table.numberOfRows).first { panel.tableView(table, shouldSelectRow: $0) })
        table.selectRowIndexes([row], byExtendingSelection: false)
        #expect(opened != nil, "a row picked opens it")
    }

    /// What the conversations said comes after the titles: the list stays where the person scrolled it, with the first row still lit.
    @Test func searchStaysWhereItIsScrolledAsMoreIsFound() async throws {
        _ = NSApplication.shared
        let items = (0..<40).map { ThreadSearchItem(destination: .session("\($0)"), kind: .session, title: "Task \($0)", project: "Cascade", date: Date(timeIntervalSinceNow: -Double($0) * 60)) }
        let model = ThreadSearchViewModel(items: items, contentSearch: { _ in [ThreadSearchHit(destination: .session("0"), snippet: "a task")] }, pause: .milliseconds(400))
        let panel = ThreadSearchPanel(model: model)
        panel.frame.size = panel.fittingSize
        panel.layoutSubtreeIfNeeded()
        func find<V: NSView>(_ type: V.Type, _ view: NSView) -> V? { view as? V ?? view.subviews.lazy.compactMap { find(type, $0) }.first }
        let table = try #require(find(NSTableView.self, panel)), clip = try #require(table.enclosingScrollView).contentView
        model.query = "task"
        try await Task.sleep(for: .milliseconds(100))
        try #require(table.numberOfRows == 40 && model.searchingContent)
        clip.scroll(to: NSPoint(x: 0, y: 600))
        var found = false
        panel.resized = { found = true }
        for _ in 0..<200 where !found { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(50))
        #expect(found && model.snippet(for: items[0]) != nil && model.highlighted == items[0].id)
        #expect(clip.bounds.minY == 600)
        model.move(1)
        try await Task.sleep(for: .milliseconds(50))
        #expect(clip.bounds.minY < 100, "the keys bring their row into sight")
    }

    /// A page taken away with a sheet up takes the sheet with it: nothing is left to answer its buttons.
    @Test func aSheetGoesWithThePageThatAskedForIt() async throws {
        let page = NSView(), window = NSWindow.aside(page, width: 500, height: 400)
        defer { window.close() }
        final class Asked: NSViewController { override func loadView() { view = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 100)) } }
        var slot: SheetSlot? = SheetSlot()
        slot?.show("ask", over: page) { Asked() }
        try await settle { window.attachedSheet != nil }
        #expect(window.attachedSheet != nil && slot != nil)
        slot = nil
        try await settle { window.attachedSheet == nil }
        #expect(window.attachedSheet == nil)
    }

    /// A toolbar draws the glass in its items over everything else in them: before macOS 27 the switch's chosen icon is in its thumb, where the thumb is.
    @Test func theToolbarsSwitchHasItsIconInTheGlass() throws {
        let view = PillBar(label: "Terminal / Chat", identifier: "agent-mode", glass: true)
        view.show(AgentView.allCases.map { .init(id: $0.id, title: $0.title, symbol: $0.symbol) }, selection: AgentView.chat.id)
        let window = NSWindow.aside(view, width: 90, height: 36)
        defer { window.close() }
        view.layoutSubtreeIfNeeded()
        let thumb = try #require(view.first(NSGlassEffectView.self)), chat = try #require(view.button("agent-mode-chat"))
        let icon = try #require(thumb.contentView?.first(NSImageView.self) { $0.image == chat.image })
        #expect(chat.contentTintColor == .clear)
        #expect(icon.convert(icon.bounds, to: view) == chat.convert(chat.bounds, to: view) && thumb.convert(thumb.bounds, to: view) == chat.convert(chat.bounds, to: view))
    }

    /// A model outlives the pages that show it: one gone is not still subscribed to it, whichever way it ended.
    @Test func whatHasEndedIsNoLongerWatching() async throws {
        let told = Told()
        var runs = 0
        weak var ended: Observing.End?, dropped: Observing.End?, quick: Observing.End?
        let first = Observing { runs += 1; _ = told.value }
        ended = first.ending
        #expect(ended != nil)
        first.end()
        do { let second = Observing { runs += 1; _ = told.value }; dropped = second.ending }
        // Ended by its own run, as a page that takes itself away is.
        var third: Observing?
        third = Observing { [weak told] in _ = told?.other; third?.end() }
        quick = third?.ending
        told.other = 1
        try await settle { ended == nil && dropped == nil && quick == nil }
        #expect(ended == nil && dropped == nil && quick == nil)
        told.value = "b"
        try await Task.sleep(for: .milliseconds(50))
        #expect(runs == 2)
        withExtendedLifetime((first, third)) {}
    }

    @Observable @MainActor final class Told { var value = "a"; var other = 0 }
    @Test func whatIsDoneOnceForAValueIsNotDoneAgainForTheSameOne() async throws {
        let told = Told()
        var done: [String] = [], runs = 0
        let observing = Observing(changed: { runs += 1; return told.other < 100 ? told.value : "" }) { done.append($0) }
        defer { observing.end() }
        told.other = 1
        try await settle { runs == 2 }
        told.value = "b"
        try await settle { done.count == 2 }
        #expect(runs == 3 && done == ["a", "b"])
    }
}
