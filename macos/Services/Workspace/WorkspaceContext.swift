import AppKit
import Foundation
import Observation
import WebKit

enum ReviewSection: String, Codable, CaseIterable, Identifiable {
    case changes = "Changes", history = "History", files = "Files"
    var id: String { rawValue }
    var title: String {
        switch self {
        case .changes: String(localized: "Changes")
        case .history: String(localized: "History")
        case .files: String(localized: "Files")
        }
    }
}

/// What the pane shows, which its active tab decides: `term` for pages, files and the Files
/// picker, `diff` for the Changes tab, `simulator` for the Simulator's. `off` is the pane shut. A
/// snapshot saved while files had a pane of their own restores to `term`.
enum WorkspacePane: String, Codable, CaseIterable {
    case off, term, diff, simulator
    init?(saved: String) { self.init(rawValue: saved == "files" ? "term" : saved) }
}

/// A tool the pane holds as a tab beside its pages and files: the worktree's changes, the
/// Simulator, the worktree's files to pick one from, a shell in the worktree, and a chat working in it. At most one tab of each, but for Files, Terminal and Chat,
/// which have as many as are opened, as web pages do.
enum WorkspaceTool: String, Codable, CaseIterable {
    case changes, simulator, files, terminal, chat, output
    fileprivate static let prefix = "tool:"
    /// Its tab's id; of Files' tabs, the first one's.
    var id: String { Self.prefix + rawValue }
    /// The tool a tab's id names, whichever of its tabs that is.
    init?(id: String) {
        guard let tab = WorkspaceToolTab(id: id) else { return nil }
        self = tab.tool
    }
    /// Whether it may have more than one tab.
    var unlimited: Bool { self == .files || self == .terminal || self == .chat }
    /// The pane its tab shows.
    var pane: WorkspacePane {
        switch self { case .changes: .diff; case .simulator: .simulator; case .files, .terminal, .chat, .output: .term }
    }
    /// The name of the folder a session's shell opens in; the tool's own with none.
    static func shellFolder(in worktree: String?) -> String {
        let name = worktree.map { URL(fileURLWithPath: $0).lastPathComponent } ?? ""
        return name.isEmpty ? terminal.title : name
    }
    var title: String {
        switch self {
        case .changes: String(localized: "Diff")
        case .simulator: String(localized: "Simulator")
        case .files: String(localized: "Open file")
        case .terminal: String(localized: "Terminal")
        case .chat: String(localized: "Chat")
        case .output: String(localized: "Output")
        }
    }
    /// Shown only for as long as this launch has what it shows, so its tab is never saved.
    var passing: Bool { self == .simulator || self == .output }
    var symbol: String {
        switch self { case .changes: "plus.forwardslash.minus"; case .simulator: "iphone"; case .files: "doc";
        case .terminal: "terminal"; case .chat: "bubble.left.and.bubble.right"; case .output: "text.alignleft" }
    }
}

/// The kinds of thing the pane shows, each an icon in its strip, in this order. A kind may have several tabs of its own,
/// which the row under the bars lists (`PaneTabRow`). Code is the worktree's changes and its files together: the Changes tab,
/// pinned first, then a tab for each file open and the explorer to pick one.
enum PaneKind: String, CaseIterable {
    case code, terminal, web, chat, simulator, output
    init(_ tab: WorkspaceTab) {
        switch tab {
        case .page: self = .web
        case .file: self = .code
        case .tool(let tab):
            self = switch tab.tool {
            case .changes, .files: .code; case .simulator: .simulator
            case .terminal: .terminal; case .chat: .chat; case .output: .output }
        }
    }
    /// The tool it opens; a web page is none. Code's is its pinned Changes tab.
    var tool: WorkspaceTool? {
        switch self {
        case .code: .changes; case .terminal: .terminal; case .web: nil
        case .chat: .chat; case .simulator: .simulator; case .output: .output }
    }
    var title: String { self == .code ? String(localized: "Code") : tool?.title ?? String(localized: "Web Page") }
    var symbol: String { self == .code ? "chevron.left.forwardslash.chevron.right" : tool?.symbol ?? "globe" }
}

/// One tab of a tool. A tool's first tab goes by the tool's name alone, which is all the tools with
/// one tab need; another Files or Chat tab adds its number, `files:2`.
struct WorkspaceToolTab: Hashable {
    let tool: WorkspaceTool
    let number: Int
    init(_ tool: WorkspaceTool, number: Int = 1) { self.tool = tool; self.number = number }
    static let changes = Self(.changes), simulator = Self(.simulator), files = Self(.files)
    static let terminal = Self(.terminal), chat = Self(.chat)
    /// What a snapshot saves it as.
    var rawValue: String { number == 1 ? tool.rawValue : "\(tool.rawValue):\(number)" }
    init?(rawValue: String) {
        let parts = rawValue.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard let tool = parts.first.flatMap({ WorkspaceTool(rawValue: String($0)) }) else { return nil }
        guard parts.count == 2 else { self.init(tool); return }
        guard tool.unlimited, let number = Int(parts[1]), number > 1 else { return nil }
        self.init(tool, number: number)
    }
    var id: String { WorkspaceTool.prefix + rawValue }
    init?(id: String) {
        guard id.hasPrefix(WorkspaceTool.prefix) else { return nil }
        self.init(rawValue: String(id.dropFirst(WorkspaceTool.prefix.count)))
    }
}

struct ContextSnapshot: Codable, Equatable, Sendable {
    var pages: [WebPageRecord] = []
    var activeID: String?
    var history: [WebPageRecord] = []
    var pane = "term"
    /// The snapshot without its page visits; file visits stay.
    var clearingPageHistory: ContextSnapshot {
        var copy = self
        let pageIDs = Set(history.map(\.id))
        copy.history = []; copy.historyOrder?.removeAll { pageIDs.contains($0) }
        return copy
    }
    var reviewSection: ReviewSection? = nil
    var documents: [FileDocumentRecord]? = nil
    var tabOrder: [String]? = nil
    /// The tool tabs open, by `WorkspaceToolTab` raw value; their places are in `tabOrder`.
    var tools: [String]? = nil
    /// The chat each Chat tab shows, by the tab's raw value; a tab not in it has none yet.
    var chats: [String: String]? = nil
    var fileHistory: [FileDocumentRecord]? = nil
    var historyOrder: [String]? = nil
}

