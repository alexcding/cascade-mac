import AppKit
import Testing

actor CLIFixture: CLISettingsService {
    var installed = true
    var installs = 0
    var signInGate: ProjectPageGate?
    func holdSignIn(_ gate: ProjectPageGate) { signInGate = gate }
    var additions: [(AccountProvider, AccountAddition)] = []
    func addAccount(_ addition: AccountAddition, to provider: AccountProvider) async throws {
        guard installed && !fails else { throw BackendError.operation("Sign-in failed") }
        if let gate = signInGate { try await gate.wait() }
        additions.append((provider, addition))
    }
    func removeSwap() { installed = false }
    func installSwap(_ provider: AccountProvider) async throws -> CLIAvailability {
        installs += 1
        if fails { throw BackendError.operation("Install failed") }
        installed = true
        return CLIAvailability(present: true)
    }
    var accountReads = 0
    var workOwner = "first"
    func replaceWorkOwner() { workOwner = "second" }
    var accountGate: ProjectPageGate?
    func holdAccounts(_ gate: ProjectPageGate) { accountGate = gate }
    func swapAccounts(_ provider: AccountProvider) async throws -> [SwapAccount] {
        accountReads += 1
        if let gate = accountGate { accountGate = nil; try await gate.wait() }
        if fails { throw BackendError.operation("Account list unavailable") }
        if provider == .codex {
            return [
                .init(email: "team@example.org", alias: "work", fiveHour: 15, sevenDay: 45, active: true, owner: workOwner),
                .init(email: "home@example.org", alias: "personal", fiveHour: 92, sevenDay: 63),
                .init(email: "shared@example.org", alias: nil, fiveHour: nil, sevenDay: nil, emailAmbiguous: true),
                .init(email: "shared@example.org", alias: nil, fiveHour: nil, sevenDay: nil, emailAmbiguous: true)
            ]
        }
        return [
            .init(email: "dev@example.org", alias: "dev", fiveHour: 32, sevenDay: 45, active: true),
            .init(email: "same@example.org", alias: "work", fiveHour: 12, sevenDay: nil, fiveHourReset: "2020-06-30T05:00:00Z"),
            .init(email: "same@example.org", alias: nil, fiveHour: nil, sevenDay: nil),
            .init(email: "--debug", alias: nil, fiveHour: nil, sevenDay: nil)
        ]
    }
    var probes = 0
    var mutations: [String] = []
    var statuses = ["claude": "absent", "codex": "absent"]
    var fails = false
    var probeGate: ProjectPageGate?
    var hooksGate: ProjectPageGate?
    var mutationGate: ProjectPageGate?
    func fail(_ value: Bool) { fails = value }
    func holdProbe(_ gate: ProjectPageGate) { probeGate = gate }
    func holdHooks(_ gate: ProjectPageGate) { hooksGate = gate }
    func holdMutation(_ gate: ProjectPageGate) { mutationGate = gate }
    func probe() async throws -> [String: CLIAvailability] {
        probes += 1
        if let gate = probeGate { probeGate = nil; try await gate.wait() }
        try await Task.sleep(for: .milliseconds(100))
        if fails { throw BackendError.operation("Probe unavailable") }
        return ["gh": CLIAvailability(present: true, authed: nil), "claude": CLIAvailability(present: true), "cswap": CLIAvailability(present: installed), "xswap": CLIAvailability(present: installed)]
    }
    func hooks() async throws -> [String: String] {
        let result = statuses
        if let gate = hooksGate { hooksGate = nil; try await gate.wait() }
        try await Task.sleep(for: .milliseconds(20))
        return result
    }
    func setHook(_ cli: ManagedCLI, installed: Bool) async throws -> [String: String] {
        mutations.append(cli.rawValue)
        if let gate = mutationGate { mutationGate = nil; try await gate.wait() }
        try await Task.sleep(for: .milliseconds(30))
        if fails { throw BackendError.operation("Hook file unavailable") }
        statuses[cli.rawValue] = installed ? "installed" : "absent"
        return statuses
    }
}

