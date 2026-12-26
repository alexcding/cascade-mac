import AppKit
import Foundation
import Observation
import OSLog
import SwiftUI
import UniformTypeIdentifiers
import WebKit

/// What the chat page shows and how it resolves file references: `ChatContext` in
/// `macos/web/chat/src/bridge.ts`. A new `threadId` replaces the conversation.
struct ChatPageContext: Encodable, Equatable, Sendable {
    enum Appearance: String, Encodable, Sendable { case light, dark }
    var threadId: String
    var projectId: String
    var cwd: String
    var projectName: String
    var appearance: Appearance = .light
    /// BCP 47, as `Intl` requires.
    var locale = Locale.current.identifier(.bcp47)
    /// Nothing in the conversation can be edited, undone or forked from: a terminal session's
    /// transcript, a subagent's thread. No composer either, unless `terminal` gives it one.
    var readOnly = false
    /// The message box of a terminal session's transcript, whose messages are typed into the terminal.
    var terminal: Terminal? = nil
    var chatFontSizePx: Int? = nil
    var homeDir: String? = FileManager.default.homeDirectoryForCurrentUser.path

    /// The pane's colour in the page's appearance (`Theme.paneBackground`), `#rrggbb`. The page takes
    /// it as its theme's surface and draws no ground of its own, so it reads as the native surface it
    /// stands on, the pane's, rather than Synara's darker one.
    var surface: String? = nil
    /// The app draws the conversation, under the page (`ChatTranscript`).
    var nativeTranscript: Bool? = nil

    /// What a terminal session's message box offers, which does not change while it is up; what does is
    /// `TerminalComposerState`.
    struct Terminal: Encodable, Equatable, Sendable {
        /// Files on this Mac can go with a message.
        var takesFiles = true
        /// Instead of the page's own, for a session with no files or commands to offer.
        var placeholder: String? = nil
    }

    /// There is a message box under the page.
    var hasComposer: Bool { !readOnly || terminal != nil }
    /// A message takes files from the app.
    var takesFiles: Bool { terminal?.takesFiles ?? !readOnly }

    static func surface(in appearance: NSAppearance) -> String {
        // sRGB either way: a component read off a catalog or grey colour throws.
        let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        var color = NSColor(srgbRed: dark ? 0 : 1, green: dark ? 0 : 1, blue: dark ? 0 : 1, alpha: 1)
        appearance.performAsCurrentDrawingAppearance {
            if let resolved = NSColor(Theme.paneBackground).usingColorSpace(.sRGB) { color = resolved }
        }
        let channel = { (value: CGFloat) in Int((min(max(value, 0), 1) * 255).rounded()) }
        return String(format: "#%02x%02x%02x", channel(color.redComponent), channel(color.greenComponent), channel(color.blueComponent))
    }
}

/// Where a chat page's requests go, and where its snapshot and providers come from. A live chat
/// forwards every request to the chat backend (`ChatServiceBackend`); a terminal session's
/// read-only transcript answers them its own way (`TranscriptPageBackend`), through the same model.
protocol ChatPageBackend: Sendable {
    /// One of the page's RPCs (`SYNARA.md`, "RPC methods the app serves").
    func call(_ method: String, params: JSONValue) async throws -> JSONValue
    /// `ServerProviderStatus[]`, pushed on the `providers` channel.
    func providers() async throws -> JSONValue
    /// `{snapshotSequence, thread}`, or null for a thread the backend does not have.
    func snapshot(threadID: String) async throws -> JSONValue
}

/// A live chat: everything to the chat backend, as it is. The service is looked up for each call,
/// so a page outlives a reconnect without being rebuilt.
struct ChatServiceBackend: ChatPageBackend {
    let service: @Sendable @MainActor () -> (any ChatServing)?

    private func resolve() async throws -> any ChatServing {
        guard let service = await service() else { throw ChatRPCError(message: String(localized: "Not connected to the backend.")) }
        return service
    }
    func call(_ method: String, params: JSONValue) async throws -> JSONValue {
        try await resolve().rpc(method, params: params)
    }
    func providers() async throws -> JSONValue { try await resolve().providerStatuses() }
    func snapshot(threadID: String) async throws -> JSONValue {
        try await resolve().rpc("orchestration.getThreadDetailSnapshot", params: ["threadId": .string(threadID)])
    }
}

/// What the page tells the app that is not a request: each handled by whoever shows the page.
enum ChatPageEvent: Equatable {
    case openLink(URL)
    case openFile(path: String, line: Int?)
    case revealFile(String)
    case openTurnDiff(threadID: String, turnID: String, filePath: String?)
    case openSettings(String)
    /// Another chat to show: a fork or a review thread the page made.
    case openThread(String)
}

/// What the model sends the page: a reply to one of its requests, or a push on a channel.
enum ChatPageOutput: Equatable {
    case reply(id: String, JSONValue)
    case push(channel: String, JSONValue)

    /// The script that delivers it, through `window.nativeChat`.
    var script: String {
        switch self {
        case .reply(let id, let value):
            "window.nativeChat.reply(\(JSONValue.string(id).jsonText), \(value.jsonText))"
        case .push(let channel, let value):
            "window.nativeChat.push(\(JSONValue.string(channel).jsonText), \(value.jsonText))"
        }
    }
}