@MainActor @Observable final class WorkspaceContext: @MainActor Identifiable {
    let id: String
    let sourceURL: String
    var remotePanel: BrowserViewport?
    private(set) var pages: [BrowserPage] = []
    private(set) var documents: [EditorDocumentViewModel] = []
    private(set) var tools: [WorkspaceToolTab] = []
    /// The chat thread each Chat tab shows. A Chat tab missing here shows the new-chat form until a
    /// chat is started in it. Closing the tab forgets the binding, never the chat.
    private(set) var chatThreads: [WorkspaceToolTab: String] = [:]
    private(set) var tabOrder: [String] = []
    private(set) var fileHistory: [FileDocumentRecord] = []
    private(set) var historyOrder: [String] = []
    private(set) var activeID: String? {
        didSet { if oldValue != activeID { remember(); workspaceViewModel?.documentStateChanged() } }
    }
    private(set) var history: [WebPageRecord] = []
    private(set) var pane: WorkspacePane = .term {
        didSet {
            if pane != .off { lastPane = pane } else { maximizeAsked = false }
            if oldValue != pane { workspaceViewModel?.reviewStateChanged() }
        }
    }
    /// Maximize Panel asked for: kept only while the pane is open, so a pane shut by any route
    /// comes back at its own width rather than maximized.
    var maximizeAsked = false
    /// The pane last shown, never `off`: what toggling the context back brings in.
    private(set) var lastPane: WorkspacePane = .term
    private(set) var reviewSection: ReviewSection = .changes {
        didSet { if oldValue != reviewSection { workspaceViewModel?.reviewStateChanged() } }
    }
    var findVisible = false
    var findText = ""
    var error: String?
    @ObservationIgnored var changed: () -> Void = {}
    /// The app-wide history every visit is also recorded in. Nil in a bare context (tests).
    @ObservationIgnored var globalHistory: BrowserHistoryStore?
    /// Shared by every context, as the history is; nil in a bare context.
    @ObservationIgnored var bookmarks: BrowserBookmarkStore?
    /// Forgets the shared history and every context's page visits; a bare context clears its own.
    @ObservationIgnored lazy var clearBrowsingHistory: () -> Void = { [weak self] in
        self?.clearPageHistory(); self?.globalHistory?.clear()
    }
    @ObservationIgnored var activateDocument: (EditorDocumentViewModel) -> Void = { _ in }
    @ObservationIgnored var activatePage: (BrowserPage) -> Void = { _ in }
    /// A loaded page of this context left the screen, and may sleep.
    @ObservationIgnored var pageHidden: () -> Void = {}
    @ObservationIgnored var isOwned: () -> Bool = { true }
    /// Called when a tool's tab closes, so what the app keeps for it (a Terminal tab's shell) goes too.
    @ObservationIgnored var toolClosed: (WorkspaceToolTab) -> Void = { _ in }
    @ObservationIgnored private let closeCoordinator: EditorCloseCoordinator
    @ObservationIgnored private let pageFactory: BrowserPageFactory
    @ObservationIgnored private let documentFactory: any DocumentFeatureFactory
    /// The address field's worktree search. Made when first asked for, so a context that never
    /// searches has none to retire.
    var fileSearch: FileSearchViewModel {
        if let searchModel { return searchModel }
        let model = documentFactory.fileSearch()
        searchModel = model
        return model
    }
    @ObservationIgnored private var searchModel: FileSearchViewModel?
    /// The Files tab's tree; it lists through the same service as the address field's search.
    /// Made when first asked for, so a context that never shows it has none to retire.
    var worktreeFiles: WorktreeFilesViewModel { worktreeFiles(for: nil) }
    /// The tree `tab` shows. Each Files tab past the first has its own, so its filter and its
    /// shown tree are its own, as each web page keeps its own place; the first Files tab and the
    /// file tabs (nil) share one.
    func worktreeFiles(for tab: WorkspaceToolTab?) -> WorktreeFilesViewModel {
        let key = tab.flatMap { $0.tool == .files ? $0.number : nil } ?? 1
        if let model = filesModels[key] { return model }
        let model = WorktreeFilesViewModel()
        model.service = { [weak self] in self?.fileSearch.service() }
        model.onAction = { [weak self] action in
            switch action { case .open(let path): self?.openFromTree(path) }
        }
        filesModels[key] = model
        return model
    }
    /// By Files tab number; 1 is the shared tree.
    @ObservationIgnored private var filesModels: [Int: WorktreeFilesViewModel] = [:]
    /// The worktree's trees and search go with the context: a listing still running must not land.
    func retireWorktreeFiles() { filesModels.values.forEach { $0.retire() }; searchModel?.retire() }
    /// A file picked from the tree opens in a tab of its own beside the one it was picked from, or
    /// selects the tab it already has; the explorer stays open for the next pick.
    func openFromTree(_ path: String) { openFile(path) }

    private(set) var workspaceViewModel: SessionWorkspaceViewModel?

    func configureWorkspace(factory: any WorkspaceFeatureFactory, service: any WorkspaceServing) {
        guard workspaceViewModel == nil else { return }
        workspaceViewModel = factory.workspace(context: self, service: service)
    }

    init(id: String, sourceURL: String, title: String, snapshot: ContextSnapshot? = nil,
         pageFactory: BrowserPageFactory = BrowserPageFactory(),
         documentFactory: any DocumentFeatureFactory = NativeDocumentFeatureFactory(),
         closeCoordinator: EditorCloseCoordinator? = nil) {
        self.id = id; self.sourceURL = sourceURL
        self.pageFactory = pageFactory
        self.documentFactory = documentFactory
        self.closeCoordinator = closeCoordinator ?? EditorCloseCoordinator(factory: documentFactory)
        if let snapshot {
            var ids: Set<String> = []
            pages = snapshot.pages.filter { safeWebURL($0.url) != nil && ids.insert($0.id).inserted }.map(pageFactory.make)
            history = Array(snapshot.history.filter { safeWebURL($0.url) != nil }.suffix(100))
            documents = (snapshot.documents ?? []).filter { $0.path.hasPrefix("/") && ids.insert($0.id).inserted }.map { documentFactory.editor(record: $0) }
            tools = (snapshot.tools ?? []).compactMap(WorkspaceToolTab.init(rawValue:)).filter { ids.insert($0.id).inserted }
            for (raw, thread) in snapshot.chats ?? [:] {
                if let tab = WorkspaceToolTab(rawValue: raw), tab.tool == .chat, tools.contains(tab), !thread.isEmpty { chatThreads[tab] = thread }
            }
            tabOrder = Self.order(snapshot.tabOrder, ids: pages.map(\.id) + documents.map(\.id) + tools.map(\.id))
            fileHistory = snapshot.fileHistory ?? []
            historyOrder = Self.order(snapshot.historyOrder, ids: history.map(\.id) + fileHistory.map(\.id))
            activeID = tabOrder.contains(snapshot.activeID ?? "") ? snapshot.activeID : tabOrder.first
            // The active tab decides the pane. A snapshot from before tools were tabs said Diff with
            // its pane alone: it gets a Changes tab.
            pane = WorkspacePane(saved: snapshot.pane) ?? .term
            if snapshot.tools == nil, pane == .diff {
                tools = [.changes]; tabOrder.append(WorkspaceTool.changes.id); activeID = WorkspaceTool.changes.id
            }
            if pane != .off { pane = activeTool?.pane ?? .term }
            reviewSection = snapshot.reviewSection ?? .changes
            lastPane = pane == .off ? .term : pane
        } else if safeWebURL(sourceURL) != nil {
            let page = pageFactory.make(.init(url: sourceURL, title: title))
            pages = [page]; tabOrder = [page.id]; activeID = page.id
        } else {
            // Nothing to show beside the terminal: a session started from no page, and the scratch
            // Terminal, open on the shell alone rather than on an empty browser. Toggling the
            // context back, or opening any page or file, brings the pane in — `lastPane` still
            // says the pages and files.
            pane = .off
        }
        pages.forEach(wire)
        documents.forEach(wire)
        remember()
    }

