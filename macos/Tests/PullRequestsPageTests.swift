import AppKit
import Foundation
import Testing
@testable import Cascade

/// What the backend answers of a pull request, as `pull_requests.rs` spells it.
enum PullRequestFixture {
    static func item(_ number: Int, title: String = "Mend the hinge", repository: String = "o/r", state: String = "open", authored: Bool = false, assigned: Bool = false,
                     created: String = "2026-12-01T10:00:00Z", updated: String = "2026-12-02T10:00:00Z", labels: [String] = [], projects: [String] = ["p"], pinned: [String] = [],
                     url: String? = nil) -> JSONValue {
        ["kind": "pullRequest", "projectId": .string(projects[0]), "projectTitle": .string(projects[0].uppercased()), "repository": .string(repository), "number": .number(Double(number)),
         "title": .string(title), "url": .string(url ?? "https://github.com/\(repository)/pull/\(number)"), "author": ["login": "ann"], "headBranch": "fix", "baseBranch": "main", "state": .string(state),
         "isDraft": false, "additions": 12, "deletions": 3, "createdAt": .string(created), "updatedAt": .string(updated), "reviewDecision": .null, "viewerReviewRequested": false,
         "isPinned": .bool(!pinned.isEmpty), "projectContexts": .array(projects.map { ["projectId": .string($0), "projectTitle": .string($0.uppercased()), "isPinned": .bool(pinned.contains($0))] }),
         "mergeability": "mergeable", "stack": .null, "labels": .array(labels.map { ["name": .string($0), "color": "ff0000"] }), "commentCount": 0, "assignees": [],
         "viewerInvolvement": ["authored": .bool(authored), "assigned": .bool(assigned), "involved": true]]
    }
    static func listed(_ number: Int, repository: String = "o/r", url: String? = nil) -> ListedPullRequest { try! item(number, repository: repository, url: url).decode() }
    static func listing(_ items: [JSONValue], truncated: Bool = false, errors: [JSONValue] = []) -> JSONValue {
        ["viewer": "me", "items": .array(items), "errors": .array(errors), "rateLimit": .null, "reviewRequestedCount": 0, "reviewRequestedCountIncomplete": false,
         "repositoryBatches": [["repository": "o/r", "projectIds": ["p"], "truncatedPullRequests": .bool(truncated), "truncatedIssues": false, "fetchedAt": "2026-12-02T10:00:00Z"]]]
    }
    static func detail(_ number: Int, _ more: [String: JSONValue] = [:]) -> JSONValue {
        var detail: [String: JSONValue] = [
            "projectId": "p", "projectTitle": "P", "repository": "o/r", "number": .number(Double(number)), "title": "Mend the hinge", "body": "", "url": .string("https://github.com/o/r/pull/\(number)"),
            "author": ["login": "ann"], "state": "open", "isDraft": false, "mergeability": "mergeable", "mergeStateStatus": "CLEAN", "reviewDecision": .null, "additions": 12, "deletions": 3,
            "headBranch": "fix", "baseBranch": "main", "createdAt": "2026-12-01T10:00:00Z", "checks": [], "comments": [], "commentsTruncated": false, "commentsIncomplete": false,
            "mergeCapabilities": ["merge": false, "squash": true, "rebase": true, "deleteBranchOnMerge": true], "stack": .null, "stackMetadataIncomplete": false,
        ]
        detail.merge(more) { $1 }
        return .object(detail)
    }
    static func stack(position: Int, _ entries: [[String: JSONValue]]) -> JSONValue {
        ["number": 3, "size": .number(Double(entries.count)), "position": .number(Double(position)), "baseBranch": "main", "entries": .array(entries.enumerated().map { index, more in
            var entry: [String: JSONValue] = ["position": .number(Double(index + 1)), "number": .number(Double(index + 5)), "title": .string("Part \(index + 1)"), "url": .string("https://github.com/o/r/pull/\(index + 5)"),
                                              "headBranch": "part", "state": "open", "isDraft": false, "mergeability": "mergeable", "mergeStateStatus": "CLEAN"]
            entry.merge(more) { $1 }
            return .object(entry)
        })]
    }
}

