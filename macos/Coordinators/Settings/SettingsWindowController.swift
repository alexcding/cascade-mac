import AppKit

/// The Settings window. It reports the window coming and going to the app coordinator, which is what the settings
/// model's activity and `canPresent` follow. Its content goes as it closes; where it was and what it showed stay.
@MainActor final class SettingsWindowController: NSObject, NSWindowDelegate {
    private let model: AppViewModel
    private var coordinator: AppCoordinator { model.coordinator }
    private(set) var window: NSWindow?

    init(model: AppViewModel) { self.model = model }

    func show() {
        let window = window ?? make()
        self.window = window
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
    }

    private func make() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 720),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.title = String(localized: "Settings")
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.fullScreenNone]
        window.tabbingMode = .disallowed
        window.toolbarStyle = .unified
        window.contentViewController = SettingsSplitController(model: model)
        window.toolbar = SettingsToolbar()
        window.contentMinSize = NSSize(width: 720, height: 560)
        window.setContentSize(NSSize(width: 820, height: 720))
        window.center()
        window.setFrameAutosaveName("CascadeSettings")
        window.delegate = self
        coordinator.setSettingsPresented(true)
        return window
    }

    func windowDidBecomeKey(_ notification: Notification) { coordinator.settingsFocused = true }
    func windowDidResignKey(_ notification: Notification) { coordinator.settingsFocused = false }
    func windowWillClose(_ notification: Notification) {
        guard let window else { return }
        self.window = nil
        window.delegate = nil
        coordinator.setSettingsPresented(false)
        // Not from inside its own closing.
        DispatchQueue.main.async { window.contentViewController = nil }
    }
}

/// The sidebar's toggle at its section's end, beside the divider the title starts after.
private final class SettingsToolbar: NSToolbar, NSToolbarDelegate {
    private static let items: [NSToolbarItem.Identifier] = [.flexibleSpace, .toggleSidebar, .sidebarTrackingSeparator]
    init() {
        super.init(identifier: "CascadeSettings")
        displayMode = .iconOnly
        allowsUserCustomization = false
        delegate = self
    }
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { Self.items }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { Self.items }
}

/// The list of sections, and the chosen one's page. The list is the window's only navigation, so whatever hides it, the toolbar's
/// toggle brings it back.
@MainActor final class SettingsSplitController: NSSplitViewController {
    private let model: AppViewModel
    private let sidebar: SettingsSidebar
    private let detail: SettingsDetailController
    private var observing: Observing?
    private var active: [any NSObjectProtocol] = []
    private var placed = false

    init(model: AppViewModel) {
        self.model = model
        sidebar = SettingsSidebar { [weak model] in model?.coordinator.settingsCoordinator?.model.section = $0 }
        detail = SettingsDetailController(model: model)
        super.init(nibName: nil, bundle: nil)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    isolated deinit {
        observing?.end()
        active.forEach(NotificationCenter.default.removeObserver)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let list = NSSplitViewItem(sidebarWithViewController: sidebar), page = NSSplitViewItem(viewController: detail)
        list.minimumThickness = 170
        list.maximumThickness = 240
        page.titlebarSeparatorStyle = .line
        [list, page].forEach(addSplitViewItem)
        observing = Observing { [weak self] in
            guard let self, let settings = self.model.coordinator.settingsCoordinator else { return }
            sidebar.show(settings.model.section)
        }
        for (name, value) in [(NSApplication.didBecomeActiveNotification, true), (NSApplication.didResignActiveNotification, false)] {
            active.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak model] _ in
                MainActor.assumeIsolated { model?.coordinator.settingsCoordinator?.model.applicationActiveChanged(value) }
            })
        }
    }
    override func viewDidAppear() {
        super.viewDidAppear()
        guard !placed else { return }
        placed = true
        splitView.setPosition(200, ofDividerAt: 0)
    }
}

/// The chosen section's page, made as it is chosen and let go as another is. The window is named for it.
@MainActor private final class SettingsDetailController: NSViewController {
    private struct Shown: Equatable {
        var settings: ObjectIdentifier?, section: SettingsSection?, logs: ObjectIdentifier?
    }
    private let model: AppViewModel
    private var observing: Observing?
    private var shown: Shown?

    init(model: AppViewModel) {
        self.model = model
        super.init(nibName: nil, bundle: nil)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    isolated deinit { observing?.end() }

    override func loadView() {
        view = PaintedView(.windowBackgroundColor)
        observing = Observing(reading: { [weak self] () -> Shown? in
            guard let coordinator = self?.model.coordinator else { return nil }
            let settings = coordinator.settingsCoordinator, section = settings?.model.section
            return Shown(settings: settings.map { ObjectIdentifier($0) }, section: section,
                         logs: section == .activity ? coordinator.logsCoordinator.map { ObjectIdentifier($0) } : nil)
        }) { [weak self] in if let next = $0 { self?.show(next) } }
    }
    override func viewDidAppear() {
        super.viewDidAppear()
        name()
    }

    private func show(_ next: Shown) {
        guard next != shown else { return }
        shown = next
        children.forEach { $0.removeFromParent() }
        view.subviews.forEach { $0.removeFromSuperview() }
        name()
        guard let settings = model.coordinator.settingsCoordinator else {
            return place(PaneNote(symbol: "gearshape", title: String(localized: "Settings"), hint: String(localized: "Connect to load settings.")))
        }
        let section = settings.model.section
        guard section == .activity else {
            return place(SettingsPages.form(section, model: settings.model, shell: settings.shell, voice: model.voice))
        }
        guard let logs = model.coordinator.logsCoordinator else {
            return place(PaneNote(symbol: "clock", title: String(localized: "Activity"), hint: String(localized: "Connect to load activity.")))
        }
        let page = LogsController(coordinator: logs)
        addChild(page)
        place(page.view)
    }
    private func place(_ page: NSView) { page.fill(view) }
    private func name() { view.window?.title = shown?.section?.title ?? String(localized: "Settings") }
}
