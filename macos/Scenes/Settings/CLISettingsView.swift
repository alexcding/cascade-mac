import AppKit

/// Settings → Integrations: the tools Cascade runs, what they report back, and how often GitHub and Jira are asked.
@MainActor enum CLISettings {
    static func sections(_ model: SettingsViewModel) -> [FormSection] {
        [setup(model.clis), tools(model.clis), webhooks(model.webhooks, clis: model.clis), hooks(model.clis), statusLine(model.clis),
         codexPermissions(), chats(model.claudeChat, clis: model.clis), chats(model.codexChat, clis: model.clis), polling(model), jira(model)]
    }

    /// Reopens the first-run welcome. A card of its own at the top of the page: it covers the tools
    /// and the hooks alike, and the welcome reuses the CLI card, which must not offer to open itself.
    private static func setup(_ model: CLISettingsViewModel) -> FormSection {
        let run = PressButton(String(localized: "Run Setup Assistant…")) { [weak model] in model?.showWelcome() }.named("cli-show-welcome")
        return FormSection(rows: [FormRow(String(localized: "Setup assistant"), about: String(localized: "Walks through installing the tools and agent hooks again."), [run], centred: true),
                                  NSStackView.bar([MobileAppLink.button()])])
    }

    /// The "CLI integration" card, the welcome's too.
    static func tools(_ model: CLISettingsViewModel) -> FormSection {
        let spinner = NSProgressIndicator.small(), refresh = PressButton(String(localized: "Refresh")) { [weak model] in model?.refresh() }.named("cli-refresh")
        let problems = [NSTextField.problem(), .problem()]
        let section = FormSection(String(localized: "CLI integration"), trailing: [spinner, refresh], rows: [NSTextField.caption(String(localized: "Use your installed tools and existing sign-ins."))])
        for cli in ManagedCLI.required { section.add(tool(cli, model, in: section)) }
        problems.forEach { section.add($0) }
        section.follow { [weak section] in
            spinner.turn(model.probing)
            refresh.isEnabled = !model.probing
            section?.say(problems[0], model.probeError)
            section?.say(problems[1], model.actionError)
        }
        return section
    }

    /// One tool: whether it is here, and what gets it here and signed in.
    private static func tool(_ cli: ManagedCLI, _ model: CLISettingsViewModel, in section: FormSection) -> StatusRow {
        let install = PressButton(String(localized: "Install")) { [weak model] in model?.openGuide(cli) }
        let copy = PressButton(String(localized: "Copy Install Command")) { [weak model] in model?.copyInstall(cli) }
        copy.toolTip = model.installCommand(cli)
        let login = PressButton(String(localized: "Copy Login Command")) { [weak model] in model?.copyLogin(cli) }
        login.toolTip = cli.loginCommand
        login.isHidden = cli.loginCommand == nil
        let row = StatusRow(cli.title, identifier: "cli-status-\(cli.rawValue)", [install, copy, login])
        section.follow { [weak row] in
            let state = model.availability[cli.rawValue]
            install.isHidden = state?.present != false
            copy.isHidden = state?.present != false || model.installCommand(cli) == nil
            row?.show(model.label(cli), tone: tone(state, cli))
        }
        return row
    }
    /// Mirrors `CLIAvailability.label(for:)`. `authed` is only probed for CLIs that have a
    /// sign-in check (gh/acli), so nil means "not applicable" or "couldn't tell" — a warning tint
    /// there would contradict the "Installed" label sitting next to it.
    private static func tone(_ state: CLIAvailability?, _ cli: ManagedCLI) -> ThemeTone {
        guard let state, state.present else { return .neutral }
        switch state.authed {
        case true: return .success
        case false: return .warning
        default: return cli.supportsHooks || cli.isExtension ? .success : .neutral
        }
    }

