import Foundation
import Observation

@MainActor @Observable final class CLISettingsViewModel {
    enum Action: Equatable { case showWelcome }
    @ObservationIgnored var onAction: (Action) -> Void = { _ in }
    @ObservationIgnored var canAct: () -> Bool = { true }
    private(set) var retired = false
    private(set) var actionError: String?
    private(set) var availability: [String: CLIAvailability] = [:]
    private(set) var hooks: [String: String] = [:]
    private(set) var probing = false
    private(set) var loadingHooks = false
    private(set) var changing: ManagedCLI?
    private(set) var probeError: String?
    private(set) var hookError: String?
    private(set) var message: String?
    @ObservationIgnored private var service: (any CLISettingsService)?
    @ObservationIgnored private var probeTask: Task<Void, Never>?
    @ObservationIgnored private var hookTask: Task<Void, Never>?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var readGeneration = UUID()
    @ObservationIgnored private var mutationTask: Task<Void, Never>?
    @ObservationIgnored private let copy: (String) -> Void
    @ObservationIgnored private let openBrowser: (URL) -> Bool

    let accountUsage: [AccountProvider: AgentAccountUsage]
    @ObservationIgnored private var accountTask: Task<Void, Never>?
    private(set) var installingSwap: AccountProvider?
    private(set) var installErrors: [AccountProvider: String] = [:]
    private(set) var addingAccount: AccountProvider?
    private(set) var accountErrors: [AccountProvider: String] = [:]
    private(set) var accountNotes: [AccountProvider: String] = [:]

    init(copy: @escaping (String) -> Void, openBrowser: @escaping (URL) -> Bool, defaults: UserDefaults = .standard) {
        self.copy = copy; self.openBrowser = openBrowser
        accountUsage = Dictionary(uniqueKeysWithValues: AccountProvider.allCases.map { ($0, AgentAccountUsage($0, defaults: defaults)) })
    }
    func connect(_ service: any CLISettingsService) {
        guard !retired else { return }
        _ = disconnect()
        self.service = service
        for usage in accountUsage.values { usage.service = service }
    }
    func label(_ cli: ManagedCLI) -> String { availability[cli.rawValue]?.label(for: cli) ?? (probing ? String(localized: "Checking…") : String(localized: "Not checked")) }
    func hookLabel(_ cli: ManagedCLI) -> String {
        guard let status = hooks[cli.rawValue] else { return loadingHooks ? String(localized: "Checking…") : String(localized: "Not checked") }
        return switch status { case "installed": String(localized: "Installed"); case "outdated": String(localized: "Update available"); default: String(localized: "Not installed") }
    }
    /// An install from before a hook was added still works; installing again is what adds it.
    func hookAction(_ cli: ManagedCLI) -> String {
        switch hooks[cli.rawValue] { case "installed": String(localized: "Remove hook"); case "outdated": String(localized: "Update hook"); default: String(localized: "Install hook") }
    }
    func canChange(_ cli: ManagedCLI) -> Bool {
        !retired && cli.supportsHooks && service != nil && changing == nil && hooks[cli.rawValue] != nil
    }
    func refresh(includeHooks: Bool = true) {
        guard !retired, let service else { return }
        let requestGeneration = readGeneration
        if probeTask == nil {
            probing = true
            probeTask = Task {
                defer { if readGeneration == requestGeneration { probeTask = nil; probing = false } }
                do {
                    let result = try await service.probe()
                    try Task.checkCancellation()
                    guard readGeneration == requestGeneration else { return }
                    availability = result; probeError = nil
                    for provider in AccountProvider.allCases where result[provider.tool.rawValue]?.present == true { installErrors[provider] = nil }
                } catch { if !Task.isCancelled && readGeneration == requestGeneration { probeError = error.localizedDescription } }
            }
        }
        if includeHooks && hookTask == nil && changing == nil && !changingStatusLine {
            loadingHooks = true
            hookTask = Task {
                defer { if readGeneration == requestGeneration { hookTask = nil; loadingHooks = false } }
                do {
                    let result = try await service.hooks()
                    try Task.checkCancellation()
                    guard readGeneration == requestGeneration else { return }
                    hooks = result; hookError = nil
                } catch { if !Task.isCancelled && readGeneration == requestGeneration { hookError = error.localizedDescription } }
            }
        }
    }
    func installSwap(_ provider: AccountProvider) {
        guard availability[provider.tool.rawValue]?.present == false else { return }
        changeAccounts(provider, install: true, addition: nil)
    }

    func addAccount(_ addition: AccountAddition, to provider: AccountProvider, install: Bool) {
        guard AccountAddition.valid(addition.alias), accountUsage[provider]?.loading == false else { return }
        changeAccounts(provider, install: install, addition: addition)
    }

    private func changeAccounts(_ provider: AccountProvider, install: Bool, addition: AccountAddition?) {
        guard !retired, canAct(), let service, accountTask == nil else { return }
        let request = generation
        installingSwap = install ? provider : nil
        addingAccount = addition == nil ? nil : provider
        installErrors[provider] = nil
        accountErrors[provider] = nil
        accountNotes[provider] = nil
        accountTask = Task {
            defer {
                if generation == request { accountTask = nil; installingSwap = nil; addingAccount = nil }
            }
            do {
                try Task.checkCancellation()
                if install {
                    let installed = try await service.installSwap(provider)
                    // A probe started before the install finished may still say it was missing.
                    await probeTask?.value
                    guard generation == request else { return }
                    availability[provider.tool.rawValue] = installed
                    installingSwap = nil
                }
                guard let addition, generation == request else { return }
                accountNotes[provider] = addition.login ? String(localized: "Complete sign-in in your browser…") : String(localized: "Saving current login…")
                try await service.addAccount(addition, to: provider)
                guard generation == request else { return }
                accountNotes[provider] = String(localized: "Account saved. Choose it under Session account or in the model picker.")
                accountUsage[provider]?.refresh()
            } catch {
                guard generation == request else { return }
                accountNotes[provider] = nil
                if installingSwap == provider { installErrors[provider] = error.localizedDescription }
                else { accountErrors[provider] = error.localizedDescription }
            }
        }
    }