    var activeDocument: EditorDocumentViewModel? { documents.first { $0.id == activeID } }
    /// The tool whose tab is active, if the active tab is a tool's.
    var activeTool: WorkspaceTool? { activeID.flatMap(WorkspaceToolTab.init(id:)).flatMap { tools.contains($0) ? $0.tool : nil } }
    /// Counts tabs opened, closed and moved by hand, never a restore: what the tab bar animates on.
    private(set) var tabEdits = 0
    /// Tabs changed in place — a blank tab giving its place to what was picked in it — are not edits:
    /// the strip swaps them rather than closing one and opening the other.
    func inPlace(_ change: () -> Void) {
        let edits = tabEdits
        change()
        tabEdits = edits
    }
    /// The empty-state page the bar opened itself: unlike Cmd-T it must not take the keyboard.
    var fillerPageID: String?
    /// The web pages' empty page: the pane's own blank one, with no other open. No tab or address stands over it until New Tab is asked for.
    var emptyPage: BrowserPage? {
        guard pages.count == 1, let page = pages.first, page.id == fillerPageID, page.controls.isBlank else { return nil }
        return page
    }
    /// The tabs the strip shows and cycling walks: every tab — pages, files and tools — in their
    /// order. A blank page is a New Tab there until what is typed or picked in it takes its place.
    var tabs: [WorkspaceTab] { tabOrder.compactMap(tab) }
    /// The tabs the context pane's strip shows: all of them. As in Raycast Agents' panel, a pane with
    /// no tab shows a New Tab, the blank page it opened for itself, never an empty strip.
    var stripTabs: [WorkspaceTab] { tabs }
    /// The tool last in the order other than Diff — the explorer, the Simulator or Live — which
    /// leaving Diff goes back to when there is no page or file.
    private var lastToolBesidesDiff: WorkspaceTab? {
        tabOrder.reversed().lazy.compactMap(tab).first { if case .tool(let tab) = $0 { tab.tool != .changes } else { false } }
    }
    /// The page or file last shown, which the tabs go back to and a save on the Simulator keeps.
    /// Noted whenever the active tab changes, and on restore.
    private(set) var lastShownID: String?
    /// The tab last shown of each kind, which its icon in the strip goes back to.
    private var lastOfKind: [PaneKind: String] = [:]
    /// The kind on show.
    var kind: PaneKind? { activeID.flatMap(tab).map(PaneKind.init) }
    /// Code's Changes tab is pinned first, wherever it was moved.
    func tabs(of kind: PaneKind) -> [WorkspaceTab] {
        let open = tabs.filter { PaneKind($0) == kind }
        guard kind == .code else { return open }
        return open.filter(\.isChanges) + open.filter { !$0.isChanges }
    }
    /// The tab the kind's icon shows: the one shown last, else its last. None when it has none open.
    func lastTab(of kind: PaneKind) -> WorkspaceTab? {
        let open = tabs(of: kind)
        return open.first { $0.id == lastOfKind[kind] } ?? open.last
    }
    private func remember() {
        guard let id = activeID else { return }
        if let tab = tab(id) { lastOfKind[PaneKind(tab)] = id }
        if pages.contains(where: { $0.id == id }) || documents.contains(where: { $0.id == id }) { lastShownID = id }
    }
    var visits: [WorkspaceVisit] { historyOrder.compactMap { id in
        if let page = history.first(where: { $0.id == id }) { return .page(page) }
        return fileHistory.first(where: { $0.id == id }).map(WorkspaceVisit.file)
    } }
    func tab(_ id: String) -> WorkspaceTab? {
        if let page = pages.first(where: { $0.id == id }) { return .page(page) }
        if let tool = WorkspaceToolTab(id: id), tools.contains(tool) { return .tool(tool) }
        return documents.first(where: { $0.id == id }).map(WorkspaceTab.file)
    }
    fileprivate static func order(_ preferred: [String]?, ids: [String]) -> [String] {
        var seen: Set<String> = []
        return ((preferred ?? []) + ids).filter { ids.contains($0) && seen.insert($0).inserted }
    }
    var activePage: BrowserPage? { pages.first { $0.id == activeID } }
    /// The Simulator's tab and Output's are never saved: what they show belongs to this launch, so a
    /// restored workspace opens on the page or file last shown instead, never on another tool.
    var snapshot: ContextSnapshot {
        let passing = Set(WorkspaceTool.allCases.filter(\.passing).map(\.id))
        let saved = passing.contains(activeID ?? "") ? lastShownID.flatMap { tabOrder.contains($0) ? $0 : nil }
            ?? tabOrder.last(where: { WorkspaceTool(id: $0) == nil }) : activeID
        return .init(pages: pages.map(\.record), activeID: saved, history: history,
                     pane: pane == .simulator ? WorkspacePane.term.rawValue : pane.rawValue,
                     reviewSection: reviewSection, documents: documents.map(\.record), tabOrder: tabOrder.filter { !passing.contains($0) },
                     tools: tools.filter { !$0.tool.passing }.map(\.rawValue),
                     chats: chatThreads.isEmpty ? nil : Dictionary(uniqueKeysWithValues: chatThreads.map { ($0.key.rawValue, $0.value) }),
                     fileHistory: fileHistory, historyOrder: historyOrder)
    }
    func setReviewSection(_ value: ReviewSection) { reviewSection = value; changed() }
    /// Diff and Simulator are tabs: asking for either opens its tab, or selects it. The pages and
    /// files leave a tool's tab for the last page or file.
    func setPane(_ value: WorkspacePane) {
        switch value {
        case .diff: openTool(.changes)
        case .simulator: openTool(.simulator)
        case .term:
            // The page or file shown last, else the last in the order. Selected as a click would
            // select it, so a page not loaded yet is loaded.
            if activeID == nil || (activeTool.map { $0.pane != .term } ?? false),
               let id = lastShownID.flatMap({ tabOrder.contains($0) ? $0 : nil }) ?? tabOrder.last(where: { WorkspaceTool(id: $0) == nil }),
               let tab = tab(id) {
                select(tab)
            } else {
                pane = .term; changed()
            }
        case .off: pane = .off; changed()
        }
    }
    /// A tool's tab, opened after the active tab or selected where it already is. A blank tab being
    /// typed in is left alone.
    /// `replacingBlank`: picked from a blank tab's start page, the tool takes that tab's place.
    /// `another`: a tool with no limit on its tabs (`WorkspaceTool.unlimited`) opens one more, as a
    /// new web page does, rather than going back to one it has.
    func openTool(_ tool: WorkspaceTool, replacingBlank: Bool = false, another: Bool = false) {
        let blank = replacingBlank ? replaceableBlank : nil
        let open = tools.filter { $0.tool == tool }
        // Of several tabs, the one shown, else the first.
        let existing = another && tool.unlimited ? nil : open.first { $0.id == activeID } ?? open.first
        // One already open is selected, and the blank closes as any tab does.
        if let existing {
            select(.tool(existing))
            if let blank { close(blank) }
            return
        }
        // A new tab takes the blank's place in place.
        func add() {
            // The lowest number free: the first tab goes by the tool's name alone.
            let taken = Set(open.map(\.number))
            let tab = WorkspaceToolTab(tool, number: (1...).first { !taken.contains($0) }!)
            tools.append(tab); insert(tab.id)
            select(.tool(tab))
        }
        if let blank { inPlace { add(); close(blank) } } else { add() }
    }
    /// A Chat tab for `thread`: the one already showing it, else a new one after the active tab. With
    /// no thread, a new tab that shows the new-chat form.
    @discardableResult func openChat(thread: String? = nil, replacingBlank: Bool = false) -> WorkspaceToolTab {
        if let thread, let existing = tools.first(where: { chatThreads[$0] == thread }) {
            let blank = replacingBlank ? replaceableBlank : nil
            select(.tool(existing))
            if let blank { close(blank) }
            return existing
        }
        openTool(.chat, replacingBlank: replacingBlank, another: true)
        let tab = activeID.flatMap(WorkspaceToolTab.init(id:)) ?? .chat
        if let thread { chatThreads[tab] = thread; changed() }
        return tab
    }
    /// The chat a Chat tab shows, once one is started in it.
    func chatThread(for tab: WorkspaceToolTab) -> String? { chatThreads[tab] }
    /// A chat started in a Chat tab's form: the tab shows it from now on.
    func bindChat(_ tab: WorkspaceToolTab, thread: String) {
        guard tab.tool == .chat, tools.contains(tab), chatThreads[tab] != thread else { return }
        chatThreads[tab] = thread; changed()
    }
    /// The blank tab a pick from its start page replaces.
    var replaceableBlank: BrowserPage? { activePage.flatMap { $0.controls.isBlank ? $0 : nil } }
    /// The pages and files, as asked for by leaving a tool or bringing the pane in. With only tools
    /// open there is no page to show: a new tab, its start page, rather than a tool's tab over
    /// nothing. Not for a caller about to open a page itself, as Cmd-T does.
    /// Leaving Diff with no page or file, a tool of the strip is shown rather than a new tab beside it.
    func showPages() {
        setPane(.term)
        guard let tool = activeTool, tool.pane != .term else { return }
        if tool == .changes, let strip = lastToolBesidesDiff { select(strip) } else { fillerPageID = openBlankPage().id }
    }
    /// The pane last shown, unless this workspace can no longer show it (`presentable`).
    func present() {
        guard pane == .off else { return }
        let shown = workspaceViewModel?.presentable(lastPane) ?? lastPane
        if shown == .term { showPages() } else { setPane(shown) }
    }
    func select(_ page: BrowserPage) {
        activeID = page.id; pane = .term; activatePage(page); changed()
    }
    func select(_ tab: WorkspaceTab) {
        switch tab { case .page(let page): select(page)
        case .file(let file): activeID = file.id; pane = .term; activateDocument(file); changed()
        case .tool(let toolTab): activeID = toolTab.id; pane = toolTab.tool.pane; changed() }
    }
    func cycle(_ direction: Int) {
        let order = tabs.map(\.id)
        guard !order.isEmpty else { return }
        // From no tab at all, the first tab is next and the last previous, as from just before
        // the strip.
        let index = order.firstIndex(of: activeID ?? "") ?? (direction > 0 ? -1 : order.count)
        if let tab = tab(order[(index + direction + order.count) % order.count]) { select(tab) }
    }
    @discardableResult func openFile(_ path: String, line: Int = 1, column: Int = 1) -> EditorDocumentViewModel? {
        guard path.hasPrefix("/"), !path.contains("\0") else { error = String(localized: "Choose an absolute file path."); return nil }
        let path = (path as NSString).standardizingPath
        // A file opened from a blank tab — its address field, or its start page — takes its place.
        let blank = replaceableBlank
        fileSearch.reset()
        // An open file is selected, and the blank closes as any tab does.
        if let file = documents.first(where: { $0.record.path == path }) {
            select(.file(file)); file.focus(line: line, column: column)
            if let blank { close(blank) }
            return file
        }
        // A new file's tab takes the blank's place in place.
        let file = documentFactory.editor(record: .init(path: path))
        func add() {
            documents.append(file); wire(file); insert(file.id); noteHistory(file.record)
            select(.file(file)); file.focus(line: line, column: column)
        }
        if let blank { inPlace { add(); close(blank) } } else { add() }
        return file
    }
    private func insert(_ id: String, atEnd: Bool = false) {
        let index = atEnd ? tabOrder.endIndex : tabOrder.firstIndex(of: activeID ?? "").map { $0 + 1 } ?? tabOrder.endIndex
        tabOrder.insert(id, at: index); tabEdits += 1
        pages.sort { tabOrder.firstIndex(of: $0.id)! < tabOrder.firstIndex(of: $1.id)! }
    }
    /// Moves a tab before another, or to the end for nil. Pages and files share one order and one bar.
    func moveTab(_ id: String, before target: String?) {
        guard id != target, let from = tabOrder.firstIndex(of: id) else { return }
        var order = tabOrder
        order.remove(at: from)
        order.insert(id, at: target.flatMap(order.firstIndex(of:)) ?? order.endIndex)
        guard order != tabOrder else { return }
        tabOrder = order; tabEdits += 1
        pages.sort { tabOrder.firstIndex(of: $0.id)! < tabOrder.firstIndex(of: $1.id)! }
        changed()
    }
    /// Closes a tab as its Close or Cmd-W does. The last of its kind leaves its kind's empty tab in its place, swapped rather than folded away
    /// and another opened out: closing never goes to another kind, nor shuts the pane. The empty tab itself has nothing to close.
    func closeByHand(_ tab: WorkspaceTab) {
        let kind = PaneKind(tab)
        if case .file(let file) = tab { return close(file, leavingFiles: workspaceViewModel?.listsWorktree == true) }
        guard tabs(of: kind).count == 1 else { return close(tab) }
        guard !isBlank(tab) else { return }
        // One not on show just goes.
        guard activeID == tab.id || tabs.count == 1 else { return close(tab) }
        switch (kind, tab) {
        case (.chat, .tool(let tool)), (.terminal, .tool(let tool)):
            leaveEmpty(tool.tool) { close(tab) }
        case (.web, .page(let page)) where page.controls.isBlank:
            page.controls.setEditingAddress(false)
            fillerPageID = page.id
        case (.web, _): leaveBlankPage { close(tab) }
        case (.simulator, _) where workspaceViewModel?.simulator != nil:
            // The tab stays, but a paired device has no more to see in it.
            if remotePanel?.tab == tab.id { remotePanel?.end() }
            workspaceViewModel?.simulator?.putAway()
        // Diff and the build's log have no empty tab.
        default: if tabs.count == 1 { leaveBlankPage { close(tab) } } else { close(tab) }
        }
    }
    /// The pane's own, so it does not take the keyboard.
    private func leaveBlankPage(_ close: () -> Void) {
        inPlace {
            let blank = openBlankPage()
            close()
            fillerPageID = blank.id
        }
    }
    /// The kind's empty tab, with no other tab shown between: one gone to for a moment would load its page.
    private func leaveEmpty(_ tool: WorkspaceTool, _ close: () -> Void) {
        inPlace {
            leaving = true
            close()
            leaving = false
            openTool(tool)
        }
    }
    @ObservationIgnored private var leaving = false
    /// A file closes later, once it may: what it leaves is looked at then.
    private func close(_ file: EditorDocumentViewModel, leavingFiles: Bool) {
        closeCoordinator.requestClose([file], isOwned: { [weak self, weak file] in
            guard let self, let file else { return false }
            return isOwned() && documents.contains { $0 === file }
        }, commit: { [weak self, weak file] in
            guard let self, let file else { return }
            // The last of Code's tabs leaves the explorer's empty page; with Changes open it gives way to it.
            guard leavingFiles, activeID == file.id, tabs(of: .code).count == 1 else { return remove(file) }
            leaveEmpty(.files) { self.remove(file) }
        })
    }
    /// There is nothing in it yet: the web pages' empty page, a Files tab, a Chat tab with neither a chat nor a new one's form, a Terminal with no shell asked for, or a Simulator with no device.
    func isBlank(_ tab: WorkspaceTab) -> Bool {
        switch tab {
        case .page(let page): page === emptyPage
        case .tool(let tool) where tool.tool == .chat: chatThread(for: tool) == nil && workspaceViewModel?.paneChat(for: tool)?.form == nil
        case .tool(let tool) where tool.tool == .files: true
        case .tool(let tool) where tool.tool == .simulator: workspaceViewModel?.simulator?.isEmpty ?? true
        case .tool(let tool) where tool.tool == .terminal: workspaceViewModel.map { $0.shell(for: tool) == nil && !$0.startsShell(tool) } ?? true
        case .tool, .file: false
        }
    }
    func close(_ tab: WorkspaceTab) {
        switch tab { case .page(let page): close(page)
        case .file(let file): close(file, leavingFiles: false)
        case .tool(let tool):
            guard tools.contains(tool) else { return }
            tools.removeAll { $0 == tool }
            // The tab's chat stays in the backend and the lists; only its page goes.
            if tool.tool == .chat { chatThreads[tool] = nil; workspaceViewModel?.chatTabClosed(tool) }
            if tool.tool == .terminal { workspaceViewModel?.shellTabClosed(tool) }
            removeTab(tool.id, of: PaneKind(tab))
            // A later Files tab's own tree goes with it; the number's next tab starts afresh. The
            // first tree stays, as the file tabs show it, but the last Files tab gone takes its
            // filter, so the next Files tab opens on the whole tree.
            if tool.tool == .files, tool.number > 1 { filesModels.removeValue(forKey: tool.number)?.retire() }
            if tool.tool == .files, !tools.contains(where: { $0.tool == .files }) { filesModels[1]?.query = "" }
            toolClosed(tool)
        }
    }
    func remove(_ file: EditorDocumentViewModel) {
        guard documents.contains(where: { $0 === file }) else { return }
        noteHistory(file.record); file.dispose(); documents.removeAll { $0 === file }
        removeTab(file.id, of: .code)
    }
    /// A tab closed while shown gives way to the last of its kind, else to the last tab there is. The
    /// last one gone leaves the tabs' pane, where the bar opens a blank page.
    private func removeTab(_ id: String, of kind: PaneKind) {
        if remotePanel?.tab == id { remotePanel?.end() }
        tabOrder.removeAll { $0 == id }; tabEdits += 1
        if activeID == id, leaving { activeID = nil } else if activeID == id {
            activeID = tabs(of: kind).last?.id ?? tabOrder.last
            if let activeID, let tab = tab(activeID) { select(tab) }
            else if pane != .off { pane = .term }
        }
        changed()
    }
    /// `allowDuplicate` opens another tab even when the address is already open, as a link that
    /// asked for a new window must; otherwise the open page is selected instead.
    @discardableResult func open(_ url: String, title: String = "", configuration: WKWebViewConfiguration? = nil,
                                 allowDuplicate: Bool = false) -> BrowserPage? {
        guard safeWebURL(url) != nil || (configuration != nil && url == "about:blank") else {
            error = String(localized: "Enter an HTTP or HTTPS address."); return nil
        }
        if configuration == nil, !allowDuplicate, let existing = pages.first(where: { $0.url == url }) { select(existing); return existing }
        let empty = emptyPage
        let page = pageFactory.make(.init(url: url, title: title.isEmpty ? (URL(string: url)?.host ?? url) : title))
        wire(page)
        pages.append(page); insert(page.id)
        if let configuration { page.materialize(configuration: configuration, load: false) }
        error = nil
        select(page)
        noteHistory(page.record)
        // The first page takes the empty one's place.
        if let empty { inPlace { close(empty) } }
        return page
    }
    /// The address a new, still-empty page carries until the user enters one.
    static let blankPageURL = "about:blank"
    static func isBlankAddress(_ url: String) -> Bool { url.hasPrefix(blankPageURL) }