    /// The "GitHub webhooks" card: pull request events delivered to automations
    /// as they happen, not on the next poll. It holds the gh extension the forwarders run, so what
    /// forwarding needs and whether it is on are read in one place.
    private static func webhooks(_ model: WebhookForwardingViewModel, clis: CLISettingsViewModel) -> FormSection {
        let title = String(localized: "Forward GitHub webhooks"), forward = SwitchButton(label: title, identifier: "settings-forward-webhooks", turned: { _ in })
        forward.turned = { [weak model, weak forward] value in
            Task { await model?.setEnabled(value); if let model { forward?.isOn = model.enabled } }
        }
        let status = NSTextField.caption(), problem = NSTextField.caption(color: Theme.palette.warn.nsColor, selectable: true)
        let projects = LiveRows<ForwardingProject> { project in
            let tag = StatusTag(identifier: "settings-forwarder-\(project.id)"), spinner = NSProgressIndicator.small()
            let fix = PressButton(String(localized: "Fix")) { [weak model] in
                guard let model, let repo = model.projects.first(where: { $0.id == project.id })?.repo else { return }
                Task { await model.fix(repo) }
            }
            fix.toolTip = String(localized: "Remove the repository's gh webhook forward hook, then start forwarding again.")
            let row = FormRow(project.name, about: " ", [tag, spinner, fix])
            return LiveRow(view: row) { [weak row] project in
                let detail = WebhookForwardingViewModel.detail(project), blocked = project.state == .hookExists
                row?.title.stringValue = project.name
                row?.about = detail.caption
                tag.show(detail.label, tone: detail.tone)
                spinner.turn(blocked && model.fixing == project.repo)
                fix.isHidden = !blocked
                fix.isEnabled = model.fixing == nil
            }
        }
        let section = FormSection(String(localized: "GitHub webhooks"))
        let fixed = ManagedCLI.webhooks.map { tool($0, clis, in: section) as NSView } + [
            FormRow(title, about: String(localized: "Pull request events reach Cascade as they happen: pull requests refresh and automations run at once. When disabled or unavailable, pull requests refresh when you look at them."), [forward]), status]
        section.follow { [weak section] in
            forward.isOn = model.enabled
            forward.isEnabled = model.settings != nil && !model.saving
            section?.set(fixed + projects.views(model.projects) + [problem])
            section?.say(status, model.status(extensionInstalled: clis.availability[ManagedCLI.ghWebhook.rawValue]?.present))
            section?.say(problem, model.error)
        }
        return section
    }

    /// An agent's turn hooks: installed or not, and what changes that. The welcome's too, under names of its own.
    static func hookRow(_ cli: ManagedCLI, _ model: CLISettingsViewModel, title: String, names: String = "", canChange: @escaping () -> Bool, in section: FormSection) -> StatusRow {
        let change = PressButton("") { [weak model] in model?.requestToggleHook(cli) }
        let row = StatusRow(title, identifier: "\(names)hook-status-\(cli.rawValue)", [change])
        section.follow { [weak row] in
            change.title = model.hookAction(cli)
            change.describe(change.title, identifier: "\(names)hook-toggle-\(cli.rawValue)")
            change.isEnabled = canChange()
            row?.show(model.hookLabel(cli), tone: model.hooks[cli.rawValue] == "installed" ? .success : .neutral, busy: model.changing == cli)
        }
        return row
    }
    static func statusLineRow(_ model: CLISettingsViewModel, title: String, names: String = "", canChange: @escaping () -> Bool, in section: FormSection) -> StatusRow {
        let change = PressButton("") { [weak model] in model?.requestToggleStatusLine() }
        let row = StatusRow(title, identifier: "\(names)statusline-status", [change])
        section.follow { [weak row] in
            change.title = model.statusLineInstalled ? String(localized: "Remove status line") : String(localized: "Install status line")
            change.describe(change.title, identifier: "\(names)statusline-toggle")
            change.isEnabled = canChange()
            row?.show(model.statusLineLabel, tone: model.statusLineInstalled ? .success : .neutral, busy: model.changingStatusLine)
        }
        return row
    }
    static var statusLineNote: NSTextField {
        .caption(String(localized: "Show context usage for Claude Code sessions started outside Cascade. Sessions started here already report it. Your existing status line is preserved."))
    }

    private static func hooks(_ model: CLISettingsViewModel) -> FormSection {
        let problem = NSTextField.problem(), message = NSTextField.row(color: Theme.palette.textSecondary.nsColor)
        let section = FormSection(String(localized: "Workflow hooks"), rows: [
            NSTextField.caption(String(localized: "Hooks report when an agent starts and finishes a turn. Installing or removing hooks preserves your other configuration."))])
        for cli in ManagedCLI.allCases where cli.supportsHooks { section.add(hookRow(cli, model, title: cli.title, canChange: { model.canChange(cli) }, in: section)) }
        section.add(problem)
        section.add(message)
        section.follow { [weak section] in
            section?.say(problem, model.hookError)
            section?.say(message, model.message)
        }
        return section
    }

    /// Claude Code reports its real context window only to its status line. Sessions the app launches
    /// get Cascade's for that launch alone; this installs it for the ones started by hand too.
    private static func statusLine(_ model: CLISettingsViewModel) -> FormSection {
        let section = FormSection(String(localized: "Context status line"), rows: [statusLineNote])
        section.add(statusLineRow(model, title: ManagedCLI.claude.title, canChange: { model.canChangeStatusLine }, in: section))
        return section
    }

    /// Codex's approvals in the sessions the app launches: `--yolo` (on by default) asks nothing and runs
    /// unsandboxed, so no permission prompt stops a session. Off, Codex asks as its own config says.
    private static func codexPermissions() -> FormSection {
        let title = String(localized: "Never ask for permission (--yolo)")
        return FormSection(String(localized: "Codex permissions"), rows: [
            FormRow(title, [PreferenceSwitch.make(CodexDriver.yoloKey, standard: true, label: title, identifier: "settings-codex-yolo")]),
            NSTextField.caption(String(localized: "Codex terminal sessions started here run commands without asking and without its sandbox, whatever your config.toml sets. Turn off to have Codex ask as config.toml says. Applies to sessions started or resumed after the change; chats still ask."))])
    }

