import AppKit
import Testing
@testable import Cascade

@MainActor private func menuApp() -> AppViewModel {
    _ = NSApplication.shared
    return AppViewModel(creationFactory: NativeCreationFlowFactory(chooseFolder: { nil }),
        shellFactory: NativeShellFeatureFactory(preferences: TestDefaults.store("main-menu"), fileIcons: nil),
        platformFactory: NativeAppPlatformFactory(configuration: { throw BackendError.configuration("No test terminal") }),
        welcomeStore: TransientWelcomeStore(shown: true),
        selectionStore: TransientSidebarSelectionStore(.overview), orderStore: TransientSidebarOrderStore())
}

@MainActor private func items(_ menu: NSMenu) -> [NSMenuItem] { menu.items.flatMap { [$0] + ($0.submenu.map(items) ?? []) } }

/// The standard items are ours to put in the bar; each key belongs to one of them.
@MainActor @Test func theMenuBarHasTheStandardItemsAndNoKeyTwice() throws {
    let model = menuApp(), kept = NSApp.mainMenu
    var ran: [ShellCommand] = []
    let menu = MainMenu(model: model, perform: { ran.append($0) }, showHelp: {}, canCheckForUpdates: { false })
    menu.install()
    defer { NSApp.mainMenu = kept }
    let bar = try #require(NSApp.mainMenu), all = items(bar)
    #expect(bar.items.count == 8)
    #expect(NSApp.servicesMenu != nil && NSApp.windowsMenu != nil && NSApp.helpMenu != nil)
    for action in ["terminate:", "hide:", "undo:", "redo:", "cut:", "copy:", "paste:", "selectAll:", "performMiniaturize:", "toggleSidebar:"] {
        #expect(all.contains { $0.action == Selector((action)) }, "\(action) has no menu item")
    }
    let keys = all.filter { !$0.keyEquivalent.isEmpty }.map { "\($0.keyEquivalentModifierMask.rawValue) \($0.keyEquivalent)" }
    #expect(Set(keys).count == keys.count, "\(Dictionary(grouping: keys) { $0 }.filter { $1.count > 1 }.keys)")

    let update = try #require(all.first { $0.title == ShellCommand.checkForUpdates.title })
    #expect(!menu.validateMenuItem(update))
    let voice = try #require(all.first { $0.title == ShellCommand.voiceControl.title })
    #expect(menu.validateMenuItem(voice))
    _ = voice.target?.perform(voice.action, with: voice)
    #expect(ran == [.voiceControl])
}

/// Settings tells the coordinator it came and went, and leaves no content behind.
@MainActor @Test func theSettingsWindowComesAndGoes() async throws {
    let model = menuApp(), settings = SettingsWindowController(model: model)
    settings.show()
    let window = try #require(settings.window)
    #expect(window.isVisible && model.coordinator.settingsPresented)
    #expect(window.frame.width >= 720 && window.frame.height >= 560)
    settings.show()
    #expect(settings.window === window)
    window.close()
    #expect(settings.window == nil && !model.coordinator.settingsPresented)
    for _ in 0..<100 where window.contentViewController != nil { try await Task.sleep(for: .milliseconds(10)) }
    #expect(window.contentViewController == nil)
}
