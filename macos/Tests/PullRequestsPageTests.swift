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
    model.show(.reviewRequested, project: "p")
    #expect(sent.isEmpty)
    ready(model)
    #expect(sent.last == .push(channel: "pullRequests", ["kind": "show", "involvement": "reviewRequested", "projectId": "p"]))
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
    await eventually("the page's read of the list") { backend.calls.contains { $0.method == "githubInbox.list" } }
    #expect(backend.calls.first { $0.method == "githubInbox.list" }?.params["look"] == .bool(true))
    let webView = try #require(model.webView)
    // The page lays its list out by its size, as any page: give it one, in a window.
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    webView.frame = NSRect(x: 0, y: 0, width: 1000, height: 700)
    window.contentView?.addSubview(webView)
    var body = ""
    for _ in 0..<200 where !body.contains("Mend the hinge") {
        body = try await webView.evaluateJavaScript("document.body.innerText") as? String ?? ""
        try await Task.sleep(for: .milliseconds(25))
    }
    #expect(body.contains("Mend the hinge") && !body.contains("Code review"), "\(body)")
    #expect(model.failure == nil)
    model.retire()
}
