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
    /// How full the conversation is, in words: "42% · 84K of 200K".
    var context: String? {
        guard let status = readout?.status else { return nil }
        let count = { (value: Int) in value.formatted(.number.notation(.compactName)) }
        let tokens = status.window.map { "\(count(status.tokens)) of \(count($0))" } ?? "\(count(status.tokens)) tokens"
        return [status.percent.map { "\(Int($0.rounded()))%" }, tokens].compactMap { $0 }.joined(separator: " · ")
    }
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

/// The agent's model, after the message box's +. Its menu changes the model and its effort; how full the conversation is and what
/// is used of the plan are the chat title's (`AgentInfo`).
struct AgentButton: View {
    let agent: AgentControls
    let choose: (AgentSelection) -> Void

    var body: some View {
        // With no models to pick from, the model alone, never a menu with nothing in it.
        if agent.catalog.models.isEmpty {
            label.accessibilityElement(children: .ignore).accessibilityLabel("Model").accessibilityValue(title)
        } else {
            menu
        }
    }

    private var menu: some View {
        Menu {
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
        } label: {
            label
        }
        .menuOrder(.fixed)
        .accessibilityLabel("Model").accessibilityValue(title)
    }

    private var label: some View {
        Text("\(Text(agent.name ?? "").foregroundStyle(.primary)) \(agent.effort ?? "")").font(.footnote.weight(.medium)).lineLimit(1).frame(maxWidth: 170)
            .foregroundStyle(.secondary).padding(.horizontal, 8).frame(minWidth: 34, minHeight: 38).contentShape(.rect)
    }

    private var title: String { [agent.name, agent.effort].compactMap { $0 }.joined(separator: " ") }
}

/// How full the conversation is, as the Mac's message box has it.
struct ContextRing: View {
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

/// Opened from the chat's title: what the session's agent runs on, how full its conversation is and what is used of its plan.
struct AgentInfo: View {
    let agent: AgentControls

    var body: some View {
        let lines = agent.readout?.limits.map { UsageSection.allowances($0) } ?? []
        VStack(alignment: .leading, spacing: 12) {
            if let name = agent.name {
                LabeledContent("Model", value: [name, agent.effort].compactMap { $0 }.joined(separator: " "))
            }
            if let context = agent.context {
                LabeledContent("Context") {
                    HStack(spacing: 6) {
                        Text(context).monospacedDigit()
                        if let percent = agent.readout?.status?.percent { ContextRing(percent: percent).frame(width: 14, height: 14) }
                    }
                }
            }
            if !lines.isEmpty {
                Divider()
                Text("Plan Usage").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                ForEach(lines) { UsageRow(line: $0) }
            }
            if agent.name == nil, agent.context == nil, lines.isEmpty {
                Text("The agent hasn’t said what it runs on yet.").foregroundStyle(.secondary)
            }
        }
        .font(.subheadline).padding(20).frame(minWidth: 280, alignment: .leading)
    }
}
