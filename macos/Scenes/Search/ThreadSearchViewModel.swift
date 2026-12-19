import Foundation
import Observation

/// One session or chat the search sheet can go to.
struct ThreadSearchItem: Identifiable, Equatable {
    enum Kind: Equatable { case session, chat }
    let destination: SidebarDestination
    let kind: Kind
    let title: String
    /// The project it belongs to, shown after the title and searched with it.
    let project: String
    /// A session's branch, searched but not shown.
    var branch = ""
    /// When it last changed, as far as the app knows: a chat's last update, a session's start.
    let date: Date?
    var pinned = false
    var id: SidebarDestination { destination }
}

/// A thread whose conversation says the words typed, with them in context.
struct ThreadSearchHit: Equatable, Sendable {
    let destination: SidebarDestination
    let snippet: String
}

/// The sidebar's Search: every session and chat, as Raycast Agents' Search Threads lists them. With
/// nothing typed, the pinned ones first, then the rest by when they last changed (Today, Yesterday,
/// This Week, Last Week, this month, last month, Older); with text typed, one list of what matches,
/// the best match first: titles at once, then, 150 ms after typing stops, those whose
/// conversations say the words (`contentSearch`), each with its words in context. Picking one goes
/// to it.
@MainActor @Observable final class ThreadSearchViewModel {
    /// `inConversation`: picked by what its conversation said, so it opens on that, a session in Chat.
    enum Action: Equatable { case open(SidebarDestination, inConversation: Bool), cancel }
    struct Section: Identifiable, Equatable {
        let id: String
        let title: String?
        let items: [ThreadSearchItem]
    }

    /// The chips under the field, as Raycast Agents' panel has its tabs: what the list shows.
    enum Scope: CaseIterable { case all, sessions, chats }

    let items: [ThreadSearchItem]
    var query = "" {
        didSet {
            guard query != oldValue else { return }
            highlighted = rows.first?.id
            searchContent()
        }
    }
    var scope = Scope.all { didSet { if scope != oldValue { highlighted = rows.first?.id } } }
    /// The row Return opens, moved by the arrow keys and the pointer.
    var highlighted: SidebarDestination?
    @ObservationIgnored var onAction: (Action) -> Void = { _ in }
    /// The conversations' words in context, for the query they were found for.
    /// Best first, as the backend ranked them.
    private(set) var hits: [ThreadSearchHit] = [] {
        didSet { snippets = Dictionary(hits.map { ($0.destination, $0.snippet) }, uniquingKeysWith: { first, _ in first }) }
    }
    @ObservationIgnored private var snippets: [SidebarDestination: String] = [:]
    private let itemsByID: [SidebarDestination: ThreadSearchItem]
    private var snippetsQuery = ""
    /// Bumped by whoever shows the panel once it can take the keyboard: the field takes the cursor.
    private(set) var focusRequests = 0
    func requestFocus() {
        guard !retired else { return }
        focusRequests += 1
    }
    /// Whether the conversations are being searched for the query shown.
    private(set) var searchingContent = false
    private let contentSearch: ((String) async -> [ThreadSearchHit])?
    @ObservationIgnored private var contentTask: Task<Void, Never>?
    /// How long typing must pause before the conversations are searched.
    private let pause: Duration
    private let now: () -> Date
    private let calendar: Calendar
    private var retired = false

    init(items: [ThreadSearchItem], contentSearch: ((String) async -> [ThreadSearchHit])? = nil,
         pause: Duration = .milliseconds(150), now: @escaping () -> Date = Date.init, calendar: Calendar = .current) {
        self.items = items; self.contentSearch = contentSearch
        itemsByID = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        self.pause = pause; self.now = now; self.calendar = calendar
        highlighted = nil
        highlighted = rows.first?.id
    }

    var sections: [Section] {
        let items = items.filter(inScope)
        let typed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !typed.isEmpty {
            let titled = Self.matches(items, typed)
            // Then what only the conversation matched, best first.
            let said = snippetsQuery == typed
                ? hits.compactMap { itemsByID[$0.destination] }.filter { item in inScope(item) && !titled.contains { $0.id == item.id } }
                : []
            let found = titled + said
            return found.isEmpty ? [] : [Section(id: "results", title: nil, items: found)]
        }
        let pinned = items.filter(\.pinned)
        let rest = items.filter { !$0.pinned }.sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
        return (pinned.isEmpty ? [] : [Section(id: "pinned", title: String(localized: "Pinned"), items: pinned)])
            + groups(rest)
    }
    private func inScope(_ item: ThreadSearchItem) -> Bool {
        switch scope {
        case .all: true
        case .sessions: item.kind == .session
        case .chats: item.kind == .chat
        }
    }
    /// The rows in the order shown, for the arrow keys.
    var rows: [ThreadSearchItem] { sections.flatMap(\.items) }

