import Foundation
import Observation

/// A project's next session has a draft choice. An existing session's choice applies
/// when its CLI next starts, never by replacing a process that may still be working.
@MainActor @Observable final class SessionAccountPicker {
    typealias Account = SessionAccount
    let provider: AccountProvider
    private let task: String?
    private let defaults: UserDefaults
    struct Choice: Equatable {
        let account: Account
        let owner: String?
    }
    private(set) var chosen: Choice?
    private func resolve(_ choice: Choice) -> Account {
        if case .saved(let name) = choice.account, choice.owner != provider.owner(of: name, in: defaults) { return .unavailable }
        return choice.account
    }
    var selection: Account? {
        guard provider.pickerNames(in: defaults) != nil else { return nil }
        if let task {
            access(keyPath: \.selection)
            return provider.override(for: task, in: defaults)
        }
        return chosen.map(resolve)
    }

    var usage: AgentAccountUsage?
    func menuTitle(_ account: Account) -> String {
        guard case .saved(let name) = account, let usage, usage.enabled,
              let row = usage.rows.first(where: { $0.selector == name }) else { return account.title }
        return row.summary
    }
    init(_ provider: AccountProvider, task: String? = nil, defaults: UserDefaults = .standard, usage: AgentAccountUsage? = nil) {
        self.provider = provider
        self.usage = usage
        self.task = task
        self.defaults = defaults
    }

    var title: String { task == nil ? String(localized: "Account") : String(localized: "Account on restart") }
    var value: String { selection?.title ?? String(localized: "Settings · \(provider.read(defaults).title)") }
    func options(for agent: SessionAgent) -> [Account]? {
        guard agent.driver?.accountProvider == provider, let names = provider.pickerNames(in: defaults) else { return nil }
        return [.standard, .mapped] + names.map(Account.saved)
    }
    func choose(_ account: Account?) {
        if let task {
            withMutation(keyPath: \.selection) { provider.assign(account, to: task, in: defaults) }
            return
        }
        var owner: String?
        if case .saved(let name) = account { owner = provider.owner(of: name, in: defaults) }
        chosen = account.map { Choice(account: $0, owner: owner) }
    }
    func created(_ id: String, account: Choice) {
        if chosen == account { chosen = nil }
        guard provider.pickerNames(in: defaults) != nil else { return }
        provider.assign(resolve(account), to: id, in: defaults)
    }
}

/// One row of the model panel, resolved to what picking it does: Synara's `ComposerModelPickerRow`
/// (`macos/web/chat/vendor/synara/apps/web/src/components/chat/ComposerModelPicker.logic.ts`).
struct AgentModelRow: Identifiable, Equatable {
    let id: String
    let agent: SessionAgent
    /// The catalog's model; nil for the CLI's own default, or for a preset naming a model the CLI
    /// no longer lists (unavailable).
    let model: AgentCatalog.Model?
    let name: String
    /// Muted text after the name: the effort a preset pins, or why it cannot run.
    let detail: String?
    let selected: Bool
    /// The preset a ★ row restores and un-stars; nil on a model row.
    let preset: AgentPreset?
    /// The CLI's own default, named by no model: a session not started yet may leave it the choice.
    var isDefault = false
}

/// The panel's rows and its star rules, as Synara's picker has them (`buildProviderTabRows`,
/// `buildStarredTabRows`, `toggleStarredModel`, `unstarModel`), on the app's presets: a star is a
/// preset, one model at the effort it was starred at.
enum AgentModelPanelRows {
    /// An agent's tab: its catalog in its order, narrowed by `query` on name and ids, after the
    /// CLI's default when that is on offer. The model `current` names is selected, whatever its
    /// effort; the default is, when nothing is chosen.
    static func models(in catalog: AgentCatalog, of agent: SessionAgent, query: String, current: AgentSelection?,
                       offersDefault: Bool = false) -> [AgentModelRow] {
        let query = normalized(query)
        let currentModel = current.flatMap { catalog.model($0.model)?.id }
        var rows: [AgentModelRow] = []
        if offersDefault, query.isEmpty {
            rows.append(AgentModelRow(id: "\(agent.rawValue):default", agent: agent, model: nil, name: String(localized: "Default"),
                                      detail: nil, selected: current == nil, preset: nil, isDefault: true))
        }
        rows += catalog.models
            .filter { query.isEmpty || [$0.name, $0.id, $0.alias].joined(separator: " ").lowercased().contains(query) }
            .map { AgentModelRow(id: "\(agent.rawValue):\($0.id)", agent: agent, model: $0, name: $0.name, detail: nil,
                                 selected: $0.id == currentModel, preset: nil) }
        return rows
    }

    /// The ★ tab's rows for one agent: its presets in their order, narrowed by `query`. One
    /// naming a model the CLI no longer lists stays, unavailable, so its star can be taken off;
    /// with no catalog read yet, none can run. `isCurrent` tells the one the agent is on.
    static func starred(_ presets: [AgentPreset], of agent: SessionAgent, in catalog: AgentCatalog?, query: String,
                        isCurrent: (AgentSelection) -> Bool) -> [AgentModelRow] {
        let query = normalized(query)
        return presets.compactMap { preset in
            let model = catalog?.model(preset.selection.model)
            let name = model?.name ?? preset.selection.model
            guard query.isEmpty || "\(name) \(preset.selection.model)".lowercased().contains(query) else { return nil }
            let effort = model.flatMap { listed in listed.efforts.first { $0.id == preset.selection.effort }?.name } ?? preset.selection.effort
            let detail: String? = catalog == nil ? nil : model == nil ? String(localized: "Unavailable") : effort
            return AgentModelRow(id: "\(agent.rawValue):preset:\(preset.id)", agent: agent, model: model, name: name, detail: detail,
                                 selected: model != nil && isCurrent(preset.selection), preset: preset)
        }
    }

