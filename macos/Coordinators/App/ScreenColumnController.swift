import AppKit

/// The screen's column of the main window (`MainSplitViewController`): the shown workspace, or the coordinator's `root`
/// destination, and the app-wide presentations. Which destination that is — a workspace, a screen, a
/// placeholder — is the coordinator's decision. The sidebar and the context pane are the window's other columns, and
/// the toolbar is described by the destinations (`AppCoordinator.windowToolbar`).
@MainActor final class ScreenColumnController: NSViewController {
    private let model: AppViewModel
    private var coordinator: AppCoordinator { model.coordinator }
    private let deck = SessionWorkspaceDeck()
    private var screen: NSViewController?
    private let connection = ConnectionBanner()
    private let dialogs: AppDialogs
    private var observing: Observing?

    init(model: AppViewModel) {
        self.model = model
        dialogs = AppDialogs(coordinator: model.coordinator)
        super.init(nibName: nil, bundle: nil)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        let root = Root()
        root.controller = self
        view = root
        addChild(deck)
        root.addSubview(deck.view)
        connection.reconnect = { [weak self] in self?.coordinator.reconnect() }
        root.addSubview(connection)
        // A page made here follows its own models: what it reads is not this one's to watch.
        observing = Observing(reading: { [coordinator] in
            Shown(workspaces: coordinator.deckWorkspaces, workspace: coordinator.shownDeckWorkspace, root: coordinator.root, screen: coordinator.root.screenID,
                  error: coordinator.connectionError)
        }) { [weak self] in self?.update($0) }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        dialogs.start(over: self)
    }

    private struct Shown {
        let workspaces: [SessionWorkspaceCoordinator], workspace: SessionWorkspaceCoordinator?, root: Destination, screen: AnyHashable?, error: String?
    }

    private func update(_ now: Shown) {
        let shown = now.workspace
        deck.update(workspaces: now.workspaces, shown: shown)
        deck.view.isHidden = shown == nil
        let root = now.root, next = shown == nil ? now.screen : nil
        if next != kind {
            kind = next
            screen?.view.removeFromSuperview()
            screen?.removeFromParent()
            screen = next == nil ? nil : root.controller?()
            if let screen {
                addChild(screen)
                view.addSubview(screen.view, positioned: .below, relativeTo: connection)
            }
        }
        if case .chatCoordinator(let chat) = root { (screen as? ChatStage)?.show(chat) }
        connection.message = now.error
        view.needsLayout = true
    }

    /// Which screen is up. One is made as it is gone to, and freed as another is; what it shows is its model's.
    private var kind: AnyHashable?

    fileprivate func layout() {
        let safe = view.safeAreaRect
        let banner = connection.isHidden ? 0 : connection.height(for: safe.width)
        connection.frame = NSRect(x: safe.minX, y: safe.minY, width: safe.width, height: banner)
        deck.view.frame = NSRect(x: safe.minX, y: safe.minY + banner, width: safe.width, height: max(0, safe.height - banner))
        screen?.view.frame = deck.view.frame
    }

    isolated deinit { observing?.end() }

    private final class Root: NSView {
        weak var controller: ScreenColumnController?
        override var isFlipped: Bool { true }
        override func layout() { super.layout(); controller?.layout() }
    }
}

/// The backend is gone, over whatever screen is up.
private final class ConnectionBanner: NSView {
    var reconnect: () -> Void = {}
    var message: String? { didSet { label.stringValue = message ?? ""; isHidden = message == nil } }
    private let icon = NSImageView(image: NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: nil)!)
    private let label = NSTextField(wrappingLabelWithString: "")
    private let button = NSButton()
    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        isHidden = true
        icon.contentTintColor = .systemOrange
        label.textColor = .systemOrange
        label.isSelectable = true
        button.title = String(localized: "Reconnect")
        button.bezelStyle = .push
        button.target = self
        button.action = #selector(pressed)
        [icon, label, button].forEach(addSubview)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    @objc private func pressed() { reconnect() }

    private func text(for width: CGFloat) -> NSSize {
        label.cell!.cellSize(forBounds: NSRect(x: 0, y: 0, width: max(40, width - 56 - 24 - 12 - button.fittingSize.width), height: .greatestFiniteMagnitude))
    }
    func height(for width: CGFloat) -> CGFloat { 16 + ceil(max(text(for: width).height, button.fittingSize.height)) }
    override func layout() {
        super.layout()
        let size = text(for: bounds.width), press = button.fittingSize, middle = 16 + (bounds.height - 16) / 2
        icon.frame = NSRect(x: 28, y: middle - 9, width: 18, height: 18)
        label.frame = NSRect(x: 52, y: middle - size.height / 2, width: ceil(size.width), height: ceil(size.height))
        button.frame = NSRect(x: label.frame.maxX + 12, y: middle - press.height / 2, width: press.width, height: press.height)
    }
}

