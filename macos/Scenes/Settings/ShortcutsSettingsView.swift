import AppKit

/// Settings → Shortcuts: every command's key, grouped as the menu bar groups them, then each
/// agent's model presets, then the keys the terminal and the chat's box send. A combination another
/// command or macOS holds is refused, never taken.
@MainActor enum ShortcutsSettings {
    static func sections(_ model: SettingsViewModel, shell: ShellStore, registry: ShortcutRegistry = .shared) -> [FormSection] {
        let hint = String(localized: "Click a shortcut, then press the new combination. Delete clears it.")
        let restore = PressButton(String(localized: "Restore Defaults"), press: {}).named("settings-shortcuts-reset")
        let row = FormRow(String(localized: "Keyboard shortcuts"), about: hint, [restore]), top = FormSection(rows: [row])
        let reject: (String?) -> Void = { [weak row] in row?.about = $0 ?? hint }
        restore.press = { registry.resetAll(); reject(nil) }
        top.follow { restore.isEnabled = registry.hasCustom }
        // The ten session keys are one row while none has a key of its own.
        let sessionsOwn = ShellCommand.allCases.contains { $0.sessionIndex != nil && registry.isCustom($0) }
        let groups = ShortcutGroup.allCases.compactMap { group -> FormSection? in
            let listed = group.commands.filter { listed($0, registry: registry) && (sessionsOwn || $0.sessionIndex == nil) }
            guard !listed.isEmpty else { return nil }
            let section = FormSection(String(localized: String.LocalizationValue(group.rawValue)))
            for command in listed {
                let controls = controls(command, registry: registry, catalogs: { [weak model] in model?.agentCatalogs ?? [:] }, in: section, rejected: reject)
                section.add(FormRow(command.title, controls))
            }
            if group == .go, !sessionsOwn {
                section.add(FormRow(String(localized: "Show Session 1–10"), about: String(localized: "The sessions as the sidebar lists them."),
                                    [NSTextField.line(String(localized: "⌘1 … ⌘0"))]))
            }
            return section
        }
        // An agent whose models have not been read yet has no section.
        return [top] + groups + SessionAgent.allCases.compactMap { agent in agent.driver.map { presets(agent, name: $0.name, model: model) } }
            + [TerminalKeybindsSection(shell: shell), .problem({ shell.settingsError })]
    }

    /// The browser's keys are not listed: they keep their defaults (⌘F, ⌥⌘R), and the page's own buttons and the menus do the rest.
    /// One someone already gave a key of their own stays listed, so it can be changed or taken off.
    static func listed(_ command: ShellCommand, registry: ShortcutRegistry) -> Bool {
        command.group != .browser || registry.isCustom(command)
    }

    /// A command's key, and what puts its default back once it has one of its own.
    static func controls(_ command: ShellCommand, registry: ShortcutRegistry, identifier: String? = nil, catalogs: @escaping () -> [SessionAgent: AgentCatalog] = { [:] },
                         in section: FormSection, rejected: @escaping (String?) -> Void) -> [NSView] {
        let restore = GlyphButton("arrow.uturn.backward", size: 13, weight: .regular, side: 20, label: String(localized: "Restore Default")) { rejected(registry.reset(command)) }
        restore.toolTip = command.defaultShortcut.map { String(localized: "Restore \($0.title)") } ?? String(localized: "Remove shortcut")
        let recorder = ShortcutRecorder(placeholder: String(localized: "None"), identifier: identifier,
                                        conflict: { registry.conflict($0, for: command) ?? presetConflict($0, catalogs: catalogs()) },
                                        rejected: rejected) { registry.assign($0, to: command) }
        section.follow {
            restore.isHidden = !registry.isCustom(command)
            recorder.shortcut = registry.shortcut(for: command)
        }
        return [restore, recorder]
    }

    /// A command and a model preset on one key: only one of them would ever run. Model names come
    /// from `catalogs` where read, else the model's ID.
    static func presetConflict(_ shortcut: KeyShortcut, catalogs: [SessionAgent: AgentCatalog] = [:]) -> String? {
        let store = AgentPresetStore()
        for agent in SessionAgent.allCases {
            guard let driver = agent.driver,
                  let preset = store.presets(for: agent).first(where: { $0.shortcut == shortcut }) else { continue }
            let model = catalogs[agent]?.model(preset.selection.model)?.name ?? preset.selection.model
            return String(localized: "\(shortcut.title) is already assigned to the \(driver.name) preset \(model).")
        }
        return nil
    }

    /// One agent's model presets: the favourites Next Model (⌘D) steps through, each with a key of its
    /// own if wanted. The same list as the model panel's ★ tab, so editing either changes both.
    private static func presets(_ agent: SessionAgent, name: String, model: SettingsViewModel) -> FormSection {
        let store = AgentPresetStore()
        func listed(_ catalog: AgentCatalog) -> [AgentPreset] {
            var list = AgentPresetList()
            list.presets = store.presets(for: agent)
            return list.resolved(in: catalog)
        }
        let editor = AgentPresetEditor(catalog: AgentCatalog(), presets: []) { store.set($0, for: agent) }
        let footer = NSTextField.caption(String(localized: "Next Model steps through these in order. A preset’s own shortcut picks it. Over the terminal, hold the modifiers to keep choosing and let go to switch; in Chat the switch is immediate."),
                                         color: .secondaryLabelColor)
        let section = FormSection(String(localized: "\(name) Models"), footer: footer, rows: [NSStackView.bar([editor])])
        let read = { [weak section, weak model] in
            let catalog = model?.agentCatalogs[agent]
            section?.isHidden = catalog == nil
            if let catalog { editor.show(catalog: catalog, presets: listed(catalog)) }
        }
        section.follow(read)
        section.hear(UserDefaults.didChangeNotification, read)
        return section
    }
}
