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
    /// Picked outside the message box, for it to do.
    var composerTool: ComposerTool?
    /// Sent from here and not in the Mac's transcript yet; the chat shows each until it is.
    private(set) var sent: [SentMessage] = []
    /// How many were sent from here: the chat goes to its end with each.
    private(set) var sends = 0

    private let kept: KeptAnswers?
    private let pairing: Int
    /// The revision `kept` has.
    private var keptRevision: String?

    init(mac: PairedMac, session: Session, remote: any RemoteServing, kept: KeptAnswers? = nil) {
        self.kept = kept
        pairing = kept?.pairing(mac.id) ?? 0
        self.mac = mac
        self.session = session
        self.remote = remote
    }

    @ObservationIgnored private var wake: AsyncStream<Void>.Continuation?
    @ObservationIgnored private var lastState: SessionState?

    func changed(_ changes: RemoteChanges, sessions: SessionsViewModel) {
        if let thread = session.chatID {
            if changes.full || changes.threads.contains(thread)
                || (changes.chats && sessions.receipts.unread(session.id) != nil) { wake?.yield(()) }
        } else if changes.full || (changes.status && sessions.snapshot?.states[session.id] != lastState) {
            wake?.yield(())
        }
    }

    func refreshDelay(eventsLive: Bool) -> Duration {
        if error != nil { return .seconds(10) }
        // The Mac holds the read itself until there is something new.
        if session.chatID == nil { return .zero }
        return eventsLive ? .seconds(60) : .seconds(2)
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
        await restore()
        defer { output.finish(); keep() }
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
            earliest = .now.advanced(by: .milliseconds(500))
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
            let delay = min(waiting ? .seconds(2) : .seconds(60), refreshDelay(eventsLive: sessions.eventsLive))
            let timer = Task {
                try await Task.sleep(for: delay)
                output.yield(())
            }
            _ = await iterator.next()
            timer.cancel()
        }
    }

    /// The conversation as last seen here, until the Mac says how it is now.
    private func restore() async {
        guard revision == nil, let kept else { return }
        let page = await Task.detached { [mac, session] in kept.transcript(mac.id, session) }.value
        guard revision == nil, let page, let text = page.snapshot else { return }
        loadedTurn = text.isEmpty ? nil : page.latestTurn
        snapshot = text
        revision = page.revision
        keptRevision = page.revision
    }

    /// Once it is no longer looked at: an agent at work changes it every few seconds.
    private func keep() {
        guard let kept, let revision, let snapshot, revision != keptRevision else { return }
        keptRevision = revision
        let page = Transcript(revision: revision, snapshot: snapshot, latestTurn: loadedTurn)
        Task.detached { [mac, session, pairing] in kept.keep(page, of: session, for: mac.id, pairing: pairing) }
    }

    func refresh() async {
        do {
            let response: Transcript
            if let thread = session.chatID {
                response = try await remote.chat(on: mac, thread: thread, since: revision)
            } else {
                response = try await remote.transcript(on: mac, task: session.id, since: revision, wait: 10)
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
        // It is in the chat at once, and out of the box. A slash command is never in the transcript as it was typed.
        let message = SentMessage(text: text, had: snapshot?.isEmpty == true ? 0 : nil)
        if !text.hasPrefix("/") { sent.append(message) }
        sends += 1
        delivery.text = ""
        defer { delivery.sending = false }
        do {
            try await delivery.sync.flushChat(text, target: target, using: remote.draft(on: mac))
            try await remote.sendChat(on: mac, target: target, text: text)
            wake?.yield(())
            // The web page, which VoiceOver reads, shows it only once the Mac has it.
            AccessibilityNotification.Announcement("Message sent").post()
            if delivery.sync.run == run { delivery.sync.chatSent() }
            Task { [weak self] in await self?.expire(message) }
        } catch {
            if delivery.sync.run == run { delivery.sync.chatSendFailed() }
            delivery.error = error.localizedDescription
            sent.removeAll { $0.id == message.id }
            // Back in the box, before what was typed since.
            delivery.text = delivery.text.isEmpty ? text : text + "\n" + delivery.text
        }
    }

    /// One the transcript never shows as it was sent goes, once no turn is running that could still take it up.
    private func expire(_ message: SentMessage) async {
        repeat { try? await Task.sleep(for: .seconds(20)) } while loadedTurn?.state == "running"
        sent.removeAll { $0.id == message.id }
    }
}

struct ConversationView: View {
    @Bindable var model: ConversationViewModel
    /// Nil while no agent runs to take a message.
    let composer: ComposerViewModel?
    let sessions: SessionsViewModel
    let visible: Bool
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
                    .safeAreaInset(edge: .bottom, spacing: 0) { VStack(spacing: 0) { problem; messageBox } }
            } else {
                VStack(spacing: 0) { problem; transcript(nil); messageBox }
            }
        }
        .onChange(of: displayedReceipt, initial: true) {
            if displayedReceipt != nil { sessions.markSeen(model.session) }
        }
        .onChange(of: ObjectIdentifier(model)) {
            renderedRevision = nil
            away = false
            undrawable = false
        }
        .task(id: phase == .active ? Watch(chat: ObjectIdentifier(model), retry: retry) : nil) {
            guard phase == .active else { return }
            await model.watch(sessions)
        }
    }

    private struct Watch: Hashable { let chat: ObjectIdentifier, retry: Int }

    /// The chat's name in the view.
    private var thread: String { "\(model.mac.id)/\(model.session.chatID ?? "\(model.session.id)/\(model.session.cli)")" }
    private var empty: Bool { model.snapshot?.isEmpty != false }
    /// A chat with nothing in it yet still has the message on its way.
    private var rows: String? { empty ? (model.sent.isEmpty || model.revision == nil ? nil : #"{"id":""}"#) : model.snapshot }

    @ViewBuilder private var problem: some View {
        if let error = model.error ?? model.renderError {
            Text(error).font(.footnote).foregroundStyle(.secondary)
            Button("Try Again") { model.renderError = nil; away = false; retry += 1 }
        }
    }

    /// `insets`: what the bars cover of it, where it runs under them.
    @ViewBuilder private func transcript(_ insets: EdgeInsets?) -> some View {
        if let insets {
            // One view for every chat: switching to another changes what it shows.
            ChatRowsView(thread: thread, snapshot: rows, revision: model.revision ?? "", sending: model.sent, sends: model.sends,
                         insets: insets, renderedRevision: $renderedRevision, away: $away, jumps: jumps) { undrawable = true }
                .overlay { if empty { nothing.padding(insets) } }
                .overlay(alignment: .bottom) { LatestMessageButton(shown: away) { jumps += 1 }.padding(.bottom, insets.bottom) }
        } else if let raw = model.snapshot, !raw.isEmpty, let revision = model.revision {
            ChatTranscriptView(session: model.session, snapshot: raw, revision: revision,
                               failure: $model.renderError, renderedRevision: $renderedRevision, away: $away, jumps: jumps)
                .id(Watch(chat: ObjectIdentifier(model), retry: retry))
                .overlay(alignment: .bottom) { LatestMessageButton(shown: away) { jumps += 1 } }
        } else { nothing }
    }

    @ViewBuilder private var nothing: some View {
        if model.revision == nil && model.error == nil {
            Waiting().id(ObjectIdentifier(model))
        } else if model.sent.isEmpty {
            ContentUnavailableView("No messages", systemImage: "bubble.left.and.bubble.right")
        }
    }

    @ViewBuilder private var messageBox: some View {
        if let composer {
            if let error = model.sendError {
                Text(error).font(.footnote).foregroundStyle(.secondary).padding(.horizontal)
            }
            MessageComposer(model: composer, placeholder: "Message \(model.session.cli.capitalized)")
                .id(composer.target.run)
        }
    }
}

/// Turns only when a chat is waited for, not at every switch to one.
private struct Waiting: View {
    @State private var shown = false
    var body: some View {
        ProgressView().opacity(shown ? 1 : 0).frame(maxWidth: .infinity, maxHeight: .infinity)
            .task {
                guard (try? await Task.sleep(for: .milliseconds(350))) != nil else { return }
                withAnimation { shown = true }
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
