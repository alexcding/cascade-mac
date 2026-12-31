import AppKit

/// The chosen section's page: one card per group, one row per setting. Only the section on show has views; what it shows is its
/// models'.
@MainActor enum SettingsPages {
    static func form(_ section: SettingsSection, model: SettingsViewModel, shell: ShellStore, voice: VoiceControl) -> GroupedForm {
        let sections = switch section {
        case .general: general(model, shell: shell)
        case .notifications: NotificationSettings.sections(model, shell: shell)
        case .terminal: TerminalSettings.sections(fonts: model.fonts, shell: shell)
        case .editor: EditorSettings.sections(fonts: model.fonts, icons: model.fileIcons, shell: shell)
        case .worktrees: WorktreeSettings.sections(model)
        case .voice: VoiceSettings.sections(voice)
        case .shortcuts: ShortcutsSettings.sections(model)
        case .remote: RemoteSettings.sections(model.remote)
        case .testRunners: TestRunnerSettings.sections(model.testRunners)
        case .clis: CLISettings.sections(model)
        case .accounts: AgentAccountSettings.sections(model)
        case .system: [ResourceUsageSettings.section(model.resources), DiagnosticsSettings.section(model.diagnostics)]
        case .activity: [FormSection]() // Not a form; `SettingsDetailController` shows it.
        }
        return GroupedForm(sections + [problem(model), loading(model)])
    }

    private static func problem(_ model: SettingsViewModel) -> FormSection {
        .problem({ model.error }, then: [NSStackView.bar([PressButton(String(localized: "Reload Settings")) { [weak model] in model?.refresh() }])])
    }
    private static func loading(_ model: SettingsViewModel) -> FormSection {
        let spinner = NSProgressIndicator.small()
        let section = FormSection(rows: [NSStackView.bar([spinner, NSTextField.line(String(localized: "Loading settings…"))])])
        section.follow { [weak section] in
            let loading = model.loading && !model.loaded
            section?.isHidden = !loading
            spinner.turn(loading)
        }
        return section
    }

    // MARK: - General

    private static func general(_ model: SettingsViewModel, shell: ShellStore) -> [FormSection] {
        let theme = ChoiceButton<AppAppearance>(label: String(localized: "Theme"), identifier: "settings-theme", quiet: true) { [weak shell] in shell?.setAppearance($0) }
        let appearance = FormSection(String(localized: "Appearance"), rows: [FormRow(String(localized: "Appearance"), [theme])])
        appearance.follow { theme.show(AppAppearance.allCases.map { ($0, $0.title) }, selection: shell.appearance) }
        let agent = ChoiceButton<SessionAgent>(label: String(localized: "Default session agent"), identifier: "settings-default-agent", quiet: true) { [weak shell] in shell?.setDefaultAgent($0) }
        let agents = FormSection(String(localized: "Default agent"), rows: [FormRow(String(localized: "New session agent"), [agent])])
        agents.follow { agent.show(SessionAgent.allCases.map { ($0, $0.label) }, selection: shell.defaultAgent) }
        return [appearance, LoginItemSettings.section(model.loginItem), MicrophoneSettings.section(model.microphone), agents,
                gitClient(shell), browsingData(model),
                // Appearance, the agent and the git client all save through the shell store.
                .problem({ shell.settingsError })]
    }

    private static func gitClient(_ shell: ShellStore) -> FormSection {
        let client = ChoiceButton<String>(label: String(localized: "Git client"), identifier: "settings-git-client", quiet: true) { [weak shell] in shell?.setGitClient($0) }
        let template = LineField(String(localized: "Command template"), identifier: "settings-git-client-command") { [weak shell] in shell?.gitClientCommandDraft = $0 }.bare()
        template.submitted = { [weak shell] in shell?.saveGitClientCommand() }
        let revert = PressButton(String(localized: "Revert Command")) { [weak shell] in shell?.revertGitClientCommand() }
        let save = PressButton(String(localized: "Save Command")) { [weak shell] in shell?.saveGitClientCommand() }
        let command = FormRow(String(localized: "Command template"), about: String(localized: "Use {path} for the checkout. Quotes group arguments; shell expansion and pipelines are not supported."), [template], wide: true)
        let buttons = NSStackView.bar([], [revert, save]), problem = NSTextField.problem()
        let section = FormSection(String(localized: "Git client"), rows: [FormRow(String(localized: "Open in Git client"), [client]), command, buttons, problem])
        section.follow { [weak section] in
            let chosen = shell.gitClient, custom = chosen == "custom"
            var choices = [(value: "", title: String(localized: "None"))] + ExternalTool.gitClients.map { (value: $0.id, title: $0.name) } + [(value: "custom", title: String(localized: "Custom…"))]
            if !choices.contains(where: { $0.value == chosen }) { choices.append((chosen, String(localized: "Unavailable (\(chosen))"))) }
            client.show(choices, selection: chosen)
            template.text = shell.gitClientCommandDraft
            for button in [revert, save] { button.isEnabled = shell.gitClientCommandDirty }
            for row in [command, buttons] { section?.hide(row, !custom) }
            section?.say(problem, custom ? shell.gitClientCommandError : nil)
        }
        return section
    }

    // MARK: - Browsing data

    /// One row per scope; each button asks first because both clears are immediate and cannot be undone. The notice below reports
    /// the last clear that landed.
    private static func browsingData(_ model: SettingsViewModel) -> FormSection {
        let clears = BrowsingDataScope.allCases.map { scope in
            let clear = PressButton(scope.buttonTitle, press: {}).named("settings-clear-\(scope.rawValue)")
            clear.press = { [weak model, weak clear] in if let window = clear?.window { ask(scope, over: window) { model?.clearBrowsingData(scope) } } }
            return (scope, clear)
        }
        let spinner = NSProgressIndicator.small(), busy = NSStackView.bar([spinner])
        let notice = NSTextField.row(color: Theme.palette.textSecondary.nsColor).named("settings-browsing-data-notice")
        let section = FormSection(String(localized: "Browsing data"), rows: clears.map { FormRow($0.title, [$1]) } + [busy, notice])
        section.follow { [weak section] in
            let clearing = model.clearingBrowsingData != nil
            clears.forEach { $1.isEnabled = !clearing }
            spinner.turn(clearing)
            section?.hide(busy, !clearing)
            section?.say(notice, model.browsingDataNotice)
        }
        return section
    }
    private static func ask(_ scope: BrowsingDataScope, over window: NSWindow, then clear: @escaping () -> Void) {
        let alert = NSAlert()
        alert.messageText = scope.confirmationTitle
        alert.informativeText = scope.confirmationMessage
        // Return does not press what cannot be undone.
        let button = alert.addButton(withTitle: scope == .history ? String(localized: "Clear History") : String(localized: "Clear Cookies"))
        button.hasDestructiveAction = true
        button.keyEquivalent = ""
        alert.addButton(withTitle: String(localized: "Cancel")).keyEquivalent = "\u{1b}"
        alert.beginSheetModal(for: window) { if $0 == .alertFirstButtonReturn { clear() } }
    }
}
