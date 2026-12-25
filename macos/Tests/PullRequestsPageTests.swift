import AppKit
import Foundation
import Testing
import WebKit
@testable import Cascade

/// What the page asked of the backend, with answers a test sets.
private final class PullRequestsBackendFixture: PullRequestsBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [(method: String, params: JSONValue)] = []
    var calls: [(method: String, params: JSONValue)] { lock.withLock { _calls } }
    var answers: [String: JSONValue] = [:]
    var failure: ChatRPCError?

    func rpc(_ method: String, params: JSONValue) async throws -> JSONValue {
        lock.withLock { _calls.append((method, params)) }
        if let failure { throw failure }
        return answers[method] ?? .null
    }
}

private func project(_ id: String, repo: String = "o/r") -> Project {
    try! JSONDecoder().decode(Project.self, from: Data("""
    {"id":"\(id)","name":"\(id.uppercased())","repo":"\(repo)","workspace":"/tmp/\(id)","jiraProjectKey":"","mergeTransition":"","forwardWebhooks":true}
    """.utf8))
}

@MainActor private func eventually(_ what: String, _ condition: () -> Bool) async {
    for _ in 0..<200 where !condition() { try? await Task.sleep(for: .milliseconds(25)) }
    #expect(condition(), "never: \(what)")
}

@MainActor private func ready(_ model: PullRequestsViewModel) {
    model.receive(message: ["kind": "event", "name": "ready", "payload": [:]])
}

@MainActor @Test func thePullRequestsPageReadsOnlyWhileSomeoneLooksAtIt() {
    var sent: [ChatPageOutput] = []
    let model = PullRequestsViewModel(output: { sent.append($0) })
    model.updateProjects([project("p"), project("folder", repo: "")])
    #expect(sent.isEmpty, "nothing goes before the page is up")
    ready(model)
    #expect(model.context["active"] == .bool(false))
    #expect(model.context["projects"] == [["id": "p", "name": "P", "cwd": "/tmp/p"]], "only those with a repository")
    model.looking = true
    model.attend()
    #expect(!sent.contains(.push(channel: "pullRequests", ["kind": "look"])), "off screen a look reads nothing")
    model.shown = true
    #expect(sent.last == .push(channel: "context", model.context) && model.context["active"] == .bool(true))
    model.attend()
    #expect(sent.last == .push(channel: "pullRequests", ["kind": "look"]))
    model.synced()
    #expect(sent.last == .push(channel: "pullRequests", ["kind": "synced"]))
}

@MainActor @Test func aFilterAskedForBeforeThePageIsUpWaitsForIt() {
    var sent: [ChatPageOutput] = []
    let model = PullRequestsViewModel(output: { sent.append($0) })
    model.show(.assigned, project: "p")
    #expect(sent.isEmpty)
    ready(model)
    #expect(sent.last == .push(channel: "pullRequests", ["kind": "show", "involvement": "assigned", "projectId": "p"]))
}

@MainActor @Test func aTabPickedWhileAnOverviewTotalWaitsKeepsItsProject() {
    var sent: [ChatPageOutput] = []
    let model = PullRequestsViewModel(output: { sent.append($0) })
    model.show(.authored, project: "p")
    model.select(.assigned)
    ready(model)
    #expect(model.filter == .assigned)
    #expect(sent.last == .push(channel: "pullRequests", ["kind": "show", "involvement": "assigned", "projectId": "p"]))
}

@MainActor @Test func aTabChosenIsAskedOfThePageAndKeptUntilItSaysSo() {
    var sent: [ChatPageOutput] = []
    let model = PullRequestsViewModel(output: { sent.append($0) })
    func said(_ name: String, _ payload: JSONValue) { model.receive(message: ["kind": "event", "name": .string(name), "payload": payload]) }
    ready(model)
    #expect(model.filter == .everything && model.counts.isEmpty)
    said("involvement", ["involvement": "authored"])
    #expect(model.filter == .authored, "the page kept it from the last launch")
    said("involvementCounts", ["everything": 3, "authored": 1, "assigned": 2])
    #expect(model.counts == [.everything: 3, .authored: 1, .assigned: 2])
    said("involvementCounts", [:])
    #expect(model.counts.isEmpty, "a list not read yet has none")
    model.select(.assigned)
    #expect(model.filter == .assigned, "the thumb moves with the click")
    #expect(sent.last == .push(channel: "pullRequests", ["kind": "involve", "involvement": "assigned"]))
    said("involvement", ["involvement": "authored"])
    #expect(model.filter == .assigned, "said before the click reached the page")
    said("involvement", ["involvement": "assigned"])
    said("involvement", ["involvement": "everything"])
    #expect(model.filter == .everything, "the page's own change")
    model.show(.authored, project: nil)
    #expect(model.filter == .authored, "an Overview total's")
}