    /// A new empty tab. It is never persisted or noted in history until it has a web address.
    @discardableResult func openBlankPage() -> BrowserPage {
        // The blank page the pane opened for itself becomes the new tab, not a second one behind it.
        if let id = fillerPageID, let filler = pages.first(where: { $0.id == id }), filler.controls.isBlank {
            fillerPageID = nil
            tabOrder.removeAll { $0 == id }; insert(id, atEnd: true)
            error = nil
            select(filler)
            return filler
        }
        let page = pageFactory.make(.init(url: Self.blankPageURL, title: ""))
        wire(page)
        // At the end, as Safari's New Tab: the tabs already open keep their places.
        pages.append(page); insert(page.id, atEnd: true)
        error = nil
        select(page)
        return page
    }

    func close(_ page: BrowserPage) {
        guard let index = pages.firstIndex(where: { $0 === page }) else { return }
        noteHistory(page.record)
        page.evict()
        pages.remove(at: index)
        removeTab(page.id, of: .web)
    }
    func apply(_ snapshot: ContextSnapshot) {
        // Used only for the first backend load, before the user edits this context.
        pages.forEach { $0.evict() }; documents.forEach { $0.dispose() }
        let restored = WorkspaceContext(id: id, sourceURL: sourceURL, title: "", snapshot: snapshot, pageFactory: pageFactory, documentFactory: documentFactory, closeCoordinator: closeCoordinator)
        pages = restored.pages; activeID = restored.activeID; history = restored.history; pane = restored.pane
        lastPane = restored.lastPane; tools = restored.tools; chatThreads = restored.chatThreads
        workspaceViewModel?.chatTabsRestored()
        reviewSection = restored.reviewSection
        documents = restored.documents; tabOrder = restored.tabOrder; fileHistory = restored.fileHistory; historyOrder = restored.historyOrder
        documents.forEach(wire)
        pages.forEach(wire)
        remember()
    }
    private func noteHistory(_ page: WebPageRecord) {
        guard safeWebURL(page.url) != nil else { return }
        globalHistory?.note(page)
        history.removeAll { $0.url == page.url }
        history.append(page)
        historyOrder.removeAll { id in !history.contains { $0.id == id } && !fileHistory.contains { $0.id == id } }
        historyOrder.removeAll { $0 == page.id }; historyOrder.append(page.id)
        trimHistory()
    }
    private func noteHistory(_ file: FileDocumentRecord) {
        fileHistory.removeAll { $0.path == file.path }; fileHistory.append(file)
        historyOrder.removeAll { id in !history.contains { $0.id == id } && !fileHistory.contains { $0.id == id } }
        historyOrder.removeAll { $0 == file.id }; historyOrder.append(file.id); trimHistory()
    }
    /// Forgets every page visit in this context, keeping file visits. Saved so the snapshot
    /// cannot re-seed the shared history on the next launch.
    func clearPageHistory() {
        guard !history.isEmpty else { return }
        let pageIDs = Set(history.map(\.id))
        historyOrder.removeAll { pageIDs.contains($0) }
        history.removeAll()
        changed()
    }
    private func trimHistory() {
        historyOrder = Array(historyOrder.suffix(100))
        history.removeAll { !historyOrder.contains($0.id) }; fileHistory.removeAll { !historyOrder.contains($0.id) }
    }
    private func wire(_ file: EditorDocumentViewModel) { file.changed = { [weak self] in self?.changed() } }
    private func wire(_ page: BrowserPage) {
        page.isOwned = { [weak self, weak page] in
            guard let self, let page else { return false }
            return isOwned() && pages.contains { $0 === page }
        }
        page.changed = { [weak self, weak page] in
            guard let self, let page else { return }
            noteHistory(page.record); changed()
        }
        page.hidden = { [weak self] in self?.pageHidden() }
        page.openPopup = { [weak self, weak page] url, configuration, openedLink in
            guard let self else { return nil }
            // Scripted popups (window.open, OAuth and payment flows, about:blank) need the child
            // web view back so the opener handshake completes, whatever panel they are in.
            guard openedLink, url.absoluteString != "about:blank" else {
                let popup = open(url.absoluteString, configuration: configuration)
                popup?.opener = page
                return popup?.webView
            }
            // The user opening a link into a new window is a page they asked for: it opens as
            // another of this panel's pages.
            open(url.absoluteString, allowDuplicate: true)
            return nil
        }
    }
}

