import AppKit
import Observation

@MainActor @Observable
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppViewModel()
    /// The main window, made once the launch has not yielded to another copy.
    @ObservationIgnored private var mainWindow: MainWindowController?
    @ObservationIgnored private var attention: AttentionMonitor?
    private var window: NSWindow? { mainWindow?.window }
    @ObservationIgnored private var helpWindow: NSWindow?
    @ObservationIgnored private lazy var settingsWindow = SettingsWindowController(model: model)
    @ObservationIgnored private lazy var mainMenu = MainMenu(model: model, perform: { [weak self] in self?.perform($0) },
        showHelp: { [weak self] in self?.showHelp() }, canCheckForUpdates: { [weak self] in self?.canCheckForUpdates == true })
    @ObservationIgnored private var statusItem: NSStatusItem?
    /// Whether a number follows the status glyph, and the menu bar thickness it was drawn for, so it
    /// is repainted only when one of them changes.
    @ObservationIgnored private var statusTitled = false
    @ObservationIgnored private var statusThickness: CGFloat = 0
    @ObservationIgnored private var tray: TrayCoordinator?
    @ObservationIgnored private var trayMenu: TrayMenuController?
    private var updater: AppUpdater?
    @ObservationIgnored private lazy var termination = AppTerminationCoordinator(prepare: { [weak self] reason in
        guard let self else { throw CancellationError() }
        switch reason {
        case .quit:
            guard await self.confirmQuit() else { throw CancellationError() }
            try await self.model.quit()
        case .update: try await self.model.prepareForUpdate()
        }
    }, finished: { _, approved in
        // `applicationShouldTerminate` answered "later", so AppKit waits for this reply and
        // ignores every Quit until it comes, a cancelled one included.
        NSApp.reply(toApplicationShouldTerminate: approved)
    }, failed: { [weak self] error in
        self?.showTerminationError(error)
    })

    /// A second copy of Cascade on the same data folder must not start: both would share the PTY
    /// daemon and the database, and whichever quits first takes the daemon — and the other's
    /// terminals — with it. Decided before anything is touched; `applicationDidFinishLaunching`
    /// then hands focus and any launch URLs to the running copy and leaves. A run given its own
    /// data folder (a checkout run from Xcode) shares neither, and runs beside the installed app.
    @ObservationIgnored private var yielding = false
    @ObservationIgnored private var runningCopy: NSRunningApplication?
    @ObservationIgnored private var forwardedURLs: [URL] = []

    func applicationWillFinishLaunching(_ notification: Notification) {
        LaunchEnvironment.dropLoaderSettings()
        let folder = DataDirectory.explicit.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? DataDirectory.standard
        if case .held(let pid) = InstanceLock.acquire(in: folder) {
            yielding = true
            runningCopy = pid.flatMap(NSRunningApplication.init(processIdentifier:))
            return
        }
        mainMenu.install()
        model.openSettingsWindow = { [weak self] in self?.settingsWindow.show() }
    }

    private func yield(to other: NSRunningApplication?) {
        other?.activate()
        // `exit`, never `terminate`: terminating would run the quit contract and kill the
        // daemon the other copy is using — the very failure this prevents.
        guard !forwardedURLs.isEmpty, let bundle = other?.bundleURL else { exit(0) }
        NSWorkspace.shared.open(forwardedURLs, withApplicationAt: bundle, configuration: .init()) { _, _ in exit(0) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { exit(0) }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if yielding { yield(to: runningCopy); return }
        model.shell.applyAppearance()
        let mainWindow = MainWindowController(model: model)
        self.mainWindow = mainWindow
        mainWindow.window?.makeKeyAndOrderFront(nil)
        model.startVoiceControl()
        NotificationCenter.default.addObserver(self, selector: #selector(sheetDidEnd),
            name: NSWindow.didEndSheetNotification, object: nil)
        // The terminal surface binds ⌘T, ⌘1–9 and the tab-cycling keys itself and would consume
        // them before the menu, so claim those ahead of the responder chain, under whatever keys
        // Settings → Shortcuts gives them. Every one carries ⌘, so nothing the CLI reads is taken.
        // A claimed key that cannot run right now is dropped, as a disabled menu item's is, rather
        // than passed on for the terminal surface to read as a binding of its own.
        // A model preset's own shortcut is claimed the same way.
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, !ShortcutRecorder.recording, window?.isKeyWindow == true, window?.attachedSheet == nil else { return event }
            if let command = ShortcutRegistry.shared.command(for: event), command.claimedAheadOfResponders {
                if model.canPerform(command) { perform(command) } else { NSSound.beep() }
                return nil
            }
            guard let shortcut = KeyShortcut(event: event), let chosen = model.choosePreset(for: shortcut) else { return event }
            if !chosen { NSSound.beep() }
            return nil
        }
        // Activity goes out as a banner only while the main window is not in front.
        model.configureNativeNotifications(isMainWindowInFront: { [weak self] in
            NSApp.isActive && self?.window?.isKeyWindow == true
        },
            showWindow: { [weak self] in self?.showWindow() })
        // Variable, not square: the share left sits beside the glyph. Unscaled, so the gap between
        // them is the bar's own image-to-title spacing, as for the weather and every titled item.
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.imageScaling = .scaleNone
        // The menu bar's own face, as the clock and weather set theirs; only the digits are fixed
        // width, so the item does not shift as the number changes.
        item.button?.font = .monospacedDigitSystemFont(ofSize: NSFont.menuBarFont(ofSize: 0).pointSize, weight: .regular)
        item.button?.setAccessibilityIdentifier("cascade-status-item")
        statusItem = item
        applyStatusImage(titled: false)
        // A display added, removed or rearranged can change the menu bar's height under the glyph.
        NotificationCenter.default.addObserver(self, selector: #selector(screenParametersChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        let tray = model.makeTray(openWindow: { [weak self] in self?.showWindow() },
            dismiss: { [weak self] in self?.trayMenu?.dismiss() },
            quit: { NSApp.terminate(nil) })
        self.tray = tray
        // The tray is the status item's own menu: either click opens it, AppKit closes it.
        let trayMenu = TrayMenuController(model: tray.model, setActive: { [weak tray] in tray?.setActive($0) })
        item.menu = trayMenu.menu
        self.trayMenu = trayMenu
        observeStatus()
        updater = AppUpdater()
        let attention = AttentionMonitor(
            isLooking: { [weak self] in NSApp.isActive && self?.window?.occlusionState.contains(.visible) == true },
            interval: { [weak self] in self?.model.refreshInterval ?? 60 })
        attention.onAttend = { [weak self] in self?.model.attend() }
        attention.onLooking = { [weak self] in self?.model.pullRequests?.looking = $0 }
        model.pullRequests?.looking = attention.looking
        self.attention = attention
        Task { await model.start() }
        // The first load after an install takes macOS half a second or more, which the first chat opened would wait for.
        Task.detached(priority: .utility) { _ = ChatLibrary.shared }
    }

    // A paired device left an offer in iCloud (`RemoteMeeting`), the only pushes the app has.
    func application(_ application: NSApplication, didFailToRegisterForRemoteNotificationsWithError error: any Error) {
        RemoteBonjour.log.error("no pushes: \(error.localizedDescription, privacy: .public)")
    }

    func application(_ application: NSApplication, didReceiveRemoteNotification userInfo: [String: Any]) {
        model.remoteMeeting?.look()
    }

    var canCheckForUpdates: Bool {
        termination.pending == nil && updater?.canCheckForUpdates == true
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        if yielding { forwardedURLs += urls; return }
        var handled = false
        for url in urls { if model.handleOpenURL(url) { handled = true } }
        guard handled else { return }
        showWindow()
    }

    @objc private func sheetDidEnd(_ notification: Notification) { model.resumePendingDeepLink() }

    func perform(_ command: ShellCommand) {
        switch command {
        case .checkForUpdates: updater?.checkForUpdates()
        case .closePage:
            // Settings and Help are windows of their own, with no tabs.
            if let key = NSApp.keyWindow, key === settingsWindow.window || key === helpWindow { key.performClose(nil) }
            else if model.hasActivePage { model.perform(command) } else { hideMainWindow() }
        case .tray: toggleTray()
        case .sidebar:
            revealWindow()
            // The list holding the selection, so the arrow keys start from it; the scrolling list otherwise.
            if let root = window?.contentView {
                let lists = [SidebarOutlineView.fixedID, SidebarOutlineView.listID].compactMap { SidebarOutlineView.find($0, in: root) }
                if let outline = lists.first(where: { $0.selectedRow >= 0 }) ?? lists.last { window?.makeFirstResponder(outline) }
            }
        default:
            revealWindow()
            model.perform(command)
        }
    }

    /// Cascade Help. Made once and kept, so it reopens where it was.
    func showHelp() {
        let help = helpWindow ?? {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 650),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            window.title = String(localized: "Cascade Help")
            window.isReleasedWhenClosed = false
            window.contentViewController = HelpController()
            window.contentMinSize = NSSize(width: 480, height: 400)
            window.setContentSize(NSSize(width: 700, height: 650))
            window.center()
            window.setFrameAutosaveName("CascadeHelp")
            return window
        }()
        helpWindow = help
        help.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    /// The tray shortcut opens the status item's menu the way a click does.
    @objc func toggleTray() { statusItem?.button?.performClick(nil) }

    /// Repaints the glyph, but only when something about it actually changed: whether a number
    /// follows it, or the thickness it is drawn for. Moving the bar to a display of another
    /// height is a screen-parameter change, not a status change, so it comes through
    /// `screenParametersChanged`.
    private func applyStatusImage(titled: Bool) {
        let thickness = NSStatusBar.system.thickness
        guard let button = statusItem?.button else { return }
        guard titled != statusTitled || thickness != statusThickness || button.image == nil else { return }
        statusTitled = titled; statusThickness = thickness
        // A little more room before the number than the bar's own image-to-title gap gives; none
        // with the glyph alone, so it stays centred.
        button.image = StatusGlyph.image(trailing: titled ? 2 : 0)
    }

    /// The share of usage left beside the glyph. A plain title, so the bar draws it in its own black or
    /// white like the clock beside it — a brand color read poorly on a tinted bar — and inverts it
    /// under the highlight. No usage window (signed out, or not fetched yet) leaves the glyph alone.
    private func applyStatusTitle(left: Int?) {
        guard let button = statusItem?.button else { return }
        let title = left.map { "\($0)%" } ?? ""
        guard button.title != title else { return }
        button.title = title
        button.imagePosition = left == nil ? .imageOnly : .imageLeading
    }

    @objc private func screenParametersChanged() { applyStatusImage(titled: statusTitled) }

    private func observeStatus() {
        withObservationTracking {
            let reviews = model.shell.pendingReviewCount
            let agent = model.shell.usageAgent
            let usage = model.shell.menuBarUsage
            let left = usage.map { Int($0.window.remaining.rounded()) }
            // The glyph stays the menu bar's own black or white; the share left of the session (or the
            // week) sits beside it.
            applyStatusImage(titled: left != nil)
            applyStatusTitle(left: left)
            let name = AgentDrivers.of(agent)?.shortName ?? agent
            let status = reviews > 0 ? String(localized: "Cascade · Pending reviews: \(reviews)") : "Cascade"
            statusItem?.button?.toolTip = left.map {
                status + " · " + (usage?.weekly == true ? String(localized: "\(name) weekly: \($0)% left")
                                                        : String(localized: "\(name) session: \($0)% left"))
            } ?? status
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeStatus() }
        }
    }

    /// ⌘W with no page open puts the window away instead of closing it, as the red button does
    /// (`MainWindowController`): sessions keep running and the app quits only through Quit.
    /// `orderOut` rather than `miniaturize`, so there is no genie animation and no Dock thumbnail;
    /// the Dock icon or the tray brings it back.
    private func hideMainWindow() { window?.orderOut(nil) }

    /// The menu bar stays up after the window is put away, so a menu command can arrive
    /// with nothing on screen; what it does must be visible.
    private func revealWindow() { if window?.isVisible != true { showWindow() } }

    // With no visible window AppKit asks whether to quit. The window was only put away, so no:
    // quitting is Quit's job.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        // Not `hasVisibleWindows`: a tab shown to a paired device is in a clear window of its own.
        revealWindow()
        return true
    }

    /// Brings Cascade forward from the background: a notification, the tray, a deep link, a
    /// Dock click after the window was put away, or a failed quit. The window always exists —
    /// closing only orders it out — so this undoes a hide. Menu commands never need it; they
    /// only fire while Cascade is active.
    private func showWindow() {
        trayMenu?.dismiss()
        NSApp.unhide(nil)
        if let window {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        }
        NSApp.activate()
    }

    func applicationDidHide(_ notification: Notification) { model.cancelBrowserPresentation() }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        switch termination.systemTermination(updateRequested: updater?.restartRequested == true) {
        case .now: return .terminateNow
        case .later: return .terminateLater
        }
    }

    /// Quit is silent with nothing running; with a session at work it asks, as Terminal does
    /// before closing a window with a process in it.
    private func confirmQuit() async -> Bool {
        guard model.hasRunningSessions else { return true }
        showWindow()
        let alert = NSAlert()
        alert.messageText = String(localized: "Quit Cascade?")
        alert.informativeText = String(localized: "All terminal sessions will be terminated.")
        alert.addButton(withTitle: String(localized: "Quit"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        // A sheet already up would hold this one back until it closed, and Quit would seem to do
        // nothing; then it asks on its own.
        guard let window, window.attachedSheet == nil else { return alert.runModal() == .alertFirstButtonReturn }
        return await alert.beginSheetModal(for: window) == .alertFirstButtonReturn
    }

    private func showTerminationError(_ error: Error) {
        showWindow()
        if error is CancellationError { return }
        Task {
            let alert = NSAlert()
            alert.messageText = String(localized: "Cascade could not quit")
            alert.informativeText = error.localizedDescription
            alert.addButton(withTitle: String(localized: "OK"))
            if let window { _ = await alert.beginSheetModal(for: window) }
        }
    }
}