    func loadAccounts(_ provider: AccountProvider) {
        guard !retired, canAct(), addingAccount != provider else { return }
        accountErrors[provider] = nil
        accountNotes[provider] = nil
        accountUsage[provider]?.refresh()
    }

    func setAccountPicker(_ enabled: Bool, for provider: AccountProvider) {
        guard !retired, canAct() else { return }
        accountUsage[provider]?.setEnabled(enabled)
    }

    func chooseAccount(_ account: SessionAccount, for provider: AccountProvider) {
        guard !retired, canAct() else { return }
        accountUsage[provider]?.choose(account)
    }

    private var statusLine: String? { hooks[APICLISettingsService.statusLineKey] }
    var statusLineInstalled: Bool { statusLine == "installed" }
    private(set) var changingStatusLine = false
    var statusLineLabel: String {
        guard let statusLine else { return loadingHooks ? String(localized: "Checking…") : String(localized: "Not checked") }
        return statusLine == "installed" ? String(localized: "Installed") : String(localized: "Not installed")
    }
    var canChangeStatusLine: Bool { !retired && service != nil && changing == nil && !changingStatusLine && statusLine != nil }
    func requestToggleStatusLine() {
        guard canChangeStatusLine, canAct(), mutationTask == nil else { return }
        let started = generation
        mutationTask = Task { await toggleStatusLine(); mutationTask = nil; reloadIfReconnected(since: started) }
    }
    func toggleStatusLine() async {
        guard canChangeStatusLine, let service else { return }
        let installed = !statusLineInstalled
        let requestGeneration = generation
        changingStatusLine = true; hookError = nil; message = nil
        defer { changingStatusLine = false }
        // A read started before this edit must not replace its returned status.
        hookTask?.cancel(); await hookTask?.value
        guard requestGeneration == generation else { return }
        do {
            let result = try await service.setStatusLine(installed: installed)
            guard requestGeneration == generation else { return }
            hooks = result
            message = installed ? String(localized: "Claude Code status line installed.") : String(localized: "Claude Code status line removed.")
        } catch { if requestGeneration == generation { hookError = error.localizedDescription } }
    }
    func toggleHook(_ cli: ManagedCLI) async {
        guard canChange(cli), let service else { return }
        let installed = hooks[cli.rawValue] != "installed"
        let requestGeneration = generation
        changing = cli; hookError = nil; message = nil
        defer { changing = nil }
        // A read started before this edit must not replace its returned status.
        hookTask?.cancel(); await hookTask?.value
        guard requestGeneration == generation else { return }
        do {
            let result = try await service.setHook(cli, installed: installed)
            guard requestGeneration == generation else { return }
            hooks = result
            message = installed ? String(localized: "\(cli.title) hooks installed.") : String(localized: "\(cli.title) hooks removed.")
        } catch { if requestGeneration == generation { hookError = error.localizedDescription } }
    }
    func copyLogin(_ cli: ManagedCLI) {
        guard !retired, canAct(), let command = cli.loginCommand else { return }
        copy(command); actionError = nil
    }
    func copyInstall(_ cli: ManagedCLI) {
        guard !retired, canAct(), let command = installCommand(cli) else { return }
        copy(command); actionError = nil
    }
    /// The install line for `cli`, when it has one worth copying.
    func installCommand(_ cli: ManagedCLI) -> String? { cli.installCommand }
    func openGuide(_ cli: ManagedCLI) {
        guard !retired, canAct() else { return }
        actionError = openBrowser(cli.installationGuide) ? nil : String(localized: "macOS could not open the installation guide.")
    }
    /// Presenting is the coordinator's: the welcome is a sheet on the main window, not on Settings.
    func showWelcome() { if !retired { onAction(.showWelcome) } }
    func requestToggleHook(_ cli: ManagedCLI) {
        guard canChange(cli), canAct(), mutationTask == nil else { return }
        let started = generation
        mutationTask = Task { await toggleHook(cli); mutationTask = nil; reloadIfReconnected(since: started) }
    }
    /// A backend that reconnects mid-edit drops the edit's returned status, and the refresh that
    /// came with the reconnect skipped the hooks because the edit was still running.
    private func reloadIfReconnected(since started: UUID) { if started != generation { refresh() } }
    func waitForMutation() async { await mutationTask?.value }
    @discardableResult func cancelReads() -> [Task<Void, Never>] {
        let reads = [probeTask, hookTask].compactMap { $0 } + accountUsage.values.compactMap { $0.cancel(disconnecting: service == nil) }
        readGeneration = UUID(); reads.forEach { $0.cancel() }
        probeTask = nil; hookTask = nil; probing = false; loadingHooks = false
        return reads
    }
    func disconnect() -> [Task<Void, Never>] {
        generation = UUID(); service = nil
        installErrors = [:]; accountErrors = [:]; accountNotes = [:]
        // A browser login can stay open for minutes. Embedded requests
        // complete when the backend stops, so Quit must reach backend.stop().
        accountTask?.cancel()
        accountTask = nil; installingSwap = nil; addingAccount = nil
        return cancelReads() + [mutationTask].compactMap { $0 }
    }
    func retire() { retired = true; onAction = { _ in }; canAct = { false }; _ = disconnect() }
    func stop() async {
        for task in disconnect() { await task.value }
    }
}