@MainActor @Suite(.serialized, .timeLimit(.minutes(1))) struct ClaudeSwapSettingsTests {
    @Test func addAccountOffersBrowserAndCurrentLoginAndRefreshesAccounts() async throws {
        let fixture = PagesFixture(), service = CLIFixture()
        defer { fixture.close() }
        await service.removeSwap()
        fixture.model.clis.connect(service)
        fixture.model.section = .accounts
        for (provider, signIn) in [(AccountProvider.claude, true), (.codex, false)] {
            let tool = provider.tool.rawValue
            func addButton() -> PressButton? {
                fixture.window.contentView?.first(PressButton.self) { $0.accessibilityIdentifier() == "\(tool)-add" }
            }
            try await settle { addButton()?.isEnabled == true && !fixture.model.clis.probing }
            try #require(addButton()).press()
            try await settle { fixture.window.attachedSheet?.isVisible == true }
            let sheet = try #require(fixture.window.attachedSheet)
            try await Task.sleep(for: .milliseconds(300))
            let field = try #require(sheet.contentView?.first(LineField.self) { $0.accessibilityIdentifier() == "\(tool)-alias" })
            let title = signIn ? String(localized: "Install and Sign In") : String(localized: "Save Current Login")
            let button = try #require(sheet.contentView?.first(NSButton.self) { $0.title == title })
            for invalid in ["", "--switch", "123", "default", "two words", "work;exit", String(repeating: "a", count: 65)] {
                field.typed(invalid)
                #expect(!button.isEnabled)
            }
            sheet.makeFirstResponder(field)
            let editor = try #require(field.currentEditor() as? NSTextView)
            editor.insertText("work", replacementRange: NSRange(location: 0, length: 0))
            #expect(field.text == "work")
            #expect(button.isEnabled)
            button.performClick(nil)
            try await settle { fixture.window.attachedSheet == nil }
            for _ in 0..<100 where fixture.model.clis.accountUsage[provider]?.accounts == nil {
                try await Task.sleep(for: .milliseconds(25))
            }
            #expect(fixture.model.clis.canAct())
            #expect(field.text == "work")
            #expect(await service.installs == 1)
            try #require(fixture.model.clis.accountUsage[provider]?.accounts != nil, "Missing accounts after adding \(tool)")
            #expect(await service.additions.last?.0 == provider)
            #expect(await service.additions.last?.1 == AccountAddition(alias: "work", login: signIn))
            fixture.model.applicationActiveChanged(true)
        }
        #expect(await service.installs == 1)
        #expect(await service.accountReads == 2)
    }

    @Test func agentAccountsIsAnIndependentSettingsPage() async throws {
        let fixture = PagesFixture(), service = CLIFixture()
        defer { fixture.close() }
        await service.removeSwap()
        let model = fixture.model
        model.clis.connect(service)
        func button(_ name: String) -> PressButton? {
            fixture.window.contentView?.first(PressButton.self) { $0.accessibilityIdentifier() == name }
        }
        let sidebar = try #require(fixture.window.contentView?.first(NSTableView.self) { $0.identifier?.rawValue == "settings-sidebar" })
        let row = try #require(SettingsSection.allCases.firstIndex(of: .accounts))
        sidebar.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        try await settle { model.section == .accounts && button("cswap-install")?.isHidden == false }
        #expect(button("xswap-install")?.isHidden == false)
        #expect(model.clis.hooks.isEmpty)
        #expect(await service.accountReads == 0)
        try #require(button("cswap-install")).press()
        try await settle { button("cswap-load")?.isHidden == false }
        try #require(button("cswap-load")).press()
        try await settle { model.clis.accountUsage[.claude]?.savedAccounts.isEmpty == false }
        #expect(await service.installs == 1)
        #expect(await service.accountReads == 1)
        model.applicationActiveChanged(true)
        try await settle { button("xswap-load")?.isHidden == false }
        for tool in ["cswap", "xswap"] {
            let note = try #require(fixture.window.contentView?.first(NSTextField.self) { $0.accessibilityIdentifier() == "\(tool)-mapping-help" })
            #expect(!note.isHiddenOrHasHiddenAncestor && note.isSelectable)
            #expect(note.stringValue.contains("\(tool) map work ~/Work"))
        }
        fixture.window.picture("agent-accounts")
        model.section = .clis
        try await settle { button("cli-show-welcome") != nil }
        #expect(button("cswap-load") == nil && button("xswap-load") == nil)
    }

    @Test func codexInstallAndQuotasAreIndependentOfClaude() async throws {
        let defaults = TestDefaults.store("xswap"), service = CLIFixture()
        await service.removeSwap()
        let model = CLISettingsViewModel(copy: { _ in }, openBrowser: { _ in true }, defaults: defaults)
        model.connect(service)
        model.refresh()
        while model.probing { await Task.yield() }
        let section = AgentAccountSettings.swap(model, .codex)
        let install = try #require(section.first(PressButton.self) { $0.accessibilityIdentifier() == "xswap-install" })
        #expect(!install.isHidden && !ManagedCLI.required.contains(.xswap))
        install.press()
        while model.installingSwap != nil { await Task.yield() }
        #expect(model.label(.xswap) == "Installed" && model.label(.cswap) == "Not installed")
        #expect(await service.accountReads == 0)
        let usage = try #require(model.accountUsage[.codex])
        model.loadAccounts(.codex)
        while usage.loading { await Task.yield() }
        model.setAccountPicker(true, for: .codex)
        model.chooseAccount(.saved("work"), for: .codex)
        #expect(AccountProvider.codex.read(defaults) == .saved("work"))
        #expect(AccountProvider.claude.read(defaults) == .standard)
        #expect(AccountProvider.claude.pickerNames(in: defaults) == nil)
        let shell = ShellStore(preferences: defaults)
        shell.accounts = model.accountUsage
        #expect(shell.accountUsage(for: "codex")?.rows.first?.week == 55)
        #expect(usage.rows.map(\.selector) == ["work", "personal"])
        try await settle {
            section.first(NSTextField.self) { $0.stringValue.contains("xswap rename") && !$0.isHiddenOrHasHiddenAncestor } != nil
        }
        #expect(shell.accountUsage(for: "claude") == nil)
        await model.stop()
    }

    @Test func refreshedAliasRequiresReselectionForEachAffectedSession() async throws {
        let defaults = TestDefaults.store("changed-owner"), service = CLIFixture()
        let usage = AgentAccountUsage(.codex, defaults: defaults)
        usage.service = service
        usage.refresh()
        try await settle { !usage.loading }
        usage.setEnabled(true)
        usage.choose(.saved("work"))
        AccountProvider.codex.assign(.saved("work"), to: "job", in: defaults)
        let draft = SessionAccountPicker(.codex, defaults: defaults)
        draft.choose(.saved("work"))
        await service.replaceWorkOwner()
        usage.refresh()
        try await settle { !usage.loading }
        #expect(usage.selection == .unavailable)
        #expect(draft.selection == .unavailable)
        #expect(AgentLaunchOrigin.interactive.account(for: .codex, task: "job", in: defaults) == .unavailable)
        #expect(SessionAgent.codex.command(sessionID: "id", account: .unavailable) == nil)
        AccountProvider.inherit(from: "job", to: "fork", in: defaults)
        usage.choose(.saved("work"))
        #expect(AccountProvider.codex.read(defaults) == .saved("work"))
        #expect(AccountProvider.codex.override(for: "job", in: defaults) == .unavailable)
        #expect(AccountProvider.codex.override(for: "fork", in: defaults) == .unavailable)
    }

    @Test func sharedSessionLogsDoNotIdentifyTheDefaultAccount() throws {
        let data = Data(#"{"session":{"usedPct":48},"source":"sessionLog"}"#.utf8)
        var limits = try JSONDecoder().decode(UsageSnapshot.Limits.self, from: data)
        let usage = AgentAccountUsage(.codex, defaults: TestDefaults.store("log-quota"))
        func hasDefaultRow(_ limits: UsageSnapshot.Limits) -> Bool {
            let table = AccountUsageTable(usage, defaultLimits: limits)
            return table.first(NSTextField.self) { $0.stringValue == String(localized: "Default login") } != nil
        }
        #expect(!hasDefaultRow(limits))
        limits.source = nil
        #expect(hasDefaultRow(limits))
    }

    @Test func quitDoesNotWaitForEmbeddedSignIn() async throws {
        let service = CLIFixture(), gate = ProjectPageGate()
        await service.holdSignIn(gate)
        let model = CLISettingsViewModel(copy: { _ in }, openBrowser: { _ in true }, defaults: TestDefaults.store("sign-in-stop"))
        model.connect(service)
        model.addAccount(.init(alias: "work", login: true), to: .claude, install: false)
        await gate.waitForStart()
        // The embedded transport can return only after the backend is stopped.
        // Simulate an uncooperative request, with a deadline for test failures.
        let deadline = Task {
            try await Task.sleep(for: .seconds(3))
            Issue.record("Stop waited for the pending browser sign-in")
            await gate.finish()
        }
        await model.stop()
        deadline.cancel()
        #expect(model.addingAccount == nil)
        await gate.finish()
        while await service.additions.isEmpty { await Task.yield() }
        #expect(model.accountNotes.isEmpty && model.accountErrors.isEmpty)
        #expect(await service.accountReads == 0)
    }

    @Test func installButtonRetriesAndChecksInstallationWithoutReadingAccounts() async throws {
        let service = CLIFixture()
        await service.removeSwap()
        let model = CLISettingsViewModel(copy: { _ in }, openBrowser: { _ in true }, defaults: TestDefaults.store("swap-install"))
        model.connect(service); model.refresh()
        while model.probing { await Task.yield() }
        let section = AgentAccountSettings.swap(model, .claude)
        func findButton(in view: NSView) -> PressButton? {
            if let button = view as? PressButton, button.accessibilityIdentifier() == "cswap-install" { return button }
            for child in view.subviews {
                if let button = findButton(in: child) { return button }
            }
            return nil
        }
        let button = try #require(findButton(in: section))
        #expect(!button.isHidden && button.isEnabled)
        await service.fail(true)
        button.press()
        while model.installingSwap != nil { await Task.yield() }
        #expect(model.installErrors[.claude] == "Install failed" && model.label(.cswap) == "Not installed")
        await service.fail(false)
        button.press(); button.press()
        while model.installingSwap != nil { await Task.yield() }
        #expect(model.installErrors[.claude] == nil && model.label(.cswap) == "Installed")
        #expect(await service.installs == 2)
        #expect(await service.accountReads == 0)
        await model.stop()
    }

    @Test func claudeSwapLoadsOnDemandAndKeepsOnlyTheSelection() async throws {
        let defaults = TestDefaults.store("cswap"), service = CLIFixture()
        var copied = ""
        let model = CLISettingsViewModel(copy: { copied = $0 }, openBrowser: { _ in true }, defaults: defaults)
        model.connect(service); model.refresh()
        while model.probing { await Task.yield() }
        #expect(await service.accountReads == 0)
        let usage = try #require(model.accountUsage[.claude])
        #expect(!ManagedCLI.required.contains(.cswap) && !ManagedCLI.cswap.supportsHooks)
        #expect(model.label(.cswap) == "Installed" && usage.selection == .standard)
        model.copyInstall(.cswap)
        #expect(copied == "uv tool install claude-swap")
        model.loadAccounts(.claude); model.loadAccounts(.claude)
        while usage.loading { await Task.yield() }
        #expect(await service.accountReads == 1)
        #expect(usage.savedAccounts.map(\.value) == [.saved("dev@example.org"), .saved("work")])
        #expect(usage.savedAccounts.first?.title.contains("68% left") == true)
        #expect(!usage.enabled && AccountProvider.claude.pickerNames(in: defaults) == nil)
        model.setAccountPicker(true, for: .claude)
        #expect(AccountProvider.claude.pickerNames(in: defaults) == ["dev@example.org", "work"])
        model.setAccountPicker(false, for: .claude)
        #expect(AccountProvider.claude.pickerNames(in: defaults) == nil)
        model.chooseAccount(.saved("dev@example.org"), for: .claude)
        #expect(AccountProvider.claude.read(defaults) == .saved("dev@example.org"))
        await service.fail(true)
        model.loadAccounts(.claude)
        while usage.loading { await Task.yield() }
        #expect(usage.error == "Account list unavailable" && usage.accounts == nil)
        #expect(usage.selection == .saved("dev@example.org"))
        model.chooseAccount(.mapped, for: .claude)
        #expect(AccountProvider.claude.read(defaults) == .mapped)
        model.chooseAccount(.standard, for: .claude)
        #expect(AccountProvider.claude.read(defaults) == .standard)
        let gate = ProjectPageGate()
        await service.fail(false); await service.holdAccounts(gate)
        model.loadAccounts(.claude); await gate.waitForStart()
        let reads = model.cancelReads()
        await gate.finish()
        for read in reads { await read.value }
        #expect(usage.accounts == nil && !usage.loading && usage.error == nil)
        model.retire(); model.chooseAccount(.mapped, for: .claude)
        #expect(AccountProvider.claude.read(defaults) == .standard)
    }
}

@MainActor @Test(.timeLimit(.minutes(1))) func cliSettingsOldStopCannotClearReplacementProbeOrService() async throws {
    let old = CLIFixture(), fresh = CLIFixture(), oldGate = ProjectPageGate(), freshGate = ProjectPageGate()
    let model = CLISettingsViewModel(copy: { _ in }, openBrowser: { _ in true })
    await old.holdProbe(oldGate); model.connect(old); model.refresh(); await oldGate.waitForStart()
    let stop = Task { await model.stop() }
    while model.probing { await Task.yield() }
    await fresh.holdProbe(freshGate); model.connect(fresh); model.refresh(); await freshGate.waitForStart()
    await oldGate.finish(); await stop.value
    #expect(model.probing)
    model.refresh()
    #expect(await fresh.probes == 1)
    await freshGate.finish()
    while model.probing || model.loadingHooks { await Task.yield() }
    #expect(model.canChange(.claude) && model.label(.gh) == "Installed; sign-in status unavailable")
    await model.stop()
}

@MainActor @Test(.timeLimit(.minutes(1))) func cliSettingsLoadHooksIndependentlyAndRejectStaleReadsDuringEdits() async throws {
    let service = CLIFixture()
    let probeGate = ProjectPageGate(), hooksGate = ProjectPageGate(), mutationGate = ProjectPageGate()
    await service.holdProbe(probeGate)
    var copied: String?
    let model = CLISettingsViewModel(copy: { copied = $0 }, openBrowser: { _ in true })
    model.connect(service)
    #expect(await service.probes == 0) // construction/reconnect does not spawn probes
    model.refresh(); model.refresh()
    await probeGate.waitForStart()
    while model.loadingHooks { try await Task.sleep(for: .milliseconds(5)) }
    #expect(model.hooks["claude"] == "absent" && model.probing)
    #expect(await service.probes == 1)
    await service.holdHooks(hooksGate)
    model.refresh() // read captures the old hook status before the edit
    await hooksGate.waitForStart()
    await service.holdMutation(mutationGate)
    let edit = Task { await model.toggleHook(.claude) }
    while model.changing == nil { await Task.yield() }
    await hooksGate.finish()
    await mutationGate.waitForStart()
    await model.toggleHook(.claude)
    await mutationGate.finish()
    await edit.value
    while model.loadingHooks { try await Task.sleep(for: .milliseconds(5)) }
    #expect(await service.mutations == ["claude"])
    #expect(model.hooks["claude"] == "installed")
    await probeGate.finish()
    while model.probing { try await Task.sleep(for: .milliseconds(5)) }
    #expect(model.label(.gh) == "Installed; sign-in status unavailable")
    await service.fail(true)
    await model.toggleHook(.claude)
    #expect(model.hooks["claude"] == "installed" && model.hookError == "Hook file unavailable")
    model.refresh()
    while model.probing { try await Task.sleep(for: .milliseconds(5)) }
    #expect(model.availability["gh"]?.present == true && model.probeError == "Probe unavailable")
    model.copyLogin(.gh)
    #expect(copied == "gh auth login")
    model.copyInstall(.ghWebhook); model.copyInstall(.gh) // only the extension has a one-line install
    #expect(copied == "gh extension install cli/gh-webhook")
    #expect(CLIAvailability(present: true).label(for: .ghWebhook) == "Installed"
        && CLIAvailability(present: false).label(for: .ghWebhook) == "Not installed")
    await service.fail(false)
    await model.toggleHook(.claude)
    #expect(model.hooks["claude"] == "absent")
    await model.stop()
    #expect(!model.canChange(.claude))
}