    /// An agent's chats over ACP, an open protocol for agents, through a program its makers publish. It needs
    /// that program only while it is on, so the two are read in one place.
    private static func chats(_ model: ChatACPSettingsViewModel, clis: CLISettingsViewModel) -> FormSection {
        let words: (section: String, title: String, caption: String, missing: String) = switch model.agent {
        case .claude:
            (String(localized: "Claude chats"), String(localized: "Use ACP for Claude chats"),
             String(localized: "Experimental. Chats with Claude go through the claude-agent-acp program. Applies the next time a chat’s agent starts; terminal sessions are not affected."),
             String(localized: "Install claude-agent-acp, or Claude chats cannot start."))
        case .codex:
            (String(localized: "Codex chats"), String(localized: "Use ACP for Codex chats"),
             String(localized: "Chats with Codex go through the codex-acp program. Chats that ask before everything still use Codex directly. Applies the next time a chat’s agent starts; terminal sessions are not affected."),
             String(localized: "Install codex-acp, or Codex chats cannot start."))
        }
        let use = SwitchButton(label: words.title, identifier: model.agent == .claude ? "settings-claude-acp" : "settings-codex-acp", turned: { _ in })
        use.turned = { [weak model, weak use] value in
            Task { await model?.setUsesACP(value); if let model { use?.isOn = model.usesACP ?? false } }
        }
        let missing = NSTextField.caption(words.missing, color: Theme.palette.warn.nsColor), problem = NSTextField.caption(color: Theme.palette.warn.nsColor, selectable: true)
        let section = FormSection(words.section, rows: [FormRow(words.title, about: words.caption, [use])])
        section.add(tool(model.program, clis, in: section))
        section.add(missing)
        section.add(problem)
        section.follow { [weak section] in
            use.isOn = model.usesACP ?? false
            use.isEnabled = model.usesACP != nil && !model.saving
            section?.hide(missing, !(model.usesACP == true && clis.availability[model.program.rawValue]?.present == false))
            section?.say(problem, model.error)
        }
        return section
    }

    // MARK: - Polling and Jira

    private static func polling(_ model: SettingsViewModel) -> FormSection {
        let github = LineField("60", label: String(localized: "GitHub poll interval"), identifier: "settings-poll-interval") { [weak model] in model?.draft.pollInterval = $0 }.bare()
        let jira = LineField("120", label: String(localized: "Jira poll interval"), identifier: "settings-jira-poll-interval") { [weak model] in model?.draft.jiraPollInterval = $0 }.bare()
        let section = FormSection(String(localized: "Polling"), rows: [
            NSTextField.caption(String(localized: "Choose how often Cascade checks GitHub and Jira for updates.")),
            FormRow(String(localized: "GitHub poll interval"), about: String(localized: "Seconds between PR refreshes. Minimum 15."), [github], wide: true),
            FormRow(String(localized: "Jira poll interval"), about: String(localized: "Seconds between ticket refreshes. Minimum 30."), [jira], wide: true)])
        section.follow {
            github.text = model.draft.pollInterval
            jira.text = model.draft.jiraPollInterval
            for field in [github, jira] { field.isEnabled = model.loaded && !model.saving }
        }
        return section
    }
    private static func jira(_ model: SettingsViewModel) -> FormSection {
        let site = LineField(String(localized: "Use the signed-in Jira site"), label: String(localized: "Jira site URL"), identifier: "settings-jira-site") { [weak model] in model?.draft.jiraBaseURL = $0 }.bare()
        let token = SecretField(String(localized: "API token"), identifier: "settings-jira-token")
        token.typed = { [weak model] in model?.draft.jiraAPIToken = $0 }
        let section = FormSection(String(localized: "Jira"), rows: [
            FormRow(String(localized: "Jira site URL"), about: String(localized: "Leave blank to use the site acli is signed in to."), [site], wide: true),
            FormRow(String(localized: "API token"), about: String(localized: "Create one at id.atlassian.com. Stored with your other settings."), [token], wide: true)])
        section.follow {
            site.text = model.draft.jiraBaseURL
            token.text = model.draft.jiraAPIToken
            site.isEnabled = model.loaded && !model.saving
            token.isEnabled = model.loaded && !model.saving
        }
        SaveRow.add(to: section, model)
        return section
    }
}

/// Cascade for iOS, on TestFlight.
@MainActor enum MobileAppLink {
    static let destination = URL(string: "https://testflight.apple.com/join/439fh7Tj")!
    static var title: String { String(localized: "Get Cascade for iOS on TestFlight") }
    static func button() -> LinkButton { LinkButton(title, symbol: "iphone", to: destination, identifier: "mobile-app-testflight") }
}
