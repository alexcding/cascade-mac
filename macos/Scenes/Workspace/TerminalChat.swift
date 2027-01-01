import AppKit
import Observation

/// A conversation on the Mac, a terminal session's or a chat's of our own: the shared chat view fills the pane (`ChatTranscript`), its rows made of the
/// session's thread by that view's own code, as on the iPhone (`ChatRowsBridge`), and the message box is the app's alone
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
    /// Steer pressed on a queued message: its ID. Only a chat whose engine queues shows one.
    @ObservationIgnored var onSteer: (String) -> Void = { _ in }
    /// A queued message's ×: taken back into the box.
    @ObservationIgnored var onUnqueue: (String) -> Void = { _ in }
    /// The reader is near the first message there is here: those before it are wanted.
    @ObservationIgnored var onNearTop: () -> Void = {}
    /// What is in a step comes once it is opened; without it the thread has all there is.
    @ObservationIgnored var steps: ChatSteps?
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
    @ObservationIgnored private(set) var imagePreview: ChatImagePreview?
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
            case "atEnd": atEnd = note["atEnd"]?.bool ?? true
            case "nearTop": onNearTop()
            case "steer":
                guard let message = note["message"]?.string else { return }
                onSteer(message)
            case "unqueue":
                guard let message = note["message"]?.string else { return }
                onUnqueue(message)
            case "image":
                guard let source = note["source"]?.string else { return }
                preview(source)
            case "link":
                guard let link = note["url"]?.string else { return }
                if let url = URL(string: link), ["http", "https"].contains(url.scheme?.lowercased()) { return openLink(url) }
                if let file = Self.file(link, in: context.cwd) {
                    if file.line == nil, ["png", "jpg", "jpeg", "webp", "gif", "heic", "tiff", "bmp"].contains((file.path as NSString).pathExtension.lowercased()) {
                        preview(file.path)
                    } else {
                        openFile(file.path, file.line)
                    }
                }
            default: break
            }
        }
    }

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

    /// The thread moved on. `earlier`: there is more before it; `older`: it has what `askedOlder` told of.
    func receive(_ thread: JSONValue, earlier: Bool = false, older: Bool = false) {
        threadRuns = ["running", "starting", "connecting"].contains(thread["thread"]?["session"]?["status"]?.string)
        next { chat in
            let json = await Task.detached(priority: .userInitiated) { thread.jsonText }.value
            chat.read += 1
            chat.snapshot = (json, String(chat.read))
            chat.before = (earlier, older || chat.before?.came == true)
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
            var rows = await ChatRowsBridge.shared.toggle(key, of: chat.id)
            if rows == nil {
                // Its rows gave way to other chats' since: read again first.
                await chat.load()
                rows = await ChatRowsBridge.shared.toggle(key, of: chat.id)
            }
            if let rows, !chat.closed { chat.show(rows) }
            await chat.askForSteps(opened: true)
        }
    }

    /// What was just `opened` stays where it is as it fills. One that is read again as it ended moves no more than anything else new does.
    private func askForSteps(opened: Bool) async {
        await steps?.ask(for: id) { [weak self] made in
            self?.next { chat in
                guard let rows = await made(), !chat.closed else { return }
                if opened { chat.transcript.hold() }
                chat.show(rows)
            }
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
        let rows = await ChatRowsBridge.shared.load(snapshot.json, revision: snapshot.revision, of: id, sending: sending)
        guard !closed else { return }
        guard let rows else { return onFail() }
        show(rows)
        await askForSteps(opened: false)
    }

    private func show(_ rows: ChatRowsBridge.Rows) {
        transcript.show(rows, fresh: !opened, folder: context.cwd)
        rowsShown += 1
        if read > 0 { opened = true }
        // With the rows, in one frame: the page stays where it is as they come.
        guard let before else { return }
        self.before = nil
        earlier = before.earlier
        if before.came { settleOlder(failed: false) } else { sayOlder() }
    }

    // MARK: Older messages

    /// Of what is read and not shown yet: there is more before it, and it has the older messages asked for.
    @ObservationIgnored private var before: (earlier: Bool, came: Bool)?
    /// There is more before what is shown.
    @ObservationIgnored private var earlier = false
    @ObservationIgnored private var olderFailed = false
    @ObservationIgnored private var olderLate = false
    @ObservationIgnored private var olderWaits: Task<Void, Never>?

    /// Those before the first are on their way, which is said once that takes long enough to read it.
    func askedOlder() {
        settleOlder(failed: false)
        olderWaits = Task { [weak self] in
            try? await Task.sleep(for: ChatSteps.late)
            guard let self, !Task.isCancelled else { return }
            olderLate = true
            sayOlder()
        }
    }
    /// They could not be had: the reader may ask again.
    func failedOlder() { settleOlder(failed: true) }
    private func settleOlder(failed: Bool) {
        olderWaits?.cancel(); olderWaits = nil
        olderLate = false
        olderFailed = failed
        sayOlder()
    }
    private func sayOlder() {
        guard !closed else { return }
        transcript.say(olderFailed ? .failed : olderLate ? .loading : earlier ? .more : .none)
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

    private func preview(_ source: String) {
        guard !context.remote || source.hasPrefix("data:image/") else { return }
        let panel = imagePreview ?? ChatImagePreview()
        imagePreview = panel
        panel.show(source, folder: context.cwd)
    }

    func close() {
        guard !closed else { return }
        closed = true
        imagePreview?.close()
        imagePreview = nil
        olderWaits?.cancel()
        composer.close()
        transcript.close()
        let id = id
        Task { await ChatRowsBridge.shared.forget(id) }
    }
}