/// The chat page (`Resources/ChatPage`, Synara's client) for one thread, and the native half of its
/// bridge (`macos/web/chat/SYNARA.md`). It owns its web view; a view only attaches it.
///
/// The page asks, the model forwards to its backend and answers with the same id. On `ready` it is
/// handed its context, the providers and the thread's snapshot, in that order; the thread's live
/// events go after the snapshot, and the ones that arrive before it are held and sent once it is
/// in, so the page never sees an event it has no conversation for. Retired is terminal: a retired
/// model sends nothing and answers nothing.
@MainActor @Observable final class ChatPageModel {
    /// The chat pages' own persistent website data store (`ChatPageHost.dataStore`).
    nonisolated static let dataStoreIdentifier = UUID(uuidString: "6A1C3E52-7F0B-4C1D-9E7A-3B2D5C8F4A10")!
    private(set) var context: ChatPageContext
    /// The last error the page reported, or a failure to reach it.
    private(set) var failure: String?
    private(set) var retired = false
    /// What the page asked of the app beyond requests.
    @ObservationIgnored var onEvent: (ChatPageEvent) -> Void = { _ in }
    /// The page's web view; nil when a test takes the output instead.
    @ObservationIgnored private(set) var webView: WKWebView?
    /// The conversation, where the app draws it under the page.
    @ObservationIgnored private(set) var transcript: ChatTranscript?
    @ObservationIgnored private let backend: any ChatPageBackend
    @ObservationIgnored private let copy: (String) -> Void
    @ObservationIgnored private var output: (ChatPageOutput) -> Void = { _ in }
    @ObservationIgnored private var host: ChatPageHost?
    /// Whether the page is this chat's alone, closed with it, rather than kept for the next chat.
    @ObservationIgnored private var ownsPage = false
    @ObservationIgnored private var appearanceObservation: NSKeyValueObservation?
    @ObservationIgnored fileprivate static let log = Logger(subsystem: "com.cascade.app", category: "chat-page")

    private enum Stream: Equatable {
        /// The page is not up: nothing goes to it.
        case down
        /// The page is up and the snapshot is on its way: events wait.
        case loading
        /// The snapshot is in; events go straight through.
        case live
    }
    @ObservationIgnored private var stream = Stream.down
    @ObservationIgnored private var held: [JSONValue] = []
    /// A `ready` (or a reload) starts a new delivery; one started earlier stops where it is.
    @ObservationIgnored private var delivery = UUID()
    @ObservationIgnored private var requests: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var lastTerminalSend: String?
    /// What became of a terminal session's messages (`TerminalComposerState`), told to a page that comes up.
    @ObservationIgnored private var terminalState: JSONValue?
    /// How much of the page's foot the message box covers, in the page's points; 0 until it is drawn.
    @ObservationIgnored private var composerHeight: CGFloat = 0
    /// The message box under the page.
    let composer = ChatPageComposer()

    /// `output` takes what would go to a web view, and no web view is made: for tests.
    /// A chat in `page`, when one is given: the page is kept by whoever gave it, for the chats after
    /// this one (the chat screen's, `ChatFeatureFactory.chatPage`), and this chat leaves it on
    /// retire. With none, the chat has a page of its own, closed when it retires.
    init(context: ChatPageContext, backend: any ChatPageBackend, page: ChatPageHost? = nil,
         copy: @escaping (String) -> Void = { NativeClipboard.copy($0) },
         output: ((ChatPageOutput) -> Void)? = nil) {
        self.context = context
        self.backend = backend
        self.copy = copy
        composer.tell = { [weak self] note in self?.tellComposer(note) }
        composer.add = { [weak self] files in self?.receiveFiles(files) }
        if let output {
            // A test's output takes every value, as a page that ran it would.
            self.output = { [weak self] value in
                output(value)
                self?.delivered(value)
            }
        } else {
            let host = page ?? ChatPageHost()
            ownsPage = page == nil
            self.host = host
            webView = host.webView
            host.followSetting()
            transcript = host.transcript
            if let transcript {
                self.context.nativeTranscript = true
                transcript.tell = { [weak self] note in self?.tellTranscript(note) }
            }
            ChatPageZoom.attach(host.webView)
            // The page's attachment images are read through the same backend as its requests.
            host.attach(self, readingAttachments: { id in
                try await backend.call("attachments.read", params: ["attachmentId": .string(id)])
            })
            self.output = { [weak host] value in host?.send(value) }
            // AppKit changes a view's appearance on the main thread.
            appearanceObservation = host.webView.observe(\.effectiveAppearance, options: [.initial, .new]) { [weak self] view, _ in
                MainActor.assumeIsolated {
                    let dark = view.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
                    self?.setAppearance(dark ? .dark : .light, surface: ChatPageContext.surface(in: view.effectiveAppearance))
                }
            }
            // A page given is up already, or on its way: it only waits for this chat's context, so
            // the chat shows at once rather than after a page boots. One that failed to come up
            // with no chat to tell is told to this one, and loaded again.
            if host.pageReady {
                ready()
            } else {
                if let failure = host.takeBootFailure() { pageFailed(failure) }
                host.load()
            }
        }
    }

    // MARK: Page → native

    /// A message the page posted to `webkit.messageHandlers.chat`.
    func receive(_ body: Any) {
        guard !retired, let message = JSONValue(foundation: body) else { return }
        receive(message: message)
    }