@MainActor @Test(.timeLimit(.minutes(1))) func thePagesRequestsGoToTheBackendAndItsFailuresComeBackWithTheirReason() async {
    var sent: [ChatPageOutput] = []
    let model = PullRequestsViewModel(output: { sent.append($0) })
    let backend = PullRequestsBackendFixture()
    backend.answers["pullRequests.detail"] = ["number": 7]
    model.connect(backend); ready(model)
    model.receive(message: ["kind": "request", "id": "1", "method": "pullRequests.detail", "params": ["number": 7]])
    await eventually("the answer") { sent.contains(.reply(id: "1", ["ok": true, "result": ["number": 7]])) }
    backend.failure = ChatRPCError(message: "no gh", code: "gh-not-installed")
    model.receive(message: ["kind": "request", "id": "2", "method": "githubInbox.list"])
    await eventually("the failure") { sent.contains(.reply(id: "2", ChatRPCError(message: "no gh", code: "gh-not-installed").reply)) }
    model.receive(message: ["kind": "request", "id": "3", "method": "orchestration.dispatchCommand"])
    #expect(sent.last == .reply(id: "3", ChatRPCError(message: "Unknown method: orchestration.dispatchCommand", code: "unavailable").reply))
    #expect(backend.calls.map(\.method) == ["pullRequests.detail", "githubInbox.list"])
}

@MainActor @Test func thePageMayAskForAnAgentOnlyInAProjectItLists() {
    let model = PullRequestsViewModel(output: { _ in })
    var actions: [PullRequestsViewModel.Action] = []
    model.onAction = { actions.append($0) }
    model.updateProjects([project("p")]); ready(model)
    func ask(_ project: String, _ url: String, prompt: JSONValue? = nil) {
        var payload: [String: JSONValue] = ["projectId": .string(project), "url": .string(url), "title": "Fix findings"]
        payload["prompt"] = prompt
        model.receive(message: ["kind": "event", "name": "startSession", "payload": .object(payload)])
    }
    let url = "https://github.com/o/r/pull/7"
    ask("other", url); ask("p", "javascript:alert(1)")
    #expect(actions.isEmpty)
    ask("p", url, prompt: "Fix it")
    #expect(actions == [.agent(.init(projectID: "p", url: url, title: "Fix findings", prompt: "Fix it"))])
    model.receive(message: ["kind": "event", "name": "openLink", "payload": ["url": "file:///etc/passwd"]])
    #expect(actions.count == 1)
}

@MainActor @Test func aRetiredPullRequestsPageSaysAndDoesNothing() {
    var sent: [ChatPageOutput] = []
    let model = PullRequestsViewModel(output: { sent.append($0) })
    ready(model)
    model.retire(); sent = []
    model.shown = true; model.looking = true; model.attend(); model.synced()
    model.show(.authored, project: nil); model.updateProjects([project("p")]); model.connect(PullRequestsBackendFixture())
    model.receive(message: ["kind": "request", "id": "1", "method": "githubInbox.list"])
    #expect(sent.isEmpty && model.webView == nil)
}

@MainActor @Test func whatChangesAPullRequestIsNeverVoiceControlsOwnDoing() {
    for method in ["pullRequests.action", "pullRequests.comment", "pullRequests.editTitle"] {
        #expect(VoiceGuard.changesPullRequest(method))
    }
    #expect(!VoiceGuard.changesPullRequest("pullRequests.detail") && !VoiceGuard.changesPullRequest("githubInbox.list"))
}

/// The tab chosen is known at launch, before the page is opened: the sidebar counts by it.
@MainActor @Test func theChosenTabIsKeptForTheSidebarsNumber() throws {
    let suite = "cascade-pull-requests-test-\(UUID().uuidString)"
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let model = PullRequestsViewModel(preferences: preferences, output: { _ in })
    #expect(model.filter == .everything)
    model.select(.assigned)
    #expect(PullRequestsViewModel(preferences: preferences, output: { _ in }).filter == .assigned)
}

