import AppKit

/// The other half of a chat's message box (`TerminalChat`): what the box shows, and what is done in it. A message goes to the
/// chat, which for a terminal session types it into the terminal; `/` offers the CLI's own commands and `@` the worktree's files.
@MainActor final class TerminalComposer {
    /// What the session's chat does for it.
    struct Session {
        var send: (_ text: String, _ files: [ChatAttachment]) async throws -> Void
        var stop: () async throws -> Void
        /// An image as a file the terminal can be given; nil when it could not be written.
        var save: (ChatPageFiles.Image) async -> ChatAttachment?
        /// What was sent before, the oldest first.
        var history: () -> [String]
        var failed: (String) -> Void
        /// What was being written when the box was last here, and where it is kept for the next time.
        var draft = ""
        var keep: (String) -> Void = { _ in }
        /// What else is done in the box: the model, the permission, resuming.
        var other: ([String: JSONValue]) -> Void = { _ in }
        /// Shift-Tab: the agent's next mode, as Claude's CLI goes from asking to not asking to planning. Nil moves the focus back.
        var nextMode: (() async throws -> Void)? = nil
    }

    let box: ChatPageComposer
    private let session: Session
    private let place: ComposerCompletion.Place
    private let completion = ComposerCompletion()
    private var files: [ChatAttachment] = [], thumbnails: [String: NSImage] = [:]
    /// Images still being written to files.
    private var saving = 0
    private var running = false
    /// An empty box offers to take up the turn that was stopped.
    private var resumes = false
    /// The caret, none while text is selected.
    private var caret: Int?
    /// Which of the messages sent before is in the box, as Up and Down go through them, and what it said.
    private var recalled: (at: Int, text: String)?
    private var closed = false
    /// What was still in the box as it closed.
    private var left = ""

    init(box: ChatPageComposer, place: ComposerCompletion.Place, source: ComposerCompletion.Source, placeholder: String, takesFiles: Bool, session: Session) {
        self.box = box
        self.session = session
        self.place = place
        completion.typed = true
        completion.source = source
        box.tell = { [weak self] note in self?.hear(note) }
        box.add = { [weak self] files in self?.add(files) }
        box.begin(placeholder: placeholder, takesFiles: takesFiles, filesLabel: String(localized: "Add files or folders"))
        followMenu()
        if session.draft.isEmpty { refresh() } else { replace(session.draft); hideMenu() }
    }

    /// The menu's rows come when they are read.
    private func followMenu() {
        withObservationTracking { showMenu() } onChange: { [weak self] in
            Task { @MainActor in if let self, !self.closed { self.followMenu() } }
        }
    }

    private func showMenu() { box.show(menu: completion.menu); box.show(hint: completion.hint) }
    /// Text put back in the box offers no menu: taken down at once, as `replace` put it up at once.
    private func hideMenu() { completion.hide(); showMenu() }

