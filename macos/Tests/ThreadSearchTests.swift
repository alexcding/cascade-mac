import Foundation
import Testing

private let now = ISO8601DateFormatter().date(from: "2026-12-18T15:00:00Z")!
private var gregorian: Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    calendar.firstWeekday = 2
    return calendar
}
private func ago(days: Int) -> Date { now.addingTimeInterval(-Double(days) * 86_400) }
private func item(_ id: String, _ title: String, project: String = "Cascade", days: Int?, pinned: Bool = false,
                  kind: ThreadSearchItem.Kind = .session, branch: String = "") -> ThreadSearchItem {
    ThreadSearchItem(destination: kind == .chat ? .chat(id) : .session(id), kind: kind, title: title, project: project,
                     branch: branch, date: days.map(ago(days:)), pinned: pinned)
}

// With nothing typed, the pinned first, then by when each last changed, as Raycast Agents' Search
// Threads groups them; newest first in each group.
@MainActor @Test func searchListsThePinnedThenByDate() {
    let model = ThreadSearchViewModel(items: [
        item("old", "Old work", days: 400),
        item("today", "Fix login", days: 0),
        item("pin", "Pinned one", days: 30, pinned: true),
        item("yesterday", "Release notes", days: 1, kind: .chat),
        item("week", "Toolbar", days: 3),
        item("undated", "Undated", days: nil),
    ], now: { now }, calendar: gregorian)
    #expect(model.sections.map(\.id) == ["pinned", "today", "yesterday", "week", "older"])
    #expect(model.sections.last?.items.map(\.title) == ["Old work", "Undated"])
    #expect(model.highlighted == .session("pin"), "the first row is ready for Return")
}

// Typed, one list of what matches every word, in the title, the project or the branch, the title
// that starts with it first.
@MainActor @Test func searchMatchesEveryWordAndRanksTitlesFirst() {
    let model = ThreadSearchViewModel(items: [
        item("a", "Tidy the toolbar", days: 0),
        item("b", "Toolbar search", days: 2),
        item("c", "Login", project: "Toolbar Lab", days: 1),
        item("d", "Unrelated", days: 0, branch: "feature/toolbar-fix"),
        item("e", "Café menu", days: 0, kind: .chat),
    ], now: { now }, calendar: gregorian)
    model.query = "toolbar"
    #expect(model.sections.count == 1 && model.sections[0].title == nil)
    #expect(model.rows.map(\.title) == ["Toolbar search", "Tidy the toolbar", "Unrelated", "Login"])
    model.query = "cafe"
    #expect(model.rows.map(\.title) == ["Café menu"], "accents and case are ignored")
    model.query = "toolbar zzz"
    #expect(model.sections.isEmpty)
}

// The arrow keys move the highlight within the rows shown; Return opens it.
@MainActor @Test func searchKeysMoveAndOpenTheHighlightedRow() {
    let model = ThreadSearchViewModel(items: [item("a", "One", days: 0), item("b", "Two", days: 1, kind: .chat)],
                                      now: { now }, calendar: gregorian)
    var opened: [ThreadSearchViewModel.Action] = []
    model.onAction = { opened.append($0) }
    model.move(1)
    model.move(1)
    model.openHighlighted()
    #expect(opened == [.open(.chat("b"), inConversation: false)])
    model.move(-5)
    #expect(model.highlighted == .session("a"))
    model.retire()
    model.openHighlighted()
    #expect(opened.count == 1, "a retired search opens nothing")
}

// The chips under the field list sessions or chats alone, typed or not.
@MainActor @Test func searchChipsListSessionsOrChatsAlone() {
    let model = ThreadSearchViewModel(items: [item("a", "Fix toolbar", days: 0), item("b", "Toolbar chat", days: 0, kind: .chat)],
                                      now: { now }, calendar: gregorian)
    model.scope = .chats
    #expect(model.rows.map(\.title) == ["Toolbar chat"])
    #expect(model.highlighted == .chat("b"))
    model.scope = .sessions
    model.query = "toolbar"
    #expect(model.rows.map(\.title) == ["Fix toolbar"])
}

// Typed, the conversations are searched once typing pauses: what only a conversation says comes
// after the title matches, in the backend's ranking, with its words in context; a title match the conversation also has
// keeps its place and shows the words too.
@MainActor @Test func searchAddsWhatTheConversationsSayAfterTheTitles() async throws {
    var asked: [String] = []
    let model = ThreadSearchViewModel(items: [
        item("a", "Sync engine notes", days: 2),
        item("b", "Fix login", days: 0),
        item("c", "Release", days: 1, kind: .chat),
    ], contentSearch: { query in
        asked.append(query)
        return [ThreadSearchHit(destination: .chat("c"), snippet: "sync engine in 0.3.16"),
                ThreadSearchHit(destination: .session("a"), snippet: "a sync engine"),
                ThreadSearchHit(destination: .session("b"), snippet: "…the sync engine retries…")]
    }, pause: .milliseconds(10), now: { now }, calendar: gregorian)
    model.query = "sync"
    model.query = "sync engine"
    #expect(model.rows.map(\.title) == ["Sync engine notes"], "titles at once")
    // Waits for the answer, however busy the machine is.
    for _ in 0..<500 where model.searchingContent { try await Task.sleep(for: .milliseconds(20)) }
    #expect(asked == ["sync engine"], "only the query typing paused on is searched")
    #expect(model.rows.map(\.title) == ["Sync engine notes", "Release", "Fix login"])
    let login = try #require(model.rows.first { $0.title == "Fix login" })
    #expect(model.snippet(for: login) == "…the sync engine retries…")
    // Picked by what its conversation said, it opens on that (a session in Chat).
    var opened: [ThreadSearchViewModel.Action] = []
    model.onAction = { opened.append($0) }
    model.open(login.id)
    #expect(opened == [.open(.session("b"), inConversation: true)])
    // One its title matched opens as it was left, though its conversation matched too.
    model.open(.session("a"))
    #expect(opened.last == .open(.session("a"), inConversation: false))
    let notes = try #require(model.rows.first { $0.title == "Sync engine notes" })
    #expect(model.snippet(for: notes) == "a sync engine")
    model.query = "sync engine n"
    #expect(model.rows.map(\.title) == ["Sync engine notes"])
    #expect(model.snippet(for: notes) == nil, "words found for another query are not shown")
    model.retire()
}
