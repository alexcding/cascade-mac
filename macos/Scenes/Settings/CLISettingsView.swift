import SwiftUI

/// The web CLIs tab's "CLI integration" card. A Section for a grouped Form; the caller owns the
/// Form so every settings tab shares one card style. Kept separate from the hooks card because the
/// web tab puts "Default agent" between the two.
struct CLIIntegrationSection: View {
    let model: CLISettingsViewModel
    var body: some View {
        Section {
            Text("Use your installed tools and existing sign-ins.")
                .font(.caption).foregroundStyle(Theme.textSecondary)
            ForEach(ManagedCLI.required) { cli in CLIStatusRow(model: model, cli: cli) }
            if let error = model.probeError { Text(error).foregroundStyle(Theme.danger) }
            if let error = model.actionError { Text(error).foregroundStyle(Theme.danger) }
        } header: {
            SettingsSectionHeader(title: String(localized: "CLI integration"), busy: model.probing) {
                Button("Refresh", action: model.refresh).disabled(model.probing)
                    .accessibilityIdentifier("cli-refresh")
            }
        }
    }
}

/// The Integrations tab's "GitHub webhooks" card: pull request events delivered to automations
/// as they happen, not on the next poll. It holds the gh extension the forwarders run, so what
/// forwarding needs and whether it is on are read in one place.
struct WebhookForwardingSection: View {
    let model: WebhookForwardingViewModel
    let clis: CLISettingsViewModel
    var body: some View {
        Section("GitHub webhooks") {
            ForEach(ManagedCLI.webhooks) { cli in CLIStatusRow(model: clis, cli: cli) }
            SettingsRow(title: String(localized: "Forward GitHub webhooks"),
                        caption: String(localized: "Pull request events reach Cascade as they happen: pull requests refresh and automations run at once. When disabled or unavailable, pull requests refresh when you look at them.")) {
                Toggle("Forward GitHub webhooks", isOn: Binding(get: { model.enabled },
                                                                        set: { value in Task { await model.setEnabled(value) } }))
                    .toggleStyle(.switch).labelsHidden()
                    .disabled(model.settings == nil || model.saving)
                    .accessibilityIdentifier("settings-forward-webhooks")
            }
            if let status = model.status(extensionInstalled: clis.availability[ManagedCLI.ghWebhook.rawValue]?.present) {
                Text(status).font(.caption).foregroundStyle(Theme.textSecondary)
            }
            ForEach(model.projects) { project in
                let detail = WebhookForwardingViewModel.detail(project)
                SettingsRow(title: project.name, caption: detail.caption) {
                    HStack(spacing: 8) {
                        StatusPill(text: detail.label, tone: detail.tone, identifier: "settings-forwarder-\(project.id)")
                        if project.state == .hookExists {
                            if model.fixing == project.repo { ProgressView().controlSize(.small) }
                            Button("Fix") { Task { await model.fix(project.repo) } }
                                .disabled(model.fixing != nil)
                                .help("Remove the repository's gh webhook forward hook, then start forwarding again.")
                        }
                    }
                }
            }
            if let error = model.error {
                Text(error).font(.caption).foregroundStyle(Theme.warn).textSelection(.enabled)
            }
        }
    }
}

private struct CLIStatusRow: View {
    let model: CLISettingsViewModel
    let cli: ManagedCLI
    var body: some View {
        let state = model.availability[cli.rawValue]
        SettingsStatusRow(title: cli.title, status: model.label(cli), tone: tone(state),
                          statusIdentifier: "cli-status-\(cli.rawValue)") {
            if state?.present == false {
                Button("Install") { model.openGuide(cli) }
                if let command = model.installCommand(cli) {
                    Button("Copy Install Command") { model.copyInstall(cli) }.help(command)
                }
            }
            if cli.loginCommand != nil {
                Button("Copy Login Command") { model.copyLogin(cli) }.help(cli.loginCommand ?? "")
            }
        }
    }

    /// Mirrors `CLIAvailability.label(for:)`. `authed` is only probed for CLIs that have a
    /// sign-in check (gh/acli), so nil means "not applicable" or "couldn't tell" — a warning tint
    /// there would contradict the "Installed" label sitting next to it.
    private func tone(_ state: CLIAvailability?) -> ThemeTone {
        guard let state, state.present else { return .neutral }
        switch state.authed {
        case true: return .success
        case false: return .warning
        default: return cli.supportsHooks || cli.isExtension ? .success : .neutral
        }
    }
}

struct MobileAppLink: View {
    static let destination = URL(string: "https://testflight.apple.com/join/439fh7Tj")!
    static var title: String { String(localized: "Get Cascade for iOS on TestFlight") }

    var body: some View {
        Link(destination: Self.destination) {
            Label(Self.title, systemImage: "iphone")
        }
        .accessibilityIdentifier("mobile-app-testflight")
    }
}

/// Reopens the first-run welcome. A card of its own at the top of the page: it covers the tools
/// and the hooks alike, and the welcome reuses the CLI card, which must not offer to open itself.
struct SetupAssistantSection: View {
    let model: CLISettingsViewModel
    var body: some View {
        Section {
            // Not a `SettingsRow`: `LabeledContent` lines its control up with the title's baseline,
            // which leaves a button beside a two-line label sitting high.
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Setup assistant")
                    Text("Walks through installing the tools and agent hooks again.")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Run Setup Assistant…", action: model.showWelcome).accessibilityIdentifier("cli-show-welcome")
            }
            MobileAppLink()
        }
    }
}