/// An open pull request's tabs are GitHub's pages, in the gap the page tells of.
@MainActor @Test func anOpenPullRequestsTabsAreGitHubsOwnPages() async throws {
    let pull = try #require(URL(string: "https://github.invalid/o/r/pull/7"))
    #expect(PullRequestsViewModel.address(of: pull, .summary, signedIn: true) == pull)
    #expect(PullRequestsViewModel.address(of: pull, .changes, signedIn: true).absoluteString == "https://github.invalid/o/r/pull/7/files")
    let login = try #require(URLComponents(url: PullRequestsViewModel.address(of: pull, .changes, signedIn: false), resolvingAgainstBaseURL: false))
    #expect(login.path == "/login" && login.queryItems == [URLQueryItem(name: "return_to", value: "/o/r/pull/7/files")])

    let model = PullRequestsViewModel(session: { _ in .distantFuture }, output: { _ in })
    ready(model)
    model.shown = true
    #expect(model.gitHub == nil, "GitHub is asked for nothing until a pull request is opened")
    gap(model, 7)
    let page = try #require(model.gitHub)
    await eventually("GitHub's page made") { page.webView != nil }
    #expect(page.dialogs.active)
    gap(model, 7, tab: "changes")
    let files = try #require(model.gitHub)
    await eventually("the other tab's page made") { files.webView != nil }
    #expect(files !== page && files.dialogs.active && !page.dialogs.active)

    // GitHub's page lies under ours, in the gap; the pointer there is its, but for a menu of ours over it.
    let ours = WKWebView(), gitHub = try #require(page.webView), other = try #require(files.webView)
    let view = PullRequestsPagesView(frame: NSRect(x: 0, y: 0, width: 500, height: 400))
    let parent = NSView(frame: view.frame)
    parent.addSubview(view)
    func hit(_ x: Double, _ y: Double) -> NSView? { view.hitTest(NSPoint(x: x, y: 400 - y)) }
    func show() { view.show(page: ours, gitHub: model.gitHub?.webView, kept: model.gitHubViews, gap: model.gap) }
    gap(model, 7)
    show()
    #expect(model.gitHub === page && view.subviews.last === ours && ours.frame == view.bounds)
    #expect(gitHub.frame == NSRect(x: 100, y: 50, width: 300, height: 200) && !gitHub.isHidden)
    #expect(other.superview === view && other.isHidden && other.frame == gitHub.frame, "the other tab's is ready behind it")
    #expect(hit(150, 60)?.isDescendant(of: gitHub) == true && hit(150, 40)?.isDescendant(of: ours) == true)
    gap(model, 7, covered: true)
    show()
    #expect(hit(150, 60)?.isDescendant(of: ours) == true && !gitHub.isHidden)

    // Left and come back to, it is as it was; another pull request has pages of its own.
    gap(model, nil)
    show()
    #expect(gitHub.isHidden && !page.dialogs.active && model.gitHub === page)
    gap(model, 8)
    #expect(model.gitHub !== page && page.webView != nil, "the last few are kept, with what is written in them")
    gap(model, 9); gap(model, 10); gap(model, 11)
    await eventually("and no more than that") { page.webView == nil }
    show()
    #expect(gitHub.superview == nil)
    let last = try #require(model.gitHub)
    model.retire()
    #expect(model.gitHub == nil && model.gap == nil && model.gitHubViews.isEmpty && last.webView == nil)
    gap(model, 9)
    #expect(model.gitHub == nil)
}

/// Only the pages last opened are kept, but one with a comment begun in it stays, and the next oldest goes
/// in its place. Sent or cleared, it goes as any other.
@MainActor @Test(.timeLimit(.minutes(1))) func aPullRequestsPageBeingWrittenInIsNotDroppedToMakeRoom() async throws {
    let model = PullRequestsViewModel(session: { _ in .distantFuture }, output: { _ in })
    ready(model)
    model.shown = true
    func opened(_ number: Int) async throws -> BrowserPage {
        gap(model, number)
        let page = try #require(model.gitHub)
        await eventually("\(number)'s page made") { page.webView != nil }
        return page
    }
    /// GitHub's page as it stands, with `text` in its comment box, and one put away that GitHub filled.
    func stands(with text: String, in page: BrowserPage, _ number: Int) async throws {
        let view = try #require(page.webView)
        page.mayGo = { _, _ in true }
        view.stopLoading()
        view.loadHTMLString("<textarea>\(text)</textarea><textarea hidden>As it was</textarea>", baseURL: URL(string: "https://github.invalid/o/r/pull/\(number)"))
        for _ in 0..<200 {
            if try await view.evaluateJavaScript("document.querySelector('textarea')?.value ?? 'none'") as? String == text, !view.isLoading { break }
            try await Task.sleep(for: .milliseconds(25))
        }
    }
    let draft = try await opened(7), view = try #require(draft.webView)
    try await stands(with: "Half a thought", in: draft, 7)
    let empty = try await opened(8)
    try await stands(with: "", in: empty, 8)
    for number in 9...11 { _ = try await opened(number) }
    await eventually("the oldest with nothing begun in it gone") { empty.webView == nil }
    // They go one at a time, each asked first whether something is being written in it.
    await eventually("only the last few kept") { model.gitHubViews.count == PullRequestsViewModel.keptPages }
    #expect(draft.webView === view)
    #expect(try await view.evaluateJavaScript("document.querySelector('textarea').value") as? String == "Half a thought")

    gap(model, 7)
    #expect(model.gitHub === draft, "come back to, it is the same page")
    // Its box put away with what was typed in it.
    _ = try await view.evaluateJavaScript("{ const box = document.querySelector('textarea'); box.value += ', and more'; box.hidden = true }")
    let next = try await opened(12)
    for number in 13...15 { _ = try await opened(number) }
    await eventually("the next oldest gone") { next.webView == nil }
    #expect(draft.webView === view, "what is in a box put away is not lost either")

    _ = try await view.evaluateJavaScript("document.querySelector('textarea').value = ''")
    for number in 16...19 { _ = try await opened(number) }
    await eventually("nothing in it, it goes in its turn") { draft.webView == nil }
    await eventually("only the last few kept") { model.gitHubViews.count == PullRequestsViewModel.keptPages }
    model.retire()
}

