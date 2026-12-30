import AppKit
import Observation
import Testing

@MainActor @Observable private final class PaneFixture: WorkspaceServing {
    var state = SessionWorkspaceState()
    func workspaceShell(_ tab: WorkspaceToolTab, in context: WorkspaceContext) -> TerminalSession? { nil }
    func workspaceState(in context: WorkspaceContext) -> SessionWorkspaceState { state }
}
private struct Listing: FileSearchService {
    let files: [String]
    func files(in root: String, matching query: String) async throws -> [String] { [] }
    func allFiles(in root: String) async throws -> (files: [String], truncated: Bool) { (files, false) }
}
private let base = URL(string: "http://127.0.0.1:9")!

@MainActor private func workspace(_ prepare: (PaneFixture) -> Void = { _ in }) -> (context: WorkspaceContext, model: SessionWorkspaceViewModel, service: PaneFixture) {
    let context = WorkspaceContext(id: "task:views", sourceURL: "", title: "Views"), service = PaneFixture()
    service.state.session = WorkspaceSession(id: "views", projectId: "p", workspace: "/tmp/cascade", worktree: "/tmp/views", title: "Views",
                                             branch: "views", url: "", createdAt: nil)
    service.state.canPresent = true
    prepare(service)
    return (context, SessionWorkspaceViewModel(context: context, service: service), service)
}

