import Foundation

/// What the address field offers for the active tab's typed text. One list: a suggested site, the
/// session's worktree files that match, the typed text and Google's phrase completions as
/// searches, then the bookmarks and the pages this session visited that match the text.
@MainActor struct BrowserAddressSuggestions {
    let context: WorkspaceContext

    var items: [AddressSuggestion] {
        // Focusing the field selects the page's own address; offering that page back is noise.
        let controls = context.activePage?.controls
        guard let typed = controls?.addressEdited == true ? controls?.address : nil else { return [] }
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [] }
        // The web only: a web tab searches no files, the Files tab does.
        return web(text)
    }
    static let fileLimit = 5

    private func web(_ text: String) -> [AddressSuggestion] {
        let searching = webAddress(text) == nil
        var history: [AddressSuggestion] = []
        // Bookmarks lead the section, then this session's own history. A bookmarked page
        // is excluded from the visits before they are capped, so it never costs a history row.
        let marks = context.bookmarks?.matching(text, limit: 3) ?? []
        history += marks.map { .init(id: $0.url, title: $0.displayTitle, detail: $0.host, url: $0.url, kind: .history) }
        // This session's own pages, newest first: one session's browsing is not offered in another's.
        let marked = Set(marks.map(\.url))
        let needle = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let visited = context.history.reversed().filter { page in
            !marked.contains(page.url)
                && (page.url.localizedCaseInsensitiveContains(needle) || page.title.localizedCaseInsensitiveContains(needle))
        }
        for page in visited.prefix(4) {
            let host = URL(string: page.url)?.host ?? page.url
            history.append(.init(id: page.url, title: page.title.isEmpty ? host : page.title, detail: host, url: page.url, kind: .history))
        }
        guard searching else { return history }
        // Safari's order: one suggested site, then four searches led by the typed text, then history.
        var items: [AddressSuggestion] = []
        let completions = SearchSuggestionStore.shared.cached(text)
        if let site = completions.first(where: \.isSite), let url = webAddress(site.text), let host = url.host {
            let name = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
            items.append(.init(id: "site:" + site.text, title: site.title.isEmpty ? name : site.title,
                               detail: site.title.isEmpty ? "" : name, url: url.absoluteString, kind: .site))
            history.removeAll { $0.url == url.absoluteString }
        }
        if let url = BrowserControlsViewModel.searchURL(for: text) {
            items.append(.init(id: "search", title: text, detail: "", url: url.absoluteString, kind: .typed))
        }
        for phrase in completions.lazy.filter({ !$0.isSite }).map(\.text).filter({ $0.caseInsensitiveCompare(text) != .orderedSame }).prefix(3) {
            guard let url = BrowserControlsViewModel.searchURL(for: phrase) else { continue }
            items.append(.init(id: "google:" + phrase, title: phrase, detail: "", url: url.absoluteString, kind: .google))
        }
        items += history
        return items
    }

    /// Opens a suggestion: a page in the active tab, a file as its own tab. Whether it was taken,
    /// so the field can let go.
    static func open(_ item: AddressSuggestion, in controls: BrowserControlsViewModel, context: WorkspaceContext) -> Bool {
        if item.kind == .file { return context.openFile(item.url) != nil }
        controls.address = item.url
        return controls.submitAddress()
    }
}

struct AddressSuggestion: Identifiable, Equatable {
    enum Kind { case file, typed, history, site, google }
    let id: String
    let title: String
    let detail: String
    let url: String
    let kind: Kind
    var isSearch: Bool { kind == .typed || kind == .google }
    /// The section a row sits under; the suggested site leads the list with none.
    var heading: String? {
        switch kind {
        case .site: nil
        case .file: String(localized: "Files")
        case .typed, .google: String(localized: "Google suggestions")
        case .history: String(localized: "Bookmarks and history")
        }
    }
}