/// The page says where an open pull request's tab is; no number, that none is open.
@MainActor private func gap(_ model: PullRequestsViewModel, _ number: Int?, tab: String = "summary", covered: Bool = false) {
    model.receive(message: ["kind": "event", "name": "gap", "payload": number.map {
        ["tab": .string(tab), "url": .string("https://github.invalid/o/r/pull/\($0)"), "x": 100, "y": 50, "width": 300, "height": 200, "covered": .bool(covered)]
    } ?? [:]])
}

/// Opening a pull request loads GitHub's pages of it ahead, but not signed out, nor for one passed by.
@MainActor @Test func gitHubsPagesAreLoadedAheadOfTheTabs() async throws {
    var signedIn = false
    let model = PullRequestsViewModel(session: { _ in signedIn ? .distantFuture : nil }, output: { _ in })
    model.gitHubOrigin = "https://github.invalid"
    ready(model)
    model.shown = true
    func open(_ number: Int) {
        model.receive(message: ["kind": "request", "id": .string("r\(number)"), "method": "pullRequests.detail",
                                "params": ["projectId": "p", "repository": "O/r", "number": .number(Double(number))]])
    }
    open(7)
    try await Task.sleep(for: .milliseconds(1000))
    #expect(model.gitHubViews.isEmpty, "signed out")
    signedIn = true
    open(7); open(8)
    await eventually("both pages loaded ahead") { model.gitHubViews.count == 2 }
    #expect(model.gap == nil && model.gitHub == nil)
    // The one it is, however it is spelled: no third is made.
    gap(model, 8)
    gap(model, 8, tab: "changes")
    #expect(model.gitHub != nil)
    try await Task.sleep(for: .milliseconds(300))
    #expect(model.gitHubViews.count == 2)
    model.retire()
}

/// Signed out of GitHub's web pages the tabs are the page's own, from `gh`; signed in, there or in any web
/// page of the app's, they are GitHub's, until the sign-in ends.
@MainActor @Test(.timeLimit(.minutes(1))) func theTabsAreGitHubsPagesOnlyWhileSignedIn() async throws {
    var session: Date?, contexts: [Bool] = []
    let model = PullRequestsViewModel(session: { _ in session }, output: {
        if case .push("context", let context) = $0, case .bool(let pages)? = context["gitHubPages"] { contexts.append(pages) }
    })
    model.gitHubOrigin = "https://github.invalid"
    ready(model)
    model.shown = true
    func settle() async throws { try await Task.sleep(for: .milliseconds(200)) }
    try await settle()
    #expect(!model.gitHubPages && contexts.last == false)

    // Sign In shows GitHub's page, which asks; the tab left before the end is the page's own again.
    model.receive(message: ["kind": "event", "name": "signIn"])
    #expect(model.gitHubPages && contexts.last == true)
    gap(model, 7)
    let asking = try #require(model.gitHub)
    await eventually("the sign-in") { asking.webView != nil }
    try await settle()
    #expect(model.gitHubPages, "it is still asking")
    gap(model, nil)
    await eventually("given up") { !model.gitHubPages && contexts.last == false }
    #expect(model.gitHubViews.isEmpty && asking.webView == nil)

    // Signed in anywhere in the app.
    session = .distantFuture
    model.attend()
    await eventually("signed in") { model.gitHubPages && contexts.last == true }
    gap(model, 7)
    let page = try #require(model.gitHub)
    await eventually("the page made") { page.webView != nil }
    let view = try #require(page.webView)

    // The sign-in gone, what is being written there stays until the person leaves it.
    func stands(_ html: String, in page: BrowserPage, _ path: String) async throws {
        let view = try #require(page.webView)
        page.mayGo = { _, _ in true }
        view.stopLoading()
        view.loadHTMLString(html + "<p id='\(path.count)\(html.count)'>", baseURL: URL(string: "https://github.invalid/o/r/pull/" + path))
        // One that ends the sign-in is closed as it loads.
        for _ in 0..<200 where page.webView === view {
            if (try? await view.evaluateJavaScript("!!document.getElementById('\(path.count)\(html.count)')")) as? Bool == true { break }
            try await Task.sleep(for: .milliseconds(25))
        }
    }
    let writing = "<title>a</title><meta name=user-login content=ann><textarea>Half a thought</textarea>"
    try await stands(writing, in: page, "7")
    session = nil
    model.attend(); try await settle()
    #expect(model.gitHubPages && page.webView != nil)
    gap(model, nil)
    await eventually("signed out") { !model.gitHubPages }
    #expect(page.webView === view && model.gitHubViews.isEmpty, "held, out of sight")

    // Sign In asks in that tab, and once signed in what was being written is there again.
    model.receive(message: ["kind": "event", "name": "signIn"])
    gap(model, 7)
    let login = try #require(model.gitHub)
    #expect(login !== page)
    await eventually("the sign-in again") { login.webView != nil }
    session = Date(timeIntervalSinceNow: 500)
    model.attend()
    await eventually("the half thought back") { model.gitHub === page && login.webView == nil }
    #expect(page.webView === view && model.gitHubPages)

    // The sign-in ends with the other tab on screen: what waits in this one is held too.
    gap(model, 7, tab: "changes")
    let changes = try #require(model.gitHub)
    await eventually("Changes made") { changes.webView != nil }
    session = nil
    model.attend()
    await eventually("the tabs the page's own") { !model.gitHubPages }
    #expect(page.webView === view && changes.webView == nil)

    // A page that names nobody: GitHub ended the sign-in its cookie still stands for. It is noticed when the
    // page loads again as it was, by its address and its title.
    session = Date(timeIntervalSinceNow: 1000)
    model.attend()
    await eventually("signed in again") { model.gitHubPages }
    gap(model, 8)
    let other = try #require(model.gitHub)
    await eventually("the other page made") { other.webView != nil }
    try await stands("<title>b</title><meta name=user-login content=ann>", in: other, "8")
    try await settle()
    #expect(model.gitHubPages)
    try await stands("<title>b</title><meta name=user-login content=''>", in: other, "8")
    await eventually("the page's own tabs") { !model.gitHubPages && model.gap == nil }
    model.attend(); try await settle()
    #expect(!model.gitHubPages, "the same sign-in is not tried again")
    session = Date(timeIntervalSinceNow: 2000)
    model.attend()
    await eventually("a new one is") { model.gitHubPages }
    model.retire()
    #expect(page.webView == nil)
}

