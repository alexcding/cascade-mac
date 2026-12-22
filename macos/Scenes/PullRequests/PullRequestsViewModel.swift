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

    @ObservationIgnored var onAction: (Action) -> Void = { _ in }
    private(set) var retired = false
    /// The last error the page reported, or a failure to reach it.
    private(set) var failure: String?
    /// The page is up: it said it is ready, and has not gone since.
    private(set) var ready = false
    /// The tab chosen. The page keeps it from one launch to the next, and says it when it comes up.
    private(set) var filter: PullRequestsFilter = .everything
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
    init(output: ((ChatPageOutput) -> Void)? = nil) {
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
                self?.setAppearance(dark ? "dark" : "light", surface: ChatPageContext.surface(in: view.effectiveAppearance))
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
        let backend = backend
        requests[id] = Task { [weak self] in
            let reply: JSONValue
            do {
                try VoiceGuard.check(method, params)
                guard let backend else { throw ChatRPCError(message: String(localized: "Connect to load pull requests.")) }
                let result = try await backend.rpc(method, params: params)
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
            pushContext()
            if let ask = pendingShow { pendingShow = nil; note(ask) }
        case "openLink":
            guard let text = payload["url"]?.string, let url = URL(string: text),
                  ["http", "https", "mailto"].contains(url.scheme?.lowercased()) else { return }
            onAction(.openLink(url))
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
        if stopped { ready = false; asked = nil }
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
