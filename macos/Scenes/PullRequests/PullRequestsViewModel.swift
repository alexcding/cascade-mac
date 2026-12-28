import Foundation
import Observation

/// What the Pull Requests page reaches the backend for: `githubInbox.list` and the `pullRequests.*` methods
/// (`pull_requests.rs`), named and shaped as Synara's are.
protocol PullRequestsBackend: Sendable {
    func rpc(_ method: String, params: JSONValue) async throws -> JSONValue
}

struct APIPullRequestsBackend: PullRequestsBackend {
    let api: APIClient

    func rpc(_ method: String, params: JSONValue) async throws -> JSONValue {
        // GitHub may take five minutes over a merge, which the backend waits out.
        try await api.postRPC(Routes.PULL_REQUESTS_RPC, ["method": .string(method), "params": params],
                              timeout: method == "pullRequests.action" || params["op"]?.string == "merge" ? 360 : 120) ?? .null
    }
}

/// How a listed pull request involves the person: the tabs over the list, and what an Overview total opens.
enum PullRequestsFilter: String, CaseIterable, Identifiable, Sendable {
    case everything, authored
    /// Asked to review it or assigned it.
    case assigned

    var id: String { rawValue }
    var title: String {
        switch self {
        case .everything: String(localized: "All")
        case .authored: String(localized: "Created", comment: "A tab: the pull requests the person opened")
        case .assigned: String(localized: "Assigned", comment: "A tab: the pull requests assigned to the person, or asking for their review")
        }
    }
}

/// What the page asks to have an agent do about a pull request.
struct PullRequestAgentRequest: Equatable, Sendable {
    let projectID: String
    let url: String
    let title: String
    /// What to tell the agent ("Fix findings", "Resolve conflicts"); nil for "Send to agent", which
    /// only opens the pull request's session.
    var prompt: String?
}

/// How the list is narrowed and ordered, beside its tab and its search; kept from one launch to the next.
struct PullRequestsListOptions: Codable, Equatable, Sendable {
    enum State: String, Codable, CaseIterable, Sendable {
        case open, closed, merged
        var title: String {
            switch self {
            case .open: String(localized: "Open", comment: "A pull request's state")
            case .closed: String(localized: "Closed", comment: "A pull request's state")
            case .merged: String(localized: "Merged", comment: "A pull request's state")
            }
        }
    }
    enum Sort: String, Codable, CaseIterable, Sendable {
        case created, updated
        var title: String { self == .created ? String(localized: "Newest") : String(localized: "Recently updated") }
    }
    var state = State.open
    var sort = Sort.created
    /// The projects listed; none is every one.
    var projects: Set<String> = []
    /// The labels one of which is on each listed, in small letters; none is any.
    var labels: Set<String> = []

    var narrows: Bool { state != .open || !projects.isEmpty || !labels.isEmpty }
}

/// The Pull Requests page (`PullRequestsController`): the list of the projects' pull requests that involve the person, and beside it
/// the one open. It keeps what the page shows and does, and no view: one is made as the page is shown, and freed as it is left.
/// The list is read from the backend's snapshots, one pull request's detail from `gh` through the backend, and only while someone
/// looks. Retired is terminal: a retired model asks nothing and answers nothing.
@MainActor @Observable final class PullRequestsViewModel {
    enum Action: Equatable {
        case openLink(URL)
        case copy(String)
        case agent(PullRequestAgentRequest)
    }
    typealias Tab = PullRequestPage.Tab

    /// What is done to the open pull request, one at a time.
    enum Change: String { case merge, ready, draft, close, reopen, approve }
    /// What is asked before it is done.
    enum Confirmation: Equatable { case merge(PullRequestMergeMethod), close }
    /// What came of something done.
    struct Notice: Equatable, Identifiable {
        let id = UUID()
        let title: String
        var detail: String?
        var failed = false
    }
    /// Why the list has nothing to show.
    enum Trouble: Equatable { case noCLI, signedOut, rateLimited, other(String) }

