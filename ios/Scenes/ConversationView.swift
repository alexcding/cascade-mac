import SwiftUI

@Observable @MainActor
final class ChatDraft {
    var text = ""
    /// What goes with it, on its way to the Mac from when it was picked.
    var files: [DraftFile] = []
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
    /// What the Mac calls what is here, and the turn it starts at: a long conversation is read from its end, and what is
    /// older as the reader comes to it.
    private var told: String?
    private var from: String?
    /// Another part of the conversation is another page of it.
    var revision: String? { told.map { told in from.map { "\(told)#\($0)" } ?? told } }
    private(set) var older = ChatRowsView.Older.none
    private var loadedTurn: ChatSummary.Turn?
    /// Whether the conversation is in a turn, which an interrupt ends here though the agent's hooks do not tell of one.
    var inTurn: Bool { loadedTurn?.state == "running" }
    private(set) var error: String?
    var delivery = ChatDraft()
    var sending: Bool { delivery.sending }
    var sendError: String? { delivery.error }
    var renderError: String?
    var draft: String {
        get { delivery.text }
        set { delivery.text = newValue }
    }
    var files: [DraftFile] { delivery.files }
    /// Picked outside the message box, for it to do.
    var composerTool: ComposerTool?
    /// Sent from here and not in the Mac's transcript yet; the chat shows each until it is.
    private(set) var sent: [SentMessage] = []
    /// What the agent waits on, as of what is here, and those answered from here, which the Mac may not have taken off yet.
    private var asks: [AgentAsk] = []
    private var answered = Set<String>()
    var ask: AgentAsk? { asks.first { !answered.contains($0.asking) } }
    private(set) var answering = false
    private(set) var answerError: String?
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
        from = page.from
        told = page.revision
        older = page.earlier == true ? .more : .none
        keptRevision = revision
    }

    /// Once it is no longer looked at: an agent at work changes it every few seconds.
    private func keep() {
        guard let kept, let told, let snapshot, revision != keptRevision else { return }
        keptRevision = revision
        // What is asked is not kept: with it the page is read again.
        let page = Transcript(revision: asks.isEmpty ? told : "", snapshot: snapshot, latestTurn: loadedTurn, from: from, earlier: older != .none)
        Task.detached { [mac, session, pairing] in kept.keep(page, of: session, for: mac.id, pairing: pairing) }
    }

    func refresh() async {
        do {
            let asked = from
            var response: Transcript, wrote: Bool
            // Letters written there come one after another, with nothing of them to draw in the conversation.
            repeat {
                response = try await read(.next(from: asked, older: false), since: told, wait: 10)
                try Task.checkCancellation()
                wrote = session.chatID == nil && delivery.sync.hear(response.draft)
            } while wrote && response.snapshot == nil && asked == from
            // A completion hook can precede the CLI's final transcript write.
            // A successful poll with no new content must not relabel the old page.
            // Nor may one asked for before older messages came take them away again: the next read has them.
            if asked == from {
                take(response)
                // What could not be had is not asked for again because the agent wrote something.
                if response.snapshot != nil, older != .loading { older = response.earlier != true ? .none : older == .failed ? .failed : .more }
            }
            // The Mac was away, and answers again.
            if error != nil, older == .failed { older = .more }
            error = nil
        } catch {
            guard !Task.isCancelled else { return }
            // What was read of it stays on screen meanwhile, and the Mac is asked again by itself.
            self.error = (error as? RemoteError)?.unreachable == true && snapshot?.isEmpty == false ? "Reconnecting…" : error.localizedDescription
        }
    }

    private func read(_ part: ChatPart, since: String?, wait: Int?) async throws -> Transcript {
        if let thread = session.chatID { return try await remote.chat(on: mac, thread: thread, since: since, part: part) }
        return try await remote.transcript(on: mac, task: session.id, since: since, wait: wait, part: part)
    }

    /// What is in a step the reader opens. A chat's own thread has all there is.
    var steps: ChatSteps? {
        guard session.chatID == nil else { return nil }
        let (remote, mac, task) = (remote, mac, session.id)
        return ChatSteps { try await remote.step(on: mac, task: task, step: $0) }
    }

    /// Told to the Mac once. One that got no answer may have been taken: what still waits is asked again.
    func answer(_ ask: AgentAsk, _ reply: AgentPromptReply) async {
        guard !answering, ask.asking == self.ask?.asking else { return }
        answering = true
        answerError = nil
        defer { answering = false; wake?.yield(()) }
        do {
            try await remote.answer(on: mac, AgentAnswer(to: ask, in: session, reply))
            answered.insert(ask.asking)
        } catch { answerError = error.localizedDescription }
    }

    private func take(_ page: Transcript) {
        if page.snapshot != nil {
            let now = page.waiting
            if now.first?.asking != asks.first?.asking { answerError = nil }
            asks = now
        }
        guard let snapshot = page.snapshot, page.revision != told || page.from != from else { return }
        loadedTurn = snapshot.isEmpty ? nil : page.latestTurn
        self.snapshot = snapshot
        from = page.from
        told = page.revision
    }

    /// The reader is near the first message there is here: those before it are read.
    func loadOlder() async {
        guard older == .more || older == .failed, let from else { return }
        older = .loading
        do {
            let page = try await read(.next(from: from, older: true), since: nil, wait: nil)
            take(page)
            older = page.earlier == true && self.from != from ? .more : .none
        } catch {
            // Asked for again by the reader, or once the Mac that was away answers.
            older = .failed
        }
    }

    static let mostFiles = 10
    func attach(_ files: [DraftFile]) {
        for file in files.prefix(Self.mostFiles - delivery.files.count) {
            delivery.files.append(file)
            file.send(to: mac, through: remote)
        }
    }
    func retry(_ file: DraftFile) { file.send(to: mac, through: remote) }
    func remove(_ file: DraftFile) {
        file.cancel()
        delivery.files.removeAll { $0.id == file.id }
    }

    func send(run: String) async {
        let text = draft, files = files
        guard !sending, !files.isEmpty || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let target = InputTarget(task: session.id, run: run, mode: .chat)
        let delivery = self.delivery
        delivery.sending = true
        delivery.error = nil
        // It is in the chat at once, and out of the box. A slash command is never in the transcript as it was typed.
        let message = SentMessage(text: text, had: snapshot?.isEmpty == true ? 0 : nil, files: files.isEmpty ? nil : files.map { FilePiece.kept($0.name) })
        if !text.hasPrefix("/") { sent.append(message) }
        sends += 1
        delivery.text = ""
        delivery.files = []
        defer { delivery.sending = false }
        do {
            for file in files { try await file.arrives() }
            try await deliver(text, files: files.map(\.id), to: target, by: delivery.sync)
            wake?.yield(())
            // The web page, which VoiceOver reads, shows it only once the Mac has it.
            AccessibilityNotification.Announcement("Message sent").post()
            delivery.sync.sent()
            Task { [weak self] in await self?.expire(message) }
        } catch {
            delivery.error = error.localizedDescription
            sent.removeAll { $0.id == message.id }
            // Back in the box, before what was typed since.
            delivery.text = text.isEmpty || delivery.text.isEmpty ? text + delivery.text : text + "\n" + delivery.text
            delivery.files = files + delivery.files
        }
    }

    /// A network lost for a moment is waited out: the Mac types a message once, however often it is asked with its `id`.
    private func deliver(_ text: String, files: [UUID], to target: InputTarget, by sync: DraftSync) async throws {
        await sync.settle()
        let id = UUID(), until = ContinuousClock.now + .seconds(30)
        var lost = false, brought = sync.synced == text
        while true {
            do {
                return try await remote.sendChat(on: mac, target: target, text: text, files: files, id: id, was: sync.known(beside: text))
            } catch let error as RemoteError where error.unreachable && !text.isEmpty && .now < until {
                // An older Mac knows a repeated message by its draft, which is empty by then: one of files alone it would send twice.
                lost = true
                try await Task.sleep(for: .seconds(1))
            } catch let refused where !brought && !lost && (refused as? RemoteError)?.unreachable != true {
                // An older Mac, which sends only what its own draft is. One that did not answer may have sent it, and is not given it again.
                do { try await sync.write(text, target: target, using: remote.draft(on: mac)) } catch is RemoteError { throw refused }
                guard sync.synced == text else { throw refused }
                brought = true
            }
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
    /// The sidebar is over it until it is there, which it tells.
    let covered: Bool
    /// An iPhone shows the list, with the chat gone from the screen.
    var listed = false
    let arrived: () -> Void
    @State private var retry = 0
    @State private var renderedRevision: String?
    @State private var away = false
    @State private var jumps = 0
    @Environment(\.scenePhase) private var phase

    private var displayedReceipt: String? {
        guard visible, phase == .active else { return nil }
        return model.displayedReceipt(renderedRevision: renderedRevision, sessions: sessions)
    }

    var body: some View {
        // Pass behind the bars, but stay inside the detail column beside the task list.
        GeometryReader { space in transcript(space.safeAreaInsets).ignoresSafeArea(edges: .vertical) }
            .safeAreaInset(edge: .bottom, spacing: 0) { VStack(spacing: 0) { problem; messageBox } }
            .onChange(of: displayedReceipt, initial: true) {
                if displayedReceipt != nil { sessions.markSeen(model.session) }
            }
            .onChange(of: ObjectIdentifier(model)) {
                renderedRevision = nil
                var at = Transaction()
                at.disablesAnimations = true
                withTransaction(at) { away = false }
            }
            // There is no chat to wait for.
            .onChange(of: rows == nil && (model.revision != nil || model.error != nil) ? ObjectIdentifier(model) : nil, initial: true) { if $1 != nil { arrived() } }
            // What could not be drawn may be, once it is another.
            .onChange(of: model.revision) { model.renderError = nil }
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
        if let error = model.error ?? model.renderError ?? (RuneChat.shared == nil ? Self.undrawn : nil) {
            Text(error).font(.footnote).foregroundStyle(.secondary)
            Button("Try Again") { model.renderError = nil; away = false; retry += 1 }
        }
    }

    /// `insets`: what the bars cover of it, as it runs under them.
    @ViewBuilder private func transcript(_ insets: EdgeInsets) -> some View {
        if model.renderError == nil, RuneChat.shared != nil {
            // One view for every chat: switching to another changes what it shows.
            ChatRowsView(thread: thread, snapshot: rows, revision: model.revision ?? "", sending: model.sent, sends: model.sends,
                         insets: insets, covered: covered, arrived: arrived, older: model.older, loadOlder: { [model] in Task { await model.loadOlder() } }, steps: model.steps,
                         renderedRevision: $renderedRevision, away: $away, jumps: jumps) { model.renderError = Self.undrawn }
                .overlay { if empty { nothing.padding(insets) } }
                .overlay(alignment: .bottomTrailing) { LatestMessageButton(shown: away) { jumps += 1 }.padding(.bottom, insets.bottom) }
        } else { Color.clear }
    }
    private static let undrawn = "Couldn’t show this conversation."

    @ViewBuilder private var nothing: some View {
        if model.revision == nil && model.error == nil {
            Waiting().id(ObjectIdentifier(model))
        } else if model.sent.isEmpty {
            ContentUnavailableView("No messages", systemImage: "bubble.left.and.bubble.right")
        }
    }

    /// In a turn that can be stopped: while it asks something, that is for the Mac.
    private var working: Bool {
        let state = sessions.state(for: model.session)
        return state?.busy == true && state?.needsInput != true && model.inTurn
    }

    @ViewBuilder private var messageBox: some View {
        if let ask = model.ask {
            let cli = model.session.chatID == nil ? model.session.cli : sessions.state(for: model.session)?.cli
            AgentAskCard(ask: ask, agent: cli.flatMap(SessionAgent.init(rawValue:))?.label ?? "The agent", busy: model.answering, error: model.answerError ?? ask.refusal) { reply in
                Task { await model.answer(ask, reply) }
            }.id(ask.asking)
        } else if let composer {
            if let error = model.sendError {
                Text(error).font(.footnote).foregroundStyle(.secondary).padding(.horizontal)
            }
            MessageComposer(model: composer, working: working, listed: listed)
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

/// Back to the latest message, over the message box's right corner, as Alma's is.
private struct LatestMessageButton: View {
    let shown: Bool
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if shown {
                Button(action: action) {
                    Image(systemName: "arrow.down").font(.footnote.weight(.semibold))
                        .frame(width: 36, height: 36).glassEffect(.regular.interactive(), in: .circle)
                        // A finger has more of it than is seen.
                        .padding(4).contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Scroll to latest message")
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.6)))
            }
        }
        // 16 from the edge and 8 over the box, as it is seen: the box has 6 of its own above it.
        .padding(.trailing, 12).padding(.bottom, -2)
        .animation(.snappy(duration: 0.2), value: shown)
    }
}