    func receive(message: JSONValue) {
        guard !retired else { return }
        switch message["kind"]?.string {
        case "request":
            guard let id = message["id"]?.string, let method = message["method"]?.string else { return }
            request(id: id, method: method, params: message["params"] ?? [:])
        case "event":
            guard let name = message["name"]?.string else { return }
            event(name, payload: message["payload"] ?? [:])
        default: break
        }
    }

    private func request(id: String, method: String, params: JSONValue) {
        let backend = backend
        var params = params
        // Read inside the chat's own folder, whatever `cwd` the page sent.
        if ChatFileAccess.folderMethods.contains(method), case .object(var object) = params {
            object["threadId"] = .string(context.threadId)
            params = .object(object)
        }
        requests[id]?.cancel()
        // Answered through the page, whichever chat is in it by then: the page waits by the
        // request's id, and a chat that left the page (`ChatPageHost.detach`) is owed its replies
        // still, for what it sent before leaving to settle as sent. Dropped only with the page.
        let deliver: (ChatPageOutput) -> Void = host.map { host in { host.send($0) } } ?? output
        // The async hop to the backend can reorder two consecutive sends
        // before the terminal has accepted either. Only order those requests,
        // so an interrupt can still stop a paste in progress.
        let sending = context.terminal != nil && method == "orchestration.dispatchCommand"
            && params["command"]?["type"] == "thread.turn.start"
        let previous = sending ? lastTerminalSend.flatMap { requests[$0] } : nil
        if sending { lastTerminalSend = id }
        requests[id] = Task { [weak self] in
            let reply: JSONValue
            do {
                try VoiceGuard.check(method, params)
                await previous?.value
                try Task.checkCancellation()
                let result = try await backend.call(method, params: params)
                reply = ["ok": true, "result": result]
            } catch let error as ChatRPCError {
                reply = error.reply
            } catch {
                reply = ChatRPCError(message: error.localizedDescription).reply
            }
            guard !Task.isCancelled else { return }
            self?.requests[id] = nil
            deliver(.reply(id: id, reply))
        }
    }

    private func event(_ name: String, payload: JSONValue) {
        switch name {
        case "ready":
            ready()
        case "openLink":
            guard let text = payload["url"]?.string, let url = URL(string: text),
                  ["http", "https"].contains(url.scheme?.lowercased()) else { return }
            onEvent(.openLink(url))
        case "openFile":
            guard let path = payload["path"]?.string, let file = confined(path) else { return }
            onEvent(.openFile(path: file, line: payload["line"]?.number.map { Int($0) }))
        case "revealFile":
            guard let path = payload["path"]?.string, let file = confined(path) else { return }
            onEvent(.revealFile(file))
        case "openTurnDiff":
            guard let turn = payload["turnId"]?.string else { return }
            onEvent(.openTurnDiff(threadID: payload["threadId"]?.string ?? context.threadId, turnID: turn,
                                  filePath: payload["filePath"]?.string.map(resolve)))
        case "openSettings":
            onEvent(.openSettings(payload["path"]?.string ?? ""))
        case "openThread":
            guard let thread = payload["threadId"]?.string, !thread.isEmpty, thread.count <= 256,
                  thread != context.threadId else { return }
            onEvent(.openThread(thread))
        case "composer":
            guard payload["threadId"]?.string == context.threadId else { return }
            composer.receive(payload["state"] ?? .null)
        case "transcript":
            guard payload["threadId"]?.string == context.threadId, let items = payload["items"]?.string else { return }
            transcript?.show(items, keep: Int(payload["keep"]?.number ?? 0), thread: context.threadId, folder: context.cwd)
        case "transcriptPlace":
            transcript?.setPlace(ChatTranscript.Place(payload))
        case "transcriptEnd":
            transcript?.toEnd()
        case "composerThumbnail":
            guard let id = payload["id"]?.string, let image = payload["dataUrl"]?.string, image.utf8.count <= 4 << 20 else { return }
            composer.receiveThumbnail(id: id, dataURL: image)
        case "composerFocus":
            composer.focusAsked(cursor: payload["cursor"]?.number.map { Int($0) }, page: webView)
        case "composerKey":
            guard let key = payload["key"]?.string else { return }
            (composer.field?.delegate as? ChatPageComposerField.Coordinator)?.perform(key)
        case "composerModelPanel":
            composer.choosingModel = true
        case "copy":
            guard let text = payload["text"]?.string, text.utf8.count <= 16 << 20 else { return }
            copy(text)
        case "error":
            let message = String((payload["message"]?.string ?? "").prefix(4096))
            failure = message
            Self.log.error("chat page error: \(message, privacy: .public)")
        case "log":
            let message = String((payload["message"]?.string ?? "").prefix(4096))
            Self.log.notice("chat page \(payload["level"]?.string ?? "info", privacy: .public): \(message, privacy: .public)")
        default: break
        }
    }

    /// A workspace-relative reference is resolved against the chat's folder.
    private func resolve(_ path: String) -> String {
        if path.hasPrefix("/") || context.cwd.isEmpty { return path }
        return ((context.cwd as NSString).appendingPathComponent(path) as NSString).standardizingPath
    }

