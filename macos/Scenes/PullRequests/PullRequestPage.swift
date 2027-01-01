import AppKit
import UniformTypeIdentifiers

/// An open pull request, its Summary as GitHub's "Conversation" and its Changes as its "Files changed", as the shared view
/// draws them (`crates/cascade-chat-view/src/review`). `PullRequestsViewModel` has it: what it reads and writes goes through
/// `gh` in the backend, and it needs no web page and no sign-in of one.
@MainActor final class PullRequestPage: SharedView {
    struct Pull: Equatable, Sendable {
        let projectID: String
        let repository: String
        let number: Int
    }

    /// The open pull request's tabs, named as the view names them.
    enum Tab: String, CaseIterable {
        /// The conversation: the description, comments, checks, the merge and what happened.
        case summary
        /// The files, all of them or some commits'.
        case changes
    }

    let pull: Pull
    /// The pull request's address.
    let url: URL
    /// Asks the backend, in Synara's spelling.
    var ask: (_ method: String, _ params: JSONValue) async throws -> JSONValue = { _, _ in throw CancellationError() }
    /// A person's picture or one in a comment, from GitHub's own hosts alone.
    var fetch: (URL) async -> Data? = PullRequestPage.fetch
    /// Asks the person for pictures and videos to put in a comment, over the window it is in.
    var pick: (NSWindow?) async -> [URL] = PullRequestPage.pick
    var open: (URL) -> Void = { _ in }
    var keep: (_ preferences: String) -> Void = { _ in }
    /// A link in it led to its other tab, or to another pull request of its stack.
    var turned: (Tab) -> Void = { _ in }
    var other: (_ number: Int) -> Void = { _ in }
    /// A file of local changes to open, relative to the worktree (`CodeReviewModel`).
    var openFile: (String) -> Void = { _ in }
    /// A block of local changes to discard: its file, hunk and block in the patch (`CodeReviewModel`).
    var discard: ([Int]) -> Void = { _ in }
    /// Something was done that the title and the buttons over the tabs tell of.
    var changed: () -> Void = {}
    /// Something is written in it and not sent.
    private(set) var writing = false
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var tab: Tab?
    private var leads: String?

    init(_ pull: Pull, url: URL, preferences: String) {
        self.pull = pull
        self.url = url
        super.init(review: true) { library, dark, _ in
            var preferences = preferences
            return preferences.withUTF8 { library.reviewOpen(dark, $0.baseAddress, $0.count) }
        }
    }

    /// The tab on screen. It is read each time the person comes to it (`visit`), and while they stay, once what it shows is old.
    func show(_ tab: Tab, visit: Bool = false) {
        self.tab = tab
        if view != nil { library?.reviewTab(id, tab == .summary, visit) }
    }
    /// Reads it again; what is being written in it stays.
    func load() {
        if view != nil { library?.reviewLoad(id) }
    }
    /// Goes to the file, the line or the comment an address of GitHub's ends in.
    func go(to fragment: String) {
        guard view != nil else { leads = fragment; return }
        give(fragment, library?.reviewGo)
    }

    override func opened() {
        if let tab { show(tab) }
        if let leads { self.leads = nil; go(to: leads) }
        shown()
    }
    override func paint() {
        guard view != nil else { return }
        library?.reviewLook(id, dark, nil, 0)
    }

    override var isEditable: Bool { view != nil }
    /// The Edit menu's commands, as the keys they stand for: the view answers no menu of the app's.
    override func edit(_ command: EditCommand) -> Bool {
        guard view != nil else { return false }
        (view as? RuneCanvas)?.edit(command)
        return true
    }

    private func give(_ words: String, _ function: (@convention(c) (UInt32, ChatViewLibrary.Bytes?, Int) -> Void)?) {
        var words = words
        words.withUTF8 { function?(id, $0.baseAddress, $0.count) }
    }

    override func told(_ what: UInt8, _ said: String) {
        guard what == 6, let said = try? JSONDecoder().decode(JSONValue.self, from: Data(said.utf8)) else { return }
        heard(said)
    }

    /// What the view says or asks for (`review/mod.rs`).
    func heard(_ said: JSONValue) {
        switch said["type"]?.string {
        case "call":
            guard let call = said["id"]?.number, let method = said["method"]?.string else { return }
            answer(UInt64(call), method, said["params"] ?? [:])
        case "picture":
            guard let key = said["key"]?.string else { return }
            picture(key, at: said["url"]?.string, head: said["head"], path: said["path"])
        case "prefs":
            if let preferences = said["prefs"], let data = try? JSONEncoder().encode(preferences) { keep(String(decoding: data, as: UTF8.self)) }
        case "open":
            if let url = said["url"]?.string.flatMap(URL.init(string:)), ["http", "https"].contains(url.scheme?.lowercased()) { open(url) }
        case "tab":
            if let tab = said["tab"]?.string.flatMap(Tab.init(rawValue:)) { self.tab = tab; turned(tab) }
        case "pull":
            if let number = said["number"]?.number { other(Int(number)) }
        case "writing": writing = said["on"] == .bool(true)
        case "openFile": if let path = said["path"]?.string { openFile(path) }
        case "discard":
            if let selection = said["selection"]?.array?.compactMap(\.number).map({ Int($0) }), selection.count == 3 { discard(selection) }
        default: break
        }
    }

