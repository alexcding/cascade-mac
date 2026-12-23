import AppKit
import Foundation
import Observation
import WebKit
import os

/// What the Pull Requests page reaches the backend for: Synara's `githubInbox.list` and
/// `pullRequests.*` methods, with Synara's input and result.
protocol PullRequestsBackend: Sendable {
    func rpc(_ method: String, params: JSONValue) async throws -> JSONValue
}

struct APIPullRequestsBackend: PullRequestsBackend {
    let api: APIClient

    func rpc(_ method: String, params: JSONValue) async throws -> JSONValue {
        // GitHub may take five minutes over a merge, which the backend waits out.
        try await api.postRPC(Routes.PULL_REQUESTS_RPC, ["method": .string(method), "params": params],
                              timeout: method == "pullRequests.action" ? 360 : 120) ?? .null
    }
}

/// How a listed pull request involves the person, in the page's own words: the page's tabs, and
/// what an Overview total opens.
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

/// The Pull Requests page: Synara's own code review page (`macos/web/chat`, the pull requests
/// entry), on the pull requests of Cascade's projects. It owns its web view; a view only attaches
/// it. The page asks for the list, one pull request's detail and diff, and its actions through the
/// app, which forwards them to the backend as they are, and is told when to read the list again:
/// while someone looks, and when the backend synced. Retired is terminal: a retired model sends
/// nothing and answers nothing.
@MainActor @Observable final class PullRequestsViewModel {
    enum Action: Equatable {
        case openLink(URL)
        case copy(String)
        case agent(PullRequestAgentRequest)
    }

    typealias Tab = GitHubPullPage.Tab

    /// The open pull request's tab, a gap in the page, and the pull request GitHub's page shows in it.
    struct Gap: Equatable {
        let tab: Tab
        let url: URL
        let frame: CGRect
        /// A menu or a dialog of the page is open over it, and takes the clicks.
        let covered: Bool
    }
    static let gitHubPageID = "github-pull-page"

