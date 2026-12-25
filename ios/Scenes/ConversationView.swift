import SwiftUI

@Observable @MainActor
final class ChatDraft {
    var text = ""
    var sending = false
    var error: String?
}

@Observable @MainActor
final class ConversationViewModel {
    let mac: PairedMac
    var session: Session
    private let remote: any RemoteServing
    let suggestions: ComposerSuggestions
    private(set) var snapshot: String?
    private(set) var revision: String?
    private(set) var error: String?
    var delivery = ChatDraft()
    var sending: Bool { delivery.sending }
    var sendError: String? { delivery.error }
    var renderError: String?
    var draft: String {
        get { delivery.text }
        set { delivery.text = newValue }
    }
    var composerTool: ComposerTool?

    init(mac: PairedMac, session: Session, remote: any RemoteServing) {
        self.mac = mac
        self.session = session
        self.remote = remote
        suggestions = ComposerSuggestions(mac: mac, task: session.id, remote: remote)
    }

    func refresh() async {
        do {
            let response: Transcript
            if let thread = session.chatID {
                response = try await remote.chat(on: mac, thread: thread, since: revision)
            } else {
                response = try await remote.transcript(on: mac, task: session.id, since: revision)
            }
            try Task.checkCancellation()
            if let snapshot = response.snapshot { self.snapshot = snapshot }
            revision = response.revision
            error = nil
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    func send(run: String) async {
        let text = draft
        guard !sending, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        delivery.sending = true
        delivery.error = nil
        defer { delivery.sending = false }
        do {
            try await remote.message(on: mac, task: session.id, run: run, text: text)
            if text == draft { draft = "" }
        } catch {
            delivery.error = error.localizedDescription
        }
    }
}

struct ConversationView: View {
    @Bindable var model: ConversationViewModel
    let terminal: TerminalViewModel?
    @State private var retry = 0
    @Environment(\.scenePhase) private var phase

    var body: some View {
        VStack(spacing: 0) {
            if let error = model.error ?? model.renderError {
                Text(error).font(.footnote).foregroundStyle(.secondary)
                Button("Try Again") { model.renderError = nil; retry += 1 }
            }
            if let raw = model.snapshot, !raw.isEmpty, let revision = model.revision {
                ChatTranscriptView(session: model.session, snapshot: raw, revision: revision,
                                   failure: $model.renderError)
                    .id(retry)
            } else if model.revision == nil && model.error == nil {
                ProgressView().frame(maxHeight: .infinity)
            } else {
                ContentUnavailableView("No messages", systemImage: "bubble.left.and.bubble.right")
            }
            if let terminal {
                if let error = model.sendError {
                    Text(error).font(.footnote).foregroundStyle(.secondary).padding(.horizontal)
                }
                MessageComposer(mode: .chat, draft: $model.draft, tool: $model.composerTool, placeholder: "Message \(model.session.cli.capitalized)",
                                suggestions: model.suggestions, sending: model.sending, send: { Task { await model.send(run: terminal.run) } })
            }
        }
        .task(id: phase == .active ? retry : nil) {
            guard phase == .active else { return }
            while !Task.isCancelled {
                await model.refresh()
                try? await Task.sleep(for: .seconds(model.error == nil ? 2 : 10))
            }
        }
    }
}
