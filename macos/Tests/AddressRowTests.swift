import AppKit
import Observation
import Testing

@MainActor @Observable private final class AddressFixture: WorkspaceServing {
    var state: SessionWorkspaceState
    init(_ state: SessionWorkspaceState) { self.state = state }
    func workspaceShell(_ tab: WorkspaceToolTab, in context: WorkspaceContext) -> TerminalSession? { nil }
    func workspaceState(in context: WorkspaceContext) -> SessionWorkspaceState { state }
}

@MainActor private func find<V: NSView>(_ type: V.Type, in view: NSView, where fits: (V) -> Bool = { _ in true }) -> V? {
    if let found = view as? V, fits(found) { return found }
    for part in view.subviews { if let found = find(type, in: part, where: fits) { return found } }
    return nil
}

/// The row over a web page, in a window: asked to edit, its field takes the keyboard; Escape, or another tab, gives it back.
@MainActor @Test func theAddressIsTypedAndLetGo() async throws {
    _ = NSApplication.shared
    let context = WorkspaceContext(id: "task:address", sourceURL: "https://example.com/one", title: "One")
    var state = SessionWorkspaceState()
    state.session = WorkspaceSession(id: "address", projectId: "p", workspace: "/tmp", worktree: "/tmp/address", title: "Address",
                                     branch: "address", url: "", createdAt: nil)
    state.canPresent = true
    let model = SessionWorkspaceViewModel(context: context, service: AddressFixture(state))
    model.setActive(true)
    let page = try #require(context.activePage)
    page.controls.active = true
    let row = AddressRow(context: context, model: model), list = AddressSuggestionList(context: context, model: model)
    let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 700, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    let content = try #require(window.contentView)
    row.frame = NSRect(x: 0, y: 344, width: 700, height: 56)
    list.frame = NSRect(x: 70, y: 0, width: 560, height: 300)
    [row, list].forEach(content.addSubview)
    func turn(until done: () -> Bool = { false }) async throws {
        for _ in 0..<100 where !done() { try await Task.sleep(for: .milliseconds(10)) }
    }
    func command(_ selector: Selector) -> Bool {
        guard let editor = row.field.currentEditor() as? NSTextView else { return false }
        return row.control(row.field, textView: editor, doCommandBy: selector)
    }
    func type(_ text: String) {
        row.field.stringValue = text
        row.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: row.field))
    }

    #expect(row.field.isHidden)
    row.layoutSubtreeIfNeeded()
    let star = try #require(find(GlyphButton.self, in: row, where: { $0.accessibilityIdentifier() == "bookmark-page" }))
    let strip = try #require(find(TabTrack.self, in: row)), own = row.convert(try #require(strip.activeFrame), from: strip)
    #expect(star.isHidden == (context.bookmarks?.canBookmark(page.url) != true) && own.contains(star.frame), "in the tab, as Safari's is")
    page.controls.setEditingAddress(true)
    try await turn { row.field.currentEditor() != nil }
    #expect(row.field.currentEditor() != nil && !row.field.isHidden)
    #expect(row.field.stringValue == "https://example.com/one", "the page's own address, to type over")
    row.layoutSubtreeIfNeeded()
    let track = try #require(find(TabTrack.self, in: row)), tab = row.convert(try #require(track.activeFrame), from: track)
    #expect(tab.contains(row.field.frame) && track.places.map(\.id) == [page.id], "the selected tab is the address")
    let middle = NSPoint(x: row.field.frame.midX, y: row.field.frame.midY)
    #expect(row.hitTest(row.convert(middle, to: row.superview))?.isDescendant(of: row.field) == true, "over the tab, not under it")

    type("example.org")
    #expect(page.controls.address == "example.org")
    #expect(command(#selector(NSResponder.cancelOperation)))
    try await turn { row.field.stringValue == "https://example.com/one" }
    #expect(!page.controls.editingAddress && row.field.isHidden && row.field.currentEditor() == nil)
    #expect(row.field.stringValue == "https://example.com/one", "Escape puts back the page's address")

    // Typed words are offered as a search, reached with the arrows.
    page.controls.setEditingAddress(true)
    try await turn { row.field.currentEditor() != nil }
    type("zebra crossing")
    try await turn { list.height > 0 }
    #expect(!list.isHidden && list.height >= AddressSuggestionList.Row.height)
    #expect(command(#selector(NSResponder.moveDown)) && model.addressHighlight == 0)
    #expect(command(#selector(NSResponder.moveUp)) && model.addressHighlight == nil)

    // Another tab ends this one's editing, and the next one's is its own.
    let blank = context.openBlankPage()
    try await turn { row.field.currentEditor() == nil }
    #expect(!page.controls.editingAddress && !blank.controls.editingAddress && list.isHidden)
    #expect(track.places.map(\.id) == [page.id, blank.id], "in the same row")
    #expect(track.places.last?.frame == track.activeFrame && !PaneTabRow.shows(context), "and in no other")

    // Clicking away lets go too.
    blank.controls.active = true
    blank.controls.setEditingAddress(true)
    try await turn { row.field.currentEditor() != nil }
    #expect(row.field.currentEditor() != nil && row.field.stringValue.isEmpty)
    window.makeFirstResponder(nil)
    #expect(!blank.controls.editingAddress && row.field.isHidden)

    // Gone with its row, the field does not keep the page editing.
    blank.controls.setEditingAddress(true)
    try await turn { row.field.currentEditor() != nil }
    row.removeFromSuperview()
    #expect(!blank.controls.editingAddress)
}