    @ObservationIgnored var onAction: (Action) -> Void = { _ in }
    private(set) var retired = false
    /// Where the open pull request's tab is, while one is open.
    private(set) var gap: Gap?
    /// How wide the list's column is, which the app's tabs stand over: nil until the page says, 0 while an
    /// open pull request has its place.
    private(set) var listWidth: CGFloat?
    /// GitHub's page in the tab last opened.
    private(set) var gitHub: BrowserPage?
    /// The pages of the pull requests last opened, the latest last, each as it was left with what is
    /// being written in it: a process each, so only `keptPages`, the last two's, one with something unsent
    /// in it keeping its place among them.
    private var kept: [KeptPage] = []
    private struct KeptPage {
        let url: URL
        let tab: Tab
        let page: BrowserPage
        /// The pull request's last commit when the page was loaded, and whether it has others since.
        var commit: String?
        var stale = false
        func shows(_ url: URL, _ tab: Tab) -> Bool { self.tab == tab && key(self.url) == key(url) }
    }
    /// Pages with something unsent in them when the sign-in ended: out of the way until there is one again.
    @ObservationIgnored private var held: [KeptPage] = []
    static let keptPages = 2 * Tab.allCases.count
    /// Every page kept: those not on screen are laid out behind it, ready.
    var gitHubViews: [WKWebView] { kept.compactMap(\.page.webView) }
    @ObservationIgnored private var preparing: Task<Void, Never>?
    @ObservationIgnored private var dropping: Task<Void, Never>?
    /// Where the pull requests are. A test, whose model has no page of its own, says elsewhere, and
    /// has GitHub's page prepared all the same.
    @ObservationIgnored var gitHubOrigin = "https://github.com" { didSet { preparesPage = true } }
    @ObservationIgnored private var preparesPage = false
    @ObservationIgnored private let pages: BrowserPageFactory
    /// The sign-in the app's web pages have with a host, told from another by when it ends; nil without one.
    @ObservationIgnored private let session: (_ host: String) async -> Date?
    @ObservationIgnored private var signedIn = false
    /// A sign-in GitHub no longer takes, though its cookie is still there.
    @ObservationIgnored private var ended: Date?
    /// The person asked to sign in, and GitHub's page is asking them.
    @ObservationIgnored private var signingIn = false
    /// An open pull request's tabs are GitHub's own pages. Signed out they are the page's own, from `gh`.
    private(set) var gitHubPages = false
    @ObservationIgnored private var cookies: CookieWatch?
    /// The last error the page reported, or a failure to reach it.
    private(set) var failure: String?
    /// The page is up: it said it is ready, and has not gone since.
    private(set) var ready = false
    /// The tab chosen. The page keeps it from one launch to the next, and says it when it comes up;
    /// kept here too, for the sidebar's number before the page is first opened.
    private(set) var filter: PullRequestsFilter {
        didSet { if filter != oldValue { preferences?.set(filter.rawValue, forKey: Self.filterKey) } }
    }
    static let filterKey = "pullRequestsFilter"
    @ObservationIgnored private let preferences: UserDefaults?
    /// How many the page lists under each tab, by its other filters and its search; empty until it has read them.
    private(set) var counts: [PullRequestsFilter: Int] = [:]
    /// A choice the page has not said back yet: what it says meanwhile is from before it.
    @ObservationIgnored private var asked: PullRequestsFilter?
    /// The page is in the window, as its view says. The web view is made the first time it is.
    var shown = false {
        didSet {
            guard shown != oldValue else { return }
            if shown { startPage(); Task { await checkSignIn() } }
            updateDialogs()
            pushContext()
        }
    }
    /// Someone is looking at the main window (`AttentionMonitor`).
    var looking = false { didSet { if looking != oldValue { pushContext() } } }
    /// Made when the page is first shown (`startPage`), and kept: the page comes back as it was left.
    private(set) var webView: WKWebView?
    @ObservationIgnored private let makesPage: Bool
    @ObservationIgnored private var backend: (any PullRequestsBackend)?
    @ObservationIgnored private var projects: [Project] = []
    @ObservationIgnored private var output: (ChatPageOutput) -> Void = { _ in }
    /// A tab or an Overview total asked for before the page was up.
    @ObservationIgnored private var pendingShow: JSONValue?
    @ObservationIgnored private var appearance: (name: String, surface: String?) = ("light", nil)
    @ObservationIgnored private var requests: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var appearanceObservation: NSKeyValueObservation?
    @ObservationIgnored private var host: PullRequestsPageHost?
    @ObservationIgnored fileprivate static let log = Logger(subsystem: "com.cascade.app", category: "pull-requests-page")

    /// `output` takes what would go to a web view, and no web view is made: for tests.
    init(pages: BrowserPageFactory = BrowserPageFactory(), preferences: UserDefaults? = nil,
         session: @escaping (_ host: String) async -> Date? = PullRequestsViewModel.webSession,
         output: ((ChatPageOutput) -> Void)? = nil) {
        self.pages = pages
        self.preferences = preferences
        filter = preferences?.string(forKey: Self.filterKey).flatMap(PullRequestsFilter.init(rawValue:)) ?? .everything
        self.session = session
        makesPage = output == nil
        if let output { self.output = output }
    }

    // MARK: From the app

    /// The backend came, or went with nil: what the page asks meanwhile fails, and is asked again.
    func connect(_ backend: (any PullRequestsBackend)?) {
        guard !retired else { return }
        self.backend = backend
        if backend != nil { note(["kind": "look"]) }
    }

    func updateProjects(_ projects: [Project]) {
        let projects = projects.filter(\.hasGitHub)
        guard !retired, projects != self.projects else { return }
        self.projects = projects
        pushContext()
    }

    /// Someone is looking: the list is read again, and the backend may sync behind the read. Off
    /// screen nothing is read: the page reads when it comes back.
    func attend() {
        guard shown else { return }
        Task { await checkSignIn() }
        note(["kind": "look"])
    }