/// Commit opens its popover under its button, and one that closes by itself ends the presentation.
@MainActor @Test func commitOpensUnderItsButtonInTheReviewBar() async throws {
    let service = GitActionFixture()
    let diff = DiffViewModel(worktree: "/tmp/views", baseURL: base, service: service, actionsService: service)
    let (context, model, held) = workspace { $0.state.diff = diff }
    diff.show()
    defer { diff.disconnect(); withExtendedLifetime(held) {} }
    let bar = ReviewBar(context: context, model: model), window = NSWindow.aside(bar, width: 520, height: TabRow.height)
    defer { window.close() }
    try await settle { bar.button("commit-changes")?.isEnabled == true && bar.button("review-section-Changes") != nil }
    #expect(bar.button("review-section-History") != nil && bar.button("toggle-file-tree")?.isEnabled == true)
    // At the pane's least width both sections are still there to press.
    let wide = bar.frame.size
    bar.setFrameSize(NSSize(width: 320, height: TabRow.height))
    bar.layoutSubtreeIfNeeded()
    let sections = try #require(bar.first(PillBar.self)), commit = try #require(bar.first(BarCluster.self))
    sections.layoutSubtreeIfNeeded()
    let places = try ["Changes", "History"].map { try #require(bar.button("review-section-\($0)")).frame }
    #expect(places.allSatisfy { $0.width > 60 } && sections.frame.maxX <= commit.frame.minX, "\(places)")
    bar.setFrameSize(wide)
    window.layoutIfNeeded()
    window.picture("review-bar")

    bar.button("toggle-file-tree")?.performClick(nil)
    #expect(!diff.filesShown)
    bar.button("commit-changes")?.performClick(nil)
    #expect(diff.coordinator.showsActions)
    // This bar's own: another test's window may have a text box too.
    func popover() -> NSWindow? { window.childWindows?.first { $0.isVisible && $0.contentView?.first(PlainTextBox.self) != nil } }
    // Another test's window may close it, as a click elsewhere does: it is opened again.
    var opens = 1
    while true {
        try await settle { !diff.coordinator.showsActions || (popover() != nil && diff.actions?.canCommit == true) }
        guard !diff.coordinator.showsActions, opens < 5 else { break }
        try await settle { bar.button("commit-changes")?.isEnabled == true }
        bar.button("commit-changes")?.performClick(nil)
        opens += 1
    }
    let up = try #require(popover()), box = try #require(up.contentView?.first(PlainTextBox.self))
    #expect(diff.actions?.canCommit == true)
    box.view.insertText("A message", replacementRange: NSRange(location: 0, length: 0))
    #expect(diff.actions?.message == "A message")
    let content = try #require(up.contentView), drawn = try #require(content.bitmapImageRepForCachingDisplay(in: content.bounds))
    content.cacheDisplay(in: content.bounds, to: drawn)
    try drawn.representation(using: .png, properties: [:])?.write(to: FileManager.default.temporaryDirectory.appendingPathComponent("cascade-commit-popover.png"))
    #expect(up.frame.width > 380)
    // Leaving the changes takes it away.
    diff.hide()
    try await settle { popover() == nil }
    #expect(popover() == nil && !diff.coordinator.showsActions)
}

/// The commits are listed under what they are, choosing one shows its own, and Find takes the keyboard.
@MainActor @Test func theHistoryIsListedChosenAndSearched() async throws {
    let model = GitHistoryViewModel(worktree: "/fixture", baseURL: base, base: "main", service: HistoryFixture(), pageSize: 3)
    let pane = GitHistoryPane(model: model), window = NSWindow.aside(pane, width: 560, height: 640)
    defer { model.hide(); window.close() }
    model.show()
    await model.waitForList(); await model.waitForDetail()
    let table = try #require(pane.first(NSTableView.self))
    try await settle { table.numberOfRows >= 4 && table.selectedRow > 0 }
    #expect(table.numberOfRows == model.rows.count + 1 + (model.hasMore ? 1 : 0))
    #expect(table.selectedRow == 1 && model.selectedSHA == model.rows.first?.sha)
    table.selectRowIndexes([2], byExtendingSelection: false)
    #expect(model.selectedSHA == model.rows[1].sha)
    await model.waitForDetail()
    try await Task.sleep(for: .milliseconds(300))
    window.picture("history")
    let search = try #require(pane.first(SearchCapsule.self))
    model.find()
    try await settle { search.field.currentEditor() != nil }
    #expect(search.field.currentEditor() != nil)
    model.search = "nothing like this"
    try await settle { table.numberOfRows == 0 }
    #expect(table.numberOfRows == 0 && table.enclosingScrollView?.superview?.isHidden == true)
}

/// The Files tab: folders open by their rows, files are chosen with a press and the arrows, the filter narrows them, and a crumb drops its folder.
@MainActor @Test func theFilesAreOpenedFilteredAndDroppedDown() async throws {
    // In one test: Xcode's own runner of a few tests runs one of a test's arguments alone.
    for dark in [false, true] { try await workTheFiles(dark: dark) }
}
@MainActor private func workTheFiles(dark: Bool) async throws {
    let (context, model, held) = workspace()
    let files = context.worktreeFiles
    files.treeShown = true
    files.service = { Listing(files: ["README.md", "Sources/App/Main.swift", "Sources/App/View.swift", "Sources/Tests/One.swift", "notes.txt"]) }
    var opened: [String] = []
    files.onAction = { if case .open(let path) = $0 { opened.append(path) } }
    let browser = FileBrowserController(context: context, model: model), window = NSWindow.aside(browser.view, width: 620, height: 420)
    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    defer { window.close(); withExtendedLifetime(held) {} }
    let outline = try #require(browser.view.first(FileOutline.self)), panel = try #require(browser.view.first(FileTreePanel.self))
    func rows() -> [String] { (0..<outline.numberOfRows).compactMap { (outline.item(atRow: $0) as? FileTreeItem)?.name } }
    try await settle { outline.numberOfRows == 3 }
    #expect(rows() == ["Sources", "notes.txt", "README.md"])

    // A press anywhere on a folder's row opens it, and its model keeps it open.
    func press(_ row: Int) throws {
        let at = outline.convert(NSPoint(x: 120, y: outline.rect(ofRow: row).midY), to: nil)
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        NSApp.postEvent(try event(.leftMouseUp), atStart: true)
        outline.mouseDown(with: try event(.leftMouseDown))
    }
    try press(0)
    try await settle { outline.numberOfRows == 5 }
    #expect(rows() == ["Sources", "App", "Tests", "notes.txt", "README.md"] && files.expansion.isOpen(["Sources/"], filtering: false))
    try press(4)
    #expect(opened == ["/tmp/views/README.md"], "one press opens a file once: \(opened)")

    // Typed over, the few matches stand open; Return opens the first, and Down goes to the list.
    let field = try #require(panel.first(NSTextField.self) { $0.isEditable })
    field.stringValue = "one"
    panel.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
    try await settle { rows() == ["Sources/Tests", "One.swift"] }
    #expect(rows() == ["Sources/Tests", "One.swift"])
    #expect(panel.control(field, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertNewline)))
    #expect(opened.last == "/tmp/views/Sources/Tests/One.swift" && opened.count == 2)
    field.stringValue = ""
    panel.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
    try await settle { outline.numberOfRows == 5 }
    #expect(rows().count == 5, "the folder opened by hand is open again")
    #expect(panel.control(field, textView: NSTextView(), doCommandBy: #selector(NSResponder.moveDown)))
    #expect(opened.last == "/tmp/views/notes.txt" && window.firstResponder === outline)

    try #require(browser.view.first(NSButton.self) { $0.accessibilityLabel() == "cascade" || $0.cell?.accessibilityLabel() == "cascade" }).performClick(nil)
    let card = try #require(browser.view.first(WorktreeFolderCard.self))
    #expect(card.height > 60)
    try await Task.sleep(for: .milliseconds(400))
    window.picture("files-\(dark ? "dark" : "light")")
    // A table makes its rows as it is drawn.
    try await settle { card.first(NSButton.self) { $0.toolTip == "notes.txt" } != nil }
    try #require(card.first(NSButton.self) { $0.toolTip == "notes.txt" }).performClick(nil)
    #expect(opened.count == 4 && browser.view.first(WorktreeFolderCard.self) == nil)

    browser.view.button("toggle-file-tree")?.performClick(nil)
    try await settle { browser.view.first(FileOutline.self) == nil }
    #expect(browser.view.first(FileOutline.self) == nil && !files.treeShown)
}

/// A block's discard is asked in a sheet, which a failure stays in and Cancel takes away.
@MainActor @Test func aDiscardIsAskedForInASheet() async throws {
    let service = GitActionFixture()
    let model = DiffViewModel(worktree: "/tmp/views", baseURL: base, service: service, actionsService: service)
    let pane = DiffPane(model: model), window = NSWindow.aside(pane, width: 700, height: 460)
    defer { model.disconnect(); window.close() }
    model.show()
    await model.waitForRefresh()
    await model.actions?.prepareDiscard(revision: "r", selection: [0, 0, 0])
    try await settle { window.attachedSheet != nil }
    let sheet = try #require(window.attachedSheet)
    await model.actions?.confirmDiscard()
    #expect(window.attachedSheet === sheet && model.actions?.error != nil)
    try await Task.sleep(for: .milliseconds(500))
    sheet.picture("discard")
    try #require(sheet.contentView?.first(NSButton.self) { $0.title == String(localized: "Cancel") }).performClick(nil)
    try await settle { window.attachedSheet == nil }
    #expect(window.attachedSheet == nil && model.coordinator.discardProposal == nil)
}