/// What the page asked of the backend, with answers a test sets.
private final class PullRequestsBackendFixture: PullRequestsBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [(method: String, params: JSONValue)] = []
    private var _answers: [String: JSONValue] = [:]
    private var _failures: [String: ChatRPCError] = [:]
    func calls(_ method: String) -> [JSONValue] { lock.withLock { _calls.filter { $0.method == method }.map(\.params) } }
    func answer(_ method: String, _ value: JSONValue) { lock.withLock { _answers[method] = value; _failures[method] = nil } }
    func fail(_ method: String, _ error: ChatRPCError) { lock.withLock { _failures[method] = error } }

    init(_ items: [JSONValue] = []) {
        answer("githubInbox.list", PullRequestFixture.listing(items))
        answer("pullRequests.detail", PullRequestFixture.detail(7))
    }
    func rpc(_ method: String, params: JSONValue) async throws -> JSONValue {
        try lock.withLock {
            _calls.append((method, params))
            if let failure = _failures[method] { throw failure }
            return _answers[method] ?? .null
        }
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

/// A page someone looks at, its list read.
@MainActor private func shownPage(_ backend: PullRequestsBackendFixture, preferences: UserDefaults? = nil, projects: [Project] = [project("p")]) async -> PullRequestsViewModel {
    let model = PullRequestsViewModel(preferences: preferences)
    model.updateProjects(projects); model.connect(backend)
    model.looking = true; model.shown = true
    await eventually("the list") { model.loaded }
    return model
}

// MARK: When it reads

@MainActor @Test(.timeLimit(.minutes(1))) func thePullRequestsPageReadsOnlyWhileSomeoneLooksAtIt() async {
    let backend = PullRequestsBackendFixture()
    let model = PullRequestsViewModel()
    model.updateProjects([project("p"), project("folder", repo: "")]); model.connect(backend)
    #expect(model.projects.map(\.id) == ["p"], "only those with a repository")
    model.looking = true; model.attend(); model.synced()
    #expect(backend.calls("githubInbox.list").isEmpty, "off screen it reads nothing")
    model.looking = false; model.shown = true; model.attend(); model.synced()
    #expect(backend.calls("githubInbox.list").isEmpty, "nor on screen with nobody looking")
    model.looking = true
    await eventually("the look") { model.loaded }
    #expect(backend.calls("githubInbox.list") == [["state": "open", "look": true, "forceRefresh": false]])
    // The echo of a sync, which must start none.
    model.synced()
    await eventually("the echo") { backend.calls("githubInbox.list").count == 2 }
    #expect(backend.calls("githubInbox.list").last?["look"] == .bool(false))
    try? await Task.sleep(for: .milliseconds(50))
    model.attend()
    await eventually("a look again") { backend.calls("githubInbox.list").count == 3 }
    #expect(backend.calls("githubInbox.list").last?["look"] == .bool(true))
    model.retire()
}

@MainActor @Test(.timeLimit(.minutes(1))) func refreshAsksGitHubAndIsNotLostBehindARead() async {
    let backend = PullRequestsBackendFixture(), model = await shownPage(backend)
    model.attend(); model.refresh()
    #expect(model.refreshing)
    await eventually("refreshed") { !model.refreshing }
    #expect(backend.calls("githubInbox.list").last == ["state": "open", "look": true, "forceRefresh": true])
    model.retire()
}

@MainActor @Test(.timeLimit(.minutes(1))) func aListNotReadSaysWhyAndOneReadIsKeptWhenAReadFails() async {
    let backend = PullRequestsBackendFixture([PullRequestFixture.item(7)])
    backend.fail("githubInbox.list", ChatRPCError(message: "no gh", code: "gh-not-installed"))
    let model = PullRequestsViewModel()
    model.updateProjects([project("p")]); model.connect(backend); model.looking = true; model.shown = true
    await eventually("the reason") { model.trouble == .noCLI }
    backend.answer("githubInbox.list", PullRequestFixture.listing([PullRequestFixture.item(7)]))
    model.retry()
    await eventually("the list") { model.listed.count == 1 && model.trouble == nil }
    backend.fail("githubInbox.list", ChatRPCError(message: "down"))
    model.attend()
    await eventually("told it is old") { model.outdated }
    #expect(model.listed.count == 1 && model.trouble == nil)
    model.retire()
}

// MARK: What it lists

@MainActor @Test(.timeLimit(.minutes(1))) func theListIsNarrowedCountedAndOrdered() async throws {
    let f = PullRequestFixture.self
    let backend = PullRequestsBackendFixture([
        f.item(1, title: "Paint the door", authored: true, created: "2026-12-01T10:00:00Z", updated: "2026-12-09T10:00:00Z", labels: ["Bug"]),
        f.item(2, title: "Mend the hinge", assigned: true, created: "2026-12-03T10:00:00Z"),
        f.item(3, title: "Oil the lock", repository: "o/q", authored: true, created: "2026-12-02T10:00:00Z", projects: ["q", "p"], pinned: ["p"]),
    ])
    let preferences = TestDefaults.store("cascade-pull-requests-list")
    let model = await shownPage(backend, preferences: preferences, projects: [project("p"), project("q", repo: "o/q")])
    #expect(model.listed.map(\.number) == [3, 2, 1], "the pinned first, then the newest")
    #expect(model.counts == [.everything: 3, .authored: 2, .assigned: 1])
    model.change { $0.sort = .updated }
    #expect(model.listed.map(\.number) == [3, 1, 2])
    model.select(.authored)
    #expect(model.listed.map(\.number) == [3, 1] && model.counts[.assigned] == 1, "each tab's own count")
    model.change { $0.labels = ["bug"] }
    #expect(model.listed.map(\.number) == [1] && model.counts == [.everything: 1, .authored: 1, .assigned: 0])
    model.clearFilters()
    #expect(model.filter == .authored, "the tab stays")
    model.change { $0.projects = ["q"] }
    let item = try #require(model.listed.first)
    #expect(model.listed.count == 1 && item.projectId == "q" && !item.isPinned, "as it is in that project: \(item)")
    model.change { $0.projects = ["gone"] }
    #expect(model.listed.count == 2, "a project deleted narrows nothing")
    model.clearFilters()
    for (words, found) in ["HINGE": 0, "ann": 2, "bug": 1, "o/q": 1, "fix": 2] { model.search = words; #expect(model.listed.count == found, "\(words)") }
    model.search = ""
    // Kept to the next launch, but for the search.
    model.change { $0.state = .merged }
    let next = PullRequestsViewModel(preferences: preferences)
    #expect(next.filter == .authored && next.options.state == .merged && next.options.sort == .updated)
    model.retire()
}

@MainActor @Test(.timeLimit(.minutes(1))) func closedOnesAreAnotherReadAndMergedAreAmongThem() async {
    let backend = PullRequestsBackendFixture([PullRequestFixture.item(1)]), model = await shownPage(backend)
    backend.answer("githubInbox.list", PullRequestFixture.listing([PullRequestFixture.item(2, state: "merged"), PullRequestFixture.item(3, state: "closed")], truncated: true))
    model.change { $0.state = .closed }
    #expect(!model.loaded)
    await eventually("the closed") { model.loaded }
    #expect(backend.calls("githubInbox.list").last?["state"] == "closed")
    #expect(model.listed.map(\.number) == [3, 2] && model.truncated == 1)
    let reads = backend.calls("githubInbox.list").count
    model.change { $0.state = .merged }
    #expect(model.listed.map(\.number) == [2] && backend.calls("githubInbox.list").count == reads)
    model.retire()
}

@MainActor @Test(.timeLimit(.minutes(1))) func anOverviewTotalOpensTheListItCounts() async {
    let model = PullRequestsViewModel()
    model.search = "x"; model.change { $0.state = .closed; $0.labels = ["bug"] }
    model.show(.assigned, project: "p")
    #expect(model.filter == .assigned && model.search.isEmpty)
    #expect(model.options.state == .open && model.options.labels.isEmpty && model.options.projects == ["p"])
    model.show(.authored, project: nil)
    #expect(model.options.projects.isEmpty)
}

@MainActor @Test(.timeLimit(.minutes(1))) func aLinkOrANumberInTheSearchOpensItsPullRequest() async {
    let backend = PullRequestsBackendFixture([PullRequestFixture.item(7), PullRequestFixture.item(9, repository: "o/q"), PullRequestFixture.item(9)]), model = await shownPage(backend)
    model.search = "https://github.com/O/r/pull/7/files#diff-1"
    #expect(model.opened?.pull == .init(projectID: "p", repository: "o/r", number: 7) && model.search.isEmpty)
    model.closePullRequest()
    model.search = "#7"
    #expect(model.opened?.pull.number == 7)
    model.closePullRequest()
    for words in ["#9", "https://github.com/o/r/pull/70", "#70", "7"] {
        model.search = words
        #expect(model.opened == nil && model.search == words, "\(words)")
    }
    model.retire()
}

@MainActor @Test(.timeLimit(.minutes(1))) func aPinIsSetInEachProjectThatLacksIt() async {
    let backend = PullRequestsBackendFixture([PullRequestFixture.item(7, projects: ["p", "q"], pinned: ["p"])]), model = await shownPage(backend)
    model.setPinned(model.listed[0], true)
    await eventually("the pin") { backend.calls("pullRequests.setPinned").count == 1 }
    #expect(backend.calls("pullRequests.setPinned") == [["projectId": "q", "repository": "o/r", "number": 7, "isPinned": true]])
    await eventually("the list again") { backend.calls("githubInbox.list").count > 1 }
    model.retire()
}

// MARK: What is done

@MainActor @Test(.timeLimit(.minutes(1))) func aMergeIsAskedFirstAndToldAfter() async throws {
    let backend = PullRequestsBackendFixture([PullRequestFixture.item(7)]), model = await shownPage(backend)
    model.select(model.listed[0])
    #expect(model.opened?.title == "Mend the hinge" && model.opened?.detail == nil, "it opens with what the list knows")
    model.ask(.merge(.squash))
    #expect(model.confirming == nil, "not before its detail is read")
    await eventually("the detail") { model.opened?.detail != nil }
    #expect(model.opened?.mergeMethod == .squash, "the first the repository allows")
    model.choose(.rebase)
    let method = try #require(model.opened?.mergeMethod)
    model.ask(.merge(method))
    #expect(model.confirming == .merge(.rebase) && backend.calls("pullRequests.action").isEmpty)
    backend.answer("pullRequests.action", ["mergeOutcome": "enqueued"])
    VoiceGuard.personActed()
    model.confirm(.merge(.rebase))
    #expect(model.changing == .merge)
    model.perform(.close)
    await eventually("the merge") { model.changing == nil }
    #expect(backend.calls("pullRequests.action") == [["projectId": "p", "repository": "o/r", "number": 7, "action": "merge", "mergeMethod": "rebase"]], "one at a time")
    #expect(model.notice?.failed == false && model.notice?.title == String(localized: "Pull request added to merge queue"))
    await eventually("read again") { backend.calls("pullRequests.detail").count == 2 && backend.calls("githubInbox.list").count == 2 }

    // The stack grew under the question: what was not told is not merged.
    let merges = backend.calls("pullRequests.action").count
    model.ask(.merge(.rebase))
    backend.answer("pullRequests.detail", PullRequestFixture.detail(7, ["stack": PullRequestFixture.stack(position: 2, [[:], [:]])]))
    model.retryDetail()
    await eventually("the stack") { model.opened?.detail?.stack != nil }
    model.confirm(.merge(.rebase))
    #expect(model.confirming == nil && model.changing == nil && model.notice?.failed == true && backend.calls("pullRequests.action").count == merges)

    model.dismissNotice()
    backend.fail("pullRequests.action", ChatRPCError(message: "GitHub: No"))
    VoiceGuard.personActed()
    model.perform(.approve)
    await eventually("the failure") { model.notice?.failed == true }
    #expect(model.notice?.detail == "GitHub: No")
    model.retire()
}

@MainActor @Test(.timeLimit(.minutes(1))) func aTitleIsRenamedAndPutBackWhenGitHubRefuses() async {
    let backend = PullRequestsBackendFixture([PullRequestFixture.item(7)]), model = await shownPage(backend)
    model.select(model.listed[0])
    await eventually("the detail") { model.opened?.detail != nil }
    VoiceGuard.personActed()
    for title in ["", "  ", "Mend the hinge ", String(repeating: "a", count: 257)] { model.rename(title) }
    #expect(backend.calls("pullRequests.editTitle").isEmpty)
    backend.fail("pullRequests.editTitle", ChatRPCError(message: "No"))
    model.rename(" Mend both hinges\n")
    #expect(model.opened?.title == "Mend both hinges")
    await eventually("put back") { model.opened?.title == "Mend the hinge" && model.notice?.failed == true }
    #expect(backend.calls("pullRequests.editTitle").first?["title"] == "Mend both hinges")
    model.retire()
}

@MainActor @Test(.timeLimit(.minutes(1))) func whatChangesAPullRequestIsNeverVoiceControlsOwnDoing() async {
    for method in ["pullRequests.action", "pullRequests.editTitle", "pullRequests.write", "pullRequests.upload"] {
        #expect(VoiceGuard.changesPullRequest(method))
    }
    #expect(!VoiceGuard.changesPullRequest("pullRequests.detail") && !VoiceGuard.changesPullRequest("githubInbox.list"))
}

@MainActor @Test(.timeLimit(.minutes(1))) func anAgentIsAskedOnlyInAProjectListed() async throws {
    let backend = PullRequestsBackendFixture([PullRequestFixture.item(7, projects: ["p", "q"])]), model = await shownPage(backend, projects: [project("p"), project("q")])
    var actions: [PullRequestsViewModel.Action] = []
    model.onAction = { actions.append($0) }
    model.select(model.listed[0])
    await eventually("the detail") { model.opened?.detail != nil }
    #expect(model.agentProjects.map(\.projectId) == ["p", "q"])
    model.change { $0.projects = ["q"] }
    #expect(model.agentProjects.map(\.projectId) == ["q"])
    model.sendToAgent(in: "elsewhere")
    #expect(actions.isEmpty)
    let url = "https://github.com/o/r/pull/7"
    model.sendToAgent(in: "q")
    #expect(actions == [.agent(.init(projectID: "q", url: url, title: "Mend the hinge", prompt: nil))])
    model.resolveConflicts()
    guard case .agent(let request)? = actions.last else { Issue.record("no request"); return }
    #expect(request.projectID == "p" && request.prompt?.hasPrefix("PR #7 (\(url)) has merge conflicts with its base branch `main`.") == true)
    model.retire()
}

@Test func theFindingsAnAgentIsToldAreQuotedAndBounded() throws {
    func comment(_ kind: String, _ body: String, at: String) -> JSONValue {
        ["kind": .string(kind), "author": ["login": "bob"], "body": .string(body), "createdAt": .string(at), "url": "https://x/1", "path": kind == "review-comment" ? "a`b.swift" : .null]
    }
    let detail: PullRequestDetail = try PullRequestFixture.detail(7, [
        "title": "Mend `it`\nnow", "commentsTruncated": true,
        "comments": [comment("review", "Later", at: "2"), comment("review-comment", "One\ntwo", at: "1"), comment("issue-comment", "Chatter", at: "3"), comment("review", " ", at: "4")],
        "checks": [["name": "lint", "status": "failure", "description": "2 errors", "url": .null], ["name": "unit", "status": "success", "description": .null, "url": .null]],
    ]).decode()
    let prompt = PullRequestPrompt.fixFindings(detail).components(separatedBy: "\n\n")
    #expect(prompt[0] == "Fix the actionable findings on PR #7 — Mend 'it' now (https://github.com/o/r/pull/7).")
    #expect(Array(prompt.suffix(3)) == ["1. Review comment on `a'b.swift` by bob at https://x/1:\n> One\n> two", "2. Review by bob at https://x/1:\n> Later", "3. Failing check:\n> lint — 2 errors"])
    #expect(prompt.contains { $0.contains("was truncated") })
    let many: PullRequestDetail = try PullRequestFixture.detail(7, ["comments": .array((0..<25).map { comment("review", "\($0)", at: "1") })]).decode()
    #expect(PullRequestPrompt.fixFindings(many).hasSuffix("5 additional findings were omitted from this bounded prompt."))
}

@Test func aStackIsMergedOnlyWhenAllUnderItCanBe() throws {
    func primary(_ position: Int, _ entries: [[String: JSONValue]], _ more: [String: JSONValue] = [:]) throws -> PullRequestDetail.Primary? {
        let detail: PullRequestDetail = try PullRequestFixture.detail(6, more.merging(["stack": PullRequestFixture.stack(position: position, entries)]) { $1 }).decode()
        return detail.primary
    }
    func blocker(_ primary: PullRequestDetail.Primary?) -> String? { if case .merge(let blocker, _) = primary { blocker } else { nil } }
    #expect(try primary(2, [["state": "merged"], [:], ["isDraft": true]]) == .merge(blocker: nil, stack: 1), "those above it are no matter")
    #expect(try primary(2, [[:], [:]]) == .merge(blocker: nil, stack: 2))
    #expect(try blocker(primary(2, [["isDraft": true], [:]])) == String(localized: "#\("5") is still a draft."))
    #expect(try blocker(primary(2, [["mergeStateStatus": "BLOCKED"], [:]])) != nil)
    #expect(try blocker(primary(1, [[:]], ["stackMetadataIncomplete": true])) != nil)
    let draft: PullRequestDetail = try PullRequestFixture.detail(7, ["isDraft": true]).decode()
    #expect(draft.primary == .ready && !draft.canApprove)
    let conflicting: PullRequestDetail = try PullRequestFixture.detail(7, ["mergeability": "conflicting"]).decode()
    #expect(blocker(conflicting.primary) != nil)
    let closed: PullRequestDetail = try PullRequestFixture.detail(7, ["state": "closed"]).decode()
    #expect(closed.primary == nil)
}

@MainActor @Test(.timeLimit(.minutes(1))) func aRetiredPullRequestsPageSaysAndDoesNothing() async {
    let backend = PullRequestsBackendFixture([PullRequestFixture.item(7)]), model = await shownPage(backend)
    let item = model.listed[0]
    model.select(item)
    await eventually("the detail") { model.opened?.detail != nil }
    model.retire()
    let reads = backend.calls("githubInbox.list").count
    model.shown = false; model.shown = true; model.looking = false; model.looking = true; model.attend(); model.synced(); model.refresh(); model.retry()
    model.connect(PullRequestsBackendFixture()); model.updateProjects([]); model.select(.authored); model.select(item); model.perform(.approve); model.search = "#7"
    #expect(backend.calls("githubInbox.list").count == reads && backend.calls("pullRequests.action").isEmpty)
    #expect(model.opened == nil && model.filter == .everything && model.projects.count == 1)
}

// MARK: On screen

/// The page in a window, and again after it was left: a view made anew shows what the model kept.
@MainActor @Test(.timeLimit(.minutes(1))) func thePageListsAndOpensAPullRequestAndComesBackAsItWas() async throws {
    let backend = PullRequestsBackendFixture([PullRequestFixture.item(8, title: "Paint the door"), PullRequestFixture.item(7)])
    let model = PullRequestsViewModel()
    model.updateProjects([project("p")]); model.connect(backend); model.looking = true
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 700), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    func show() -> PullRequestsController {
        let page = PullRequestsController(model: model)
        window.contentViewController = page
        window.setContentSize(NSSize(width: 1100, height: 700))
        return page
    }
    func all<View: NSView>(_ type: View.Type, in view: NSView) -> [View] { (view as? View).map { [$0] } ?? [] + view.subviews.flatMap { all(type, in: $0) } }
    func button(_ page: PullRequestsController, _ identifier: String) -> NSButton? {
        all(NSButton.self, in: page.view).first { $0.accessibilityIdentifier() == identifier && !$0.isHiddenOrHasHiddenAncestor }
    }
    var page = show()
    window.showAside()
    await eventually("shown") { model.shown }
    let table = try #require(all(NSTableView.self, in: page.view).first)
    await eventually("the rows") { table.numberOfRows == 2 }
    #expect(button(page, "pull-requests-tabs-everything")?.accessibilityLabel()?.contains("2") == true)
    table.selectRowIndexes([1], byExtendingSelection: false)
    #expect(model.opened?.pull.number == 7)
    await eventually("the buttons") { button(page, "pull-request-merge") != nil && button(page, "pull-request-approve") != nil }
    page.view.layoutSubtreeIfNeeded()
    #expect(page.list.frame.width == 352 && page.detail.frame.minX == 353 && page.detail.surface.frame.maxY == page.detail.bounds.height)
    let bar = ["pull-request-tabs-changes", "pull-request-link", "pull-request-approve", "pull-request-merge", "pull-request-merge-options"].compactMap { button(page, $0) }
    let places = bar.map { $0.convert($0.bounds, to: page.view) }
    #expect(places.count == 5 && zip(places, places.dropFirst()).allSatisfy { $0.maxX <= $1.minX } && places[4].maxX == 1100 - 24, "\(places)")
    button(page, "pull-request-tabs-changes")?.performClick(nil)
    #expect(model.opened?.tab == .changes)

    // Drawn, it rests: nothing in it asks to be drawn again by being drawn.
    try? await Task.sleep(for: .milliseconds(400))
    page.view.displayIfNeeded()
    #expect(all(PaintedView.self, in: page.view).allSatisfy { !$0.needsDisplay })

    // At the narrowest it may be, a stack's buttons still leave the tabs their room.
    backend.answer("pullRequests.detail", PullRequestFixture.detail(7, ["stack": PullRequestFixture.stack(position: 2, [[:], [:]])]))
    model.retryDetail()
    await eventually("the stack") { model.opened?.detail?.stack != nil }
    window.setContentSize(NSSize(width: 725, height: 700))
    page.view.layoutSubtreeIfNeeded()
    let tight = ["pull-request-tabs-changes", "pull-request-agent", "pull-request-merge", "pull-request-merge-options"].compactMap { button(page, $0) }.map { $0.convert($0.bounds, to: page.view) }
    #expect(tight.count >= 3 && zip(tight, tight.dropFirst()).allSatisfy { $0.maxX <= $1.minX }, "\(page.detail.frame) \(tight)")
    #expect(page.detail.actions().contains { $0.submenu != nil }, "the stack is in the menu")
    window.setContentSize(NSSize(width: 1100, height: 700))

    // Left, the view goes and the model keeps what it showed.
    weak var gone = page
    let opened = model.opened
    page = show()
    await eventually("the first view freed") { gone == nil }
    await eventually("the rows again") { all(NSTableView.self, in: page.view).first?.selectedRow == 1 }
    #expect(model.opened === opened && model.opened?.tab == .changes && model.shown)

    // Too narrow for two, one shows at a time.
    window.setContentSize(NSSize(width: 600, height: 700))
    page.view.layoutSubtreeIfNeeded()
    #expect(page.list.isHidden && page.detail.frame.width == 600)
    button(page, "pull-request-back")?.performClick(nil)
    await eventually("the list alone") { page.view.layoutSubtreeIfNeeded(); return !page.list.isHidden && page.detail.isHidden }
    window.contentViewController = nil
    #expect(!model.shown)
    model.retire(); window.close()
}