@MainActor @Observable final class ViewerStore {
    let closeCoordinator: EditorCloseCoordinator
    let fileOpen: FileOpenViewModel
    let fileOpenCoordinator: FileOpenCoordinator
    private(set) var contexts: [String: WorkspaceContext] = [:]
    private(set) var activeContextID: String? {
        didSet {
            guard oldValue != activeContextID else { return }
            fileOpen.cancel()
            oldValue.flatMap { contexts[$0] }?.workspaceViewModel?.setActive(false)
            active?.workspaceViewModel?.setActive(true)
            activeContextChanged()
        }
    }
    @ObservationIgnored var prepareContext: (WorkspaceContext) -> Void = { _ in }
    /// Called after a context leaves `contexts`, so owners can drop what they hold for it.
    /// Whether a pane shell of a task not opened yet still runs from before this launch.
    @ObservationIgnored var shellRuns: (_ contextID: String, WorkspaceToolTab) -> Bool = { _, _ in false }
    @ObservationIgnored var contextRemoved: (WorkspaceContext) -> Void = { _ in }
    /// Called after `active` changes: the context a selection shows is now a different one, or none.
    @ObservationIgnored var activeContextChanged: () -> Void = {}
    @ObservationIgnored private var api: APIClient?
    /// Every context's last snapshot, open or not: what `cacheURL` holds between launches.
    @ObservationIgnored private var saved: [String: ContextSnapshot] = [:]
    /// Whether the file's contents are in `saved`, or there was no file. A file that was not read
    /// is never written over: it is set aside first.
    @ObservationIgnored private var readFromDisk = false
    /// The write a change asked for, half a second on: a page's title, address and loading state each change, and the file
    /// holds every context's snapshot, so one write is made for a run of them. Written at once on stop and quit.
    @ObservationIgnored private var pendingWrite: Task<Void, Never>?
    @ObservationIgnored private var quitObserver: (any NSObjectProtocol)?
    /// Why the last write failed, for the app to show; nil while writes succeed.
    @ObservationIgnored private(set) var lastError: String?
    /// What happened to a saved file that could not be read, told once at startup. Unlike
    /// `lastError`, a later successful write does not clear it.
    @ObservationIgnored private var recoveryNotice: String?
    @ObservationIgnored private let pageFactory: BrowserPageFactory
    @ObservationIgnored private let documentFactory: any DocumentFeatureFactory
    /// Shared by every context: pages visited anywhere, for the start page and address bar.
    let browserHistory: BrowserHistoryStore
    /// Shared by every context: the pages bookmarked from any panel.
    let browserBookmarks: BrowserBookmarkStore
    private let cacheURL: URL?
    private let pageLimits: PageSleeper.Limits
    /// `pending` named the snapshots not yet mirrored to the backend; nothing is mirrored now, and
    /// the field stays so files written before that still decode.
    private struct Cache: Codable { let snapshots: [String: ContextSnapshot]; let pending: Set<String> }
    init(cacheURL: URL? = nil, pageLimits: PageSleeper.Limits = .init(),
         browserHistory: BrowserHistoryStore = BrowserHistoryStore(),
         browserBookmarks: BrowserBookmarkStore = BrowserBookmarkStore(),
         pageFactory: BrowserPageFactory = BrowserPageFactory(),
         documentFactory: any DocumentFeatureFactory = NativeDocumentFeatureFactory(),
         closeCoordinator: EditorCloseCoordinator? = nil) {
        self.cacheURL = cacheURL
        self.pageLimits = pageLimits
        self.browserHistory = browserHistory
        self.browserBookmarks = browserBookmarks
        self.pageFactory = pageFactory
        self.documentFactory = documentFactory
        self.closeCoordinator = closeCoordinator ?? EditorCloseCoordinator(factory: documentFactory)
        fileOpen = documentFactory.fileOpen()
        fileOpenCoordinator = documentFactory.fileOpenCoordinator()
        fileOpenCoordinator.bind(fileOpen, activeContext: { [weak self] in self?.active })
        if cacheURL != nil {
            quitObserver = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.flushPageTabs() }
            }
        }
        guard let cacheURL, FileManager.default.fileExists(atPath: cacheURL.path) else {
            // No file: nothing saved on this Mac yet.
            readFromDisk = true
            return
        }
        guard let data = try? Data(contentsOf: cacheURL) else {
            // Unread (an I/O error): set aside before the first write.
            recoveryNotice = String(localized: "The saved page tabs could not be read; they start empty.")
            return
        }
        guard let cache = try? JSONDecoder().decode(Cache.self, from: data) else {
            // A file this build wrote that no longer reads: set aside now, for a look.
            recoveryNotice = setAside(cacheURL)
                ? String(localized: "The saved page tabs could not be read and were set aside.")
                : String(localized: "The saved page tabs could not be read; they start empty.")
            return
        }
        // Sidebar tabs are gone: their snapshots (`tab:<id>`) have no context to restore into, and
        // are dropped rather than seeding history; the next write leaves them out of the file.
        saved = cache.snapshots.filter { !$0.key.hasPrefix("tab:") }
        readFromDisk = true
        // Pages visited in a context not opened this launch still belong in the address bar.
        for snapshot in saved.values { browserHistory.seed(snapshot.history) }
    }

    /// The notice, once: nil after it is taken.
    func takeRecoveryNotice() -> String? {
        defer { recoveryNotice = nil }
        return recoveryNotice
    }

    /// Moves the file out of the way as `page-tabs.json.broken`, for a look, and frees the path.
    /// `false` when it could not be moved, in which case the path is still not the store's to write.
    private func setAside(_ cacheURL: URL) -> Bool {
        guard FileManager.default.setAsideBroken(cacheURL) else { return false }
        readFromDisk = true
        return true
    }

    var active: WorkspaceContext? { activeContextID.flatMap { contexts[$0] } }
    func configure(_ document: EditorDocumentViewModel) {
        guard let api else { return }
        document.connect(service: documentFactory.editorService(api: api), makeSurface: { [documentFactory] in documentFactory.editorSurface(baseURL: api.baseURL) })
    }
    /// `directory` is where the panel starts: the session's worktree, so a file is picked from it.
    func openFile(in context: WorkspaceContext, directory: String? = nil) {
        guard active === context, !closeCoordinator.isPresenting else { return }
        fileOpen.begin(contextID: context.id, directory: directory)
    }
    /// Whether any document is open in these contexts, or on a file under these worktrees: what
    /// `closeDocuments` would have to close, and could ask about.
    func hasDocuments(contextIDs: Set<String>, worktrees: [String]) -> Bool {
        contexts.values.contains { context in
            context.documents.contains { Self.affects($0, context: context, contextIDs: contextIDs, worktrees: worktrees) }
        }
    }

    private static func affects(_ document: EditorDocumentViewModel, context: WorkspaceContext,
                                contextIDs: Set<String>?, worktrees: [String]) -> Bool {
        if contextIDs == nil || contextIDs!.contains(context.id) { return true }
        let path = URL(fileURLWithPath: document.record.path).resolvingSymlinksInPath().path
        return worktrees.contains { root in
            let root = URL(fileURLWithPath: root).resolvingSymlinksInPath().path
            return path == root || path.hasPrefix(root + "/")
        }
    }

    func closeDocuments(contextIDs: Set<String>? = nil, worktrees: [String] = []) async -> Bool {
        fileOpen.cancel()
        func affected(_ document: EditorDocumentViewModel, context: WorkspaceContext) -> Bool {
            Self.affects(document, context: context, contextIDs: contextIDs, worktrees: worktrees)
        }
        while true {
            let targets = contexts.values.flatMap { context in
                context.documents.filter { affected($0, context: context) }.map { (context, $0) }
            }
            if targets.isEmpty { return true }
            guard await closeCoordinator.close(targets.map { $0.1 }, isOwned: {
                targets.allSatisfy { context, document in
                    contexts[context.id] === context && context.documents.contains { $0 === document }
                }
            }, commit: {
                for (context, document) in targets { context.remove(document) }
            }) else { return false }
            // Include documents opened by other routes while a save awaits.
        }
    }
    /// Contexts are restored from `cacheURL` when the store is made; connecting only gives the
    /// documents their editor service.
    func connect(_ api: APIClient) {
        fileOpenCoordinator.enabled = true
        self.api = api
        contexts.values.flatMap(\.documents).forEach(configure)
    }
    private func workspace(id: String, url: String, title: String) -> WorkspaceContext {
        // An open context is already wired. Writing `contexts` or its observed properties again
        // would invalidate every view of the workspace on screen, on every sidebar switch.
        if let existing = contexts[id] { prepareContext(existing); return existing }
        let context = WorkspaceContext(id: id, sourceURL: url, title: title,
                                       snapshot: saved[id], pageFactory: pageFactory, documentFactory: documentFactory, closeCoordinator: closeCoordinator)
        contexts[id] = context
        context.globalHistory = browserHistory
        context.bookmarks = browserBookmarks
        context.clearBrowsingHistory = { [weak self] in self?.clearBrowsingHistory() }
        context.fileSearch.service = { [weak self] in
            guard let self, let api else { return nil }
            return documentFactory.fileSearchService(api: api)
        }
        browserHistory.seed(context.history)
        context.isOwned = { [weak self, weak context] in
            guard let self, let context else { return false }
            return contexts[context.id] === context
        }
        prepareContext(context)
        context.changed = { [weak self, weak context] in
            if let context { self?.save(context) }
        }
        context.activatePage = { [weak self] in self?.activate($0) }
        context.pageHidden = { [weak self] in self?.sleeper.pageHidden() }
        context.activateDocument = { [weak self] in self?.configure($0) }
        context.documents.forEach(configure)
        return context
    }
    /// The tabs a paired device would find in the panel, in its order, without opening one that was not opened yet.
    /// Nil when there are none, and empty for the page a task was started from, which has no name until it is opened.
    func sharedTabs(id: String, url: String) -> [RemoteBrowserFrame.Tab]? {
        let tabs: [RemoteBrowserFrame.Tab]
        if let context = contexts[id] {
            tabs = BrowserViewport.shared(context).map { BrowserViewport.named($0, in: context) }
        } else if let saved = saved[id] {
            let all = saved.pages.filter { safeWebURL($0.url) != nil }.map(BrowserViewport.named)
                + (saved.documents ?? []).map { BrowserViewport.named(file: $0.id, $0.title) }
                + (saved.tools ?? []).compactMap(WorkspaceToolTab.init(rawValue:)).filter { tab in
                    switch tab.tool { case .terminal: shellRuns(id, tab); case .output, .simulator: false; case .chat: saved.chats?[tab.rawValue] != nil; default: true }
                }.map(BrowserViewport.named)
            let byID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            tabs = WorkspaceContext.order(saved.tabOrder, ids: all.map(\.id)).compactMap { byID[$0] }
        } else {
            return safeWebURL(url) == nil ? nil : []
        }
        return tabs.isEmpty ? nil : tabs
    }
    @discardableResult func restore(id: String, url: String, title: String) -> WorkspaceContext {
        workspace(id: id, url: url, title: title)
    }
    @discardableResult func select(id: String, url: String, title: String) -> WorkspaceContext {
        let context = workspace(id: id, url: url, title: title)
        activeContextID = id
        // Its page loads when it is shown (`BrowserPage.shown`), which a shut panel does not do.
        return context
    }
    func deactivate() { activeContextID = nil }
    func remove(id: String) async {
        if fileOpen.request?.contextID == id { fileOpen.cancel() }
        let context = contexts.removeValue(forKey: id)
        context?.remotePanel?.end()
        context?.workspaceViewModel?.setActive(false)
        if let context { contextRemoved(context) }
        context?.changed = {}
        context?.pages.forEach { $0.evict() }
        context?.documents.forEach { $0.dispose() }
        context?.retireWorktreeFiles()
        // The session's Chat tabs' pages go with it; their chats stay.
        context?.workspaceViewModel?.retireChats()
        if activeContextID == id { activeContextID = nil }
        saved.removeValue(forKey: id)
        cache()
    }
    /// Each page is its own content process: those nobody has looked at for a while are let go.
    @ObservationIgnored private lazy var sleeper = PageSleeper(limits: pageLimits) { [weak self] in
        self?.contexts.values.flatMap(\.pages) ?? []
    }
    private func activate(_ page: BrowserPage) {
        page.loadIfNeeded()
    }
    /// Clears the shared history and every context's page visits, live or only saved, so no
    /// snapshot can seed the cleared entries back on restore.
    func clearBrowsingHistory() {
        for context in contexts.values { context.clearPageHistory() }
        for (id, snapshot) in saved where contexts[id] == nil && !snapshot.history.isEmpty {
            saved[id] = snapshot.clearingPageHistory
        }
        cache()
        browserHistory.clear()
    }
    /// Reloads every materialized page so a cleared cookie jar takes effect on screen instead of
    /// leaving the old authenticated session running in memory. A sleeping page forgets what its site
    /// kept for the tab, which it would otherwise wake with.
    func reloadLivePages() {
        for context in contexts.values {
            for page in context.pages { if page.webView != nil { page.reload() } else { page.forgetStorage() } }
        }
    }
    private func save(_ context: WorkspaceContext) {
        saved[context.id] = context.snapshot
        guard cacheURL != nil, pendingWrite == nil else { return }
        pendingWrite = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, let self else { return }
            pendingWrite = nil
            cache()
        }
    }
    /// A change not written yet is written now.
    func flushPageTabs() {
        if pendingWrite != nil { cache() }
    }
    private func cache() {
        pendingWrite?.cancel(); pendingWrite = nil
        guard let cacheURL else { return }
        if !readFromDisk, FileManager.default.fileExists(atPath: cacheURL.path) {
            // Unread at startup (an I/O error), still here now: set aside, never written over.
            guard setAside(cacheURL) else {
                writeFailed(String(localized: "Could not save page tabs: the unread saved file could not be set aside."))
                return
            }
        }
        do {
            try FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(Cache(snapshots: saved, pending: [])).write(to: cacheURL, options: .atomic)
            readFromDisk = true
            lastError = nil
        } catch { writeFailed(String(localized: "Could not save page tabs: \(error.localizedDescription)")) }
    }
    /// Told to the context on screen at once, and kept for the app to show when none is.
    private func writeFailed(_ message: String) {
        lastError = message
        active?.error = message
    }
    func stop() async {
        flushPageTabs()
        fileOpenCoordinator.enabled = false
        sleeper.stop()
        api = nil
    }
    isolated deinit {
        pendingWrite?.cancel()
        if let quitObserver { NotificationCenter.default.removeObserver(quitObserver) }
    }
}
