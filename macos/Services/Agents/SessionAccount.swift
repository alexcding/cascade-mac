import Foundation

enum SessionAccount: Hashable, Sendable {
    case standard, mapped, saved(String), unavailable

    var title: String {
        switch self {
        case .standard: String(localized: "Default login")
        case .mapped: String(localized: "Directory mapping")
        case .saved(let name): name
        case .unavailable: String(localized: "Choose another account")
        }
    }

    /// A selector is typed into a live terminal. Reject options, unstable slot
    /// numbers and terminal controls, including when reading back preferences.
    static func valid(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix("-") && !name.allSatisfy(\.isNumber)
            && name.rangeOfCharacter(from: .controlCharacters.union(.whitespacesAndNewlines)) == nil
    }
}

/// The two tools have separate defaults and overrides, including on a task
/// handed back and forth between agents. A selector stays bound to the owner reported when it was chosen.
enum AccountProvider: String, CaseIterable, Sendable {
    case claude, codex

    var tool: ManagedCLI { self == .claude ? .cswap : .xswap }
    private var key: String { rawValue + "SwapAccount" }
    private var pickerKey: String { rawValue + "SwapPicker" }
    private var sessionsKey: String { rawValue + "SwapSessions" }

    private var ownersKey: String { rawValue + "SwapOwners" }
    private var missing: String { "--unavailable" }

    func owner(of name: String, in defaults: UserDefaults) -> String? {
        defaults.dictionary(forKey: ownersKey)?[name] as? String
    }

    /// A successful list refresh can invalidate a saved selector. Keep a
    /// blocked choice until the user picks again, including on inherited tasks.
    func reconcile(_ owners: [String: String], in defaults: UserDefaults) {
        let previous = defaults.dictionary(forKey: ownersKey) as? [String: String] ?? [:]
        func changed(_ name: String) -> Bool {
            SessionAccount.valid(name) && (previous[name] == nil || owners[name] != previous[name])
        }
        if let name = defaults.string(forKey: key), changed(name) {
            defaults.set(missing, forKey: key)
        }
        var sessions = defaults.dictionary(forKey: sessionsKey) as? [String: String] ?? [:]
        for (task, name) in sessions where changed(name) { sessions[task] = missing }
        if !sessions.isEmpty { defaults.set(sessions, forKey: sessionsKey) }
        rememberOwners(owners, in: defaults)
    }

    func rememberOwners(_ owners: [String: String], in defaults: UserDefaults) {
        // With the picker off, only the global selection belongs in preferences.
        let saved = pickerNames(in: defaults) == nil ? owners.filter { $0.key == defaults.string(forKey: key) } : owners
        defaults.set(saved, forKey: ownersKey)
    }

    func pickerNames(in defaults: UserDefaults) -> [String]? {
        defaults.stringArray(forKey: pickerKey)?.filter(SessionAccount.valid)
    }
    func setPicker(_ names: [String]?, in defaults: UserDefaults) {
        defaults.set(names, forKey: pickerKey)
        if names == nil {
            defaults.removeObject(forKey: sessionsKey)
            rememberOwners(defaults.dictionary(forKey: ownersKey) as? [String: String] ?? [:], in: defaults)
        }
    }

    /// An absent override follows Settings. "-" is never a valid account name.
    func override(for task: String, in defaults: UserDefaults = .standard) -> SessionAccount? {
        guard pickerNames(in: defaults) != nil,
              let value = defaults.dictionary(forKey: sessionsKey)?[task] as? String else { return nil }
        return switch value {
        case "-": .standard
        case "": .mapped
        case missing: .unavailable
        default: .saved(value)
        }
    }
    @MainActor func assign(_ account: SessionAccount?, to task: String, in defaults: UserDefaults = .standard) {
        var sessions = defaults.dictionary(forKey: sessionsKey) as? [String: String] ?? [:]
        guard account == nil || pickerNames(in: defaults) != nil else { return }
        switch account {
        case .unavailable: sessions[task] = missing
        case .standard: sessions[task] = "-"
        case .mapped: sessions[task] = ""
        case .saved(let name): sessions[task] = name
        case nil: guard sessions.removeValue(forKey: task) != nil else { return }
        }
        defaults.set(sessions, forKey: sessionsKey)
    }

    @MainActor static func inherit(from source: String?, to task: String, in defaults: UserDefaults = .standard) {
        for provider in allCases {
            provider.assign(source.flatMap { provider.override(for: $0, in: defaults) }, to: task, in: defaults)
        }
    }

    func read(_ defaults: UserDefaults = .standard) -> SessionAccount {
        guard let name = defaults.string(forKey: key) else { return .standard }
        if name == missing { return .unavailable }
        return name.isEmpty ? .mapped : .saved(name)
    }
    func store(_ account: SessionAccount, in defaults: UserDefaults) {
        switch account {
        case .unavailable: defaults.set(missing, forKey: key)
        case .standard: defaults.removeObject(forKey: key)
        case .mapped: defaults.set("", forKey: key)
        case .saved(let name): defaults.set(name, forKey: key)
        }
    }

    func command(_ account: SessionAccount) -> [String] {
        if account == .standard { return [rawValue] }
        if account == .unavailable { return ["false"] }
        // Match the backend's per-user search paths in shells with a minimal PATH.
        let fallback = self == .codex ? ".cargo/bin" : ".local/bin"
        var parts = [#"PATH="$PATH:$HOME/\#(fallback)""#, tool.rawValue, "run"]
        if case .saved(let name) = account {
            guard SessionAccount.valid(name), self != .codex || name.lowercased() != "default" else { return ["false"] }
            parts.append(AgentDrivers.quote(name))
        }
        // Cascade reads Codex transcripts from the main home. Never merge a
        // private history or change the global login to make a launch succeed.
        if self == .codex { parts.append("--share-history") }
        return parts + ["--"]
    }
}