    /// A pull request opened, as it was left: its tab, what it is known to be, and GitHub's page of it.
    @MainActor @Observable final class Opened {
        let page: PullRequestPage
        /// What the list, or the stack it was opened from, knew of it.
        fileprivate(set) var listed: ListedPullRequest?
        fileprivate(set) var named: String?
        fileprivate(set) var tab = Tab.summary
        fileprivate(set) var detail: PullRequestDetail?
        /// Why its detail could not be read the last time.
        fileprivate(set) var failure: String?
        fileprivate(set) var method: PullRequestMergeMethod?
        @ObservationIgnored fileprivate var readAt = Date.distantPast
        @ObservationIgnored fileprivate var reading: Task<Void, Never>?
        /// Asked for while it was being read: what comes may be from before.
        @ObservationIgnored fileprivate var again = false
        fileprivate init(_ page: PullRequestPage) { self.page = page }

        var pull: PullRequestPage.Pull { page.pull }
        var title: String { detail?.title ?? listed?.title ?? named ?? "#\(pull.number)" }
        var standing: PullRequestStanding? { detail?.standing ?? listed?.standing }
        /// The way chosen to merge, or the first the repository allows.
        var mergeMethod: PullRequestMergeMethod {
            let allowed = detail?.mergeMethods ?? []
            return method.flatMap { allowed.contains($0) ? $0 : nil } ?? allowed.first ?? .merge
        }
        fileprivate func close() { reading?.cancel(); reading = nil; page.close() }
    }

    @ObservationIgnored var onAction: (Action) -> Void = { _ in }
    private(set) var retired = false

    // The list
    private(set) var filter: PullRequestsFilter {
        didSet { if filter != oldValue { preferences?.set(filter.rawValue, forKey: Self.filterKey) } }
    }
    private(set) var options: PullRequestsListOptions {
        didSet { if options != oldValue, let data = try? JSONEncoder().encode(options) { preferences?.set(data, forKey: Self.optionsKey) } }
    }
    /// What is typed in the search. A pull request's address or its number, when one listed is it, opens it instead.
    var search = "" {
        didSet {
            guard search != oldValue, !retired, let item = named(by: search) else { return }
            search = ""
            select(item)
        }
    }
    /// Each window read so far, the open ones and the closed.
    private var listings: [Window: PullRequestListing] = [:]
    private var troubles: [Window: Trouble] = [:]
    /// Asked to read everything again, which is under way.
    private(set) var refreshing = false
    /// How wide the list was dragged; nil until it is.
    var listWidth: CGFloat?

    // The pull request open
    private(set) var opened: Opened?
    /// Those kept, the latest last: one with something unsent keeps its place among the last `keptPages`.
    @ObservationIgnored private var kept: [Opened] = []
    static let keptPages = 2
    private(set) var changing: Change?
    var confirming: Confirmation?
    @ObservationIgnored private var asked: Merge?
    private(set) var notice: Notice?

    static let filterKey = "pullRequestsFilter"
    static let optionsKey = "pullRequestsList"
    static let changesKey = "pullRequestChanges"
    /// How old an open pull request's detail may be before a look reads it again.
    static let detailLasts: TimeInterval = 60
    @ObservationIgnored private let preferences: UserDefaults?
    @ObservationIgnored private var backend: (any PullRequestsBackend)?
    private(set) var projects: [Project] = []

    private enum Window: String { case open, closed }
    private enum Read: Int, Comparable {
        /// After the backend reported a sync: it starts none.
        case echo
        /// Someone looks: the backend may sync behind it.
        case look
        /// Refresh: it syncs first.
        case refresh
        static func < (left: Read, right: Read) -> Bool { left.rawValue < right.rawValue }
    }
    @ObservationIgnored private var reading: [Window: (read: Read, task: Task<Void, Never>)] = [:]
    @ObservationIgnored private var waiting: [Window: Read] = [:]
    @ObservationIgnored private var tasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var noticeEnds: Task<Void, Never>?

    /// The page is on screen, as its controller says.
    var shown = false {
        didSet {
            guard shown != oldValue, !retired else { return }
            if !shown { confirming = nil }
            guard shown else { return }
            if looking { read(.look) }
            if let opened { visit(opened, back: true) }
        }
    }
    /// Someone is looking at the main window (`AttentionMonitor`).
    var looking = false {
        didSet { if !oldValue { attend() } }
    }

