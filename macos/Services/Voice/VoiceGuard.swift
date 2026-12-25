import AppKit

/// What voice control does on its own — a task woken by what it watches, a program through
/// `cascade-control` — never answers a permission prompt. The words on a button say too little
/// (a "Yes" may approve, and the app speaks other languages), so the prompts are known by what
/// they are: an agent's tool approval in a chat page is refused where the page sends it to the
/// app, and anything in a dialog or a sheet is not pressed (`AppControl.inDialog`). Nor does it
/// change a pull request: that page's merge, approval, comment or rename goes out under your name.
@MainActor enum VoiceGuard {
    /// Until when an unattended action counts as being done: for as long as it runs, and a moment
    /// after, for a page that answers a press a little later.
    private static var unattendedUntil = Date.distantPast
    private static let settle: TimeInterval = 2
    /// How many unattended actions run now: a task's and a program's may overlap, and the first to
    /// end must not leave the other unguarded.
    private static var running = 0
    /// Your last click or key in the app.
    private static var personAt = Date.distantPast
    /// A request this soon after your click or key is yours.
    private static let yours: TimeInterval = 1
    /// The time: a test moves it rather than wait, as the guard is the whole app's.
    static var clock: () -> Date = { Date() }

    /// Does `body` as an action nobody asked for just then.
    static func unattended<T>(_ body: () async throws -> T) async rethrows -> T {
        watchThePerson()
        running += 1
        defer {
            running -= 1
            if running == 0 { unattendedUntil = clock().addingTimeInterval(settle) }
        }
        return try await body()
    }

    static var actingUnattended: Bool { running > 0 || clock() < unattendedUntil }

    /// Your own click or key in the app: what follows it is yours, never refused.
    static func personActed() {
        personAt = clock()
        if running == 0 { unattendedUntil = .distantPast }
    }

    private static var watching: Any?
    private static func watchThePerson() {
        guard watching == nil else { return }
        watching = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { event in
            personActed()
            return event
        }
    }

    /// A chat page's request, refused when it answers a tool approval or the agent's questions
    /// while voice control acts on its own: a terminal agent's questions are answered through its
    /// permission hook, and both are the person's to answer.
    static func check(_ method: String, _ params: JSONValue) throws {
        guard actingUnattended, clock().timeIntervalSince(personAt) > yours else { return }
        if changesPullRequest(method) {
            throw ChatRPCError(message: String(localized: "Only you can change a pull request; voice control did not."))
        }
        guard isApproval(method, params) else { return }
        throw ChatRPCError(message: String(localized: "Only you can answer a permission prompt; voice control did not."))
    }

    /// GitHub's own pages of a pull request, in its tabs: what is pressed or typed there goes
    /// straight to GitHub, so an unattended action does neither.
    static func check(_ page: NSView) throws {
        guard actingUnattended, page.accessibilityIdentifier() == PullRequestsViewModel.gitHubPageID else { return }
        throw ChatRPCError(message: String(localized: "Only you can change a pull request; voice control did not."))
    }

    static func changesPullRequest(_ method: String) -> Bool {
        ["pullRequests.action", "pullRequests.comment", "pullRequests.editTitle"].contains(method)
    }

    /// `terminal.answer` is a key that answers what a terminal's agent asks: a pick from its list, Stop's Escape.
    static func isApproval(_ method: String, _ params: JSONValue) -> Bool {
        method == "terminal.answer" || method == "orchestration.dispatchCommand"
            && ["thread.approval.respond", "thread.user-input.respond"].contains(params["command"]?["type"]?.string ?? "")
    }
}