    func move(_ step: Int) {
        guard !retired else { return }
        let rows = rows
        guard !rows.isEmpty else { return }
        let index = highlighted.flatMap { id in rows.firstIndex { $0.id == id } } ?? (step > 0 ? -1 : rows.count)
        highlighted = rows[min(max(index + step, 0), rows.count - 1)].id
    }
    func openHighlighted() {
        guard let highlighted else { return }
        open(highlighted)
    }
    func open(_ destination: SidebarDestination) {
        guard !retired else { return }
        // Found by what its conversation said, not by its title: it opens on its conversation.
        let typed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let inConversation = rows.first { $0.id == destination }.flatMap(snippet(for:)) != nil
            && !Self.matches(items, typed).contains { $0.id == destination }
        onAction(.open(destination, inConversation: inConversation))
    }
    func cancel() {
        guard !retired else { return }
        onAction(.cancel)
    }
    func retire() {
        retired = true
        contentTask?.cancel()
    }

    /// What the conversation said, for a row of the query shown; nil when it was matched by title
    /// alone or not searched yet.
    func snippet(for item: ThreadSearchItem) -> String? {
        snippetsQuery == query.trimmingCharacters(in: .whitespacesAndNewlines) ? snippets[item.id] : nil
    }

    private func searchContent() {
        contentTask?.cancel()
        let typed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let contentSearch, !retired, !typed.isEmpty else {
            searchingContent = false
            return
        }
        searchingContent = true
        let pause = pause
        contentTask = Task { [weak self] in
            try? await Task.sleep(for: pause)
            guard !Task.isCancelled else { return }
            let found = await contentSearch(typed)
            guard !Task.isCancelled, let self, !self.retired else { return }
            let first = self.rows.first?.id
            self.hits = found
            self.snippetsQuery = typed
            self.searchingContent = false
            // Keep the highlight where it was, unless it was on the first row and new rows came.
            if self.highlighted == nil || self.highlighted == first { self.highlighted = self.rows.first?.id }
        }
    }

    // MARK: Matching

    /// Every word typed must be found in the title, the project or the branch. A title that starts
    /// with the text comes first, then one with a word that does, then the rest, each newest first.
    static func matches(_ items: [ThreadSearchItem], _ text: String) -> [ThreadSearchItem] {
        let words = fold(text).split(whereSeparator: \.isWhitespace).map(String.init)
        let whole = fold(text)
        func score(_ item: ThreadSearchItem) -> Int? {
            let title = fold(item.title)
            let haystack = title + " " + fold(item.project) + " " + fold(item.branch)
            guard words.allSatisfy(haystack.contains) else { return nil }
            if title.hasPrefix(whole) { return 0 }
            let titleWords = title.split { !$0.isLetter && !$0.isNumber }
            if words.allSatisfy({ word in titleWords.contains { $0.hasPrefix(word) } }) { return 1 }
            return words.allSatisfy(title.contains) ? 2 : 3
        }
        return items.compactMap { item in score(item).map { (item, $0) } }
            .sorted { $0.1 != $1.1 ? $0.1 < $1.1 : ($0.0.date ?? .distantPast) > ($1.0.date ?? .distantPast) }
            .map(\.0)
    }
    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    // MARK: Dates

    private func groups(_ sorted: [ThreadSearchItem]) -> [Section] {
        let today = calendar.startOfDay(for: now())
        let yesterday = calendar.date(byAdding: .day, value: -1, to: today) ?? today
        let week = calendar.dateInterval(of: .weekOfYear, for: today)?.start ?? today
        let lastWeek = calendar.date(byAdding: .weekOfYear, value: -1, to: week) ?? week
        let month = calendar.dateInterval(of: .month, for: today)?.start ?? today
        let lastMonth = calendar.date(byAdding: .month, value: -1, to: month) ?? month
        let monthName = { (date: Date) in date.formatted(.dateTime.month(.wide)) }
        let bounds: [(String, String, Date?)] = [
            ("today", String(localized: "Today"), today),
            ("yesterday", String(localized: "Yesterday"), yesterday),
            ("week", String(localized: "This Week"), week),
            ("last-week", String(localized: "Last Week"), lastWeek),
            ("month", monthName(month), month),
            ("last-month", monthName(lastMonth), lastMonth),
            ("older", String(localized: "Older"), nil),
        ]
        var buckets = Array(repeating: [ThreadSearchItem](), count: bounds.count)
        for item in sorted {
            let date = item.date ?? .distantPast
            let index = bounds.firstIndex { $0.2.map { date >= $0 } ?? true } ?? bounds.count - 1
            buckets[index].append(item)
        }
        return zip(bounds, buckets).compactMap { bound, items in
            items.isEmpty ? nil : Section(id: bound.0, title: bound.1, items: items)
        }
    }
}