/// The web CLIs tab's "Workflow hooks" card.
struct WorkflowHooksSection: View {
    let model: CLISettingsViewModel
    var body: some View {
        Section("Workflow hooks") {
            Text("Hooks report when an agent starts and finishes a turn. Installing or removing hooks preserves your other configuration.")
                .font(.caption).foregroundStyle(Theme.textSecondary)
            ForEach(ManagedCLI.allCases.filter(\.supportsHooks)) { cli in
                SettingsStatusRow(title: cli.title, status: model.hookLabel(cli),
                                  tone: model.hooks[cli.rawValue] == "installed" ? .success : .neutral,
                                  statusIdentifier: "hook-status-\(cli.rawValue)", busy: model.changing == cli) {
                    Button(model.hookAction(cli)) {
                        model.requestToggleHook(cli)
                    }.disabled(!model.canChange(cli)).accessibilityIdentifier("hook-toggle-\(cli.rawValue)")
                }
            }
            if let error = model.hookError { Text(error).foregroundStyle(Theme.danger).textSelection(.enabled) }
            if let message = model.message { Text(message).foregroundStyle(Theme.textSecondary) }
        }
    }
}

/// Claude Code reports its real context window only to its status line. Sessions the app launches
/// get Cascade's for that launch alone; this installs it for the ones started by hand too.
struct AgentStatusLineSection: View {
    let model: CLISettingsViewModel
    var body: some View {
        Section("Context status line") {
            Text("Show context usage for Claude Code sessions started outside Cascade. Sessions started here already report it. Your existing status line is preserved.")
                .font(.caption).foregroundStyle(Theme.textSecondary)
            SettingsStatusRow(title: ManagedCLI.claude.title, status: model.statusLineLabel,
                              tone: model.statusLineInstalled ? .success : .neutral,
                              statusIdentifier: "statusline-status", busy: model.changingStatusLine) {
                Button(LocalizedStringKey(model.statusLineInstalled ? "Remove status line" : "Install status line"), action: model.requestToggleStatusLine)
                    .disabled(!model.canChangeStatusLine).accessibilityIdentifier("statusline-toggle")
            }
        }
    }
}

/// Codex's approvals in the sessions the app launches: `--yolo` (on by default) asks nothing and runs
/// unsandboxed, so no permission prompt stops a session. Off, Codex asks as its own config says.
struct CodexPermissionsSection: View {
    @AppStorage(CodexDriver.yoloKey) private var yolo = true
    var body: some View {
        Section("Codex permissions") {
            Toggle("Never ask for permission (--yolo)", isOn: $yolo)
                .accessibilityIdentifier("settings-codex-yolo")
            Text("Codex terminal sessions started here run commands without asking and without its sandbox, whatever your config.toml sets. Turn off to have Codex ask as config.toml says. Applies to sessions started or resumed after the change; chats still ask.")
                .font(.caption).foregroundStyle(Theme.textSecondary)
        }
    }
}

/// An agent's chats over ACP, an open protocol for agents, through a program its makers publish. It needs
/// that program only while it is on, so the two are read in one place.
struct ChatACPSection: View {
    let model: ChatACPSettingsViewModel
    let clis: CLISettingsViewModel
    private var words: (section: LocalizedStringResource, title: LocalizedStringResource, caption: LocalizedStringResource, missing: LocalizedStringResource) {
        switch model.agent {
        case .claude:
            ("Claude chats", "Use ACP for Claude chats",
             "Experimental. Chats with Claude go through the claude-agent-acp program. Applies the next time a chat’s agent starts; terminal sessions are not affected.",
             "Install claude-agent-acp, or Claude chats cannot start.")
        case .codex:
            ("Codex chats", "Use ACP for Codex chats",
             "Experimental. Chats with Codex go through the codex-acp program. Chats that ask before everything still use Codex directly. Applies the next time a chat’s agent starts; terminal sessions are not affected.",
             "Install codex-acp, or Codex chats cannot start.")
        }
    }
    var body: some View {
        let words = words
        Section(String(localized: words.section)) {
            SettingsRow(title: String(localized: words.title), caption: String(localized: words.caption)) {
                Toggle(String(localized: words.title), isOn: Binding(get: { model.usesACP ?? false },
                                                                    set: { value in Task { await model.setUsesACP(value) } }))
                    .toggleStyle(.switch).labelsHidden()
                    .disabled(model.usesACP == nil || model.saving)
                    .accessibilityIdentifier(model.agent == .claude ? "settings-claude-acp" : "settings-codex-acp")
            }
            CLIStatusRow(model: clis, cli: model.program)
            if model.usesACP == true, clis.availability[model.program.rawValue]?.present == false {
                Text(words.missing).font(.caption).foregroundStyle(Theme.warn)
            }
            if let error = model.error {
                Text(error).font(.caption).foregroundStyle(Theme.warn).textSelection(.enabled)
            }
        }
    }
}