/// The app-wide sheets and confirmations, as sheets of the main window. The coordinator says which is up; one is shown at
/// a time, and one the coordinator takes back is closed.
@MainActor private final class AppDialogs {
    private enum Kind: Equatable { case sheet(UUID), restart(UUID), removal(UUID), failure(UUID) }
    private let coordinator: AppCoordinator
    private weak var owner: NSViewController?
    private var observing: Observing?
    private var up: Kind?
    private var close: () -> Void = {}

    init(coordinator: AppCoordinator) { self.coordinator = coordinator }
    isolated deinit { observing?.end() }

    func start(over owner: NSViewController) {
        guard observing == nil else { return }
        self.owner = owner
        observing = Observing { [weak self] in self?.update() }
    }

    private var asked: Kind? {
        if let sheet = coordinator.sheet { return .sheet(sheet.id) }
        if let request = coordinator.restartConfirmation { return .restart(request.id) }
        if let request = coordinator.removal, request.phase == .confirming { return .removal(request.id) }
        return coordinator.removalFailure.map { .failure($0.id) }
    }

    private func update() {
        let next = asked
        guard next != up else { return }
        if up != nil { up = nil; close(); close = {} }
        // The screen's column may be folded away under a maximized pane: the window is asked over what holds it then.
        guard let next, let owner = owner?.view.window == nil ? owner?.parent : owner, let window = owner.view.window else { return }
        up = next
        switch next {
        case .sheet:
            guard let sheet = coordinator.sheet else { return }
            let cancel = { [coordinator] in coordinator.dismissSheet(id: sheet.id) }
            let host: NSViewController = switch sheet.destination {
            case .welcome(let model): WelcomeController(model: model, cancel: cancel)
            case .newProject(let model): NewProjectController(model: model, cancel: cancel)
            case .remoteProject(let model): RemoteProjectSettingsController(model: model, cancel: cancel)
            }
            owner.presentAsSheet(host)
            close = { [weak owner] in owner?.dismiss(host) }
        case .restart(let id):
            ask(String(localized: "Restart this session?"),
                String(localized: "This stops the session’s shell and any command it is running. The worktree is kept. The agent resumes its saved conversation when an ID is available."),
                confirm: String(localized: "Restart Session"), as: next, in: window) { [coordinator] yes in
                if yes { coordinator.confirmRestart(id: id) } else { coordinator.dismissRestart(id: id) }
            }
        case .removal(let id):
            guard let request = coordinator.removal else { return }
            ask(request.model.promptTitle, request.model.promptMessage, confirm: request.model.confirmLabel, as: next, in: window) { [coordinator] yes in
                if yes { coordinator.confirmRemoval(id: id) } else { coordinator.cancelRemoval(id: id) }
            }
        case .failure(let id):
            ask(String(localized: "The session could not be removed"), coordinator.removalFailure?.message ?? "", confirm: nil, as: next, in: window) { [coordinator] _ in
                coordinator.dismissRemovalFailure(id: id)
            }
        }
    }

    private func ask(_ title: String, _ message: String, confirm: String?, as kind: Kind, in window: NSWindow, then answer: @escaping (Bool) -> Void) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        if let confirm {
            // Return does not press what cannot be undone.
            let button = alert.addButton(withTitle: confirm)
            button.hasDestructiveAction = true
            button.keyEquivalent = ""
            alert.addButton(withTitle: String(localized: "Cancel")).keyEquivalent = "\u{1b}"
        } else {
            alert.addButton(withTitle: String(localized: "OK"))
        }
        alert.beginSheetModal(for: window) { [weak self] response in
            // Closed by the coordinator, not answered.
            guard let self, up == kind else { return }
            up = nil
            close = {}
            answer(confirm != nil && response == .alertFirstButtonReturn)
        }
        close = { [weak window] in if alert.window.sheetParent != nil { window?.endSheet(alert.window, returnCode: .abort) } }
    }
}
