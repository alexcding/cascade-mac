import SwiftUI

/// What the agent of the task on screen runs on, how full its conversation is and what is used of its plan, kept as the Mac has it.
@Observable @MainActor
final class AgentControls {
    private let mac: PairedMac
    private let target: InputTarget
    private let remote: any RemoteServing
    private(set) var catalog = AgentCatalog()
    private(set) var readout: SessionAgentReadout?
    /// Asked for here, and shown until the agent says what it runs on now: it may take a turn to.
    private var pending: (selection: AgentSelection, from: AgentSelection?, at: ContinuousClock.Instant)?
    private(set) var switching = false

    init(mac: PairedMac, target: InputTarget, remote: any RemoteServing) {
        self.mac = mac
        self.target = target
        self.remote = remote
    }

    private var reported: AgentSelection? {
        readout?.status.flatMap { status in status.model.map { AgentSelection(model: $0, effort: status.effort) } }
    }
    var current: AgentSelection? { pending?.selection ?? reported }
    var model: AgentCatalog.Model? { catalog.model(current?.model) }
    var name: String? { model?.name ?? current?.model }
    var effort: String? { model?.efforts.first { $0.id == current?.effort }?.name }
    /// Nothing is shown of an agent that said nothing yet, or on a Mac that does not tell.
    var known: Bool { current != nil }
    var canSwitch: Bool { readout?.busy == false && !switching && !catalog.models.isEmpty }

    /// Read while the message box is on screen, as often as the Mac's own reads it.
    func watch() async {
        while !Task.isCancelled {
            let told = try? await remote.agent(on: mac, task: target.task, models: catalog.models.isEmpty)
            guard !Task.isCancelled else { return }
            if let told { took(told) }
            let wait: Duration = readout == nil && told == nil ? .seconds(30) : readout?.busy == true || pending != nil ? .seconds(2) : .seconds(5)
            guard (try? await Task.sleep(for: wait)) != nil else { return }
        }
    }

    private func took(_ told: SessionAgentReadout) {
        if let models = told.models, !models.isEmpty { catalog.models = models }
        if readout != told { readout = told }
        // Only the model or effort moving answers a switch. One that never lands is not claimed for ever.
        if let pending, !switching, reported != pending.from || pending.at.duration(to: .now) > .seconds(20) { self.pending = nil }
    }

    func change(to selection: AgentSelection) async throws {
        guard canSwitch, selection != current else { return }
        pending = (selection, reported, .now)
        switching = true
        defer { switching = false }
        do {
            _ = try await remote.command(on: mac, .init(op: .switchModel, task: target.task,
                                                        args: .init(runId: target.run, model: selection.model, effort: selection.effort)))
            pending?.at = .now
        } catch {
            pending = nil
            throw error
        }
    }

    /// `model` at the effort it runs at now when it has that one, else at its own.
    func selection(of model: AgentCatalog.Model) -> AgentSelection {
        AgentSelection(model: model.id, effort: model.efforts.first { $0.id == current?.effort }?.id ?? model.defaultEffort)
    }
}

/// The agent's model and how full its conversation is, beside the microphone. Its menu changes the model and tells the rest.
struct AgentButton: View {
    let agent: AgentControls
    /// Short of room: the model alone, without its effort.
    let brief: Bool
    let choose: (AgentSelection) -> Void

    private var status: AgentStatus? { agent.readout?.status }

    var body: some View {
        Menu {
            // Buttons that do nothing: text alone is drawn as one that is off.
            Section("Context") { Button(context) {} }
            if !allowances.isEmpty {
                Section("Plan Usage") { ForEach(allowances, id: \.self) { Button($0) {} } }
            }
            if !agent.catalog.models.isEmpty {
                Section(agent.canSwitch ? "Model" : "Model · change it when the agent is idle") {
                    ForEach(agent.catalog.models) { model in
                        Toggle(model.name, isOn: Binding { agent.model?.id == model.id } set: { _ in choose(agent.selection(of: model)) })
                    }
                    if let model = agent.model, !model.efforts.isEmpty {
                        Menu {
                            ForEach(model.efforts) { level in
                                Toggle(level.name, isOn: Binding { agent.current?.effort == level.id } set: { _ in choose(.init(model: model.id, effort: level.id)) })
                            }
                        } label: {
                            Text("Effort")
                            if let effort = agent.effort { Text(effort) }
                        }
                    }
                }.disabled(!agent.canSwitch)
            }
        } label: {
            HStack(spacing: 6) {
                Text(brief ? agent.name ?? "" : title).font(.footnote.weight(.medium)).lineLimit(1).frame(maxWidth: brief ? 84 : 170)
                if let percent = status?.percent { ContextRing(percent: percent).frame(width: 16, height: 16) }
            }
            .foregroundStyle(.secondary).padding(.horizontal, 8).frame(minWidth: 34, minHeight: 38).contentShape(.rect)
        }
        .menuOrder(.fixed)
        .accessibilityLabel("Model and usage").accessibilityValue([title, context].joined(separator: ", "))
    }

    private var title: String { [agent.name, agent.effort].compactMap { $0 }.joined(separator: " ") }

    private var context: String {
        guard let status else { return "" }
        let count = { (value: Int) in value.formatted(.number.notation(.compactName)) }
        let tokens = status.window.map { "\(count(status.tokens)) of \(count($0))" } ?? "\(count(status.tokens)) tokens"
        return [status.percent.map { "\(Int($0.rounded()))%" }, tokens].compactMap { $0 }.joined(separator: " · ")
    }

    private var allowances: [String] {
        guard let limits = agent.readout?.limits else { return [] }
        let named = [("Session", limits.session), ("Week", limits.weekly)] + (limits.scoped ?? []).map { ($0.label ?? "Other", $0) }
        return named.compactMap { name, used in
            used.map { used in
                let again = used.resetsAt.flatMap { Date(mac: $0) }.map { ", resets \($0.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated)))" }
                return "\(name): \(Int(used.usedPct))% used\(again ?? "")"
            }
        }
    }
}

/// As the Mac's message box has it.
private struct ContextRing: View {
    let percent: Double

    var body: some View {
        let share = min(max(percent / 100, 0), 1)
        ZStack {
            Circle().stroke(Color.secondary.opacity(0.3), lineWidth: 2)
            Circle().trim(from: 0, to: share)
                .stroke(share >= 0.9 ? Color.orange : Color.primary.opacity(0.7), style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
    }
}
