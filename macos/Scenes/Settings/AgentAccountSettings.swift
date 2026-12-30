import AppKit

/// Settings → Agents: the terminal sessions' accounts, then the agents' workflow hooks and Codex's permissions.
@MainActor enum AgentAccountSettings {
    static func sections(_ settings: SettingsViewModel) -> [FormSection] {
        let model = settings.clis
        let retry = PressButton(String(localized: "Refresh")) { [weak model] in model?.refresh(includeHooks: false) }
        let problem = FormSection.problem({ model.probeError ?? model.actionError }, then: [NSStackView.bar([retry])])
        let sharing = FormSection(String(localized: "What sessions share"), rows: [
            NSTextField.caption(String(localized: "New project tasks start in separate worktrees by default. Sessions in the same folder can edit the same files. Separate worktrees still share the Git repository.")),
            NSTextField.caption(String(localized: "Logins are separate. Claude Code shares local history and settings by default. Cascade also shares local history across managed Codex accounts. Resuming or forking a conversation can send earlier messages through a different account."))
        ])
        return [problem] + AccountProvider.allCases.map { swap(model, $0) } + [sharing, CLISettings.hooks(model), CLISettings.codexPermissions()]
    }

    static func swap(_ model: CLISettingsViewModel, _ provider: AccountProvider) -> FormSection {
        let tool = provider.tool, codex = provider == .codex
        let usage = model.accountUsage[provider]!
        let agent = AgentDrivers.driver(for: provider.rawValue)
        let heading = String(localized: "\(agent.name) accounts")
        let standard = String(localized: "Default \(agent.shortName) login")
        let spinner = NSProgressIndicator.small()
        let load = PressButton(String(localized: "Load Accounts")) { [weak model] in model?.loadAccounts(provider) }
        let add = PressButton(String(localized: "Add Account…"), symbol: "plus") {}.named("\(tool.rawValue)-add")
        add.press = { [weak model, weak add] in
            guard let model, model.canAct(), let window = add?.window, window.attachedSheet == nil, let installed = model.availability[tool.rawValue]?.present else { return }
            askToAdd(provider, model: model, install: !installed, over: window)
        }
        let section = FormSection(heading, trailing: [spinner, load, add])
        let install = PressButton(String(localized: "Install")) { [weak model] in model?.installSwap(provider) }.named("\(tool.rawValue)-install")
        install.toolTip = codex ? String(localized: "Build and install maddada/codex-swap 0.3.9 with Cargo for your user account.")
            : String(localized: "Install claude-swap with uv or pipx for your user account.")
        let copy = PressButton(String(localized: "Copy Install Command"), symbol: "doc.on.doc") { [weak model] in model?.copyInstall(tool) }
        let guide = PressButton(String(localized: "Guide")) { [weak model] in model?.openGuide(tool) }
        let status = section.add(StatusRow(tool.title, identifier: "cli-status-\(tool.rawValue)", [install, copy, guide]))
        let title = String(localized: "Session account")
        let picker = ChoiceButton<SessionAccount>(label: title, identifier: "settings-\(tool.rawValue)-account", quiet: true) { [weak model] in
            model?.chooseAccount($0, for: provider)
        }
        let row = section.add(FormRow(title, [picker], wide: true))
        let label = String(localized: "Show accounts in the model picker and usage")
        let multi = SwitchButton(label: label, identifier: "settings-\(tool.rawValue)-picker") { [weak model] in model?.setAccountPicker($0, for: provider) }
        let multiRow = section.add(FormRow(label, [multi]))
        let note = section.add(NSTextField.caption())
        let problem = section.add(NSTextField.problem())
        let mapping = section.add(NSTextField.caption(codex
            ? String(localized: "Directory mapping uses the account for the worktree folder or its closest mapped parent. If none matches, xswap uses its launch default. To map ~/Work to the work account, run this in Terminal.\nxswap map work ~/Work")
            : String(localized: "Directory mapping uses the account for the worktree folder or its closest mapped parent. If none matches, Claude uses your default login. To map ~/Work to the work account, run this in Terminal.\ncswap map work ~/Work"),
            selectable: true).named("\(tool.rawValue)-mapping-help"))
        section.follow { [weak section] in
            let state = model.availability[tool.rawValue], installed = state?.present
            install.isHidden = installed != false
            let available = model.installingSwap == nil && model.addingAccount == nil
            install.isEnabled = available
            add.isEnabled = available && installed != nil && !usage.loading
            copy.isHidden = installed != false
            status.show(model.installingSwap == provider ? String(localized: "Installing…") : model.label(tool),
                        tone: CLISettings.tone(state, tool), busy: model.installingSwap == provider)
            spinner.turn(usage.loading || model.addingAccount == provider)
            load.isHidden = installed != true
            load.isEnabled = !usage.loading && model.addingAccount != provider
            load.title = usage.accounts == nil ? String(localized: "Load Accounts") : String(localized: "Refresh Accounts")
            load.describe(load.title, identifier: "\(tool.rawValue)-load")
            section?.hide(row, installed != true && usage.selection == .standard)
            section?.hide(mapping, installed != true && usage.selection != .mapped)
            var choices: [(value: SessionAccount, title: String)] = [(.standard, standard)]
            if installed == true || usage.selection == .mapped {
                choices.append((.mapped, String(localized: "Use directory mapping")))
            }
            let saved = usage.savedAccounts
            section?.hide(multiRow, installed != true && !usage.enabled)
            multi.isOn = usage.enabled
            multi.isEnabled = usage.enabled || !saved.isEmpty
            multiRow.about = usage.enabled
                ? String(localized: "Refresh here, in Overview or in the menu bar. Turning this off clears per-session choices for future launches.")
                : String(localized: "Choose a login per session and show account names and quotas in Overview and the menu bar.")
            if installed == true { choices += saved }
            var warning = usage.error
            if let accounts = usage.accounts, accounts.count > saved.count {
                warning = codex
                    ? String(localized: "Give accounts with the same email distinct aliases using xswap rename, then refresh.")
                    : String(localized: "Give accounts with the same email distinct aliases using cswap alias, then refresh.")
            }
            if usage.selection == .unavailable {
                choices.append((.unavailable, SessionAccount.unavailable.title))
                warning = String(localized: "The selected account is missing. Choose another account before starting a session.")
            }
            if case .saved(let name) = usage.selection, !choices.contains(where: { $0.value == usage.selection }) {
                choices.append((usage.selection, name))
                if usage.accounts != nil { warning = String(localized: "The selected account is missing. Choose another account before starting a session.") }
            }
            if installed == false && usage.selection != .standard {
                warning = String(localized: "Install \(tool.title) or choose \(standard) before starting a session.")
            }
            picker.show(choices, selection: usage.selection)
            let help: String
            if codex {
                if installed != true {
                    help = String(localized: "Install codex-swap with Cargo to run separate ChatGPT logins side by side. It uses file-based credentials.")
                } else {
                    help = String(localized: "Add an account to sign in with ChatGPT or save your current Codex login. Load Accounts checks quotas online.")
                }
            } else {
                help = switch usage.selection {
                case .standard where installed != true:
                    String(localized: "Use a different account for Claude Code sessions without changing your Mac’s default login. Install uses uv or pipx.")
                case .standard, .mapped:
                    String(localized: "Add an account to sign in with Claude or save your current Claude Code login. Loading usage may request Keychain access.")
                case .saved, .unavailable:
                    String(localized: "Applies when starting, resuming or forking a terminal session. Standalone chats keep your default login. Keep shared history on in cswap for Chat and resume.")
                }
            }
            section?.say(note, model.accountNotes[provider] ?? help)
            section?.say(problem, model.installErrors[provider] ?? model.accountErrors[provider] ?? warning)
        }
        return section
    }

