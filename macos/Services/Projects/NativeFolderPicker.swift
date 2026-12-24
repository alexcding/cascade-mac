import AppKit

@MainActor enum NativeFolderPicker {
    static func choose() async -> String? {
        guard let window = NSApp.keyWindow else { return nil }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.prompt = String(localized: "Choose Workspace")
        let response = await panel.beginSheetModal(for: window)
        return response == .OK ? panel.url?.path : nil
    }

    /// Where a new project's folder is made, starting in `folder`.
    static func chooseLocation(in folder: String) async -> String? {
        guard let window = NSApp.keyWindow else { return nil }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        if !folder.isEmpty { panel.directoryURL = URL(fileURLWithPath: folder, isDirectory: true) }
        panel.prompt = String(localized: "Choose Location")
        let response = await panel.beginSheetModal(for: window)
        return response == .OK ? panel.url?.path : nil
    }

    /// A file, starting in `folder`: the project's setup script.
    static func chooseFile(in folder: String) async -> String? {
        guard let window = NSApp.keyWindow else { return nil }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.showsHiddenFiles = true
        panel.directoryURL = URL(fileURLWithPath: folder, isDirectory: true)
        panel.prompt = String(localized: "Choose Script")
        let response = await panel.beginSheetModal(for: window)
        return response == .OK ? panel.url?.path : nil
    }
}
