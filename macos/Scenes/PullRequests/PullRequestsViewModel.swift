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
                              timeout: method == "pullRequests.action" || params["op"]?.string == "merge" ? 360 : 120) ?? .null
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

    typealias Tab = PullRequestPage.Tab

    /// The open pull request's tab, a gap in the page that the app draws it in.
    struct Gap: Equatable {
        let tab: Tab
        let url: URL
        /// Which it is read of.
        let pull: PullRequestPage.Pull
        let frame: CGRect
        /// A menu or a dialog of the page is open over it, and takes the clicks.
        let covered: Bool
    }

    @ObservationIgnored var onAction: (Action) -> Void = { _ in }
    private(set) var retired = false
    /// Where the open pull request's tab is, while one is open.
    private(set) var gap: Gap?
    /// How wide the list's column is, which the app's tabs stand over: nil until the page says, 0 while an
    /// open pull request has its place.
    private(set) var listWidth: CGFloat?
    /// The pull request last opened, and those kept, the latest last, each as it was left with what is being written in it:
    /// one with something unsent keeps its place among the last `keptPages`.
    private(set) var open: PullRequestPage?
    @ObservationIgnored private var kept: [PullRequestPage] = []
    static let keptPages = 2
    static let changesKey = "pullRequestChanges"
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
            if shown { startPage() }
            pushContext()
            if shown, let gap, let open { visit(open, gap.tab, back: true) }
        }
    }
    /// Someone is looking at the main window (`AttentionMonitor`).
    var looking = false { didSet { if looking != oldValue { pushContext() } } }
    /// Made when the page is first shown (`startPage`), and kept: the page comes back as it was left.
    private(set) var webView: WKWebView?
    @ObservationIgnored private let makesPage: Bool
    @ObservationIgnored private var backend: (any PullRequestsBackend)?
    @ObservationIgnored private var projects: [Project] = []
    @ObservationIgnored private var output: (PageOutput) -> Void = { _ in }
    /// A tab or an Overview total asked for before the page was up.
    @ObservationIgnored private var pendingShow: JSONValue?
    @ObservationIgnored private var appearance: (name: String, surface: String?) = ("light", nil)
    @ObservationIgnored private var requests: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var appearanceObservation: NSKeyValueObservation?
    @ObservationIgnored private var host: PullRequestsPageHost?
    @ObservationIgnored fileprivate static let log = Logger(subsystem: "com.cascade.app", category: "pull-requests-page")

    /// `output` takes what would go to a web view, and no web view is made: for tests.
    init(preferences: UserDefaults? = nil, output: ((PageOutput) -> Void)? = nil) {
        self.preferences = preferences
        filter = preferences?.string(forKey: Self.filterKey).flatMap(PullRequestsFilter.init(rawValue:)) ?? .everything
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

    /// Someone is looking: the list is read again, and the backend may sync behind the read, and so is an open
    /// pull request once it is old. Off screen nothing is read: the page reads when it comes back.
    func attend() {
        guard shown else { return }
        if let gap { open?.show(gap.tab) }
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
        gap = nil
        for each in kept { each.close() }
        kept = []; open = nil
    }

    // MARK: The open pull request

    private func place(_ gap: Gap?) {
        let before = self.gap
        guard gap != before else { return }
        self.gap = gap
        // A move or a menu over it leaves it be.
        guard let gap, before?.tab != gap.tab || before?.pull != gap.pull else { return }
        let again = kept.contains { $0.pull == gap.pull }
        let page = keep(gap.pull, gap.url)
        open = page
        if again { visit(page, gap.tab, back: before?.pull != gap.pull) } else { page.show(gap.tab) }
    }

    /// The person came to a tab of a pull request kept: it is read again, and when they come `back` to the pull request, so are
    /// the title and buttons the web page has over it.
    private func visit(_ page: PullRequestPage, _ tab: Tab, back: Bool) {
        page.show(tab, visit: true)
        if back { note(place("changed", page.pull)) }
    }

    /// A pull request's page: the one kept, or a new one.
    private func keep(_ pull: PullRequestPage.Pull, _ url: URL) -> PullRequestPage {
        if let index = kept.firstIndex(where: { $0.pull == pull }) {
            let page = kept.remove(at: index)
            kept.append(page)
            return page
        }
        let page = PullRequestPage(pull, url: url, preferences: preferences?.string(forKey: Self.changesKey) ?? "")
        page.ask = { [weak self] method, params in
            guard let self, !retired else { throw CancellationError() }
            guard let backend else { throw ChatRPCError(message: String(localized: "Connect to load pull requests.")) }
            return try await backend.rpc(method, params: params)
        }
        page.keep = { [weak self] in self?.preferences?.set($0, forKey: Self.changesKey) }
        page.open = { [weak self, weak page] target in
            guard let self, let page, isOpen(page), safeWebURL(target.absoluteString) != nil else { return }
            onAction(.openLink(target))
        }
        page.turned = { [weak self, weak page] tab in
            guard let self, let page, isOpen(page) else { return }
            note(["kind": "tab", "tab": .string(tab.rawValue)])
        }
        page.other = { [weak self, weak page] number in
            guard let self, let page, isOpen(page) else { return }
            note(place("open", .init(projectID: pull.projectID, repository: pull.repository, number: number)))
        }
        page.changed = { [weak self] in
            guard let self else { return }
            note(place("changed", pull))
        }
        kept.append(page)
        // One with something unsent in it stays until that is sent or cleared.
        while kept.count > Self.keptPages, let oldest = kept.dropLast().firstIndex(where: { !$0.writing && $0 !== open }) {
            kept.remove(at: oldest).close()
        }
        return page
    }
    private func isOpen(_ page: PullRequestPage) -> Bool { !retired && gap != nil && page === open }
    private func place(_ kind: String, _ pull: PullRequestPage.Pull) -> JSONValue {
        ["kind": .string(kind), "projectId": .string(pull.projectID), "repository": .string(pull.repository), "number": .number(Double(pull.number))]
    }

    // MARK: Native → page

    private func note(_ note: JSONValue) {
        guard !retired, ready else { return }
        output(.push(channel: "pullRequests", note))
    }

    var context: JSONValue {
        var context: [String: JSONValue] = [
            "appearance": .string(appearance.name), "locale": .string(Locale.current.identifier(.bcp47)),
            "active": .bool(shown && looking),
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
                self?.setAppearance(dark ? "dark" : "light", surface: PageAssets.surface(in: view.effectiveAppearance))
            }
        }
        host.load()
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
        // Refresh, in the list's menu, is the open pull request's as well.
        if method == "githubInbox.list", params["forceRefresh"] == .bool(true), gap != nil { open?.load() }
        let backend = backend
        requests[id] = Task { [weak self] in
            let reply: JSONValue
            do {
                try VoiceGuard.check(method, params)
                guard let backend else { throw ChatRPCError(message: String(localized: "Connect to load pull requests.")) }
                let result = try await backend.rpc(method, params: params)
                if ["pullRequests.action", "pullRequests.editTitle"].contains(method) { self?.reload(params) }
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

    /// Something was done to a pull request from the page's own buttons.
    private func reload(_ params: JSONValue) {
        guard !retired, let number = params["number"]?.number, let project = params["projectId"]?.string else { return }
        kept.first { $0.pull.projectID == project && $0.pull.number == Int(number) }?.load()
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
        case "list":
            if let width = payload["width"]?.number, listWidth != width { listWidth = width }
        case "gap":
            guard let tab = payload["tab"]?.string.flatMap(Tab.init(rawValue:)), let url = payload["url"]?.string.flatMap(safeWebURL), url.scheme == "https",
                  let x = payload["x"]?.number, let y = payload["y"]?.number,
                  let width = payload["width"]?.number, let height = payload["height"]?.number,
                  let project = payload["projectId"]?.string, let repository = payload["repository"]?.string, let number = payload["number"]?.number else { return place(nil) }
            place(Gap(tab: tab, url: url, pull: .init(projectID: project, repository: repository, number: Int(number)),
                      frame: CGRect(x: x, y: y, width: width, height: height), covered: payload["covered"] == .bool(true)))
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
    static let pageURL = URL(string: "\(PageAssets.scheme)://page/PullRequestsPage.html")!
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
        config.setURLSchemeHandler(DevicePageAssets(), forURLScheme: PageAssets.scheme)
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

    func send(_ value: PageOutput) {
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
