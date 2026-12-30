import AppKit

/// The menu bar tray: a native dropdown — the pull requests waiting on your review, plan
/// usage, Quit.
/// Either click on the status item opens it.
/// The menu is rebuilt each time it opens and whenever its data changes while it is up; every
/// row hands its click to the view model, which is the only thing that knows whether it may act.
@MainActor final class TrayMenuController: NSObject, NSMenuDelegate {
    /// Task Hub's row width: a longer title is cut and given an ellipsis.
    static let titleLimit = 38
    static let iconSide: CGFloat = 16
    static let usageWidth: CGFloat = 300

    let menu = NSMenu()
    private let model: TrayViewModel
    /// Told when the menu opens and closes; the owner decides what "active" means for the model.
    private let setActive: (Bool) -> Void
    private var isOpen = false
    nonisolated(unsafe) private var avatarObserver: NSObjectProtocol?
    /// The first row: whose plan the tray shows. Its width is the menu's.
    private lazy var agentItem: NSMenuItem = {
        let item = NSMenuItem()
        item.view = TrayAgentRow(shell: model.shell)
        return item
    }()
    private lazy var usage = UsagePanel(shell: model.shell)
    private lazy var usageItem: NSMenuItem = {
        let item = NSMenuItem()
        item.view = usage
        return item
    }()
    /// Moves the resets on while the menu stays open.
    private var clock: Timer?

    init(model: TrayViewModel, setActive: @escaping (Bool) -> Void) {
        self.model = model; self.setActive = setActive
        super.init()
        menu.delegate = self
        menu.autoenablesItems = false
        rebuild()
        observe()
        observeUsage()
        // A face that arrives after the menu opened swaps in for the octicon.
        avatarObserver = NotificationCenter.default.addObserver(forName: SidebarAvatars.loaded, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.rebuildIfOpen() }
        }
    }

    deinit { avatarObserver.map(NotificationCenter.default.removeObserver) }

    func menuWillOpen(_ menu: NSMenu) {
        isOpen = true
        setActive(true)
        rebuild()
        let timer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.resizeIfOpen() } }
        RunLoop.main.add(timer, forMode: .common)
        clock = timer
    }
    /// AppKit closes the menu and then delivers the chosen item's action, so the model stays
    /// active until that action has had its turn; deactivating here would drop the click.
    func menuDidClose(_ menu: NSMenu) {
        isOpen = false
        clock?.invalidate()
        clock = nil
        Task { @MainActor [weak self] in
            guard let self, !isOpen else { return }
            setActive(false)
        }
    }
    func dismiss() { menu.cancelTracking() }

    /// Two tracks: a review change rebuilds the rows; usage only changes what the two
    /// rows of our own draw, so they are told and measured again, not rebuilt —
    /// rebuilding would detach the very row that is handling the click.
    private func observe() {
        withObservationTracking {
            let shell = model.shell
            _ = model.snapshot(); _ = model.actionError; _ = model.active
            _ = shell.trayError
        } onChange: { [weak self] in
            Task { @MainActor in self?.rebuildIfOpen(); self?.observe() }
        }
    }
    private func observeUsage() {
        withObservationTracking {
            let shell = model.shell
            _ = shell.accountUsage(for: shell.usageAgent)?.snapshot
            _ = shell.usageAgent; _ = shell.usage; _ = shell.usageLoading; _ = shell.usageError
        } onChange: { [weak self] in
            Task { @MainActor in self?.resizeIfOpen(); self?.observeUsage() }
        }
    }

    private func rebuildIfOpen() { if isOpen { rebuild() } }
    private func resizeIfOpen() { if isOpen { sizeRows() } }

    private func rebuild() {
        let shell = model.shell
        var items: [NSMenuItem] = [agentItem, .separator()]
        // The section exists only while there is something to review; nothing stands in for it.
        let snapshot = model.snapshot()
        let pending = snapshot.pending
        var listed = false
        if !pending.isEmpty { items.append(header(String(localized: "Review requested"))); listed = true }
        if let error = shell.trayError {
            items.append(note(Self.truncate(pending.isEmpty ? String(localized: "Reviews unavailable. \(error)") : String(localized: "Showing last available reviews. \(error)"), limit: 60)))
            listed = true
        }
        for pr in pending {
            let item = row(String(localized: "PR #\(pr.number) \(pr.title)"), action: .openReview(pr.id), enabled: model.canOpen(pr, in: snapshot))
            item.image = TrayIcons.github(login: pr.author?.login, frozen: nil, ci: pr.ci)
            item.toolTip = "\(pr.projectName ?? pr.repo) · \(pr.ciLabel)"
            items.append(item)
        }
        // No placeholder: with nothing to review the menu goes straight from the picker to usage.
        if listed { items.append(.separator()) }
        sizeRows()
        items.append(usageItem)
        if let error = model.actionError { items.append(note(error)) }
        items.append(.separator())
        items.append(row(String(localized: "Quit Cascade"), action: .quit))
        menu.items = items
    }

    /// A menu item takes a frame, not a layout, so each row is measured here for the width it is given.
    private func sizeRows() {
        usage.show()
        for view in [agentItem.view, usageItem.view].compactMap({ $0 }) {
            view.layoutSubtreeIfNeeded()
            var size = view.fittingSize
            size.width = Self.usageWidth
            view.frame = NSRect(origin: .zero, size: size)
        }
    }

    private func row(_ title: String, action: TrayViewModel.Action, enabled: Bool = true) -> NSMenuItem {
        let item = NSMenuItem(title: Self.truncate(title, limit: Self.titleLimit), action: #selector(rowClicked(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = TrayMenuAction(action)
        item.isEnabled = enabled
        return item
    }
    private func header(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        item.attributedTitle = NSAttributedString(string: title, attributes: [.font: NSFont.menuFont(ofSize: NSFont.smallSystemFontSize)])
        return item
    }
    private func note(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    @objc private func rowClicked(_ sender: NSMenuItem) {
        guard let boxed = sender.representedObject as? TrayMenuAction else { return }
        switch boxed.action {
        case .quit: model.quit()
        case .openReview(let id): model.openReview(id)
        }
    }

    /// Task Hub's cut: the first `limit - 1` characters, trailing space dropped, then an ellipsis.
    static func truncate(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        let head = String(text.prefix(limit - 1))
        return head.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression) + "…"
    }
}

