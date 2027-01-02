import SwiftUI

/// Settings' AI Usage: what each agent's plan has used, as each paired Mac, where the agents run, reads it. Read each time Settings
/// opens; the model menu beside the message box shows only the model.
struct UsageSection: View {
    let connections: ConnectionsViewModel
    @State private var read: [String: MacUsage] = [:]
    @State private var failed: Set<String> = []
    /// Macs still reading when it stopped asking, and how many times each was asked again by hand.
    @State private var stillReading: Set<String> = []
    @State private var tries: [String: Int] = [:]

    var body: some View {
        let macs = connections.macs
        ForEach(macs) { mac in
            Section {
                if let usage = read[mac.id] { rows(usage, of: mac) }
                else if failed.contains(mac.id) { Text("Can’t read usage from \(mac.name)").foregroundStyle(.secondary) }
                else { ProgressView().frame(maxWidth: .infinity) }
            } header: {
                // On the header, one view a Mac: on the section it would be given to each row, and each would read again.
                Text(macs.count > 1 ? "AI Usage · \(mac.name)" : "AI Usage")
                    .task(id: "\(mac.id) \(tries[mac.id, default: 0])") { await load(mac) }
            }
        }
    }

    @ViewBuilder private func rows(_ usage: MacUsage, of mac: PairedMac) -> some View {
        let lines = Self.lines(usage)
        if lines.isEmpty {
            if usage.refreshing != true { Text("No plan usage reported yet").foregroundStyle(.secondary) }
            else if stillReading.contains(mac.id) {
                HStack {
                    Text("\(mac.name) is still reading usage").foregroundStyle(.secondary)
                    Spacer()
                    Button("Try Again") { tries[mac.id, default: 0] += 1 }
                }
            } else { ProgressView().frame(maxWidth: .infinity) }
        }
        ForEach(lines) { UsageRow(line: $0) }
    }

    /// A Mac answers with what it read last and reads its agents again behind it when that is old, saying so: it is asked again
    /// until it has read them, for half a minute at most.
    private func load(_ mac: PairedMac) async {
        stillReading.remove(mac.id)
        // Given up on while the Mac still reads: said so, with a way to ask again, rather than a spinner that never ends.
        defer { if !Task.isCancelled, read[mac.id]?.refreshing == true { stillReading.insert(mac.id) } }
        for attempt in 0..<15 {
            do {
                let usage = try await connections.usage(on: mac)
                read[mac.id] = usage
                failed.remove(mac.id)
                if usage.refreshing != true { return }
            } catch {
                if read[mac.id] == nil { failed.insert(mac.id) }
                return
            }
            guard attempt < 14, (try? await Task.sleep(for: .seconds(2))) != nil else { return }
        }
    }

    struct Line: Identifiable, Equatable {
        let id: String
        let title: String
        let percent: Int
        let resets: Date?
    }

    /// Each agent's allowances, Claude's before Codex's.
    static func lines(_ usage: MacUsage) -> [Line] {
        usage.agents.sorted { $0.key < $1.key }.flatMap { cli, agent in
            agent.limits.map { allowances($0, agent: SessionAgent(rawValue: cli)?.label ?? cli.capitalized) } ?? []
        }
    }

    /// One agent's allowances: its session, its week, then any of its own; named after `agent` where there are several agents.
    static func allowances(_ limits: SessionAgentReadout.Limits, agent: String? = nil) -> [Line] {
        let named = [("Session", limits.session), ("Week", limits.weekly)] + (limits.scoped ?? []).map { ($0.label ?? "Other", $0) }
        return named.compactMap { kind, used in
            used.map { Line(id: "\(agent ?? "").\(kind)", title: agent.map { "\($0) · \(kind)" } ?? kind, percent: Int($0.usedPct.rounded()),
                            resets: $0.resetsAt.flatMap { Date(mac: $0) }) }
        }
    }
}

/// An allowance: how much of it is used, and when it starts again.
struct UsageRow: View {
    let line: UsageSection.Line

    var body: some View {
        LabeledContent {
            Text("\(line.percent)% used").monospacedDigit()
        } label: {
            Text(line.title)
            if let resets = line.resets { Text("Resets \(resets, format: .relative(presentation: .numeric, unitsStyle: .abbreviated))") }
        }
    }
}