    /// What a model row switches to or stars: the model at the effort `current` runs at when the
    /// model has that level, else at its own default; at none for a model with no levels.
    static func selection(of model: AgentCatalog.Model, carrying current: AgentSelection?) -> AgentSelection {
        guard !model.efforts.isEmpty else { return AgentSelection(model: model.id, effort: nil) }
        let carried = current?.effort.flatMap { level in model.efforts.contains { $0.id == level } ? level : nil }
        return AgentSelection(model: model.id, effort: carried ?? model.defaultEffort)
    }

    /// Whether a preset is `model`'s, at whatever effort: the model row's star.
    static func isStarred(_ model: AgentCatalog.Model, in presets: [AgentPreset], catalog: AgentCatalog) -> Bool {
        presets.contains { catalog.model($0.selection.model)?.id == model.id }
    }

    /// Stars `selection`, or takes its star off when it is starred as it is.
    static func toggle(_ selection: AgentSelection, in presets: [AgentPreset], catalog: AgentCatalog) -> [AgentPreset] {
        func same(_ preset: AgentPreset) -> Bool {
            (catalog.model(preset.selection.model)?.id ?? preset.selection.model) == (catalog.model(selection.model)?.id ?? selection.model)
                && preset.selection.effort == selection.effort
        }
        if presets.contains(where: same) { return presets.filter { !same($0) } }
        return presets + [AgentPreset(selection: selection)]
    }

    /// Takes off every star of `model`, whatever effort each pins.
    static func unstar(_ model: AgentCatalog.Model, in presets: [AgentPreset], catalog: AgentCatalog) -> [AgentPreset] {
        presets.filter { catalog.model($0.selection.model)?.id != model.id }
    }

    private static func normalized(_ query: String) -> String { query.trimmingCharacters(in: .whitespaces).lowercased() }
}

/// The presets of each CLI, where the session toolbar keeps them (`AgentPresetList`), for the
/// panel to read and star into wherever it opens.
struct AgentPresetStore {
    var defaults = UserDefaults.standard

    func presets(for agent: SessionAgent) -> [AgentPreset] {
        defaults.string(forKey: AgentPresetList.key(for: agent.rawValue)).flatMap(AgentPresetList.init(rawValue:))?.presets ?? []
    }

    func set(_ presets: [AgentPreset], for agent: SessionAgent) {
        var list = AgentPresetList()
        list.presets = presets
        defaults.set(list.rawValue, forKey: AgentPresetList.key(for: agent.rawValue))
    }
}

/// The current model's traits the panel's footer draws, as Synara's does
/// (`ComposerModelPickerTraitRows`): the effort ladder and where it stands, speed, thinking, and
/// the context window. A chat's come from Synara's own resolution (`ChatModelTraits`); a
/// terminal agent's from its CLI's catalog, which reports a ladder and nothing else.
struct AgentModelTraits: Equatable {
    struct Level: Equatable, Identifiable {
        let value: String
        let label: String
        var id: String { value }
    }
    struct Context: Equatable {
        let label: String
        let options: [Level]
        let value: String?
        let defaultValue: String?
    }
    var effortLevels: [Level] = []
    var effort: String?
    var defaultEffort: String?
    var ladderIndex = 0
    var statusLabel: String?
    /// Ultrathink in the prompt pins the ladder.
    var locked = false
    var supportsFastMode = false
    var fastModeEnabled = false
    var thinking: Bool?
    var context: Context?

    init(_ traits: ChatModelTraits) {
        effortLevels = traits.effortLevels.map { Level(value: $0.value, label: $0.label) }
        effort = traits.effort
        defaultEffort = traits.defaultEffort
        ladderIndex = traits.ladderIndex
        statusLabel = traits.statusLabel
        locked = traits.locked
        supportsFastMode = traits.supportsFastMode
        fastModeEnabled = traits.fastModeEnabled
        thinking = traits.thinkingEnabled
        if traits.contextOptions.count > 1 {
            context = Context(label: traits.contextLabel ?? String(localized: "Context"),
                              options: traits.contextOptions.map { Level(value: $0.value, label: $0.label) },
                              value: traits.contextWindow, defaultValue: traits.defaultContextWindow)
        }
    }

    /// A CLI's `model` at `effort`; none is the model's own default level.
    init(model: AgentCatalog.Model, effort: String?) {
        effortLevels = model.efforts.map { Level(value: $0.id, label: $0.name) }
        defaultEffort = model.defaultEffort
        self.effort = effort ?? model.defaultEffort
        ladderIndex = effortLevels.firstIndex { $0.value == self.effort } ?? 0
        statusLabel = effortLevels.first { $0.value == self.effort }?.label
    }

    /// Whether there is anything to draw.
    var isEmpty: Bool { effortLevels.isEmpty && thinking == nil && context == nil }
}