    /// A file the page asks to open or reveal, as the real file it names, only when that is inside
    /// the chat's folder (`ChatFileAccess`): the page draws what the agent wrote.
    private func confined(_ path: String) -> String? {
        guard !path.isEmpty else { return nil }
        guard let file = ChatFileAccess.confined(path, to: context.cwd) else {
            Self.log.notice("chat page asked for a file outside its folder, or a missing one; ignored")
            return nil
        }
        return file
    }

    // MARK: Native → page

    /// The page is up, for the first time or again after a reload: it is told everything afresh.
    private func ready() {
        let delivery = UUID()
        self.delivery = delivery
        stream = .loading
        failure = nil
        send(.push(channel: "context", try! JSONValue.from(context)))
        if let terminalState { send(.push(channel: "terminal", terminalState)) }
        if composerHeight > 0 { send(.push(channel: "composerHeight", .number(composerHeight))) }
        let backend = backend, threadID = context.threadId
        Task { [weak self] in
            // Asked for together, pushed in the order they were: the providers, then the thread.
            async let providers: JSONValue? = try? await backend.providers()
            let read = Task { try await backend.snapshot(threadID: threadID) }
            if let providers = await providers {
                guard let self, self.delivery == delivery, !retired else { read.cancel(); return }
                send(.push(channel: "providers", providers))
            }
            let snapshot: JSONValue?
            do { snapshot = try await read.value }
            catch {
                guard let self, self.delivery == delivery, !retired else { return }
                snapshotFailed(error)
                return
            }
            guard let self, self.delivery == delivery, !retired else { return }
            deliver(snapshot: snapshot ?? .null)
        }
    }

    /// The snapshot, then whatever the page has not seen of what was held.
    private func deliver(snapshot: JSONValue) {
        let after = snapshot["snapshotSequence"]?.number ?? 0
        if snapshot["thread"] != nil {
            send(.push(channel: "thread", ["kind": "snapshot", "snapshot": snapshot]))
        }
        stream = .live
        let pending = held
        held = []
        for event in pending where (event["sequence"]?.number ?? .infinity) > after {
            send(.push(channel: "thread", ["kind": "event", "event": event]))
        }
    }

    /// The thread's events from a `chat-thread` event: through at once once the snapshot is in,
    /// held until then.
    func receiveThreadEvents(_ events: [JSONValue]) {
        guard !retired else { return }
        switch stream {
        case .live:
            for event in events { send(.push(channel: "thread", ["kind": "event", "event": event])) }
        case .loading, .down:
            // Before the page is up there is nothing to send to, but the next `ready` reads a
            // snapshot that may predate them: keep them until then.
            held.append(contentsOf: events)
            if held.count > 2000 { held.removeFirst(held.count - 2000) }
        }
    }

    /// A newer snapshot from whoever polls the thread instead of streaming its events (a terminal
    /// session's transcript): through to a page that is up, whose stream it replaces. False when
    /// the page is not up, and its next `ready` reads one itself.
    @discardableResult func receiveSnapshot(_ snapshot: JSONValue) -> Bool {
        guard !retired, stream != .down else { return false }
        deliver(snapshot: snapshot)
        return true
    }

    /// The page reads the thread again: after a reconnect, when events may have been missed.
    func resync() {
        guard !retired, stream != .down else { return }
        let delivery = UUID()
        self.delivery = delivery
        stream = .loading
        let backend = backend, threadID = context.threadId
        Task { [weak self] in
            let snapshot: JSONValue
            do { snapshot = try await backend.snapshot(threadID: threadID) }
            catch {
                guard let self, self.delivery == delivery, !retired else { return }
                snapshotFailed(error)
                return
            }
            guard let self, self.delivery == delivery, !retired else { return }
            deliver(snapshot: snapshot)
        }
    }

    /// No snapshot came. Events are not held for one that may never come: the stream goes live and
    /// what was held goes through, and the page, finding a gap or no conversation, reads the thread
    /// itself.
    private func snapshotFailed(_ error: any Error) {
        Self.log.error("chat snapshot failed: \(error.localizedDescription, privacy: .public)")
        deliver(snapshot: .null)
    }

    /// The providers changed (one was installed or signed in): the page is told again.
    func refreshProviders() {
        guard !retired, stream != .down else { return }
        let backend = backend
        Task { [weak self] in
            guard let providers = try? await backend.providers(), let self, !retired, stream != .down else { return }
            send(.push(channel: "providers", providers))
        }
    }

    /// Without a surface, the pane's colour in the plain light or dark appearance.
    func setAppearance(_ appearance: ChatPageContext.Appearance, surface: String? = nil) {
        let surface = surface ?? NSAppearance(named: appearance == .dark ? .darkAqua : .aqua).map(ChatPageContext.surface(in:))
        guard !retired else { return }
        transcript?.setLook(dark: appearance == .dark, surface: surface)
        guard context.appearance != appearance || context.surface != surface else { return }
        context.appearance = appearance; context.surface = surface
        if stream != .down { send(.push(channel: "context", try! JSONValue.from(context))) }
    }

    /// The chat's folder or project name changed under it.
    func update(projectName: String? = nil, cwd: String? = nil) {
        guard !retired else { return }
        var next = context
        if let projectName { next.projectName = projectName }
        if let cwd, !cwd.isEmpty { next.cwd = cwd }
        guard next != context else { return }
        context = next
        if stream != .down { send(.push(channel: "context", try! JSONValue.from(context))) }
    }

