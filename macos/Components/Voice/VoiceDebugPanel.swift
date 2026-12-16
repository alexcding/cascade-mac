import AppKit
import SwiftUI

/// Voice control's debug panel: a small window of its own that stays up while the app is used, so
/// what voice control hears, sends, costs and does can be watched. Opened by switching the
/// microphone on and from its right-click menu; closed by its own close button.
@MainActor final class VoiceDebugPanel {
    static let shared = VoiceDebugPanel()
    /// Its window's identifier: `AppControl` leaves it out of what it offers to press.
    static let identifier = "voice-debug"
    private var panel: NSPanel?

    func show(_ voice: VoiceControl) {
        if let panel {
            panel.orderFront(nil)
            return
        }
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 460, height: 420),
                            styleMask: [.titled, .closable, .resizable, .utilityWindow, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.identifier = NSUserInterfaceItemIdentifier(Self.identifier)
        panel.title = String(localized: "Voice Control Debug")
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.contentView = NSHostingView(rootView: VoiceDebugView(voice: voice))
        panel.setFrameAutosaveName("VoiceDebugPanel")
        // Beside the main window's bottom left, near the button, the first time.
        if !panel.setFrameUsingName("VoiceDebugPanel"), let main = NSApp.mainWindow ?? NSApp.windows.first(where: { $0.isVisible }) {
            panel.setFrameOrigin(NSPoint(x: main.frame.minX + 12, y: main.frame.minY + 60))
        }
        panel.orderFront(nil)
        self.panel = panel
    }
}

/// Everything voice control is doing: its state, what it costs, and the log of what it heard and did.
struct VoiceDebugView: View {
    let voice: VoiceControl
    private static let time: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            figures
            if !voice.tasks.isEmpty {
                Divider()
                tasks
            }
            Divider()
            HStack {
                Text("Log").font(.system(size: 11, weight: .semibold))
                Spacer()
                Button("Copy All") { copy() }.controlSize(.small)
            }
            log
        }
        .padding(12)
        .frame(minWidth: 380, minHeight: 300)
    }

    private var status: String {
        switch voice.status {
        case .off: "Off"
        case .starting: "Starting…"
        case .listening: "Listening"
        case .speaking: "Hearing a voice…"
        case .thinking: "Waiting for the model…"
        case .failed(let reason): "Stopped: \(reason)"
        }
    }

    private var figures: some View {
        let tally = voice.tally
        return Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 4) {
            row("Status", status)
            row("Model", "\(voice.agent.title) · \(voice.model ?? "default")\(voice.sendsVoice ? " · hears the recording" : " · macOS recognition")")
            row("Phrases", "\(tally.phrases) sent · \(tally.noise) noise not sent · \(tally.acted) acted · \(tally.answered - tally.acted) no action · \(tally.failed) failed")
            row("Time", tally.lastSeconds.map { String(format: "last %.1f s · average %.1f s", $0, tally.totalSeconds / Double(max(tally.answered, 1))) } ?? "—")
            row("Speech → action", tally.lastToAction.map { String(format: "last %.1f s · average %.1f s", $0, tally.toActionTotal / Double(max(tally.toActionCount, 1))) } ?? "—")
            row("Last phrase", tally.last.map { "\(Self.count($0.input)) in (\(Self.count($0.cached)) cached) · \(Self.count($0.output)) out" } ?? "—")
            row("Since on", "\(Self.count(tally.tokens.input)) in (\(Self.count(tally.tokens.cached)) cached) · \(Self.count(tally.tokens.output)) out")
            row("At this rate", tally.answered == 0 ? "—" : "\(Self.count(Int(tally.perHour))) an hour · \(Self.count(Int(tally.perHour * 8))) for 8 hours")
            row("Plan allowance", Self.allowance(voice.limits))
        }
        .font(.system(size: 11, design: .monospaced))
        .textSelection(.enabled)
    }

    /// The open tasks: what each waits on and has done, each with its own Stop.
    private var tasks: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Tasks").font(.system(size: 11, weight: .semibold))
                Spacer()
                Button("Stop All") { voice.stopAllTasks() }.controlSize(.small)
            }
            ForEach(voice.tasks.open) { task in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(task.id) · \(task.title)").fixedSize(horizontal: false, vertical: true)
                        Text(Self.waits(task)).foregroundStyle(Theme.textSecondary)
                        if let last = task.notes.last {
                            Text("Last: \(last)").foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer()
                    Button("Stop") { voice.stopTask(task.id) }.controlSize(.small)
                }
            }
        }
        .font(.system(size: 11, design: .monospaced))
        .textSelection(.enabled)
    }

    /// `waits on agent asks, agent finished in fix-payments · woken 3 times`.
    private static func waits(_ task: VoiceTask) -> String {
        var text = "waits on " + task.wake.map(\.title).sorted().joined(separator: ", ")
        if !task.match.isEmpty { text += " holding “\(task.match)”" }
        if task.wake.contains(.time) { text += " every \(VoiceTask.minutes(task.minutes))" }
        return text + " · woken \(task.woken.count) times"
    }

    private func row(_ name: String, _ value: String) -> some View {
        GridRow {
            Text(name).foregroundStyle(Theme.textSecondary)
            Text(value).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var log: some View {
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    if voice.journal.isEmpty {
                        Text("Nothing yet. Turn voice control on and speak.").foregroundStyle(Theme.textSecondary)
                    }
                    ForEach(voice.journal) { entry in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(Self.time.string(from: entry.time)).foregroundStyle(Theme.textTertiary)
                            Text(entry.text).fixedSize(horizontal: false, vertical: true)
                        }
                        .id(entry.id)
                    }
                }
                .font(.system(size: 11, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onAppear { reader.scrollTo(voice.journal.last?.id, anchor: .bottom) }
            .onChange(of: voice.journal.last?.id) { _, id in reader.scrollTo(id, anchor: .bottom) }
        }
    }

    /// 12,345 → "12.3k", 2,400,000 → "2.4M".
    static func count(_ value: Int) -> String {
        switch value {
        case ..<1_000: "\(value)"
        case ..<1_000_000: String(format: "%.1fk", Double(value) / 1_000)
        default: String(format: "%.1fM", Double(value) / 1_000_000)
        }
    }

    /// `35% of the week used (all Codex use) · starts again Tue 22 Dec, 15:06`.
    static func allowance(_ limits: VoiceLimits?) -> String {
        guard let limits else { return "— (told with the first phrase)" }
        let window = limits.window.map { $0 >= 10_000 ? "the week" : $0 >= 1_400 ? "the day" : "\(Int($0 / 60)) hours" } ?? "the window"
        var text = "\(Int(limits.used.rounded()))% of \(window) used (all Codex use)"
        if let reset = limits.resetDate {
            text += " · starts again \(reset.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated).hour().minute()))"
        }
        return text
    }

    private func copy() {
        let tally = voice.tally
        var lines = ["Status: \(status)", "Model: \(voice.agent.title) \(voice.model ?? "default")",
                     "Phrases: \(tally.phrases) sent, \(tally.noise) noise, \(tally.acted) acted, \(tally.failed) failed",
                     "Tokens since on: \(tally.tokens.input) in (\(tally.tokens.cached) cached), \(tally.tokens.output) out",
                     "Plan allowance: \(Self.allowance(voice.limits))", ""]
        lines += voice.tasks.open.map { "Task \($0.id): \($0.title) — \(Self.waits($0))" }
        lines += voice.journal.map { "\(Self.time.string(from: $0.time))  \($0.text)" }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
    }
}
