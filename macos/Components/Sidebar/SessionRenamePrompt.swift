import AppKit

/// Rename, from a session's sidebar row or its title's menu: the system's own text prompt, as a sheet on
/// `window`. An empty name puts the worktree folder back; whether anything changed is the app's to decide.
/// With `suggest`, Generate is beside the field.
@MainActor enum SessionRenamePrompt {
    static func show(name: String, over window: NSWindow?, suggest: (() async throws -> String)?,
                     rename: @escaping (String) -> Void) {
        let alert = NSAlert()
        alert.window.setAccessibilityIdentifier("rename-session-dialog")
        alert.messageText = String(localized: "Rename Task")
        alert.informativeText = String(localized: "Leave it empty to show the worktree folder's name.")
        alert.addButton(withTitle: String(localized: "Rename"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        let field = NSTextField(string: name)
        field.placeholderString = String(localized: "Task name")
        field.setAccessibilityIdentifier("rename-session-input")
        field.setAccessibilityLabel(String(localized: "Task name"))
        let generator = suggest.map { SessionNameGenerator(field: field, suggest: $0) }
        if let generator {
            alert.accessoryView = generator.view
        } else {
            field.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
            alert.accessoryView = field
        }
        let answer = { (response: NSApplication.ModalResponse) in
            generator?.cancel()
            if response == .alertFirstButtonReturn { rename(field.stringValue) }
        }
        // NSAlert focuses its default button on show, so the field is focused after it.
        if let window {
            alert.beginSheetModal(for: window, completionHandler: answer)
            alert.window.makeFirstResponder(field)
        } else {
            alert.window.initialFirstResponder = field
            answer(alert.runModal())
        }
    }
}