    /// What became of a terminal session's messages: to the page now, or once it is up.
    func setTerminalState(_ state: JSONValue) {
        guard !retired, terminalState != state else { return }
        terminalState = state
        if stream != .down { send(.push(channel: "terminal", state)) }
    }

    /// The message box covers this much of the page's foot: the page keeps its last message clear of it.
    func setComposerHeight(_ height: CGFloat) {
        let height = height.rounded(.up)
        guard !retired, height > 0, composerHeight != height else { return }
        composerHeight = height
        if stream != .down { send(.push(channel: "composerHeight", .number(height))) }
    }

    /// What the person did in the message box.
    private func tellComposer(_ note: [String: JSONValue]) {
        guard !retired, stream != .down else { return }
        send(.push(channel: "composer", .object(note.merging(["threadId": .string(context.threadId)]) { $1 })))
    }

    /// What the reader did in the app's drawing of the conversation.
    private func tellTranscript(_ note: JSONValue) {
        guard !retired, stream != .down else { return }
        send(.push(channel: "transcript", note))
    }

    /// The page's find bar, with the keyboard in it.
    func find() {
        guard let webView else { return }
        webView.window?.makeFirstResponder(webView)
        composer.find()
    }

    /// Files and folders for the message (`ChatPageFiles`), picked, dropped or pasted: the page mentions
    /// the paths (`@/abs/path`), never uploading them, and attaches the images.
    func receiveFiles(_ files: ChatPageFiles) {
        guard takesFiles, !files.isEmpty else { return }
        send(.push(channel: "files", files.json))
    }

    /// Whether the page takes files now: the app then handles a drop or paste of Finder files on it
    /// instead of WebKit.
    /// Not while the page is down (loading, or reloading after its process ended): the files
    /// could not reach it, so WebKit keeps the gesture as it would with no app in between.
    var takesFiles: Bool { !retired && stream != .down && context.takesFiles }

    /// The page's content process ended; it reloads and says `ready` again.
    fileprivate func pageWentAway() {
        guard !retired else { return }
        stream = .down
        delivery = UUID()
        composer.reset()
    }

    fileprivate func pageFailed(_ message: String) {
        guard !retired else { return }
        failure = message
    }

    /// The page went to another chat before this one retired (`ChatPageHost.attach`): this chat
    /// is off it from here, as a retired one is.
    fileprivate func pageTaken() { leavePage() }

    /// The page took a push: a failure shown before is over. Not for `files`, `composer` and
    /// `composerHeight`, which the person's own doing sends, and say nothing of whether the page recovered.
    fileprivate func delivered(_ value: ChatPageOutput) {
        guard !retired, case .push(let channel, _) = value, channel != "files", channel != "composer", channel != "composerHeight", channel != "transcript", failure != nil else { return }
        failure = nil
    }

    private func send(_ value: ChatPageOutput) {
        guard !retired else { return }
        output(value)
    }

    func retire() {
        guard !retired else { return }
        retired = true
        leavePage()
    }

    /// The chat is off the page from here: nothing more is sent to it or taken from it, and what
    /// was on its way to it is dropped. The replies it is owed still reach the page (`request`),
    /// unless the page is its own and closes with it.
    private func leavePage() {
        delivery = UUID()
        stream = .down
        held = []
        if ownsPage || host == nil { for task in requests.values { task.cancel() } }
        requests = [:]
        onEvent = { _ in }
        output = { _ in }
        composer.reset()
        appearanceObservation?.invalidate(); appearanceObservation = nil
        if ownsPage { host?.close() } else { host?.detach(self) }
        host = nil
        webView = nil
        transcript = nil
    }
}

/// One size for every chat page, kept across launches, as the terminal font is: a session's
/// conversation, a Chat tab and a chat of its own alike. ⌘+ / ⌘− step it, ⌘0 goes back to actual
/// size, and every open chat follows at once, its message box with it.
@MainActor enum ChatPageZoom {
    private static let key = "workspace.chatZoom"
    private static let open = NSHashTable<WKWebView>.weakObjects()
    @MainActor @Observable fileprivate final class Size {
        var value = CGFloat(UserDefaults.standard.object(forKey: ChatPageZoom.key) as? Double ?? 1)
    }
    private static let size = Size()
    /// Read by the views that follow it.
    static var current: CGFloat { size.value }

    static func attach(_ webView: WKWebView) {
        if current != 1 { webView.pageZoom = current }
        open.add(webView)
    }

    /// A chat with no page follows `current`.
    static func step(_ delta: Double?) {
        let zoom = delta.map { min(3, max(0.5, current + $0)) } ?? 1
        UserDefaults.standard.set(Double(zoom), forKey: key)
        size.value = zoom
        for view in open.allObjects {
            view.pageZoom = zoom
            (view.superview as? ChatPageSurfaceHost)?.transcript?.setZoom(zoom)
        }
    }

