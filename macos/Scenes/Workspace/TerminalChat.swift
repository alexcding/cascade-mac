import AppKit
import SwiftUI

/// A conversation on the Mac, a terminal session's or a chat's of our own: the shared chat view fills the pane (`ChatTranscript`), its rows made of the
/// session's thread by that view's own code, as on the iPhone (`ChatRows`), and the message box is the app's alone
/// (`TerminalComposer`). The session's chat owns it and says what the session does (`TranscriptChatModel`); a view only attaches it.
@MainActor @Observable final class TerminalChat {
    let transcript: ChatTranscript
    let composer: TerminalComposer
    var box: ChatPageComposer { composer.box }
    /// The conversation's last message is in sight, or being followed.
    private(set) var atEnd = true
    /// The conversation is drawn, on screen: what stood in its place may go (`ChatStage`).
    private(set) var inSight = false
    /// The thread as last read says the agent works, for a CLI whose hooks say nothing of it.
    @ObservationIgnored private(set) var threadRuns = false
    /// A turn's changed files are asked for, by the turn's id.
    @ObservationIgnored var onReview: (String) -> Void = { _ in }
    /// A subagent's own chat; where none can be shown its row opens in place.
    @ObservationIgnored var onThread: ((String) -> Void)?
    /// The reader is near the first message there is here: those before it are wanted.
    @ObservationIgnored var onNearTop: () -> Void = {}
    /// The conversation could not be read.
    @ObservationIgnored var onFail: () -> Void = {}
    /// Its name among the rows kept: this chat's alone, though the session has another after it.
    @ObservationIgnored private let id = UUID().uuidString
    @ObservationIgnored private let context: ChatPageContext
    /// The conversation as last read, and how often it was.
    @ObservationIgnored private(set) var snapshot: (json: String, revision: String)
    @ObservationIgnored private(set) var read = 0
    @ObservationIgnored private var sending: [SentMessage] = []
    /// The conversation is there: until then what is shown is what was sent into an empty one.
    @ObservationIgnored private var opened = false
    /// The last thing asked of the rows; the next waits for it, so none is drawn over a newer.
    @ObservationIgnored private var last: Task<Void, Never>?
    @ObservationIgnored private var closed = false
    /// How often the view was given rows; for tests.
    @ObservationIgnored private(set) var rowsShown = 0

    init(transcript: ChatTranscript, composer: TerminalComposer, context: ChatPageContext,
         openLink: @escaping (URL) -> Void, openFile: @escaping (String, Int?) -> Void) {
        self.transcript = transcript
        self.composer = composer
        self.context = context
        snapshot = (JSONValue.object(["id": .string(context.threadId), "messages": []]).jsonText, "none")
        // Told while the views are being updated: it is said after.
        transcript.onSight = { [weak self] seen in DispatchQueue.main.async { self?.sight(seen) } }
        transcript.tell = { [weak self] note in
            guard let self, !closed else { return }
            switch note["kind"]?.string {
            case "toggle":
                guard let key = note["key"]?.string else { return }
                if key.hasPrefix("review:") { onReview(String(key.dropFirst(7))) } else if let onThread, key.hasPrefix("subagent:") { onThread(key) } else { toggle(key) }
            case "speak":
                guard let reply = note["id"]?.string, let text = note["text"]?.string else { return }
                Self.reading[id] = Reading(chat: self)
                Self.reader.toggle(reply, of: id, markdown: text)
            case "atEnd": atEnd = note["atEnd"]?.bool ?? true
            case "nearTop": onNearTop()
            case "link":
                guard let link = note["url"]?.string else { return }
                if let url = URL(string: link), ["http", "https"].contains(url.scheme?.lowercased()) { return openLink(url) }
                if let file = Self.file(link, in: context.cwd) { openFile(file.path, file.line) }
            default: break
            }
        }
    }