    init(preferences: UserDefaults? = nil) {
        self.preferences = preferences
        filter = preferences?.string(forKey: Self.filterKey).flatMap(PullRequestsFilter.init(rawValue:)) ?? .everything
        options = preferences?.data(forKey: Self.optionsKey).flatMap { try? JSONDecoder().decode(PullRequestsListOptions.self, from: $0) } ?? .init()
    }

    // MARK: From the app

    /// The backend came, or went with nil: what is asked meanwhile fails, and is asked again.
    func connect(_ backend: (any PullRequestsBackend)?) {
        guard !retired else { return }
        self.backend = backend
        guard backend != nil else { return }
        // One asked of the backend before is no answer of this one's.
        for each in reading.values { each.task.cancel() }
        reading = [:]; waiting = [:]; refreshing = false
        guard shown, looking else { return }
        read(.look)
        if let opened { readDetail(opened) }
    }

    func updateProjects(_ projects: [Project]) {
        let projects = projects.filter(\.hasGitHub)
        guard !retired, projects != self.projects else { return }
        self.projects = projects
        if shown, looking { read(.echo) }
    }

    /// Someone is looking: the list is read again, and the backend may sync behind the read, and so is an open
    /// pull request once it is old. Off screen nothing is read: the page reads when it comes back.
    func attend() {
        guard shown, looking, !retired else { return }
        if let opened {
            opened.page.show(opened.tab)
            if Date().timeIntervalSince(opened.readAt) > Self.detailLasts { readDetail(opened) }
        }
        read(.look)
    }

    /// The backend synced: the list is read again, by a read that starts no sync.
    func synced() { if shown, looking, !retired { read(.echo) } }

    /// The list under `filter` alone, in one project or in every one.
    func show(_ filter: PullRequestsFilter, project: String?) {
        guard !retired else { return }
        search = ""
        self.filter = filter
        change { $0.state = .open; $0.labels = []; $0.projects = project.map { [$0] } ?? [] }
    }

    /// A tab clicked: the list under it, by the other filters as they are.
    func select(_ filter: PullRequestsFilter) { if !retired { self.filter = filter } }

    func retire() {
        guard !retired else { return }
        retired = true
        for each in reading.values { each.task.cancel() }
        for task in tasks.values { task.cancel() }
        reading = [:]; waiting = [:]; tasks = [:]
        noticeEnds?.cancel()
        onAction = { _ in }
        backend = nil
        confirming = nil; notice = nil; changing = nil; refreshing = false
        for each in kept { each.close() }
        kept = []; opened = nil
    }

    // MARK: The list

    func change(_ options: (inout PullRequestsListOptions) -> Void) {
        guard !retired else { return }
        let before = window
        options(&self.options)
        if window != before, shown { read(.look) }
    }
    /// Back to every open one; the tab stays.
    func clearFilters() {
        search = ""
        change { $0.state = .open; $0.projects = []; $0.labels = [] }
    }
    var isFiltered: Bool { options.narrows || !words.isEmpty }