    /// The open chat page that has the key window's keyboard, in it or in its message box.
    static var focused: WKWebView? {
        guard let responder = NSApp.keyWindow?.firstResponder as? NSView else { return nil }
        if let field = responder as? ComposerTextView {
            // The box stands beside its page, in the same chat. New Task's and a new chat's has no page.
            guard field.composer is ChatPageComposerField.Coordinator else { return nil }
            var view = responder.superview
            while let around = view {
                if let page = open.allObjects.first(where: { $0.isDescendant(of: around) }) { return page }
                view = around.superview
            }
            return nil
        }
        return open.allObjects.first { page in
            responder.isDescendant(of: page) || (page.superview as? ChatPageSurfaceHost)?.transcript?.view.map(responder.isDescendant(of:)) == true
        }
    }
}

/// What the app adds to a message, pushed on the page's `files` channel: the paths it mentions,
/// and the images it attaches as it does a pasted one (prepared, then uploaded with the message).
struct ChatPageFiles: Sendable, Equatable {
    struct Image: Sendable, Equatable {
        var name: String
        var mimeType: String
        var data: Data
    }
    var paths: [String] = []
    var images: [Image] = []

    var isEmpty: Bool { paths.isEmpty && images.isEmpty }

    /// `{paths: string[], images: [{name, mimeType, dataBase64}]}`.
    var json: JSONValue {
        [
            "paths": .array(paths.map(JSONValue.string)),
            "images": .array(images.map {
                ["name": .string($0.name), "mimeType": .string($0.mimeType), "dataBase64": .string($0.data.base64EncodedString())]
            }),
        ]
    }
}

/// How Finder files split, the same for the open panel, a drop and a paste: a regular file whose
/// type is an image the agents take (`ChatImageTypes.sent`) is an image; any other file (RAW, SVG,
/// HEIC included), every folder, and an image too large to import go to the agent by path. Each
/// file is looked at once, on disk, links resolved, so a folder or a link to one named `x.png` is
/// never taken for an image.
enum ChatPagePick {
    /// Synara's `PROVIDER_SEND_TURN_MAX_IMAGE_IMPORT_BYTES`: the largest image it will prepare.
    static let maxImageBytes = 32 * 1024 * 1024
    /// Synara's `PROVIDER_SEND_TURN_MAX_ATTACHMENTS`, the images one message carries.
    static let maxImages = 20
    /// The image bytes one drop or paste pushes to the page, which go over as base64 in a script:
    /// images past it go by their path rather than stalling the app and the page.
    static let maxPushedBytes = 64 * 1024 * 1024

    /// The MIME type `url` is attached as, or nil when it goes by its path.
    static func imageType(of url: URL) -> String? {
        let resolved = url.resolvingSymlinksInPath()
        guard let values = try? resolved.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentTypeKey]),
              values.isRegularFile == true, let size = values.fileSize, size <= maxImageBytes,
              let type = (values.contentType ?? UTType(filenameExtension: resolved.pathExtension))?.preferredMIMEType?.lowercased(),
              ChatImageTypes.sent.contains(type) else { return nil }
        return type
    }

    /// What a drop or paste of `urls` adds. Reads the images, so it is run off the main actor. Past
    /// one more image than a message carries none is read: the page refuses what is over the limit,
    /// and says so, from the first one over it. An image that cannot be read goes by its path.
    static func read(_ urls: [URL]) -> ChatPageFiles {
        var files = ChatPageFiles()
        var pushed = 0
        for url in urls {
            guard let type = imageType(of: url) else { files.paths.append(url.path); continue }
            guard files.images.count <= maxImages else { continue }
            guard let data = try? Data(contentsOf: url.resolvingSymlinksInPath(), options: .mappedIfSafe),
                  data.count <= maxImageBytes, pushed + data.count <= maxPushedBytes else { files.paths.append(url.path); continue }
            pushed += data.count
            files.images.append(.init(name: url.lastPathComponent, mimeType: type, data: data))
        }
        return files
    }

    /// The Finder files a pasteboard carries.
    static func fileURLs(on pasteboard: NSPasteboard) -> [URL] {
        pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }
}

/// The chat page's web view. A drop or paste of Finder files is the app's, whole: WebKit would give
/// the page those files with no path, so it never sees the gesture, and the app hands the files to
/// its host to read and push on `files`. The page then shows no drop of its own (no drop target
/// lights up), and the files are taken wherever on the page they land. A drop or paste with no
/// Finder files in it (an image dragged from a web page, a screenshot on the clipboard) goes to
/// WebKit as it is, and the page handles it as Synara does.
private final class ChatPageWebView: WKWebView {
    var takesFiles: () -> Bool = { false }
    var onFiles: ([URL]) -> Void = { _ in }

    /// Whether the drag under way is the app's: it carries Finder files and the page takes them.
    private var ownsDrag = false