    private var hasContent: Bool { !files.isEmpty || !box.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// A terminal takes a message mid-turn: Send stands in Stop's place while there is one.
    private func refresh() {
        session.keep(box.text)
        // With the text it was worked out from, not a turn after it (`followMenu` is told only once the change is made).
        showMenu()
        box.show(action: running && !hasContent
            ? .init(kind: .stop, enabled: true, busy: false, label: String(localized: "Stop"))
            : resumes && !hasContent ? .init(kind: .resume, enabled: true, busy: false, label: String(localized: "Resume"))
            : .init(kind: .send, enabled: hasContent && saving == 0, busy: false, label: String(localized: "Send")))
        box.show(attachments: files.map { .init(kind: thumbnails[$0.id.uuidString] == nil ? "file" : "image", id: $0.id.uuidString, label: $0.name) },
                 thumbnails: thumbnails, preparing: saving > 0 ? String(localized: "Preparing image…") : nil)
    }

    /// The agent works, or is at its prompt.
    func setRunning(_ running: Bool) {
        guard running != self.running else { return }
        self.running = running
        refresh()
    }

    func set(running: Bool, resumes: Bool) {
        guard running != self.running || resumes != self.resumes else { return }
        self.running = running
        self.resumes = resumes
        refresh()
    }

    // MARK: What is done in the box

    private func hear(_ note: [String: JSONValue]) {
        guard !closed else { return }
        switch note["type"]?.string {
        case "edit":
            caret = note["collapsed"]?.bool == false ? nil : note["cursor"]?.number.map { Int($0) }
            if recalled.map({ $0.text != box.text }) == true { recalled = nil }
            completion.update(box.text, caret: caret, in: place)
            refresh()
        case "key": press(note["key"]?.string ?? "")
        case "send": send()
        case "stop": stop()
        case "closeMenu": completion.dismiss()
        case "pick": pick(note["id"]?.string)
        case "highlight": if let row = row(note["id"]?.string) { completion.highlight(row) }
        case "remove":
            guard let id = note["id"]?.string else { return }
            files.removeAll { $0.id.uuidString == id }
            thumbnails[id] = nil
            refresh()
        default: session.other(note)
        }
    }

    private func press(_ key: String) {
        let menu = completion.menu != nil
        switch key {
        case "Enter", "Tab":
            if menu, key == "Tab" || completion.returnPicks { pick(completion.active?.id) } else if key == "Tab" { box.passOn(key) } else { send() }
        case "ArrowUp", "ArrowDown":
            let step = key == "ArrowUp" ? -1 : 1
            if menu { completion.move(by: step) } else if !recall(step) { box.passOn(key) }
        case "Escape":
            // Stops the agent, as in the CLIs, only from an empty box: with something written, Escape is the text's.
            if menu { completion.dismiss() } else if running && !hasContent { stop() } else { box.passOn(key) }
        case "BackTab":
            guard let nextMode = session.nextMode else { return box.passOn(key) }
            Task { do { try await nextMode() } catch { if !closed { session.failed(error.localizedDescription) } } }
        default: box.passOn(key)
        }
    }

    private func row(_ id: String?) -> ComposerCompletion.Menu.Row? { completion.menu?.groups.flatMap(\.rows).first { $0.id == id } }

    private func pick(_ id: String?) {
        guard let row = row(id), let done = completion.completing(box.text, caret: caret, with: row) else { return }
        replace(done.text, caret: done.caret)
    }

    private func replace(_ text: String, caret: Int? = nil) {
        let caret = caret ?? (text as NSString).length
        box.replace(text, caret: caret)
        self.caret = caret
        completion.update(text, caret: caret, in: place)
        refresh()
    }

    /// Up and Down through what was sent before, from an empty box; false where they are the text's own.
    private func recall(_ step: Int) -> Bool {
        let sent = session.history()
        guard recalled != nil || (box.text.isEmpty && step < 0), !sent.isEmpty else { return false }
        let at = (recalled?.at ?? sent.count) + step
        guard at >= 0 else { return true }
        let text = at < sent.count ? sent[at] : ""
        recalled = at < sent.count ? (at, text) : nil
        box.replace(text, caret: (text as NSString).length)
        caret = nil
        completion.hide()
        refresh()
        return true
    }

    /// Mid-turn it goes into the turn at work, as Return does in both CLIs; a command waits for the turn to end.
    private func send() {
        guard hasContent, saving == 0 else { return }
        let text = box.text, files = files, thumbnails = thumbnails
        let send = session.send
        clear()
        Task {
            do { try await send(text, files) } catch {
                // Gone from the screen meanwhile: it is the chat's draft again.
                guard !closed else { return session.keep([text, left].filter { !$0.isEmpty }.joined(separator: "\n")) }
                give(back: text, files: files, thumbnails: thumbnails)
                session.failed(error.localizedDescription)
            }
        }
    }

    private func clear() {
        files = []; thumbnails = [:]; recalled = nil
        replace("")
        hideMenu()
    }

    /// Something asked of the conversation could not be done.
    func failed(_ why: String) { if !closed { session.failed(why) } }

    private func stop() {
        Task { do { try await session.stop() } catch { if !closed { session.failed(error.localizedDescription) } } }
    }

    /// Text put in the box as if typed, its menu offered: `/mention`'s `@`.
    func write(_ text: String) {
        guard !closed else { return }
        replace(text)
    }

    /// What is written, taken out of the box to go on elsewhere (a fork's own box); its files stay.
    func takeText() -> String {
        guard !closed else { return "" }
        let text = box.text
        if !text.isEmpty { replace("") }
        return text
    }

    /// A message that was not sent, before whatever was written since.
    func give(back text: String, files: [ChatAttachment], thumbnails: [String: NSImage] = [:]) {
        self.files = files + self.files
        self.thumbnails.merge(thumbnails) { $1 }
        for file in files where self.thumbnails[file.id.uuidString] == nil {
            self.thumbnails[file.id.uuidString] = NSImage(contentsOfFile: ChatAttachmentReader.unescape(file.path))
        }
        replace([text, box.text].filter { !$0.isEmpty }.joined(separator: "\n"))
        hideMenu()
    }

    // MARK: Files

    /// A path is named where the caret is; an image goes with the message.
    private func add(_ added: ChatPageFiles) {
        guard !closed, box.takesFiles else { return }
        if !added.paths.isEmpty {
            let text = box.text as NSString, at = min(caret ?? text.length, text.length)
            let before = at > 0 && !CharacterSet.whitespacesAndNewlines.contains(Unicode.Scalar(text.character(at: at - 1)) ?? " ") ? " " : ""
            let words = before + added.paths.map { ChatFirstMessage.mention($0) + " " }.joined()
            replace(text.replacingCharacters(in: NSRange(location: at, length: 0), with: words), caret: at + (words as NSString).length)
        }
        let images = added.images.prefix(max(0, ChatPagePick.maxImages - thumbnails.count - saving))
        guard !images.isEmpty else { return }
        saving += images.count
        refresh()
        Task {
            for image in images {
                let file = await session.save(image)
                guard !closed else { return }
                saving -= 1
                if let file {
                    files.append(file)
                    thumbnails[file.id.uuidString] = NSImage(data: image.data) ?? NSImage()
                } else {
                    session.failed(String(localized: "The image could not be saved."))
                }
                refresh()
            }
        }
    }

    /// Images are attached: the draft kept is the text alone.
    var hasFiles: Bool { !files.isEmpty }

    /// What is in the box, taken out of it.
    func take() -> (text: String, files: [ChatAttachment]) {
        defer { clear() }
        return (box.text, files)
    }

    func close() {
        closed = true
        left = box.text
        completion.hide()
        box.tell = { _ in }; box.add = { _ in }
        box.reset()
    }
}