    /// The backend synced: the list is read again, by a read that starts no sync.
    func synced() { note(["kind": "synced"]) }

    /// The list under `filter` alone, in one project or in every one.
    func show(_ filter: PullRequestsFilter, project: String?) {
        var ask: [String: JSONValue] = ["kind": "show", "involvement": .string(filter.rawValue)]
        if let project { ask["projectId"] = .string(project) }
        choose(filter, .object(ask))
    }

    /// A tab clicked: the list under it, by the page's other filters as they are.
    func select(_ filter: PullRequestsFilter) {
        choose(filter, ["kind": "involve", "involvement": .string(filter.rawValue)])
    }

    private func choose(_ filter: PullRequestsFilter, _ ask: JSONValue) {
        guard !retired else { return }
        if filter != self.filter { asked = filter; self.filter = filter }
        if ready { note(ask) } else if case .object(var total)? = pendingShow, total["kind"] == "show", ask["kind"] == "involve" {
            // A tab picked while an Overview total waits is picked in that total's project.
            total["involvement"] = .string(filter.rawValue)
            pendingShow = .object(total)
        } else { pendingShow = ask }
    }

    func retire() {
        guard !retired else { return }
        retired = true
        for task in requests.values { task.cancel() }
        requests = [:]
        appearanceObservation?.invalidate(); appearanceObservation = nil
        onAction = { _ in }
        output = { _ in }
        backend = nil
        host?.close()
        host = nil
        webView = nil
        cookies?.stop()
        cookies = nil
        dropPages()
        for each in held { each.page.evict() }
        held = []
    }

    /// Every page goes but `writing`, which are held.
    private func dropPages(but writing: [BrowserPage] = []) {
        preparing?.cancel()
        gap = nil
        for each in kept {
            if writing.contains(where: { $0 === each.page }) { held.append(each) } else { each.page.evict() }
        }
        kept = []
        gitHub = nil
        updateDialogs()
    }

    /// Signed in again: what was being written is back in its tab, in place of one that asked to sign in.
    private func takeBack() {
        guard !held.isEmpty else { return }
        for each in held {
            if let index = kept.firstIndex(where: { $0.shows(each.url, each.tab) }) {
                let asked = kept.remove(at: index).page
                if gitHub === asked { gitHub = each.page }
                asked.evict()
            }
            kept.append(each)
        }
        held = []
        // The one on screen is the last to go.
        if let index = kept.firstIndex(where: { $0.page === gitHub }) { kept.append(kept.remove(at: index)) }
        updateDialogs()
    }

    // MARK: GitHub's page

    /// The app's web pages, the session panes' among them, share one sign-in. GitHub keeps it in this
    /// cookie; only that it is there is asked, never what it says.
    static func webSession(_ host: String) async -> Date? {
        await WKWebsiteDataStore.default().httpCookieStore.allCookies().first {
            $0.name == "user_session" && $0.domain.trimmingCharacters(in: ["."]) == host && !$0.value.isEmpty
                && ($0.expiresDate ?? .distantFuture) > .now
        }.map { $0.expiresDate ?? .distantFuture }
    }

    /// Whether the web pages are signed in, and with it whose the tabs are.
    private func checkSignIn() async {
        let now = await session(URL(string: gitHubOrigin)?.host ?? "")
        guard !retired else { return }
        let before = signedIn
        signedIn = now != nil && now != ended
        if signedIn { signingIn = false }
        let wanted = signedIn || signingIn
        if wanted != gitHubPages {
            // What is being written there is not taken away: the tabs change once the person leaves it, and
            // it is held, as what was left in a page out of sight is.
            var writing: [BrowserPage] = []
            if !wanted {
                if gap != nil, let gitHub, await isWriting(gitHub) { return }
                for page in kept.map(\.page) { if await isWriting(page) { writing.append(page) } }
            }
            guard !retired, wanted != gitHubPages, wanted == (signedIn || signingIn) else { return }
            gitHubPages = wanted
            if !wanted { dropPages(but: writing) }
            pushContext()
        }
        if signedIn { takeBack() }
        if signedIn, !before, let gap { prepare(gap.url); leaveSignIn() }
    }