    private func finderFiles(_ pasteboard: NSPasteboard) -> [URL]? {
        guard takesFiles() else { return nil }
        let urls = ChatPagePick.fileURLs(on: pasteboard)
        return urls.isEmpty ? nil : urls
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        ownsDrag = finderFiles(sender.draggingPasteboard) != nil
        return ownsDrag ? .copy : super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        ownsDrag ? .copy : super.draggingUpdated(sender)
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        guard ownsDrag else { super.draggingExited(sender); return }
        ownsDrag = false
    }

    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        ownsDrag || super.prepareForDragOperation(sender)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard ownsDrag else { return super.performDragOperation(sender) }
        guard let urls = finderFiles(sender.draggingPasteboard) else { return false }
        onFiles(urls)
        return true
    }

    override func concludeDragOperation(_ sender: (any NSDraggingInfo)?) {
        guard ownsDrag else { super.concludeDragOperation(sender); return }
        ownsDrag = false
    }

    /// WKWebView implements `paste:` without declaring it, so WebKit's is called through its
    /// implementation rather than `super`, once WebKit is known to have one:
    /// `class_getMethodImplementation` hands back a forwarding stub for a selector it lacks.
    @objc func paste(_ sender: Any?) {
        if let urls = finderFiles(.general) { onFiles(urls); return }
        let selector = #selector(paste(_:))
        guard WKWebView.instancesRespond(to: selector),
              let implementation = class_getMethodImplementation(WKWebView.self, selector) else { return }
        typealias Paste = @convention(c) (AnyObject, Selector, Any?) -> Void
        unsafeBitCast(implementation, to: Paste.self)(self, selector, sender)
    }

    /// The context menu's Paste is WebKit's own command, which never reaches `paste:`: while the
    /// pasteboard holds Finder files it is pointed at the app's handling instead. Found by WebKit's
    /// identifier for it; a WebKit that names it otherwise leaves it WebKit's.
    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        guard finderFiles(.general) != nil else { return }
        for item in menu.items where item.identifier?.rawValue == "WKMenuItemIdentifierPaste" {
            item.target = self
            item.action = #selector(pasteFinderFiles(_:))
            item.isEnabled = true
        }
    }

    @objc private func pasteFinderFiles(_ sender: Any?) {
        if let urls = finderFiles(.general) { onFiles(urls) }
    }
}