    private var window: Window { options.state == .open ? .open : .closed }
    private var words: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }
    /// The projects chosen that are still there.
    var chosenProjects: Set<String> { options.projects.intersection(projects.map(\.id)) }

    /// The list has been read, whatever is in it.
    var loaded: Bool { listings[window] != nil }
    /// Nothing could be read; with a list from before, `outdated`.
    var trouble: Trouble? { loaded ? nil : troubles[window] }
    /// The last read failed, and what is shown is from before.
    var outdated: Bool { loaded && troubles[window] != nil }
    private func isListed(_ project: String) -> Bool { chosenProjects.isEmpty || chosenProjects.contains(project) }
    /// How many of the projects listed GitHub did not answer for.
    var unavailable: Int { listings[window]?.errors.filter { isListed($0.projectId) }.count ?? 0 }
    /// How many repositories have more on GitHub than is kept.
    var truncated: Int { listings[window]?.repositoryBatches.filter { $0.truncatedPullRequests && $0.projectIds.contains(where: isListed) }.count ?? 0 }

    /// Those the filters and the search leave, under every tab.
    private var left: [ListedPullRequest] {
        guard let listing = listings[window] else { return [] }
        let projects = chosenProjects, words = words, options = options, preferred = opened?.pull.projectID
        return listing.items.compactMap { item in
            guard options.state != .merged || item.state == .merged,
                  options.labels.isEmpty || item.labels.contains(where: { options.labels.contains($0.name.lowercased()) }),
                  item.matches(words) else { return nil }
            return item.scoped(to: projects, preferring: preferred)
        }
    }
    /// What the list shows, the pinned first, each part in the order chosen.
    var listed: [ListedPullRequest] {
        func date(_ item: ListedPullRequest) -> String { (options.sort == .updated ? item.updatedAt : item.createdAt) ?? "" }
        return left.filter { $0.involves(filter) }.sorted {
            if $0.isPinned != $1.isPinned { return $0.isPinned }
            return date($0) != date($1) ? date($0) > date($1) : $0.number > $1.number
        }
    }
    /// How many are listed under each tab; empty until the list has been read.
    var counts: [PullRequestsFilter: Int] {
        guard loaded else { return [:] }
        let left = left
        return Dictionary(uniqueKeysWithValues: PullRequestsFilter.allCases.map { filter in (filter, left.count { $0.involves(filter) }) })
    }
    /// The labels there are to choose, with how many have each, and those chosen that none has now.
    var labels: [(label: PullRequestLabel, count: Int)] {
        var found: [String: (label: PullRequestLabel, count: Int)] = [:]
        for item in listings[window]?.items ?? [] where options.state != .merged || item.state == .merged {
            guard item.scoped(to: chosenProjects, preferring: nil) != nil else { continue }
            for (key, label) in Dictionary(item.labels.map { ($0.name.lowercased(), $0) }, uniquingKeysWith: { first, _ in first }) {
                found[key, default: (label, 0)].count += 1
            }
        }
        for chosen in options.labels where found[chosen] == nil { found[chosen] = (.init(name: chosen), 0) }
        return found.values.sorted { $0.label.name.localizedStandardCompare($1.label.name) == .orderedAscending }
    }

    private func read(_ why: Read) { read(window, why) }
    private func read(_ window: Window, _ why: Read) {
        guard !retired else { return }
        if let under = reading[window] {
            // A look is answered by the look under way; what a sync or Refresh brings may be newer than what is on its way.
            if why != .look || under.read < why { waiting[window] = max(waiting[window] ?? why, why) }
            return
        }
        guard let backend else {
            troubles[window] = .other(String(localized: "Connect to load pull requests."))
            if why == .refresh { refreshing = false }
            return
        }
        let params: JSONValue = ["state": .string(window.rawValue), "look": .bool(why >= .look), "forceRefresh": .bool(why == .refresh)]
        reading[window] = (why, Task { [weak self] in
            var listing: PullRequestListing?, trouble: Trouble?
            do {
                let answer = try await backend.rpc("githubInbox.list", params: params)
                listing = try await Task.detached { try answer.decode(PullRequestListing.self) }.value
            } catch {
                trouble = Self.trouble(error)
            }
            guard let self, !Task.isCancelled, !retired else { return }
            reading[window] = nil
            if let listing, listings[window] != listing { listings[window] = listing }
            if troubles[window] != trouble { troubles[window] = trouble }
            if why == .refresh { refreshing = false }
            if let next = waiting.removeValue(forKey: window) { read(window, next) }
        })
    }
    private static func trouble(_ error: any Error) -> Trouble {
        switch (error as? ChatRPCError)?.code {
        case "gh-not-installed": .noCLI
        case "gh-not-authenticated": .signedOut
        case "rate-limited": .rateLimited
        default: .other(error.localizedDescription)
        }
    }

    /// Refresh, in the list's menu: the list and the pull request open are read from GitHub.
    func refresh() {
        guard !retired, !refreshing, backend != nil, changing == nil else { return }
        refreshing = true
        read(.refresh)
        guard let opened else { return }
        opened.page.load()
        readDetail(opened)
    }
    /// Try Again, in place of a list that could not be read.
    func retry() { read(.look) }

    /// The one listed that `text` is the address or the number of.
    private func named(by text: String) -> ListedPullRequest? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let found: [ListedPullRequest]
        if let match = text.wholeMatch(of: /(?:https?:\/\/)?(?:www\.)?github\.com\/([^\/\s]+\/[^\/\s]+)\/pull\/(\d+)(?:[\/?#]\S*)?/.ignoresCase()), let number = Int(match.2) {
            let key = ListedPullRequest.key(String(match.1), number)
            found = Array(listings.values.flatMap(\.items).filter { $0.key == key }.prefix(1))
        } else if let match = text.wholeMatch(of: /#(\d+)/), let number = Int(match.1) {
            found = (listings[window]?.items ?? []).filter { $0.number == number }
        } else { return nil }
        guard found.count == 1 else { return nil }
        return found[0].scoped(to: chosenProjects, preferring: nil) ?? found[0]
    }

    func setPinned(_ item: ListedPullRequest, _ pinned: Bool) {
        let contexts = item.projectContexts.filter { $0.isPinned != pinned }
        guard !retired, let backend, !contexts.isEmpty else { return }
        run { [weak self] in
            do {
                for context in contexts {
                    try await backend.rpc("pullRequests.setPinned", params: ["projectId": .string(context.projectId), "repository": .string(item.repository),
                                                                             "number": .number(Double(item.number)), "isPinned": .bool(pinned)])
                }
            } catch {
                self?.tell(.init(title: String(localized: "The pull request could not be pinned"), detail: error.localizedDescription, failed: true))
            }
            self?.readAll()
        }
    }
    /// Reads again every window read so far.
    private func readAll() { for window in listings.keys { read(window, .echo) } }

    // MARK: The open pull request

    func select(_ item: ListedPullRequest) {
        guard let url = safeWebURL(item.url) else { return }
        open(item.pull, url: url, listed: item)
    }
    /// The list alone again: what was open stays as it was left.
    func closePullRequest() { opened = nil; confirming = nil }

    /// Another of the open pull request's repository, by its stack.
    func open(number: Int) {
        guard let opened, opened.pull.number != number else { return }
        let pull = PullRequestPage.Pull(projectID: opened.pull.projectID, repository: opened.pull.repository, number: number)
        let entry = opened.detail?.stack?.entries.first { $0.number == number }
        let key = ListedPullRequest.key(pull.repository, number)
        let item = listings.values.lazy.flatMap(\.items).first { $0.key == key }
        guard let url = safeWebURL(entry?.url ?? item?.url ?? "https://github.com/\(pull.repository)/pull/\(number)") else { return }
        open(pull, url: url, listed: item, named: entry?.title)
    }

    private func open(_ pull: PullRequestPage.Pull, url: URL, listed: ListedPullRequest?, named: String? = nil) {
        guard !retired, opened?.pull != pull else { return }
        let again = kept.contains { $0.pull == pull }
        let next = keep(pull, url)
        if let listed { next.listed = listed }
        if let named { next.named = named }
        confirming = nil
        opened = next
        if again { visit(next, back: true) } else {
            next.page.show(next.tab)
            readDetail(next)
        }
    }

    func turn(to tab: Tab) {
        guard let opened, opened.tab != tab else { return }
        opened.tab = tab
        visit(opened, back: false)
    }

    /// The person came to a tab of a pull request kept: it is read again, and when they come `back` to the pull request, so are
    /// the title and the buttons over it.
    private func visit(_ opened: Opened, back: Bool) {
        opened.page.show(opened.tab, visit: true)
        if back { readDetail(opened) }
    }

    /// A pull request opened before and kept, or a new one.
    private func keep(_ pull: PullRequestPage.Pull, _ url: URL) -> Opened {
        if let index = kept.firstIndex(where: { $0.pull == pull }) {
            let one = kept.remove(at: index)
            kept.append(one)
            return one
        }
        let page = PullRequestPage(pull, url: url, preferences: preferences?.string(forKey: Self.changesKey) ?? "")
        let one = Opened(page)
        page.ask = { [weak self] method, params in
            guard let self, !retired else { throw CancellationError() }
            guard let backend else { throw ChatRPCError(message: String(localized: "Connect to load pull requests.")) }
            return try await backend.rpc(method, params: params)
        }
        page.keep = { [weak self] in self?.preferences?.set($0, forKey: Self.changesKey) }
        page.open = { [weak self, weak one] target in
            guard let self, one != nil, opened === one, safeWebURL(target.absoluteString) != nil else { return }
            onAction(.openLink(target))
        }
        page.turned = { [weak self, weak one] tab in
            guard let self, let one, opened === one, one.tab != tab else { return }
            // The view shows it already.
            one.tab = tab
        }
        page.other = { [weak self, weak one] number in
            guard let self, one != nil, opened === one else { return }
            open(number: number)
        }
        page.changed = { [weak self, weak one] in
            guard let self, let one else { return }
            readDetail(one)
        }
        kept.append(one)
        // One with something unsent in it stays until that is sent or cleared.
        while kept.count > Self.keptPages, let oldest = kept.dropLast().firstIndex(where: { !$0.page.writing && $0 !== opened }) {
            kept.remove(at: oldest).close()
        }
        return one
    }

    /// Reads what the title and the buttons go by.
    private func readDetail(_ opened: Opened) {
        guard !retired else { return }
        guard opened.reading == nil else { opened.again = true; return }
        guard let backend else {
            opened.failure = String(localized: "Connect to load pull requests.")
            return
        }
        let params = opened.page.place([:])
        opened.reading = Task { [weak self, weak opened] in
            var detail: PullRequestDetail?, failure: String?
            do {
                let answer = try await backend.rpc("pullRequests.detail", params: params)
                detail = try await Task.detached { try answer.decode(PullRequestDetail.self) }.value
            } catch {
                failure = error.localizedDescription
            }
            guard let self, let opened, !Task.isCancelled, !retired else { return }
            opened.reading = nil
            opened.readAt = Date()
            if let detail, opened.detail != detail { opened.detail = detail }
            if opened.failure != failure { opened.failure = failure }
            if opened.again { opened.again = false; readDetail(opened) }
        }
    }
    func retryDetail() { if let opened { readDetail(opened) } }

    // MARK: What is done to it

    func choose(_ method: PullRequestMergeMethod) { opened?.method = method }

    /// Asks first, before a merge or a close.
    func ask(_ confirmation: Confirmation) {
        guard !retired, changing == nil, let detail = opened?.detail else { return }
        if case .merge = confirmation {
            guard case .merge(nil, _) = detail.primary else { return }
        }
        asked = opened?.detail.map(Merge.init)
        confirming = confirmation
    }
    /// What a merge was asked about: the page reads on under the question.
    private struct Merge: Equatable {
        let primary: PullRequestDetail.Primary?, base: String?, stack: [Int]
        init(_ detail: PullRequestDetail) {
            primary = detail.primary
            base = detail.stack?.baseBranch ?? detail.baseBranch
            stack = detail.stack.map { stack in stack.entries.filter { $0.position <= stack.position && $0.state != .merged }.map(\.number) } ?? []
        }
    }
    func confirm(_ confirmation: Confirmation) {
        guard confirming == confirmation else { return }
        confirming = nil
        switch confirmation {
        case .merge(let method):
            guard asked != nil, opened?.detail.map(Merge.init) == asked else {
                return tell(.init(title: String(localized: "The pull request changed. Look at it again before merging."), failed: true))
            }
            perform(.merge, method: method)
        case .close: perform(.close)
        }
    }

    func perform(_ change: Change, method: PullRequestMergeMethod? = nil) {
        guard !retired, changing == nil, let opened else { return }
        let stacked = opened.detail?.stack != nil
        var params: [String: JSONValue] = ["action": .string(change.rawValue)]
        if let method { params["mergeMethod"] = .string(method.rawValue) }
        send("pullRequests.action", .object(params), of: opened, as: change, failure: String(localized: "Pull request action failed")) { answer in
            switch change {
            case .merge where answer["mergeOutcome"] == "enqueued":
                stacked ? String(localized: "Stack added to merge queue") : String(localized: "Pull request added to merge queue")
            case .merge: stacked ? String(localized: "Stack merged") : String(localized: "Pull request merged")
            case .ready: String(localized: "Pull request marked ready")
            case .draft: String(localized: "Pull request converted to draft")
            case .close: String(localized: "Pull request closed")
            case .reopen: String(localized: "Pull request reopened")
            case .approve: String(localized: "Pull request approved")
            }
        }
    }

    /// Whether `title` is one GitHub takes.
    static func isTitle(_ title: String) -> Bool { !title.isEmpty && title.unicodeScalars.count <= 256 }
    func rename(_ title: String) {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !retired, let opened, let was = opened.detail?.title, title != was, Self.isTitle(title) else { return }
        opened.detail?.title = title
        send("pullRequests.editTitle", ["title": .string(title)], of: opened, as: nil, failure: String(localized: "Could not rename the pull request"),
             undo: { opened.detail?.title = was }, success: { _ in String(localized: "Title updated") })
    }

    private func send(_ method: String, _ params: JSONValue, of opened: Opened, as change: Change?, failure: String,
                      undo: @escaping @MainActor () -> Void = {}, success: @escaping @MainActor (JSONValue) -> String) {
        let params = opened.page.place(params), backend = backend
        if let change { changing = change }
        run { [weak self] in
            do {
                try VoiceGuard.check(method, params)
                guard let backend else { throw ChatRPCError(message: String(localized: "Connect to load pull requests.")) }
                let answer = try await backend.rpc(method, params: params)
                guard let self, !retired else { return }
                opened.page.load()
                tell(.init(title: success(answer)))
            } catch {
                undo()
                self?.tell(.init(title: failure, detail: error.localizedDescription, failed: true))
            }
            guard let self, !retired else { return }
            if change != nil { changing = nil }
            // GitHub may have done it, whatever was answered.
            readDetail(opened)
            readAll()
        }
    }

    private func tell(_ notice: Notice) {
        guard !retired else { return }
        self.notice = notice
        noticeEnds?.cancel()
        // What failed stays until it is read.
        noticeEnds = notice.failed ? nil : Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { self?.notice = nil }
        }
    }
    func dismissNotice() { noticeEnds?.cancel(); notice = nil }

    func copyLink() { if let opened { onAction(.copy(opened.page.url.absoluteString)); tell(.init(title: String(localized: "Link copied"))) } }
    func openOnGitHub(files: Bool = false) {
        guard let opened, let url = URL(string: opened.page.url.absoluteString + (files ? "/files" : "")) else { return }
        onAction(.openLink(url))
    }

    // MARK: An agent

    /// The projects the open pull request can be sent to an agent in.
    var agentProjects: [ListedPullRequest.Context] {
        guard let opened else { return [] }
        let key = ListedPullRequest.key(opened.pull.repository, opened.pull.number)
        let contexts = listings.values.lazy.flatMap(\.items).first { $0.key == key }?.projectContexts ?? opened.listed?.projectContexts ?? []
        let chosen = contexts.filter { chosenProjects.contains($0.projectId) }
        if !chosen.isEmpty { return chosen }
        if !contexts.isEmpty { return contexts }
        return projects.first { $0.id == opened.pull.projectID }.map { [.init(projectId: $0.id, projectTitle: $0.name.isEmpty ? $0.repo : $0.name, isPinned: false)] } ?? []
    }
    func sendToAgent(in project: String) { agent(in: project, title: opened?.title ?? "", prompt: nil) }
    func fixFindings() { if let opened, let detail = opened.detail { agent(in: opened.pull.projectID, title: String(localized: "Fix findings"), prompt: PullRequestPrompt.fixFindings(detail)) } }
    func resolveConflicts() { if let opened, let detail = opened.detail { agent(in: opened.pull.projectID, title: String(localized: "Merge conflicts"), prompt: PullRequestPrompt.resolveConflicts(detail)) } }
    private func agent(in project: String, title: String, prompt: String?) {
        guard !retired, let opened, projects.contains(where: { $0.id == project }) else { return }
        onAction(.agent(.init(projectID: project, url: opened.page.url.absoluteString, title: title, prompt: prompt)))
    }

    private func run(_ work: @escaping @MainActor () async -> Void) {
        let id = UUID()
        tasks[id] = Task { [weak self] in
            await work()
            self?.tasks[id] = nil
        }
    }
}
