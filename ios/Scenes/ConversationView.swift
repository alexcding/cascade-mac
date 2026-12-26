import SwiftUI

@Observable @MainActor
final class ChatDraft {
    var text = ""
    var sync = DraftSync()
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
    private var loadedTurn: ChatSummary.Turn?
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

    @ObservationIgnored private var wake: AsyncStream<Void>.Continuation?
    @ObservationIgnored private var lastState: SessionState?
    @ObservationIgnored private var sentAt: ContinuousClock.Instant?

    func dictate(_ frame: DictationFrame) async throws -> String {
        try await remote.dictate(on: mac, frame: frame)
        guard frame.action == .finish, let target = frame.target else { return "" }
        return try await input(.init(target: target, recording: frame.id, consume: true, includeReview: true))
    }

    func input(_ request: InputRequest) async throws -> String {
        try await remote.input(on: mac, request: request)
    }

    func changed(_ changes: RemoteChanges, sessions: SessionsViewModel) {
        if let thread = session.chatID {
            if changes.full || changes.threads.contains(thread)
                || (changes.chats && sessions.receipts.unread(session.id) != nil) { wake?.yield(()) }
        } else if changes.full || (changes.status && sessions.snapshot?.states[session.id] != lastState) {
            wake?.yield(())
        }
    }

    func refreshDelay(eventsLive: Bool, busy: Bool) -> Duration {
        if error != nil { return .seconds(10) }
        if !eventsLive { return .seconds(2) }
        if session.chatID != nil { return .seconds(60) }
        // Terminal hooks signal turn boundaries, not every transcript append.
        if busy || sentAt.map({ $0.duration(to: .now) < .seconds(10) }) == true { return .seconds(2) }
        return .seconds(15)
    }

    func displayedReceipt(renderedRevision: String?, sessions: SessionsViewModel) -> String? {
        guard error == nil, renderError == nil, let renderedRevision, renderedRevision == revision,
              snapshot?.isEmpty == false else { return nil }
        // The list and detail requests can finish in either order.
        return sessions.receipts.matchingReceipt(session, turn: loadedTurn)
    }

    func watch(_ sessions: SessionsViewModel) async {
        let (signals, output) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        wake = output
        defer { output.finish() }
        var iterator = signals.makeAsyncIterator()
        var earliest = ContinuousClock.now
        var pendingReceipt: String?
        var pendingSince = earliest
        while !Task.isCancelled {
            // A timer and its matching event can arrive together. Keep a
            // single in-flight read and one buffered wake for changes during it.
            if earliest > .now {
                do { try await Task.sleep(until: earliest, clock: .continuous) }
                catch { return }
            }
            earliest = .now.advanced(by: .seconds(2))
            lastState = sessions.snapshot?.states[session.id]
            let receipt = sessions.receipts.unread(session.id)
            await refresh()
            guard !Task.isCancelled else { return }
            if pendingReceipt != receipt {
                pendingReceipt = receipt
                pendingSince = .now
            }
            let waiting = receipt != nil && sessions.receipts.matchingReceipt(session, turn: loadedTurn) == nil
                && error == nil && pendingSince.duration(to: .now) < .seconds(10)
            let delay = waiting ? .seconds(2) : refreshDelay(eventsLive: sessions.eventsLive, busy: lastState?.busy == true)
            let timer = Task {
                try await Task.sleep(for: delay)
                output.yield(())
            }
            _ = await iterator.next()
            timer.cancel()
        }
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
            // A completion hook can precede the CLI's final transcript write.
            // A successful poll with no new content must not relabel the old page.
            if let snapshot = response.snapshot, response.revision != revision {
                loadedTurn = snapshot.isEmpty ? nil : response.latestTurn
                self.snapshot = snapshot
                revision = response.revision
            }
            error = nil
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    func send(run: String) async {
        let text = draft
        guard !sending, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let target = InputTarget(task: session.id, run: run, mode: .chat)
        let delivery = self.delivery
        delivery.sync.select(run)
        delivery.sending = true
        delivery.error = nil
        defer { delivery.sending = false }
        do {
            try await delivery.sync.flushChat(text, target: target, using: input)
            try await remote.sendChat(on: mac, target: target, text: text)
            sentAt = .now
            wake?.yield(())
            if text == delivery.text { delivery.text = "" }
            if delivery.sync.run == run { delivery.sync.chatSent() }
        } catch {
            if delivery.sync.run == run { delivery.sync.chatSendFailed() }
            delivery.error = error.localizedDescription
        }
    }
}

struct ConversationView: View {
    @Bindable var model: ConversationViewModel
    let terminal: TerminalViewModel?
    let sessions: SessionsViewModel
    let visible: Bool
    let openTerminal: () -> Void
    @State private var retry = 0
    @State private var renderedRevision: String?
    @State private var away = false
    @State private var jumps = 0
    @State private var undrawable = false
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.scenePhase) private var phase