@Test func cliStatusDistinguishesMissingSignedOutAndUnknownAuthorization() {
    #expect(CLIAvailability(present: false, authed: false).label(for: .gh) == "Not found")
    #expect(CLIAvailability(present: true, authed: false).label(for: .gh) == "Not signed in")
    #expect(CLIAvailability(present: true, authed: true).label(for: .acli) == "Signed in")
    #expect(CLIAvailability(present: true).label(for: .claude) == "Installed")
    #expect(CLIAvailability(present: true).label(for: .acli) == "Installed; sign-in status unavailable")
}

@MainActor @Test(.timeLimit(.minutes(1)), arguments: [(ChatACPSettingsViewModel.Agent.claude, "chat_acp_claude"), (.codex, "chat_acp_codex")])
func chatsUseExternalACPOnlyWhenTurnedOnAndSaveAtOnce(agent: ChatACPSettingsViewModel.Agent, key: String) async throws {
    let service = SettingsFixture()
    let model = ChatACPSettingsViewModel(agent)
    #expect(model.usesExternalACP == nil)
    model.connect(service); model.refresh()
    while model.usesExternalACP == nil { try await Task.sleep(for: .milliseconds(5)) }
    #expect(model.usesExternalACP == false)
    await model.setUsesExternalACP(true)
    #expect(model.usesExternalACP == true && !model.saving)
    #expect(await service.writes == [[key: "true"]])
    // A failed save leaves the switch where it was, and says why.
    await service.fail(true)
    await model.setUsesExternalACP(false)
    #expect(model.usesExternalACP == true && model.error == "Save failed" && !model.saving)
    await service.fail(false)
    // Retired, it changes nothing.
    model.retire()
    await model.setUsesExternalACP(false)
    #expect(await service.writes.count == 1)
    #expect(ManagedCLI.webhooks == [.ghWebhook] && !ManagedCLI.required.contains(model.program))
    #expect(CLIAvailability(present: false).label(for: model.program) == "Not installed")
}
