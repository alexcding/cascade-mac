import AppKit

/// The menu bar. A command's title and key both come from the shortcut table, so Settings → Shortcuts and the menu bar
/// cannot disagree; whether it can run is asked as its menu opens or its key is pressed. The standard items go
/// through the responder chain.
@MainActor final class MainMenu: NSObject, NSMenuItemValidation {
    private let model: AppViewModel
    private let perform: (ShellCommand) -> Void
    private let canCheckForUpdates: () -> Bool
    private let showHelp: () -> Void
    private var items: [ShellCommand: NSMenuItem] = [:]
    private var keys: Observing?

    init(model: AppViewModel, perform: @escaping (ShellCommand) -> Void, showHelp: @escaping () -> Void, canCheckForUpdates: @escaping () -> Bool) {
        self.model = model
        self.perform = perform
        self.showHelp = showHelp
        self.canCheckForUpdates = canCheckForUpdates
        super.init()
    }
    isolated deinit { keys?.end() }

    func install() {
        let services = NSMenu(), window = windowMenu, help = helpMenu
        let bar = NSMenu()
        for (title, menu) in [("Cascade", appMenu(services)), (String(localized: "File"), fileMenu), (String(localized: "Edit"), editMenu),
                              (String(localized: "View"), viewMenu), (String(localized: "Product"), productMenu), (String(localized: "Go"), goMenu),
                              (String(localized: "Window"), window), (String(localized: "Help"), help)] {
            menu.title = title
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.submenu = menu
            bar.addItem(item)
        }
        NSApp.mainMenu = bar
        NSApp.servicesMenu = services
        NSApp.windowsMenu = window
        NSApp.helpMenu = help
        // A key set in Settings is the menu's at once.
        keys = Observing { [weak self] in
            guard let self else { return }
            for (command, item) in items {
                let shortcut = ShortcutRegistry.shared.shortcut(for: command)
                item.keyEquivalent = shortcut.map { $0.key.count == 1 ? $0.key : "" } ?? ""
                item.keyEquivalentModifierMask = shortcut?.flags ?? []
            }
        }
    }

    // MARK: Menus

