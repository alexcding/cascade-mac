import SwiftUI

@MainActor struct TerminalDraft {
    var text = ""
    var sync = DraftSync()
    var unconfirmed: String?
    var isEmpty: Bool { text.isEmpty && unconfirmed == nil }
}

@Observable @MainActor
final class TerminalViewModel {
    private let mac: PairedMac
    private let session: Session
    let run: String
    private let service: any TerminalServing
    private let remote: any RemoteServing
    private(set) var screen: TerminalScreen?
    private(set) var error: String?
    private(set) var connected = false
    private var generation = 0
    private var pendingLine: String?
    private var sendingDictation = false
    var sending: Bool { pendingLine != nil || sendingDictation }
    var input = TerminalDraft()
    var draft: String {
        get { input.text }
        set { input.text = newValue }
    }
    var canEdit: Bool { connected || input.unconfirmed != nil }
    var canWrite: Bool { connected && input.unconfirmed == nil && !sending }
    var composerTool: ComposerTool?
    var writeError: String?

    init(mac: PairedMac, session: Session, run: String, service: any TerminalServing, remote: any RemoteServing) {
        self.mac = mac
        self.session = session
        self.run = run
        self.service = service
        self.remote = remote
    }

    // Run synchronously before the coordinator saves a draft. An interrupted
    // Return may already have executed, even if the last frame never arrived.
    func detach() {
        generation += 1
        connected = false
        input.sync.stopSharing()
        if let pendingLine {
            input.unconfirmed = pendingLine
            if draft == pendingLine { draft = "" }
            self.pendingLine = nil
        }
        service.close()
    }

    func resolveLine(restore: Bool) {
        guard let line = input.unconfirmed else { return }
        if restore {
            guard draft.isEmpty else { return }
            draft = line
        }
        input.unconfirmed = nil
    }

    func watch() async {
        guard !Task.isCancelled else { return }
        if sending { detach() }
        generation += 1
        let attempt = generation
        connected = false
        screen = nil
        error = nil
        defer { if generation == attempt { detach() } }
        do {
            let frames = try service.connect(mac: mac, task: session.id, run: run)
            for try await frame in frames {
                guard !Task.isCancelled, generation == attempt else { return }
                if let pendingLine, let count = frame.completedLines, count > (screen?.completedLines ?? 0) {
                    let target = InputTarget(task: session.id, run: run, mode: .terminal)
                    if input.sync.shares(target) {
                        let sync = input.sync
                        sync.delivered(pendingLine, to: target) { [remote, mac] request in
                            try await remote.input(on: mac, request: request)
                        }
                    }
                    if draft == pendingLine { draft = "" }
                    self.pendingLine = nil
                }
                screen = frame
                connected = true
            }
            if !Task.isCancelled && generation == attempt { error = "The terminal disconnected." }
        } catch {
            if !Task.isCancelled, generation == attempt { self.error = error.localizedDescription }
        }
    }

    func send(_ keys: String, line: Bool = false) -> Bool {
        guard !sending, input.unconfirmed == nil else { return false }
        guard connected, service.write(keys, line: line) else {
            writeError = "Input wasn’t queued. Check the connection and try again."
            return false
        }
        writeError = nil
        return true
    }

    /// Only the Mac can check the process and prompt captured at mic start.
    /// Never retry a rejected or unacknowledged send as raw terminal keys.
    func submitDictation(_ recording: UUID) {
        guard canWrite, validLine(), !draft.isEmpty else { return }
        let target = InputTarget(task: session.id, run: run, mode: .terminal)
        let delivery = DictationSend(target: target, recording: recording, line: draft, shared: input.sync.shares(target))
        sendingDictation = true
        writeError = nil
        Task {
            defer { sendingDictation = false }
            do {
                try await remote.sendDictation(on: mac, delivery: delivery)
                if draft == delivery.line { draft = "" }
                input.sync.stopSharing()
            } catch {
                writeError = "Check the terminal before sending again. " + error.localizedDescription
            }
        }
    }

    private func validLine() -> Bool {
        guard !draft.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              draft.utf8.count < 8192 else {
            writeError = "Enter a single line of less than 8 KB."
            return false
        }
        return true
    }

    func submit() {
        guard validLine() else { return }
        if draft.isEmpty { _ = send("\r") }
        else if send(draft, line: true) { pendingLine = draft }
    }
}

struct TerminalView: View {
    @Bindable var model: TerminalViewModel
    let dictate: DictationCapture.Exchange
    let input: MessageComposer.Input
    let task: String
    let suggestions: ComposerSuggestions?
    @Environment(\.scenePhase) private var phase
    @State private var retry = 0

    @State private var position = ScrollPosition(edge: .bottom)
    @AppStorage("terminal.wrapLines") private var wrapLines = true

    var body: some View {
        VStack(spacing: 0) {
            if let error = model.error {
                Text(error).font(.footnote)
                Button("Reconnect") { retry += 1 }
            } else if !model.connected { ProgressView("Attaching…") }
            if model.screen?.truncated == true {
                Text("Showing recent output only").font(.caption).foregroundStyle(.secondary)
            }
            ScrollView(wrapLines ? .vertical : [.horizontal, .vertical]) {
                Text(verbatim: (wrapLines ? model.screen?.reflow : nil) ?? model.screen?.text ?? "")
                    .font(.system(.footnote, design: .monospaced))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: !wrapLines, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .padding(12)
            }
            .defaultScrollAnchor(.bottomLeading)
            .defaultScrollAnchor(.topLeading, for: .alignment)
            .scrollPosition($position)
            .onScrollGeometryChange(for: CGSize.self) { $0.containerSize } action: { old, new in
                if old.height > new.height { position.scrollTo(edge: .bottom) }
            }
            .onChange(of: wrapLines) { position.scrollTo(edge: .bottom) }
            .scrollDismissesKeyboard(.interactively)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            if let line = model.input.unconfirmed {
                VStack(spacing: 6) {
                    Text("Delivery unconfirmed. Check the terminal before retrying.")
                    Text(verbatim: line).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle)
                    HStack {
                        Button("Dismiss") { model.resolveLine(restore: false) }
                        Button("Restore Draft") { model.resolveLine(restore: true) }
                            .disabled(!model.draft.isEmpty)
                    }.buttonStyle(.bordered)
                }.font(.footnote).padding(.horizontal)
            }
            if let error = model.writeError { Text(error).font(.footnote).foregroundStyle(.secondary) }
            MessageComposer(mode: .terminal, dictate: dictate, input: input, target: .init(task: task, run: model.run, mode: .terminal),
                            sync: model.input.sync, draft: $model.draft, tool: $model.composerTool, placeholder: "Type in Terminal",
                            suggestions: suggestions, sending: model.sending, enabled: model.canEdit, canSubmit: model.canWrite, send: model.submit, key: { _ = model.send($0) },
                            sendDictation: model.submitDictation)
        }
        .task(id: phase == .active ? retry : nil) {
            if phase == .active { await model.watch() }
        }
    }
}