    /// Reads a reply aloud, one in the whole app: `AppViewModel` gives it the backend.
    static let reader: ReplyReader = {
        let reader = ReplyReader(call: { _ in throw BackendError.configuration(String(localized: "Cascade's backend is not running.")) }) {
            try CodexCall.peer(muted: true, changed: $0)
        }
        reader.changed = { was, now in
            if let was, was.chat != now?.chat { reading[was.chat]?.chat?.transcript.setSpeaking(nil, waits: false) }
            if let now { reading[now.chat]?.chat?.transcript.setSpeaking(now.id, waits: now.waits) }
        }
        reader.failed = { reply, why in reading[reply.chat]?.chat?.composer.failed(why) }
        return reader
    }()
    private struct Reading { weak var chat: TerminalChat? }
    private static var reading: [String: Reading] = [:]

    @ObservationIgnored private var sighted: Task<Void, Never>?
    private func sight(_ seen: Bool) {
        guard seen else {
            sighted?.cancel(); sighted = nil
            if inSight { inSight = false }
            return
        }
        guard !inSight, sighted == nil else { return }
        sighted = Task { [weak self] in
            // The first frame of a view just put in its window can be lost, and it is drawn once more: two of the screen's frames.
            try? await Task.sleep(for: .milliseconds(34))
            guard let self, !Task.isCancelled, !closed else { return }
            sighted = nil
            inSight = true
        }
    }

    /// The thread moved on.
    func receive(_ thread: JSONValue) {
        threadRuns = ["running", "starting", "connecting"].contains(thread["thread"]?["session"]?["status"]?.string)
        next { chat in
            let json = await Task.detached(priority: .userInitiated) { thread.jsonText }.value
            chat.read += 1
            chat.snapshot = (json, String(chat.read))
            await chat.load()
        }
    }

    /// The messages sent that the thread does not have yet. A new one is gone to.
    func setSending(_ messages: [SentMessage]) {
        guard messages != sending else { return }
        let new = messages.contains { message in !sending.contains { $0.id == message.id } }
        sending = messages
        next { chat in
            await chat.load()
            if new { chat.transcript.toEnd() }
        }
    }

    private func toggle(_ key: String) {
        transcript.hold()
        next { chat in
            var rows = await ChatRows.shared.toggle(key, of: chat.id)
            if rows == nil {
                // Its rows gave way to other chats' since: read again first.
                await chat.load()
                rows = await ChatRows.shared.toggle(key, of: chat.id)
            }
            if let rows, !chat.closed { chat.show(rows) }
        }
    }

    func toEnd() { transcript.toEnd() }

    private func next(_ work: @escaping @MainActor (TerminalChat) async -> Void) {
        guard !closed else { return }
        let before = last
        last = Task { [weak self] in
            await before?.value
            if let self, !closed { await work(self) }
        }
    }

    private func load() async {
        let rows = await ChatRows.shared.load(snapshot.json, revision: snapshot.revision, of: id, sending: sending)
        guard !closed else { return }
        guard let rows else { return onFail() }
        show(rows)
    }

    private func show(_ rows: ChatRows.Rows) {
        transcript.show(rows, fresh: !opened, folder: context.cwd)
        rowsShown += 1
        if read > 0 { opened = true }
    }