    /// Signed in from another of the app's web pages, one still asking here goes on. One signed in here is by
    /// then on its way.
    private func leaveSignIn() {
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self, !retired, signedIn, let gap, let page = gitHub, page.webView?.url?.path == "/login" else { return }
            page.navigate(Self.address(of: gap.url, gap.tab, signedIn: true).absoluteString)
        }
    }

    /// The page's Sign In: GitHub's own page asks, in the tab, and goes on to the pull request.
    private func signIn() {
        guard !gitHubPages else { return }
        signingIn = true
        gitHubPages = true
        pushContext()
    }

    /// Every page of GitHub's names who is signed in. One of the pull request's that names nobody says the
    /// sign-in has ended, whatever its cookie says.
    private func checkReader(of page: BrowserPage, at here: GitHubPullPage) async {
        // The page's address is the next one's while the last, a sign-in, still stands: the document says which it is.
        guard let said = try? await page.webView?.evaluateJavaScript(Self.reader, in: nil, contentWorld: .defaultClient) as? [String],
              said.count == 2, URL(string: said[0]).flatMap(here.place(of:)) != nil, said[1].isEmpty else { return }
        guard signedIn, let now = await session(URL(string: gitHubOrigin)?.host ?? "") else { return }
        ended = now
        await checkSignIn()
    }
    private static let reader = "[location.href, document.querySelector('meta[name=\"user-login\"]')?.content ?? 'unknown']"

    /// Signed out, GitHub answers a private repository with "not found": it is asked to sign in first,
    /// and goes on to the page.
    static func address(of pullRequest: URL, _ tab: Tab, signedIn: Bool) -> URL {
        let page = tab == .changes ? pullRequest.appending(path: "files") : pullRequest
        guard !signedIn, var login = URLComponents(url: page, resolvingAgainstBaseURL: false) else { return page }
        login.path = "/login"
        login.queryItems = [URLQueryItem(name: "return_to", value: page.path)]
        return login.url ?? page
    }

    private func place(_ gap: Gap?) {
        let before = self.gap
        guard gap != before else { return }
        self.gap = gap
        // A move or a menu over it leaves the page be.
        if let gap, before?.tab != gap.tab || before.map({ key($0.url) }) != key(gap.url) {
            gitHub = keep(gap.url, gap.tab)
            prepare(gap.url)
        }
        reloadStale()
        updateDialogs()
        // A sign-in left half way, or one that ended under something being written.
        if gap == nil, before != nil, gitHubPages, !signedIn { signingIn = false; Task { await checkSignIn() } }
    }

    /// What the backend read of a pull request names its last commit: with others pushed since, GitHub's
    /// pages of it are loaded again. Not under someone's eyes, where GitHub says so itself: once they leave.
    private func noteCommit(of url: URL, _ detail: JSONValue) {
        guard case .array(let commits)? = detail["commits"], let commit = commits.last?["oid"]?.string else { return }
        for index in kept.indices where key(kept[index].url) == key(url) {
            if let before = kept[index].commit, before != commit { kept[index].stale = true }
            kept[index].commit = commit
        }
        reloadStale()
    }

    /// One being written in stays stale, and is asked again the next time a page is left.
    private func reloadStale() {
        func due(_ each: KeptPage) -> Bool { each.stale && (gap == nil || each.page !== gitHub) }
        for page in kept.filter(due).map(\.page) {
            Task {
                guard await !isWriting(page), let index = kept.firstIndex(where: { $0.page === page }), due(kept[index]) else { return }
                kept[index].stale = false
                if page.webView != nil { page.reload() }
            }
        }
    }

    /// Loads it again, unless something is being written in it.
    private func reload(_ page: BrowserPage) {
        Task { if await !isWriting(page), page.webView != nil { page.reload() } }
    }

    private func isWriting(_ page: BrowserPage) async -> Bool {
        (try? await page.webView?.evaluateJavaScript(Self.writing, in: nil, contentWorld: .defaultClient) as? Bool) == true
    }
    /// A box put away, as a review's is when its panel is closed, counts once its text is not what GitHub filled it with.
    private static let writing = """
        [...document.querySelectorAll('textarea')].some((text) => text.value.trim() !== ''
          && (text.offsetParent !== null || text.value !== text.defaultValue))
        """

    /// A pull request was opened: GitHub's pages of it are loaded, Summary's at once and Changes' behind
    /// it, unless another was opened by then. Not while signed out.
    private func prepare(_ url: URL) {
        func missing(_ tab: Tab) -> Bool { !kept.contains { $0.shows(url, tab) } }
        guard makesPage || preparesPage, shown, Tab.allCases.contains(where: missing) else { return }
        preparing?.cancel()
        preparing = Task { [weak self] in
            await self?.checkSignIn()
            for tab in [Tab.summary, .changes] {
                if tab == .changes { try? await Task.sleep(for: .milliseconds(750)) }
                guard let self, !Task.isCancelled, !retired, shown, signedIn else { return }
                if !kept.contains(where: { $0.shows(url, tab) }) { keep(url, tab) }
            }
        }
    }

    /// A tab's page of a pull request: the one kept, or a new one, so that another's never stands under
    /// this one's name.
    @discardableResult private func keep(_ url: URL, _ tab: Tab) -> BrowserPage {
        if let index = kept.firstIndex(where: { $0.shows(url, tab) }) {
            let known = kept.remove(at: index), page = known.page
            // One left at the sign-in, or whose process ended, is begun again.
            let there = page.webView.map { $0.url.map(GitHubPullPage(pull: url, tab: tab).holds) == true } ?? true
            if page.error == nil, there {
                kept.append(known)
                dropOldest()
                return page
            }
            page.evict()
        }
        let page = make(url, tab)
        kept.append(KeptPage(url: url, tab: tab, page: page))
        dropOldest()
        Task { [weak self] in
            guard let self else { return }
            await checkSignIn()
            guard !retired, kept.contains(where: { $0.page === page }) else { return }
            let view = page.materialize(load: false)
            view.setAccessibilityIdentifier(Self.gitHubPageID)
            // Behind the page is only the sign-in.
            view.allowsBackForwardNavigationGestures = false
            page.navigate(Self.address(of: url, tab, signedIn: signedIn).absoluteString)
        }
        return page
    }

    /// Past `keptPages` the oldest go, but for one something is being written in: it stays until that is
    /// sent or cleared, and the next oldest goes. Never one of the pull request last opened.
    private func dropOldest() {
        dropping?.cancel()
        guard kept.count > Self.keptPages else { return }
        dropping = Task { [weak self] in
            for page in self?.kept.map(\.page) ?? [] {
                guard let self, !Task.isCancelled, kept.count > Self.keptPages else { return }
                let writing = await isWriting(page)
                guard !Task.isCancelled, !retired, kept.count > Self.keptPages, let last = kept.last else { return }
                guard !writing, page !== gitHub, let index = kept.firstIndex(where: { $0.page === page }),
                      key(kept[index].url) != key(last.url) else { continue }
                kept.remove(at: index).page.evict()
            }
        }
    }

    private func make(_ url: URL, _ tab: Tab) -> BrowserPage {
        let page = pages.make(WebPageRecord(url: WorkspaceContext.blankPageURL, title: ""))
        let here = GitHubPullPage(pull: url, tab: tab), configure = page.configureWebView, changed = page.changed
        let start = Self.address(of: url, tab, signedIn: true).absoluteString
        page.isOwned = { [weak self, weak page] in self.map { !$0.retired && $0.gitHub === page } == true }
        page.configureWebView = { configure($0); here.attach(to: $0) }
        // A link out of the page asks for a window of its own.
        page.openPopup = { [weak self, weak page] target, _, _ in
            guard let self, safeWebURL(target.absoluteString) != nil else { return nil }
            if let page, let other = here.place(of: target), other != tab { turn(from: page, to: target, on: other, of: url) } else { onAction(.openLink(target)) }
            return nil
        }
        page.mayGo = { [weak self, weak page] target, link in
            guard let self, let page else { return false }
            switch here.step(to: target, from: page.webView?.url, link: link) {
            case .stay: return true
            case .browser: onAction(.openLink(target))
            case .start: Task { page.navigate(start) }
            case .other:
                turn(from: page, to: target, on: tab == .summary ? .changes : .summary, of: url, sent: !link)
                // What a form sent changed is in this page too.
                if !link { Task { page.navigate(start) } }
            }
            return false
        }
        page.finished = { [weak self, weak page] in
            guard let self, let page else { return }
            Task { await self.checkReader(of: page, at: here) }
        }
        // GitHub goes from one to the other by itself without a navigation, as when a review is sent.
        page.changed = { [weak self, weak page] in
            changed()
            guard let self, let page, let now = page.webView?.url, let place = here.place(of: now) else { return }
            Task { await self.checkReader(of: page, at: here) }
            guard place != tab else { return }
            let other = place
            turn(from: page, to: now, on: other, of: url, sent: true)
            page.navigate(start)
        }
        return page
    }

    /// GitHub's page on screen leads to the pull request's other one: the tab changes, as if picked.
    /// `sent`: something was, so what the other page has of it is old.
    private func turn(from page: BrowserPage, to target: URL, on tab: Tab, of url: URL, sent: Bool = false) {
        guard !retired, gap != nil, page === gitHub else { return }
        let other = keep(url, tab)
        if other.webView != nil {
            other.navigate(target.absoluteString)
            if sent { reload(other) }
        }
        note(["kind": "tab", "tab": .string(tab.rawValue)])
    }

    /// GitHub's page asks and picks files only while it is on screen.
    private func updateDialogs() {
        for each in kept { each.page.dialogs.active = shown && gap != nil && each.page === gitHub }
    }

    // MARK: Native → page

    private func note(_ note: JSONValue) {
        guard !retired, ready else { return }
        output(.push(channel: "pullRequests", note))
    }

    var context: JSONValue {
        var context: [String: JSONValue] = [
            "appearance": .string(appearance.name), "locale": .string(Locale.current.identifier(.bcp47)),
            "active": .bool(shown && looking), "gitHubPages": .bool(gitHubPages),
            "projects": .array(projects.map {
                ["id": .string($0.id), "name": .string($0.name.isEmpty ? $0.repo : $0.name), "cwd": .string($0.workspace)]
            }),
        ]
        if let surface = appearance.surface { context["surface"] = .string(surface) }
        return .object(context)
    }

    private func pushContext() {
        guard !retired, ready else { return }
        output(.push(channel: "context", context))
    }

    private func setAppearance(_ name: String, surface: String?) {
        guard !retired, appearance.name != name || appearance.surface != surface else { return }
        appearance = (name, surface)
        pushContext()
    }

    /// Makes the page and loads it, once.
    private func startPage() {
        guard !retired, makesPage, host == nil else { return }
        let host = PullRequestsPageHost()
        self.host = host
        webView = host.webView
        host.model = self
        output = { [weak host] value in host?.send(value) }
        appearanceObservation = host.webView.observe(\.effectiveAppearance, options: [.initial, .new]) { [weak self] view, _ in
            MainActor.assumeIsolated {
                let dark = view.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
                self?.setAppearance(dark ? "dark" : "light", surface: ChatPageContext.surface(in: view.effectiveAppearance))
            }
        }
        host.load()
        // Signed in or out in a session's web page, the tabs follow.
        cookies = CookieWatch { [weak self] in Task { await self?.checkSignIn() } }
    }

    // MARK: Page → native

    /// A message the page posted to `webkit.messageHandlers.chat`.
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
        guard method == "githubInbox.list" || method.hasPrefix("pullRequests.") else {
            output(.reply(id: id, ChatRPCError(message: "Unknown method: \(method)", code: "unavailable").reply))
            return
        }
        // The page asks for a pull request's detail when it is opened.
        var opened: URL?
        if method == "pullRequests.detail", let repository = params["repository"]?.string, let number = params["number"]?.number {
            opened = safeWebURL("\(gitHubOrigin)/\(repository)/pull/\(Int(number))")
        }
        if let opened { prepare(opened) }
        // Refresh, in the list's menu, is GitHub's pages' as well.
        if method == "githubInbox.list", params["forceRefresh"] == .bool(true) { for each in kept { reload(each.page) } }
        let backend = backend
        requests[id] = Task { [weak self] in
            let reply: JSONValue
            do {
                try VoiceGuard.check(method, params)
                guard let backend else { throw ChatRPCError(message: String(localized: "Connect to load pull requests.")) }
                let result = try await backend.rpc(method, params: params)
                if let opened { self?.noteCommit(of: opened, result) }
                reply = ["ok": true, "result": result]
            } catch let error as ChatRPCError {
                reply = error.reply
            } catch {
                reply = ChatRPCError(message: error.localizedDescription).reply
            }
            guard let self, !Task.isCancelled, !retired else { return }
            requests[id] = nil
            output(.reply(id: id, reply))
        }
    }

    private func event(_ name: String, payload: JSONValue) {
        switch name {
        case "ready":
            ready = true
            failure = nil
            listWidth = nil
            place(nil)
            pushContext()
            if let ask = pendingShow { pendingShow = nil; note(ask) }
        case "openLink":
            guard let text = payload["url"]?.string, let url = URL(string: text),
                  ["http", "https", "mailto"].contains(url.scheme?.lowercased()) else { return }
            onAction(.openLink(url))
        case "signIn": signIn()
        case "list":
            if let width = payload["width"]?.number, listWidth != width { listWidth = width }
        case "gap":
            guard let tab = payload["tab"]?.string.flatMap(Tab.init(rawValue:)), let url = payload["url"]?.string.flatMap(safeWebURL), url.scheme == "https",
                  let x = payload["x"]?.number, let y = payload["y"]?.number,
                  let width = payload["width"]?.number, let height = payload["height"]?.number else { return place(nil) }
            place(Gap(tab: tab, url: url, frame: CGRect(x: x, y: y, width: width, height: height), covered: payload["covered"] == .bool(true)))
        case "involvement":
            guard let said = payload["involvement"]?.string.flatMap(PullRequestsFilter.init(rawValue:)) else { return }
            if let asked, asked != said { return }
            asked = nil
            if filter != said { filter = said }
        case "involvementCounts":
            let said = Dictionary(uniqueKeysWithValues: PullRequestsFilter.allCases.compactMap { filter in
                payload[filter.rawValue]?.number.map { (filter, Int($0)) }
            })
            if counts != said { counts = said }
        case "copy":
            if let text = payload["text"]?.string { onAction(.copy(text)) }
        case "startSession":
            guard let project = payload["projectId"]?.string, projects.contains(where: { $0.id == project }),
                  let url = payload["url"]?.string, safeWebURL(url) != nil else { return }
            onAction(.agent(.init(projectID: project, url: url, title: payload["title"]?.string ?? "",
                                  prompt: payload["prompt"]?.string)))
        case "error":
            pageFailed(payload["message"]?.string ?? "unknown error", stopped: false)
        case "log":
            Self.log.info("pull requests page: \(payload["message"]?.string ?? "", privacy: .public)")
        default: break
        }
    }

    /// `stopped`: the page is gone, rather than still there with an error of its own.
    fileprivate func pageFailed(_ message: String, stopped: Bool) {
        guard !retired else { return }
        Self.log.error("pull requests page: \(message, privacy: .public)")
        failure = message
        if stopped { ready = false; asked = nil; listWidth = nil; place(nil) }
    }
}