    private static func askToAdd(_ provider: AccountProvider, model: CLISettingsViewModel, install: Bool, over window: NSWindow) {
        let alert = NSAlert()
        let name = AgentDrivers.driver(for: provider.rawValue).name
        alert.messageText = String(localized: "Add a \(name) account")
        var details = [String(localized: "Choose a unique alias such as work or personal. Use up to 64 letters, digits, dots, hyphens or underscores.")]
        if install { details.append(String(localized: "Cascade will install \(provider.tool.title) first.")) }
        details.append(provider == .claude
            ? String(localized: "Sign In uses the Claude account in your default browser. To keep the login you already use in Claude Code, choose Save Current Login.")
            : String(localized: "Sign In opens ChatGPT in your browser. Save Current Login requires closing Codex sessions first. Accounts share local conversation history."))
        details.append(String(localized: "Cascade will refresh account usage after saving."))
        alert.informativeText = details.joined(separator: "\n\n")
        let signIn = alert.addButton(withTitle: install ? String(localized: "Install and Sign In") : String(localized: "Sign In"))
        let save = alert.addButton(withTitle: install ? String(localized: "Install and Save Current Login") : String(localized: "Save Current Login"))
        alert.addButton(withTitle: String(localized: "Cancel")).keyEquivalent = "\u{1b}"
        let alias = LineField(String(localized: "Account alias"), identifier: "\(provider.tool.rawValue)-alias")
        alias.frame = NSRect(x: 0, y: 0, width: 300, height: 24)
        alias.typed = { [weak signIn, weak save] text in
            let valid = AccountAddition.valid(text)
            signIn?.isEnabled = valid
            save?.isEnabled = valid
        }
        alias.typed("")
        alert.accessoryView = alias
        alert.window.initialFirstResponder = alias
        alert.beginSheetModal(for: window) { [weak model] response in
            guard response == .alertFirstButtonReturn || response == .alertSecondButtonReturn else { return }
            let addition = AccountAddition(alias: alias.text, login: response == .alertFirstButtonReturn)
            model?.addAccount(addition, to: provider, install: install)
        }
    }
}
