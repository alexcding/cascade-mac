import AppKit
import Testing
@testable import Cascade

/// The pane's icons, on the system's tabs or our own before macOS 27: each picks its kind, by the pointer, VoiceOver and voice control alike.
@MainActor @Test func thePanesKindsArePickedByTheirIcons() async throws {
    let kinds: [PaneKind] = [.diff, .files, .terminal, .web]
    let bar = IconSwitch(label: "Panel", identifier: "kinds"), root = NSView()
    root.addSubview(bar)
    let window = NSWindow.aside(root, width: 420, height: 60)
    window.title = "Kinds"
    defer { window.close() }
    var picked: [String] = []
    bar.select = { picked.append($0) }
    func show(_ kinds: [PaneKind], _ selection: PaneKind?) {
        bar.show(kinds.map { .init(id: $0.rawValue, title: $0.title, symbol: $0.symbol) }, selection: selection?.rawValue ?? "")
    }
    show(kinds, .files)
    #expect(bar.intrinsicContentSize.height == Theme.Size.toolbarControl, "in line with the toolbar's own")
    bar.frame = NSRect(origin: NSPoint(x: 12, y: 12), size: bar.intrinsicContentSize)
    bar.layoutSubtreeIfNeeded()

    let control = AppControl()
    // Found by its name in the app's tree, as voice control has it, and pressed there.
    window.styleMask.insert(.titled)
    let terminal = try #require(await control.look().first { $0.window == window.title && $0.label.contains(PaneKind.terminal.title) })
    try await control.press(terminal.id)
    #expect(picked == [PaneKind.terminal.rawValue])

    guard let tabs = bar.first(NSSegmentedControl.self) else { return }
    #expect(tabs.selectedSegment == 2)
    let names = (tabs.cell?.accessibilityChildren() ?? []).compactMap { ($0 as? any NSAccessibilityProtocol)?.accessibilityIdentifier() }
    #expect(names == kinds.map { "kinds-\($0.rawValue)" })
    // Nothing came of it: the choice is what is on show again.
    try await settle { tabs.selectedSegment == 1 }
    show(kinds, .web)
    #expect(tabs.selectedSegment == 3)
    show(kinds, nil)
    #expect(tabs.selectedSegment == -1)
    // One more kind, and short of room, they share what there is.
    show(PaneKind.allCases, .diff)
    bar.frame.size.width = 200
    bar.layoutSubtreeIfNeeded()
    #expect(tabs.segmentCount == PaneKind.allCases.count && tabs.fittingSize.width <= 201, "\(tabs.fittingSize.width)")
    bar.frame.size = bar.intrinsicContentSize
    bar.layoutSubtreeIfNeeded()
    #expect(tabs.width(forSegment: 0) == 43)
}

@Observable @MainActor private final class SwitchShown { var chat = false; var session = 1 }

/// Terminal / Chat in the window's toolbar: picked there as voice control does, and showing the session gone to.
@MainActor @Test func theToolbarsSwitchPicksTerminalOrChat() async throws {
    let shown = SwitchShown()
    let controller = MainToolbarController {
        WindowToolbar(leading: [.title("A session")], trailing: [.agentMode(showsChat: shown.chat, of: shown.session) { shown.chat = $0 }])
    }
    let window = NSWindow.aside(NSView(), width: 700, height: 200)
    window.styleMask.insert(.titled)
    window.title = "Switch"
    controller.window = window
    defer { window.close() }
    let control = AppControl()
    func press(_ view: AgentView) async throws {
        let part = try #require(await control.look().first { $0.window == window.title && $0.label.contains(view.title) })
        try await control.press(part.id)
    }
    try await press(.chat)
    #expect(shown.chat)
    try await press(.terminal)
    #expect(!shown.chat)

    guard IconSwitch.isSystems else { return }
    let item = try #require(window.toolbar?.items.first { $0.itemIdentifier.rawValue == "agent-mode" }), tabs = try #require(item.view?.first(NSSegmentedControl.self))
    #expect(item.isBordered, "its glass is the toolbar's")
    #expect(tabs.selectedSegment == 0 && tabs.frame.height == Theme.Size.toolbarControl)
    (shown.session, shown.chat) = (2, true)
    try await settle { tabs.selectedSegment == 1 }
    #expect(tabs.selectedSegment == 1)
}