/// An `Action` boxed for `representedObject`.
private final class TrayMenuAction: NSObject {
    let action: TrayViewModel.Action
    init(_ action: TrayViewModel.Action) { self.action = action }
}

/// Menu row icons: the PR author's round avatar with a CI dot at its corner, or the GitHub
/// mark when there is no face yet.
@MainActor enum TrayIcons {
    static func github(login: String?, frozen: String?, ci: TrayPR.CI?) -> NSImage? {
        let side = TrayMenuController.iconSide
        let dot: NSColor? = switch (ci?.status, ci?.conclusion) {
        case ("in_progress", _), ("queued", _): SidebarPalette.warn
        case (_, "success"): SidebarPalette.success
        case (_, "failure"): SidebarPalette.danger
        default: nil
        }
        guard let avatar = SidebarAvatars.image(login: login, frozen: frozen) else {
            return SidebarIcons.brand("github", size: side)
        }
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            NSBezierPath(ovalIn: rect).addClip()
            avatar.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
            guard let dot else { return true }
            NSGraphicsContext.current?.cgContext.resetClip()
            let r: CGFloat = 5
            let dotRect = NSRect(x: rect.maxX - r, y: 0, width: r, height: r)
            // A clear ring, so the avatar is cut away around the dot whatever the menu is drawn on.
            NSGraphicsContext.current?.compositingOperation = .clear
            NSBezierPath(ovalIn: dotRect.insetBy(dx: -1, dy: -1)).fill()
            NSGraphicsContext.current?.compositingOperation = .sourceOver
            dot.setFill()
            NSBezierPath(ovalIn: dotRect).fill()
            return true
        }
        return image
    }
}

/// Whose plan the tray shows, as the menu's first row. A custom control rather than the
/// system segmented one: a light, half-transparent track over the menu's own material, with
/// a soft pill under the chosen agent.
final class TrayAgentRow: NSView {
    private let shell: ShellStore
    private let bar = PillBar(label: String(localized: "Usage agent"), identifier: "tray-agent", height: 29, fontSize: 12, soft: true)
    private var observing: Observing?

    init(shell: ShellStore) {
        self.shell = shell
        super.init(frame: .zero)
        bar.select = { [shell] in shell.setUsageAgent($0) }
        bar.pin(to: self, insets: NSEdgeInsets(top: 6, left: 14, bottom: 6, right: 14))
        widthAnchor.constraint(equalToConstant: TrayMenuController.usageWidth).isActive = true
        observing = Observing { [weak self] in self?.show() }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    isolated deinit { observing?.end() }

    private func show() {
        bar.show(AgentDrivers.choices.map { .init(id: $0.key, title: $0.title) }, selection: shell.usageAgent)
    }
}