/// The page's web view and its delegates.
@MainActor private final class PullRequestsPageHost: NSObject, WKNavigationDelegate, WKUIDelegate {
    static let pageURL = URL(string: "\(ChatPageAssets.scheme)://page/PullRequestsPage.html")!
    /// The page's own persistent store: Synara keeps the list's filters, sort and folded sections in
    /// it. Apart from the chat pages', which write the same settings whole.
    static let dataStore = WKWebsiteDataStore(forIdentifier: UUID(uuidString: "B0D7C1E4-93A5-4E0F-8C52-6F1A2D7E9B31")!)
    let webView: WKWebView
    weak var model: PullRequestsViewModel?
    private var closed = false

    override init() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = Self.dataStore
        // The same built files, on the same scheme, as the Simulator page's.
        config.setURLSchemeHandler(DevicePageAssets(), forURLScheme: ChatPageAssets.scheme)
        webView = WKWebView(frame: .zero, configuration: config)
        super.init()
        // Through a weak proxy: the controller holds its handlers strongly.
        config.userContentController.add(PullRequestsMessageProxy(host: self), name: "chat")
        webView.navigationDelegate = self
        webView.uiDelegate = self
        // Neither the page nor the view draws a ground: the native surface behind shows.
        webView.setValue(false, forKey: "drawsBackground")
        webView.setAccessibilityIdentifier("pull-requests-page")
    }

    func load() {
        guard !closed else { return }
        webView.load(URLRequest(url: Self.pageURL))
    }

    func receive(_ body: Any) {
        guard let message = JSONValue(foundation: body) else { return }
        model?.receive(message: message)
    }

    func send(_ value: ChatPageOutput) {
        guard !closed else { return }
        webView.evaluateJavaScript(value.script) { [weak model] _, error in
            guard let error else { return }
            let message = (error as NSError).userInfo["WKJavaScriptExceptionMessage"] as? String ?? error.localizedDescription
            model?.pageFailed(message, stopped: false)
        }
    }

    func close() {
        closed = true
        webView.stopLoading(); webView.navigationDelegate = nil; webView.uiDelegate = nil
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "chat")
        webView.removeFromSuperview()
    }

    /// The page itself, and nothing else: a link goes out through `openLink`.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        decisionHandler(action.request.url == Self.pageURL && action.targetFrame?.isMainFrame == true ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        model?.pageFailed(error.localizedDescription, stopped: true)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        model?.pageFailed(error.localizedDescription, stopped: true)
    }

    /// A page that went away (its process ended) is loaded again; it asks for its lists anew.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        model?.pageFailed(String(localized: "The Pull Requests page stopped."), stopped: true)
        load()
    }
}

@MainActor private final class PullRequestsMessageProxy: NSObject, WKScriptMessageHandler {
    weak var host: PullRequestsPageHost?
    init(host: PullRequestsPageHost) { self.host = host }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        host?.receive(message.body)
    }
}

/// Says when the app's web pages' cookies change, once for those that change together.
@MainActor private final class CookieWatch: NSObject, WKHTTPCookieStoreObserver {
    private let store = WKWebsiteDataStore.default().httpCookieStore
    private let changed: () -> Void
    private var pending: Task<Void, Never>?

    init(changed: @escaping () -> Void) {
        self.changed = changed
        super.init()
        store.add(self)
    }

    func stop() { store.remove(self); pending?.cancel() }

    func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
        guard pending == nil else { return }
        pending = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard let self, !Task.isCancelled else { return }
            pending = nil
            changed()
        }
    }
}

/// One pull request, however its repository is spelled.
private func key(_ url: URL) -> String { url.absoluteString.lowercased() }
