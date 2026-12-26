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
    var sent: [PageOutput] = []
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
    var sent: [PageOutput] = []
    let model = PullRequestsViewModel(output: { sent.append($0) })
    model.show(.assigned, project: "p")
    #expect(sent.isEmpty)
    ready(model)
    #expect(sent.last == .push(channel: "pullRequests", ["kind": "show", "involvement": "assigned", "projectId": "p"]))
}

@MainActor @Test func aTabPickedWhileAnOverviewTotalWaitsKeepsItsProject() {
    var sent: [PageOutput] = []
    let model = PullRequestsViewModel(output: { sent.append($0) })
    model.show(.authored, project: "p")
    model.select(.assigned)
    ready(model)
    #expect(model.filter == .assigned)
    #expect(sent.last == .push(channel: "pullRequests", ["kind": "show", "involvement": "assigned", "projectId": "p"]))
}

@MainActor @Test func aTabChosenIsAskedOfThePageAndKeptUntilItSaysSo() {
    var sent: [PageOutput] = []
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
    var sent: [PageOutput] = []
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
    var sent: [PageOutput] = []
    let model = PullRequestsViewModel(output: { sent.append($0) })
    ready(model)
    model.retire(); sent = []
    model.shown = true; model.looking = true; model.attend(); model.synced()
    model.show(.authored, project: nil); model.updateProjects([project("p")]); model.connect(PullRequestsBackendFixture())
    model.receive(message: ["kind": "request", "id": "1", "method": "githubInbox.list"])
    #expect(sent.isEmpty && model.webView == nil)
}

@MainActor @Test func whatChangesAPullRequestIsNeverVoiceControlsOwnDoing() {
    for method in ["pullRequests.action", "pullRequests.editTitle", "pullRequests.write", "pullRequests.upload"] {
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

/// The built page in a real web view: it comes up, reads its list through the app and draws it.
@MainActor @Test(.timeLimit(.minutes(1))) func theBuiltPageListsAProjectsPullRequests() async throws {
    PageAssets.useBuiltPage()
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
    // Nothing of the page paints over the gap a tab leaves for the app's view.
    let painted = try await webView.callAsyncJavaScript("""
        const detail = document.createElement('div');
        detail.className = 'app-content-surface';
        detail.innerHTML = '<div data-pull-request-gap="changes"></div>';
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