/// The WebKit side of a chat page: the web view, its scheme, its navigation policy and its message
/// handler. Held by its `ChatPageModel`, or by the screen that keeps it across the
/// chats it shows (`ChatFeatureFactory.chatPage`); never by a view. Synara's client takes a few
/// hundred milliseconds to boot, so a page kept shows its next chat far sooner than a page made
/// for it would.
@MainActor final class ChatPageHost: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    let webView: WKWebView
    fileprivate let assets: ChatPageAssets
    /// The conversation under the page, with the setting on.
    private(set) var transcript = ChatTranscript.make()
    /// The model whose chat is in the page, if one is.
    private(set) weak var owner: ChatPageModel?
    /// Where the page's load stands: not loaded (or failed), loading, loaded and booting Synara's
    /// client, or up (it said `ready`, and has not gone away since). A model that attaches to a
    /// page that is up hands it its context at once, as the page will not say `ready` again; to
    /// one loading or booting, it waits for that; to one not loaded, it loads it.
    private enum Load { case none, loading, booting, up }
    private var state = Load.none
    /// The page's own load, told apart from any other navigation the delegate hears of.
    private var navigation: WKNavigation?
    /// What went wrong while no chat was in the page (loaded ahead of its first): kept for the
    /// first chat to show, as the page is loaded again for it.
    private var bootFailure: String?
    private var closed = false

    var pageReady: Bool { state == .up }

    /// One persistent store for every chat page, a chat's and a terminal transcript's alike: the
    /// page keeps each thread's composer draft and queued follow-ups in its localStorage, and they
    /// must outlive the page, which goes when its screen does. Not `.default()`, which the browser
    /// pane's sites share and Settings clears: the chat page's origin has nothing to do with
    /// them. Pages open at once share its localStorage; the page merges its writes
    /// (`macos/web/chat/src/storage.ts`).
    static let dataStore = WKWebsiteDataStore(forIdentifier: ChatPageModel.dataStoreIdentifier)

    override init() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = Self.dataStore
        let assets = ChatPageAssets()
        self.assets = assets
        config.setURLSchemeHandler(assets, forURLScheme: ChatPageAssets.scheme)
        let webView = ChatPageWebView(frame: .zero, configuration: config)
        self.webView = webView
        super.init()
        // Through a weak proxy: the controller holds its handlers strongly.
        config.userContentController.add(ChatPageMessageProxy(host: self), name: "chat")
        webView.navigationDelegate = self
        webView.takesFiles = { [weak self] in self?.owner?.takesFiles ?? false }
        // To the chat the files were dropped on, if it is still in the page once they are read.
        webView.onFiles = { [weak self] urls in
            guard let self, let model = owner else { return }
            Task { [weak self] in
                let files = await Task.detached(priority: .userInitiated) { ChatPagePick.read(urls) }.value
                guard let self, owner === model else { return }
                model.receiveFiles(files)
            }
        }
        // Neither the page nor the view draws a ground: the native surface behind shows (styles.css).
        webView.setValue(false, forKey: "drawsBackground")
        webView.setAccessibilityIdentifier("chat-page")
    }

    /// A page kept across chats goes by the setting as it is when each opens.
    fileprivate func followSetting() {
        guard !closed, (transcript != nil) != ChatTranscript.enabled else { return }
        transcript?.close()
        transcript = ChatTranscript.make()
    }

    /// Loads the page, unless it is loaded or on its way.
    func load() {
        guard state == .none, !closed else { return }
        state = .loading
        assets.forgetVisuals()
        navigation = webView.load(URLRequest(url: ChatPageAssets.pageURL))
    }

    /// What went wrong with no chat in the page, once, for the chat that attaches next.
    fileprivate func takeBootFailure() -> String? {
        defer { bootFailure = nil }
        return bootFailure
    }

    /// The page's load or boot failed: told to the chat in the page, or kept for the next.
    private func failed(_ message: String) {
        state = .none
        navigation = nil
        if let owner { owner.pageFailed(message); return }
        ChatPageModel.log.error("chat page failed with no chat in it: \(message, privacy: .public)")
        bootFailure = message
    }

    /// Shows `model`'s chat, whose attachments `reader` reads. One chat is in the page at a
    /// time: the one before has left it (`detach`) or closed it with itself; one still in it is
    /// taken off and cut off from the page (`ChatPageModel.pageTaken`).
    fileprivate func attach(_ model: ChatPageModel, readingAttachments reader: @escaping ChatPageAssets.AttachmentReader) {
        if let previous = owner { detach(previous); previous.pageTaken() }
        owner = model
        assets.readAttachment = reader
    }

    /// `model`'s chat leaves the page, which stays for the next chat: its drafts are written now,
    /// as on a close, and the chat is taken off the page, so the next one never sees it. The view
    /// stays where it is, for the screen that shows the page next to take. A page that is not up
    /// has no chat in it to take off.
    fileprivate func detach(_ model: ChatPageModel) {
        guard owner === model else { return }
        owner = nil
        assets.readAttachment = nil
        guard pageReady else { return }
        webView.evaluateJavaScript("window.nativeChat?.flush?.()")
        send(.push(channel: "context", .null))
        transcript?.setPlace(nil)
    }

    /// Answered to the model that sent it: by the time the page has run it, the page may be
    /// another chat's.
    fileprivate func send(_ value: ChatPageOutput) {
        guard !closed else { return }
        let sender = owner
        webView.evaluateJavaScript(value.script) { _, error in
            guard let error else { sender?.delivered(value); return }
            let message = (error as NSError).userInfo["WKJavaScriptExceptionMessage"] as? String ?? error.localizedDescription
            sender?.pageFailed(message)
        }
    }

    func close() {
        closed = true
        // Synara writes drafts on a debounce; have it write them now, before the page goes. The
        // completion holds the web view until the page has.
        let webView = webView
        webView.evaluateJavaScript("window.nativeChat?.flush?.()") { _, _ in _ = webView }
        webView.stopLoading(); webView.navigationDelegate = nil
        (webView as? ChatPageWebView)?.takesFiles = { false }
        (webView as? ChatPageWebView)?.onFiles = { _ in }
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "chat")
        webView.removeFromSuperview()
        transcript?.close()
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        decisionHandler(Self.allows(action.request.url, inMainFrame: action.targetFrame?.isMainFrame == true, assets: assets) ? .allow : .cancel)
    }

    /// The page's own load, and in a frame only an inline visual's document: Synara's
    /// `subframeNavigationGuard` (a frame stays on the document the app wrote into it, so a visual
    /// cannot carry data out in a URL it navigates its frame to). A frame's own about:srcdoc and
    /// about:blank are allowed, as there; no frame navigates anywhere else.
    static func allows(_ url: URL?, inMainFrame: Bool, assets: ChatPageAssets) -> Bool {
        guard let url else { return false }
        if inMainFrame { return url == ChatPageAssets.pageURL }
        return url.absoluteString == "about:srcdoc" || url.absoluteString == "about:blank" || assets.isVisualDocument(url)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        transcript?.setPlace(nil)
        state = .none
        navigation = nil
        owner?.pageWentAway()
        load()
    }

    // The page's own load, and no other navigation: loaded, Synara's client boots and says
    // `ready`; failed, the next `load` tries again, and the chat hears of it, unless the load was
    // stopped on purpose (the page's close).
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard navigation == self.navigation, state == .loading else { return }
        state = .booting
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        loadFailed(navigation, error)
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        loadFailed(navigation, error)
    }
    private func loadFailed(_ navigation: WKNavigation?, _ error: any Error) {
        guard navigation == self.navigation else { return }
        let error = error as NSError
        if error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled {
            state = .none; self.navigation = nil
        } else {
            failed(error.localizedDescription)
        }
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.webView === webView, message.frameInfo.isMainFrame,
              message.frameInfo.request.url == ChatPageAssets.pageURL,
              let value = JSONValue(foundation: message.body) else { return }
        // The page's state is noted here, not by the chat: a page loaded ahead of its first chat
        // says `ready` to no one, and an error while it boots means `ready` is not coming.
        if value["kind"]?.string == "event" {
            switch value["name"]?.string {
            case "ready":
                state = .up
                bootFailure = nil
            case "error" where state == .booting:
                failed(String((value["payload"]?["message"]?.string ?? "").prefix(4096)))
            case "visualDocument":
                // The page's, whichever chat is in it: kept for the visual's frame to load.
                if let id = value["payload"]?["id"]?.string, let html = value["payload"]?["html"]?.string {
                    assets.registerVisual(id: id, html: html)
                }
                return
            default: break
            }
        }
        owner?.receive(message: value)
    }
}

@MainActor private final class ChatPageMessageProxy: NSObject, WKScriptMessageHandler {
    weak var host: ChatPageHost?
    init(host: ChatPageHost) { self.host = host }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        host?.userContentController(userContentController, didReceive: message)
    }
}