    /// A file the conversation links to, and its line, when it is in the chat's folder: what the agent wrote says nothing of
    /// what may be opened. A name that ends as a place in the file does (`a.swift:12`, `a.swift#L12`) is tried whole first.
    static func file(_ link: String, in folder: String) -> (path: String, line: Int?)? {
        var link = link
        if link.lowercased().hasPrefix("file://") { link = String(link.dropFirst(7)) }
        for path in [link.removingPercentEncoding ?? link, link] {
            if let file = ChatFileAccess.confined(path, to: folder) { return (file, nil) }
            if let at = path.firstMatch(of: /(?::(\d+)(?:[:-]\d+)*|#L(\d+)(?:[C-].*)?)$/),
               let file = ChatFileAccess.confined(String(path[..<at.range.lowerBound]), to: folder) {
                return (file, (at.1 ?? at.2).flatMap { Int($0) })
            }
        }
        return nil
    }

    /// Its reply is not read aloud any more.
    func stopReading() { if Self.reader.reply?.chat == id { Self.reader.stop() } }

    func close() {
        guard !closed else { return }
        closed = true
        stopReading()
        Self.reading[id] = nil
        composer.close()
        transcript.close()
        let id = id
        Task { await ChatRows.shared.forget(id) }
    }
}

/// It on screen: the conversation, the message box over its foot, and in the box's place what the agent asks.
struct TerminalChatView: View {
    let chat: TerminalChat
    let session: any ChatAsking
    /// A terminal session's own controls; a chat's are its box's.
    var terminal: ChatPageComposerView.Terminal? = nil
    /// The list its CLI has up in the terminal.
    var menu: AgentMenuPanel? = nil
    /// Nothing can be written to it: a subagent's thread, another Mac's chat. What its agent asks is asked all the same.
    var readOnly = false
    /// Nil until it is measured.
    @State private var boxHeight: CGFloat?
    @State private var panelHeight: CGFloat = 0
    /// The width of the conversation's own scroll bar, at its right (`bar.rs` `TRACK`).
    private static let scrollBar: CGFloat = 15

    var body: some View {
        let asks = session.permission != nil || menu != nil
        // One gone back to stands as it was left until its box is measured in this view, or it would drop behind it and come up again.
        let foot = asks && panelHeight > 0 ? panelHeight : readOnly ? 0 : boxHeight ?? chat.transcript.foot
        ZStack(alignment: .bottom) {
            ChatSurface(transcript: chat.transcript, zoom: ChatPageZoom.current)
            if foot > 0 { fade.frame(height: ComposerMetrics.foot).padding(.trailing, Self.scrollBar).allowsHitTesting(false) }
            VStack(spacing: 8) {
                ToEndButton(shown: !chat.atEnd) { chat.toEnd() }
                if let error = session.error { failure(error).composerColumn(foot: 0) }
                ZStack(alignment: .bottom) {
                    if !readOnly {
                        ChatPageComposerView(composer: chat.box, terminal: terminal)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { boxHeight = $0 }
                            // Kept under what is asked, with what is written in it.
                            .opacity(asks ? 0 : 1).disabled(asks).accessibilityHidden(asks)
                    }
                    Group {
                        if let prompt = session.permission { AgentPromptPanel(prompt: prompt, session: session).id(prompt.id) } else if let menu { menu }
                    }
                    .composerColumn()
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { panelHeight = $0 }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: session.permission?.id, initial: true) { _, asked in handKeyboard(asked: asked != nil) }
        .onChange(of: foot, initial: true) { _, foot in chat.transcript.setFoot(foot) }
    }

    /// The box, though not seen, would go on taking what is typed while something is asked in its place. It has the keyboard back
    /// after, unless the person took it elsewhere.
    private func handKeyboard(asked: Bool) {
        if asked {
            if let field = chat.box.field, let window = field.window, window.firstResponder === field { window.makeFirstResponder(nil) }
        } else {
            // Once the panel is off the screen.
            DispatchQueue.main.async {
                if let window = chat.box.field?.window, window.firstResponder === window { chat.box.takeKeyboard() }
            }
        }
    }

    /// The conversation is gone at the foot of the margin under the box. Behind the box it is faint in the box's own shape
    /// (`ComposerGlass`). It ends where the scroll bar starts, which goes to the foot of the page.
    private var fade: some View {
        LinearGradient(colors: [Theme.paneBackground.opacity(0), Theme.paneBackground], startPoint: .top, endPoint: .bottom)
    }

    private func failure(_ message: String) -> some View {
        HStack(spacing: 8) {
            Label(message, systemImage: "exclamationmark.triangle").textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button { session.dismissError() } label: { Image(systemName: "xmark").frame(width: 20, height: 20).contentShape(Rectangle()) }
                .buttonStyle(.plain).help(String(localized: "Dismiss")).accessibilityLabel(String(localized: "Dismiss"))
        }
        .font(.system(size: 12)).foregroundStyle(Theme.warn)
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(Theme.warnBackground, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityIdentifier("chat-error")
    }
}

private struct ToEndButton: View {
    let shown: Bool
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if shown {
                Button(action: action) {
                    Image(systemName: "arrow.down").font(.system(size: 13, weight: .semibold)).frame(width: 32, height: 32).contentShape(Circle())
                }
                .buttonStyle(.plain).glassEffect(.regular.interactive(), in: .circle)
                .help(String(localized: "Scroll to latest message")).accessibilityLabel(String(localized: "Scroll to latest message"))
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.8)))
            }
        }
        .animation(.snappy(duration: 0.2), value: shown)
    }
}
