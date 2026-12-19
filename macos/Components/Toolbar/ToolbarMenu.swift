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
        for choice in choices {
            let action = MenuAction(choice)
            let entry = NSMenuItem(title: choice.title, action: #selector(MenuAction.choose), keyEquivalent: "")
            // An item holds its target weakly: the entry holds it too, for as long as the menu lives.
            // A local array did not, in a release build, whose optimiser frees it before the menu
            // closes; the item's target was then nil, and its action went up the responder chain.
            entry.target = action
            entry.representedObject = action
            entry.image = NSImage(systemSymbolName: choice.symbol, accessibilityDescription: nil)
            menu.addItem(entry)
        }
        // Under the toolbar, its leading edge a little before the click: 2pt down, whichever way the
        // content view counts.
        let click = content.convert(event.locationInWindow, from: nil)
        let top = content.convert(NSPoint(x: 0, y: window.contentLayoutRect.maxY), from: nil).y
        menu.popUp(positioning: nil, at: NSPoint(x: click.x - 16, y: top + (content.isFlipped ? 2 : -2)), in: content)
        return true
    }

    private final class MenuAction: NSObject {
        let choice: CompactTabNewItem
        init(_ choice: CompactTabNewItem) { self.choice = choice }
        /// Named for this alone: under `run`, an action that lost its target reached
        /// `NSApplication.run`, which started a second event loop inside the menu's and never returned.
        @objc func choose() { choice.action() }
    }
}