/// A link in GitHub's page to the pull request's other one opens the other tab there; any other, the browser.
@MainActor @Test(.timeLimit(.minutes(1))) func aLinkToThePullRequestsOtherPageOpensItsTab() async throws {
    var pushed: [JSONValue] = [], opened: [URL] = []
    let model = PullRequestsViewModel(session: { _ in .distantFuture }, output: { if case .push("pullRequests", let note) = $0 { pushed.append(note) } })
    model.onAction = { if case .openLink(let url) = $0 { opened.append(url) } }
    ready(model)
    model.shown = true
    gap(model, 7, tab: "changes"); gap(model, 7)
    await eventually("both pages made") { model.gitHubViews.count == 2 }
    let page = try #require(model.gitHub)
    let pull = "https://github.invalid/o/r/pull/7"
    let view = try #require(page.webView)
    view.stopLoading()
    view.loadHTMLString("<a id=files href='\(pull)/files#x'>x</a><a id=ann href='/ann'>ann</a>", baseURL: URL(string: pull))
    func press(_ id: String) async throws {
        for _ in 0..<200 {
            if try await view.evaluateJavaScript("!!document.getElementById('\(id)')") as? Bool == true { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        _ = try await view.evaluateJavaScript("document.getElementById('\(id)').click(); true")
    }
    try await press("ann")
    await eventually("the browser") { opened.map(\.path) == ["/ann"] }
    #expect(pushed.isEmpty)
    try await press("files")
    await eventually("the other tab") { pushed == [["kind": "tab", "tab": "changes"]] }
    #expect(opened.count == 1 && model.gitHub === page, "the page turns the tab, and says so")
    // One not on screen turns nothing.
    gap(model, nil)
    try await press("files")
    try await Task.sleep(for: .milliseconds(200))
    #expect(pushed.count == 1)
    model.retire()
}

/// GitHub's page is loaded again for new commits and by Refresh, but never over what is being written.
@MainActor @Test(.timeLimit(.minutes(1))) func gitHubsPageIsLoadedAgainWhenThePullRequestChanges() async throws {
    let backend = PullRequestsBackendFixture()
    let model = PullRequestsViewModel(session: { _ in .distantFuture }, output: { _ in })
    model.gitHubOrigin = "https://github.invalid"
    ready(model)
    model.connect(backend)
    model.shown = true
    var asked = 0
    func ask(_ method: String, _ params: JSONValue) {
        asked += 1
        model.receive(message: ["kind": "request", "id": .string("r\(asked)"), "method": .string(method), "params": params])
    }
    func detail(_ commit: String) {
        backend.answers["pullRequests.detail"] = ["commits": [["oid": "first"], ["oid": .string(commit)]]]
        ask("pullRequests.detail", ["projectId": "p", "repository": "o/r", "number": 7])
    }
    detail("a")
    gap(model, 7)
    let page = try #require(model.gitHub)
    await eventually("the page made") { page.webView != nil }
    let view = try #require(page.webView)
    var loads = 0
    /// GitHub's page as it stands, with `text` in its comment box; what loads it again is counted, and goes nowhere.
    func stands(with text: String) async throws {
        page.mayGo = { _, _ in true }
        view.stopLoading()
        view.loadHTMLString("<textarea>\(text)</textarea>", baseURL: URL(string: "https://github.invalid/o/r/pull/7"))
        for _ in 0..<200 {
            if try await view.evaluateJavaScript("document.querySelector('textarea')?.value ?? 'none'") as? String == text, !view.isLoading { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        loads = 0
        page.mayGo = { _, _ in loads += 1; return false }
    }
    func settle() async throws { try await Task.sleep(for: .milliseconds(400)) }
    try await stands(with: "")
    detail("a"); try await settle()
    #expect(loads == 0, "nothing new")
    detail("b"); try await settle()
    #expect(loads == 0, "not under someone's eyes")
    gap(model, nil)
    await eventually("loaded again for a new commit") { loads == 1 }
    ask("githubInbox.list", ["forceRefresh": true])
    await eventually("loaded again by Refresh") { loads == 2 }
    ask("githubInbox.list", [:]); try await settle()
    #expect(loads == 2, "a read of the list alone is no Refresh")
    try await stands(with: "Half a thought")
    detail("c"); ask("githubInbox.list", ["forceRefresh": true]); try await settle()
    #expect(loads == 0, "something is being written")
    gap(model, 7)
    _ = try await view.evaluateJavaScript("document.querySelector('textarea').value = ''")
    try await settle()
    #expect(loads == 0 && model.gitHub === page, "nor under someone's eyes once it is sent")
    gap(model, nil)
    await eventually("loaded again once it is left with nothing in it") { loads == 1 }
    gap(model, 7); gap(model, nil); try await settle()
    #expect(loads == 1, "and only once")
    model.retire()
}

/// GitHub's page keeps to the pull request: its links out open in the browser, signing in is left be.
@Test func gitHubsPageStaysOnThePullRequest() throws {
    let pull = try #require(URL(string: "https://github.com/o/r/pull/7"))
    func step(_ to: String, on tab: GitHubPullPage.Tab = .changes, from: String? = "https://github.com/o/r/pull/7/files", link: Bool = true) -> GitHubPullPage.Step {
        GitHubPullPage(pull: pull, tab: tab).step(to: URL(string: to)!, from: from.flatMap(URL.init(string:)), link: link)
    }
    for files in ["files?w=1#diff-1", "changes/abc..def", "commits/abc", "files/abc"] {
        #expect(step("https://github.com/o/r/pull/7/\(files)") == .stay, "\(files)")
        #expect(step("https://github.com/o/r/pull/7/\(files)", on: .summary, from: pull.absoluteString) == .other, "\(files)")
    }
    for conversation in ["", "/", "#issuecomment-1", "?a=b"] {
        #expect(step("https://github.com/O/R/pull/7\(conversation)", on: .summary, from: pull.absoluteString) == .stay, "\(conversation)")
        #expect(step("https://github.com/o/r/pull/7\(conversation)") == .other, "\(conversation)")
    }
    for outside in ["https://github.com/o/r", "https://github.com/o/r/pull/7/checks", "https://github.com/o/r/pull/71",
                    "https://github.com/o/r/pull/71/files", "https://github.com/ann", "https://evil.example/o/r/pull/7/files"] {
        #expect(step(outside) == .browser && step(outside, on: .summary, from: pull.absoluteString) == .browser, "\(outside)")
    }
    #expect(step("https://github.com/o/r/pull/7#review-1", link: false) == .other, "a review sent lands on the conversation")
    let login = "https://github.com/login?return_to=x"
    #expect(step("https://github.com/sessions/two-factor/sms", from: login) == .stay, "a link of the sign-in is followed")
    #expect(step("https://sso.example/saml", from: login, link: false) == .stay)
    #expect(step("https://github.com/", from: login, link: false) == .start)
    #expect(step(pull.absoluteString, from: login, link: false) == .start, "signed in for the files, it goes on to them")
    #expect(step(login, from: nil, link: false) == .stay)
}

/// What the script does to a page laid out as GitHub's is: only what is reviewed is drawn, and a link out
/// asks for a window of its own.
@MainActor @Test(.timeLimit(.minutes(1))) func gitHubsPageDrawsOnlyWhatIsReviewed() async throws {
    let pull = try #require(URL(string: "https://github.com/o/r/pull/7"))
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .nonPersistent()
    GitHubPullPage(pull: pull, tab: .changes).attach(to: configuration)
    let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
    view.loadHTMLString("""
        <header role="banner" class="out">GitHub</header><div id="partial-discussion-header" class="out">Title</div>
        <div class="prc-PageHeader-PageHeader-x out"><h1>Title</h1></div>
        <div class="prc-PageHeader-PageHeader-x prHeader__a"><div class="prTitleArea__b out">Title</div><button class="in">Submit review</button></div>
        <nav class="out" aria-label="Pull request tabs"><a href="/o/r/pull/7/commits">Commits</a></nav>
        <div class="FilesToolbarStickyHeader__c in" style="--toolbar-height: 60px; --header-height: 107px">
        <div id="bar" class="updatedHeaderToolbar__d" style="--sticky-header-extra-offset: 48px; position: relative; top: var(--sticky-header-extra-offset)">All commits</div>
        <div id="name" style="position: relative; top: var(--header-height)">Basket.swift</div></div><div id="files" class="in">
        <a id="away" href="/ann">ann</a><a id="here" href="/o/r/pull/7/files#x">x</a></div><footer class="footer out">Terms</footer>
        """, baseURL: pull.appending(path: "files"))
    var drawn: String?
    for _ in 0..<200 where drawn == nil {
        try await Task.sleep(for: .milliseconds(25))
        drawn = try? await view.callAsyncJavaScript("""
            if (!document.querySelector('footer')) return null;
            const shown = (name) => [...document.querySelectorAll('.' + name)].map((element) => element.offsetHeight > 0).join();
            addEventListener('click', (event) => event.preventDefault());
            for (const id of ['away', 'here']) document.getElementById(id).click();
            return [shown('out'), shown('in'), document.getElementById('away').target, document.getElementById('here').target,
              getComputedStyle(document.getElementById('bar')).top, getComputedStyle(document.getElementById('name')).top].join('|');
            """, arguments: [:], in: nil, contentWorld: .page) as? String
    }
    #expect(drawn == "false,false,false,false,false,false|true,true,true|_blank||0px|59px", "with no room left for the title")
}

/// The built page in a real web view: it comes up, reads its list through the app and draws it.
@MainActor @Test(.timeLimit(.minutes(1))) func theBuiltPageListsAProjectsPullRequests() async throws {
    ChatPageAssets.useBuiltPage()
    let backend = PullRequestsBackendFixture()
    backend.answers["githubInbox.list"] = [
        "viewer": "me", "errors": [], "rateLimit": .null, "reviewRequestedCount": 0, "reviewRequestedCountIncomplete": false,
        "repositoryBatches": [["repository": "o/r", "projectIds": ["p"], "truncatedPullRequests": false, "truncatedIssues": false, "fetchedAt": "2026-12-02T10:00:00Z"]],
        "items": [[
            "kind": "pullRequest", "projectId": "p", "projectTitle": "P", "repository": "o/r", "number": 7, "title": "Mend the hinge",
            "url": "https://github.com/o/r/pull/7", "author": .null, "headBranch": "fix", "baseBranch": "main", "state": "open",
            "isDraft": false, "additions": 1, "deletions": 0, "createdAt": "2026-12-01T10:00:00Z", "updatedAt": "2026-12-02T10:00:00Z",
            "reviewDecision": .null, "viewerReviewRequested": false, "isPinned": false,
            "projectContexts": [["projectId": "p", "projectTitle": "P", "isPinned": false]], "mergeability": "mergeable", "stack": .null,
            "labels": [], "commentCount": 0, "assignees": [], "viewerInvolvement": ["authored": false, "assigned": false, "involved": true],
        ]],
    ]
    let model = PullRequestsViewModel()
    model.updateProjects([project("p")]); model.connect(backend)
    model.looking = true
    model.shown = true
    let webView = try #require(model.webView)
    // The page lays its list out by its size, as any page: give it one, in a window.
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    webView.frame = NSRect(x: 0, y: 0, width: 1000, height: 700)
    window.contentView?.addSubview(webView)
    await eventually("the page's read of the list") { backend.calls.contains { $0.method == "githubInbox.list" } }
    #expect(backend.calls.first { $0.method == "githubInbox.list" }?.params["look"] == .bool(true))
    var body = ""
    for _ in 0..<200 where !body.contains("Mend the hinge") {
        body = try await webView.evaluateJavaScript("document.body.innerText") as? String ?? ""
        try await Task.sleep(for: .milliseconds(25))
    }
    #expect(body.contains("Mend the hinge") && !body.contains("Code review"), "\(body)")
    for _ in 0..<200 {
        if try await webView.evaluateJavaScript("document.querySelectorAll('.cascade-pull-requests section').length") as? Int == 2 { break }
        try await Task.sleep(for: .milliseconds(25))
    }
    // The app's tabs stand over the list's column, in the room the page leaves; an open pull request's are
    // on their line, under a rule on the search field's, from the divider on.
    let laid = try await webView.callAsyncJavaScript("""
        const list = document.querySelector('.\\\\@container\\\\/list').closest('section'), detail = list.nextElementSibling;
        const bar = document.createElement('div');
        bar.className = '@container/topbar';
        bar.innerHTML = '<div class="flex min-h-12"><div role="radiogroup"><button aria-checked="true">Summary</button></div></div>';
        detail.prepend(bar);
        const box = (element) => element.getBoundingClientRect(), pill = box(bar.querySelector('[role=radiogroup]'));
        const laid = { width: box(list).width, room: box(list.firstElementChild).top, divider: box(list).right, pillTop: pill.top,
          pillHeight: pill.height, pillLeft: pill.left, barLeft: box(bar).left, barBottom: box(bar).bottom };
        bar.remove();
        return laid;
        """, arguments: [:], in: nil, contentWorld: .page)
    let lines = try #require(laid.flatMap { JSONValue(foundation: $0) })
    func line(_ name: String) throws -> Double { try #require(lines[name]?.number) }
    await eventually("the list's width") { model.listWidth.map { abs($0 - ((try? line("width")) ?? 0)) < 1 } == true }
    #expect(try line("width") >= 304 && line("room") == 61 && line("pillTop") == 12 && line("pillHeight") == 36, "\(lines)")
    #expect(try line("barLeft") == line("divider") && line("barBottom") == 61 && line("pillLeft") == line("divider") + 24, "\(lines)")
    // The app's tabs: each one's count, and the list under the one chosen.
    await eventually("the counts") { model.counts == [.everything: 1, .authored: 0, .assigned: 0] }
    #expect(model.filter == .everything)
    model.select(.assigned)
    for _ in 0..<200 where body.contains("Mend the hinge") {
        body = try await webView.evaluateJavaScript("document.body.innerText") as? String ?? ""
        try await Task.sleep(for: .milliseconds(25))
    }
    #expect(!body.contains("Mend the hinge") && model.filter == .assigned)
    model.select(.everything)
    // The open pull request's tabs have one thumb, which slides from the tab left to the one chosen.
    let slide = try await webView.callAsyncJavaScript("""
        const page = document.querySelector('.cascade-pull-requests'), bar = document.createElement('div');
        bar.className = '@container/topbar';
        bar.innerHTML = '<div role="radiogroup" style="width: max-content"><button aria-checked="true">Summary</button><button aria-checked="false">Changes</button></div>';
        page.prepend(bar);
        const group = bar.firstChild, [from, to] = group.children;
        const left = () => parseFloat(getComputedStyle(group, '::before').left);
        // Synara holds transitions until the frame after a theme change, which a page on no screen never draws.
        document.documentElement.classList.remove('no-transitions');
        const start = left();
        from.setAttribute('aria-checked', 'false'); to.setAttribute('aria-checked', 'true');
        left();
        // Set by hand: a window on no screen runs no animation.
        const slides = group.getAnimations({ subtree: true }).filter((slide) => slide.effect.pseudoElement === '::before');
        for (const slide of slides) { slide.pause(); slide.currentTime = 40; }
        const between = left();
        for (const slide of slides) slide.finish();
        const moved = { start, between, end: left(), from: from.offsetLeft, to: to.offsetLeft };
        bar.remove();
        return moved;
        """, arguments: [:], in: nil, contentWorld: .page)
    let moved = try #require(slide.flatMap { JSONValue(foundation: $0) })
    func place(_ name: String) throws -> Double { try #require(moved[name]?.number) }
    #expect(try abs(place("start") - place("from")) < 1 && abs(place("end") - place("to")) < 1, "\(moved)")
    #expect(try place("between") > place("from") + 1 && place("between") < place("to") - 1, "it slides: \(moved)")
    // Nothing of the page paints over the gap a tab leaves for GitHub's page.
    let painted = try await webView.callAsyncJavaScript("""
        const detail = document.createElement('div');
        detail.className = 'app-content-surface';
        detail.innerHTML = '<div data-github-gap="changes"></div>';
        document.querySelector('.cascade-pull-requests').append(detail);
        const painted = [];
        for (let element = detail.firstChild; element; element = element.parentElement) {
          const { backgroundColor, backgroundImage } = getComputedStyle(element);
          if (backgroundColor !== 'rgba(0, 0, 0, 0)' || backgroundImage !== 'none') painted.push(`${element.tagName}.${element.className}: ${backgroundColor} ${backgroundImage}`);
        }
        detail.remove();
        return painted.join('; ');
        """, arguments: [:], in: nil, contentWorld: .page) as? String
    #expect(painted == "")
    #expect(model.failure == nil)
    model.retire()
}