    private func appMenu(_ services: NSMenu) -> NSMenu {
        let serviceItem = NSMenuItem(title: String(localized: "Services"), action: nil, keyEquivalent: "")
        serviceItem.submenu = services
        return menu([
            standard(String(localized: "About Cascade"), #selector(NSApplication.orderFrontStandardAboutPanel(_:))),
            command(.checkForUpdates), .separator(),
            own(String(localized: "Settings…"), #selector(openSettings), key: ","), .separator(),
            serviceItem, .separator(),
            standard(String(localized: "Hide Cascade"), #selector(NSApplication.hide(_:)), key: "h"),
            standard(String(localized: "Hide Others"), #selector(NSApplication.hideOtherApplications(_:)), key: "h", [.command, .option]),
            standard(String(localized: "Show All"), #selector(NSApplication.unhideAllApplications(_:))), .separator(),
            standard(String(localized: "Quit Cascade"), #selector(NSApplication.terminate(_:)), key: "q"),
        ])
    }

    private var fileMenu: NSMenu {
        menu([command(.newProject), command(.newSession), command(.newTab), command(.openFile), .separator(),
              command(.saveFile), command(.closePage)])
    }

    private var editMenu: NSMenu {
        menu([
            standard(String(localized: "Undo"), Selector(("undo:")), key: "z"),
            standard(String(localized: "Redo"), Selector(("redo:")), key: "z", [.command, .shift]), .separator(),
            standard(String(localized: "Cut"), #selector(NSText.cut(_:)), key: "x"),
            standard(String(localized: "Copy"), #selector(NSText.copy(_:)), key: "c"),
            standard(String(localized: "Paste"), #selector(NSText.paste(_:)), key: "v"),
            standard(String(localized: "Paste and Match Style"), #selector(NSTextView.pasteAsPlainText(_:)), key: "v", [.command, .option, .shift]),
            standard(String(localized: "Delete"), #selector(NSText.delete(_:))),
            standard(String(localized: "Select All"), #selector(NSText.selectAll(_:)), key: "a"), .separator(),
            command(.findPage),
        ])
    }

    /// AppKit adds Enter Full Screen.
    private var viewMenu: NSMenu {
        menu([
            command(.refresh), command(.reloadPage), command(.tray), command(.voiceControl),
            // Voice control's own, under its switch. They are the person's alone, so they are no commands: voice and
            // `cascade-control` are never offered them.
            own(String(localized: "Talk to Codex"), #selector(talkToCodex)),
            own(String(localized: "Stop All Voice Tasks"), #selector(stopVoiceTasks)), .separator(),
            // One set of zoom keys: the page when a web page has focus, the code font otherwise.
            command(.biggerFont), command(.smallerFont), command(.resetFont), .separator(),
            command(.zoomIn), command(.zoomOut), command(.resetZoom), .separator(),
            // Focus Sidebar in Go keeps off its key.
            standard(String(localized: "Toggle Sidebar"), #selector(NSSplitViewController.toggleSidebar(_:)), key: "s", [.command, .control]),
        ])
    }

    private var productMenu: NSMenu {
        menu([command(.runProject), command(.stopBuild), .separator(),
              command(.nextModel), command(.previousModel), command(.toggleChat), .separator(),
              command(.compactConversation), command(.clearConversation)])
    }

    private var goMenu: NSMenu {
        menu([command(.overview), command(.terminal), command(.sidebar), command(.activity), .separator(),
              command(.nextSession), command(.previousSession)] + ShellCommand.sessions.map { command($0) } + [.separator(),
              command(.back), command(.forward), .separator(),
              command(.nextPage), command(.previousPage)])
    }

    /// AppKit lists the windows under these.
    private var windowMenu: NSMenu {
        menu([
            standard(String(localized: "Minimize"), #selector(NSWindow.performMiniaturize(_:)), key: "m"),
            standard(String(localized: "Zoom"), #selector(NSWindow.performZoom(_:))), .separator(),
            standard(String(localized: "Bring All to Front"), #selector(NSApplication.arrangeInFront(_:))),
        ])
    }

    private var helpMenu: NSMenu {
        menu([own(String(localized: "Cascade Help"), #selector(openHelp), key: "?"),
              standard(String(localized: "Detailed User Guide (English)"), #selector(NSApplication.showHelp(_:)))])
    }

    // MARK: Items

    private func menu(_ items: [NSMenuItem]) -> NSMenu {
        let menu = NSMenu()
        items.forEach(menu.addItem)
        return menu
    }

    private func command(_ command: ShellCommand) -> NSMenuItem {
        let item = own(command.title, #selector(run(_:)))
        item.representedObject = command.rawValue
        items[command] = item
        return item
    }

    private func own(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    private func standard(_ title: String, _ action: Selector, key: String = "", _ modifiers: NSEvent.ModifierFlags = .command) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        return item
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(run(_:)):
            guard let command = Self.command(of: item) else { return false }
            return command == .checkForUpdates ? canCheckForUpdates() : model.canPerform(command)
        case #selector(talkToCodex): return !model.voice.enabled && !model.voice.call.active
        case #selector(stopVoiceTasks): return !model.voice.tasks.open.isEmpty
        default: return true
        }
    }

    private static func command(of item: NSMenuItem) -> ShellCommand? { (item.representedObject as? String).flatMap(ShellCommand.init(rawValue:)) }

    @objc private func run(_ item: NSMenuItem) { if let command = Self.command(of: item) { perform(command) } }
    @objc private func openSettings() { model.presentSettings() }
    @objc private func openHelp() { showHelp() }
    @objc private func talkToCodex() { model.voice.startCall() }
    @objc private func stopVoiceTasks() { model.voice.stopAllTasks() }
}
