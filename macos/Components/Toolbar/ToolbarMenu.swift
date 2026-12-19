import AppKit

/// A menu dropped from a toolbar button, under the click that pressed it: a bordered toolbar item
/// has no view of its own to hang one from. Each entry runs its choice's action. Returns false when
/// there is no click to place it by (a press through accessibility, voice control or
/// `cascade-control`), so the caller acts without it.
@MainActor enum ToolbarMenu {
    @discardableResult
    static func drop(_ choices: [CompactTabNewItem], from item: NSToolbarItem) -> Bool {
        guard let event = NSApp.currentEvent, event.type == .leftMouseDown || event.type == .leftMouseUp,
              let window = event.window, let content = window.contentView else { return false }
        let menu = NSMenu()
        // Kept for as long as the menu tracks: `popUp` returns once it closes.
        let actions = choices.map(MenuAction.init)
        for (choice, action) in zip(choices, actions) {
            let entry = NSMenuItem(title: choice.title, action: #selector(MenuAction.run), keyEquivalent: "")
            entry.target = action
            entry.image = NSImage(systemSymbolName: choice.symbol, accessibilityDescription: nil)
            menu.addItem(entry)
        }
        // Under the toolbar, its leading edge a little before the click: 2pt down, whichever way the
        // content view counts.
        let click = content.convert(event.locationInWindow, from: nil)
        let top = content.convert(NSPoint(x: 0, y: window.contentLayoutRect.maxY), from: nil).y
        menu.popUp(positioning: nil, at: NSPoint(x: click.x - 16, y: top + (content.isFlipped ? 2 : -2)), in: content)
        _ = actions
        return true
    }

    private final class MenuAction: NSObject {
        let choice: CompactTabNewItem
        init(_ choice: CompactTabNewItem) { self.choice = choice }
        @objc func run() { choice.action() }
    }
}
