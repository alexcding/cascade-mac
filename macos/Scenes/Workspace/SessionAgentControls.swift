import AppKit

/// One entry in the model menu: a model and effort, and the shortcut that reaches it.
struct AgentPreset: Codable, Equatable, Identifiable, Sendable {
    /// Random for a preset the user adds; derived from the model for one the catalog stands in
    /// with, so the same stand-in is the same row from one render to the next.
    var id = UUID().uuidString
    var selection: AgentSelection
    var shortcut: AgentShortcut?
}

/// The presets the model menu lists, stored per CLI so each keeps its own models.
struct AgentPresetList: RawRepresentable, Equatable {
    var presets: [AgentPreset] = []

    /// The preference a CLI's presets are kept under, read wherever the panel opens (`AgentPresetStore`).
    static func key(for cli: String) -> String { "workspace.agentPresetList.\(cli)" }

    init() {}
    init?(rawValue: String) {
        guard let data = rawValue.data(using: .utf8),
              let value = try? JSONDecoder().decode([AgentPreset].self, from: data) else { return nil }
        presets = value
    }
    /// Sorted keys, because two of these are compared by this string: the standard library's `==`
    /// for a `RawRepresentable` wins over the synthesized one, and JSON key order is otherwise
    /// free to differ between two encodings of the same presets.
    var rawValue: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return (try? encoder.encode(presets)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
    }

    /// The stored presets whose models the catalog still lists: a CLI's models change, and a
    /// preset naming a gone one cannot run. With none left, the catalog's first two at their
    /// default efforts, so the menu is never empty.
    func resolved(in catalog: AgentCatalog) -> [AgentPreset] {
        let listed = presets.filter { catalog.model($0.selection.model) != nil }
        if !listed.isEmpty { return listed }
        return catalog.models.prefix(2).map {
            AgentPreset(id: "default-\($0.id)", selection: AgentSelection(model: $0.id, effort: $0.defaultEffort))
        }
    }
}

/// What a session's agent needs while its screen is up: its presets, whose shortcuts the app takes ahead of the
/// terminal (`AppViewModel.choosePreset(for:)`), and the status the Chat composer and the model panel read.
@MainActor final class SessionAgentWatch {
    private unowned let model: SessionWorkspaceViewModel
    private var observing: Observing?
    private var status: (trigger: String, task: Task<Void, Never>)?
    private var defaults: (any NSObjectProtocol)?

    init(model: SessionWorkspaceViewModel) { self.model = model }
    isolated deinit { stop() }

    func onScreen(_ shown: Bool) {
        guard shown != (observing != nil) else { return }
        guard shown else { return stop() }
        observing = Observing(reading: { [unowned model] in
            (cli: model.agentDriver?.cli, catalog: model.agentCatalog, trigger: model.agentStatusTrigger)
        }) { [weak self] now in
            guard let self else { return }
            readPresets()
            guard now.cli != nil else { status?.task.cancel(); status = nil; return }
            guard status?.trigger != now.trigger else { return }
            status?.task.cancel()
            status = (now.trigger, Task { [weak model] in await model?.watchAgentStatus() })
        }
        defaults = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.readPresets() }
        }
    }

    private func stop() {
        observing?.end()
        observing = nil
        status?.task.cancel()
        status = nil
        if let defaults { NotificationCenter.default.removeObserver(defaults) }
        defaults = nil
    }

    private func readPresets() {
        guard let driver = model.agentDriver else { return }
        let list = UserDefaults.standard.string(forKey: AgentPresetList.key(for: driver.cli)).flatMap(AgentPresetList.init(rawValue:)) ?? AgentPresetList()
        let presets = list.resolved(in: model.agentCatalog)
        if model.agentPresets != presets { model.agentPresets = presets }
    }
}