    private func answer(_ call: UInt64, _ method: String, _ params: JSONValue) {
        if method == "files.pick" {
            return run { [weak self, pick] in
                let picked = await pick(self?.view?.window)
                let said: JSONValue = ["paths": .array(picked.map { .string($0.path) })]
                guard let self, !Task.isCancelled, let said = try? JSONEncoder().encode(said) else { return }
                reply(call, true, said)
            }
        }
        let params = place(params)
        run { [weak self, ask] in
            var good = true, said: Data
            do {
                try VoiceGuard.check(method, params)
                let answer = try await ask(method, params)
                // A diff may be megabytes: spelled out beside the main thread.
                said = try await Task.detached { try JSONEncoder().encode(answer) }.value
            } catch {
                good = false
                said = Data(((error as? ChatRPCError)?.message ?? error.localizedDescription).utf8)
            }
            guard let self, !Task.isCancelled else { return }
            reply(call, good, said)
            if good, method == "pullRequests.write", Self.telling.contains(params["op"]?.string ?? "") { changed() }
        }
    }
    /// What changes the title, the state or the buttons over the tabs.
    static let telling: Set = ["close", "reopen", "ready", "draft", "merge", "autoMerge", "queue", "updateBranch", "deleteBranch", "submit", "dismiss", "apply"]
    /// Answers a call of the view's.
    func reply(_ call: UInt64, _ good: Bool, _ said: Data) {
        guard id != 0 else { return }
        said.withUnsafeBytes { library?.reviewReply(id, call, good, $0.baseAddress?.assumingMemoryBound(to: UInt8.self), $0.count) }
    }

    /// A picture by its address, which GitHub may have signed (`address`), or a file's as it is at a commit; none answers with nothing.
    private func picture(_ key: String, at address: String?, head: JSONValue?, path: JSONValue?) {
        run { [weak self, ask, fetch] in
            var data: Data?
            if let head, let path, let place = self?.place(["head": head, "path": path]) {
                data = (try? await ask("pullRequests.blob", place))?["base64"]?.string.flatMap { Data(base64Encoded: $0) }
            } else if let url = URL(string: address ?? key), Self.isGitHubs(url) {
                data = await fetch(url)
            }
            guard let self, !Task.isCancelled, id != 0 else { return }
            var key = key
            key.withUTF8 { key in
                (data ?? Data()).withUnsafeBytes {
                    library?.reviewPicture(id, key.baseAddress, key.count, $0.baseAddress?.assumingMemoryBound(to: UInt8.self), $0.count)
                }
            }
        }
    }

    /// `params` for this pull request, whatever they name.
    func place(_ params: JSONValue) -> JSONValue {
        guard case .object(var all) = params else { return params }
        all["projectId"] = .string(pull.projectID)
        all["repository"] = .string(pull.repository)
        all["number"] = .number(Double(pull.number))
        return .object(all)
    }

    static func isGitHubs(_ url: URL) -> Bool { url.scheme == "https" && url.host?.hasSuffix(".githubusercontent.com") == true }
    /// Asked with no cookies, and nothing past a picture's size is taken.
    private static let pictures: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 20
        return URLSession(configuration: configuration)
    }()
    private static func fetch(_ url: URL) async -> Data? {
        guard let (data, response) = try? await pictures.data(from: url), (response as? HTTPURLResponse)?.statusCode == 200, data.count < 20_000_000 else { return nil }
        return data
    }

    /// What GitHub takes in a comment.
    private static let kinds: [UTType] = [.png, .jpeg, .gif, .webP, .svg, .mpeg4Movie, .quickTimeMovie] + ["webm"].compactMap { UTType(filenameExtension: $0) }
    private static func pick(_ window: NSWindow?) async -> [URL] {
        guard let window, window.isVisible, window.attachedSheet == nil else { return [] }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = kinds
        return await panel.beginSheetModal(for: window) == .OK ? panel.urls : []
    }

    private func run(_ work: @escaping @MainActor () async -> Void) {
        let id = UUID()
        tasks[id] = Task { [weak self] in
            await work()
            self?.tasks[id] = nil
        }
    }

    override func close() {
        super.close()
        for task in tasks.values { task.cancel() }
        tasks = [:]
        writing = false
        ask = { _, _ in throw CancellationError() }
        open = { _ in }; keep = { _ in }; changed = {}; turned = { _ in }; other = { _ in }; openFile = { _ in }; discard = { _ in }
    }
}