    private var displayedReceipt: String? {
        guard visible, phase == .active else { return nil }
        return model.displayedReceipt(renderedRevision: renderedRevision, sessions: sessions)
    }

    /// Drawn by the view the Mac shares. VoiceOver reads only the web page, which also has whatever that view cannot draw.
    private var drawn: Bool { !undrawable && !voiceOver && GPUIChat.shared != nil }

    var body: some View {
        Group {
            if drawn {
                // The chat has all of the screen, and passes behind the bars.
                GeometryReader { space in transcript(space.safeAreaInsets).ignoresSafeArea() }
                    .safeAreaBar(edge: .bottom, spacing: 0) { VStack(spacing: 0) { problem; composer } }
            } else {
                VStack(spacing: 0) { problem; transcript(nil); composer }
            }
        }
        .onChange(of: displayedReceipt, initial: true) {
            if displayedReceipt != nil { sessions.markSeen(model.session) }
        }
        .task(id: phase == .active ? retry : nil) {
            guard phase == .active else { return }
            await model.watch(sessions)
        }
    }

    @ViewBuilder private var problem: some View {
        if let error = model.error ?? model.renderError {
            Text(error).font(.footnote).foregroundStyle(.secondary)
            Button("Try Again") { model.renderError = nil; away = false; retry += 1 }
        }
    }

    /// `insets`: what the bars cover of it, where it runs under them.
    @ViewBuilder private func transcript(_ insets: EdgeInsets?) -> some View {
        if let raw = model.snapshot, !raw.isEmpty, let revision = model.revision {
            if let insets {
                ChatRowsView(thread: model.session.chatID ?? "transcript-\(model.session.id)", snapshot: raw, revision: revision, insets: insets,
                             renderedRevision: $renderedRevision, away: $away, jumps: jumps) { undrawable = true }
                    .id(retry)
                    .overlay(alignment: .bottom) { LatestMessageButton(shown: away) { jumps += 1 }.padding(.bottom, insets.bottom) }
            } else {
                ChatTranscriptView(session: model.session, snapshot: raw, revision: revision,
                                   failure: $model.renderError, renderedRevision: $renderedRevision, away: $away, jumps: jumps)
                    .id(retry)
                    .overlay(alignment: .bottom) { LatestMessageButton(shown: away) { jumps += 1 } }
            }
        } else if model.revision == nil && model.error == nil {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView("No messages", systemImage: "bubble.left.and.bubble.right")
        }
    }

    @ViewBuilder private var composer: some View {
        if let terminal {
            if let error = model.sendError {
                VStack(spacing: 6) {
                    Text(error).foregroundStyle(.secondary)
                    Button("Open Terminal", systemImage: "terminal", action: openTerminal)
                }
                .font(.footnote).padding(.horizontal)
            }
            MessageComposer(mode: .chat, dictate: model.dictate, input: model.input, target: .init(task: model.session.id, run: terminal.run, mode: .chat),
                            sync: model.delivery.sync, draft: $model.draft, tool: $model.composerTool, placeholder: "Message \(model.session.cli.capitalized)",
                            suggestions: model.suggestions, sending: model.sending) {
                Task { await model.send(run: terminal.run) }
            }
            .id(terminal.run)
        }
    }
}

/// Back to the latest message, as the Mac's chat has it: shown while the reader is away from it.
struct LatestMessageButton: View {
    let shown: Bool
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if shown {
                Button(action: action) {
                    Image(systemName: "arrow.down").font(.system(size: 17, weight: .semibold))
                        .frame(width: 44, height: 44).contentShape(Circle())
                }
                .buttonStyle(.plain).glassEffect(.regular.interactive(), in: .circle)
                .accessibilityLabel("Scroll to latest message")
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.8)))
            }
        }
        .padding(.bottom, 12)
        .animation(.snappy(duration: 0.2), value: shown)
    }
}
