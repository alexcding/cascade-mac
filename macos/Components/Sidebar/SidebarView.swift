import AppKit

/// The sidebar's column. The outline starts at its top: Dashboard and Automation in a list of their own that
/// stays put, and everything after them in one that scrolls. Under it, a footer with the account menu and voice control’s
/// switch at its end. New Task is a button in the toolbar at the sidebar's trailing edge
/// (`AppCoordinator.windowToolbar`). New Project is File → New Project and New Task's project picker.
final class SidebarView: NSView {
    private let viewModel: RootViewModel
    private let top: SidebarRows, rest: SidebarRows
    private let fade = SidebarFade()
    private let footer = NSStackView()
    private let account: SidebarAccountButton
    private var voice: VoiceFooterButton?
    private let voiceCard = VoiceCardState()
    private var card: VoiceCardOverlay?
    private var observing: [Observing] = []

    /// The rows that stay at the top while the rest scrolls.
    static let fixedIDs: Set<String> = ["overview", "pull-requests", "automation"]

    init(viewModel: RootViewModel) {
        self.viewModel = viewModel
        account = SidebarAccountButton(shell: viewModel.shell, settings: viewModel.openSettings)
        top = SidebarRows(CocoaSidebar(entries: [], selection: viewModel.sidebarSelection, onSelect: viewModel.select, fixed: true))
        rest = SidebarRows(CocoaSidebar(entries: [], selection: viewModel.sidebarSelection, onSelect: viewModel.select))
        super.init(frame: .zero)
        update()
        footer.spacing = 0
        footer.addArrangedSubview(account)
        rest.scroll.fill(fade)
        for part in [top.scroll, fade, footer] { part.translatesAutoresizingMaskIntoConstraints = false; addSubview(part) }
        top.scroll.setContentHuggingPriority(.required, for: .vertical)
        top.scroll.setContentCompressionResistancePriority(.required, for: .vertical)
        NSLayoutConstraint.activate([top.scroll, fade, footer].flatMap { [$0.leadingAnchor.constraint(equalTo: leadingAnchor), $0.trailingAnchor.constraint(equalTo: trailingAnchor)] } + [
            top.scroll.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor), fade.topAnchor.constraint(equalTo: top.scroll.bottomAnchor),
            footer.topAnchor.constraint(equalTo: fade.bottomAnchor), footer.bottomAnchor.constraint(equalTo: bottomAnchor),
            footer.heightAnchor.constraint(equalToConstant: VoiceFooterButton.height)])
        observing = [Observing { [weak self] in self?.update() }, Observing { [weak self] in self?.showVoice() }]
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    isolated deinit { observing.forEach { $0.end() } }

    private func update() {
        let entries = viewModel.entries, first = Array(entries.prefix { Self.fixedIDs.contains($0.id) })
        top.update(CocoaSidebar(entries: first, selection: viewModel.sidebarSelection, onSelect: viewModel.select, fixed: true))
        rest.update(list(Array(entries.dropFirst(first.count))))
    }

    private func list(_ entries: [SidebarEntry]) -> CocoaSidebar {
        CocoaSidebar(entries: entries, selection: viewModel.sidebarSelection,
                     list: viewModel.list, listProjects: viewModel.listProjects, remoteLists: viewModel.remoteLists, onList: viewModel.setList(_:on:),
                     agentCLIs: viewModel.agentCLIs, previews: viewModel.previews,
                     sessionShortcuts: viewModel.sessionShortcuts,
                     keepsSessionShortcuts: viewModel.voice?.listens ?? false,
                     onSelect: viewModel.select,
                     onToggleSection: viewModel.toggleSection, onNewProject: viewModel.newProject(on:), onNewChat: viewModel.newChat,
                     onNewTask: viewModel.newTask(in:),
                     onNewRemoteTask: viewModel.newRemoteTask,
                     onMoveProject: viewModel.moveProject, onMoveSession: viewModel.moveSession,
                     onMovePinned: viewModel.movePinned, onTogglePin: viewModel.togglePin,
                     onRemoveSession: viewModel.removeSession,
                     onRenameSession: viewModel.renameSession, onSuggestSessionName: viewModel.suggestSessionName,
                     onForkSession: viewModel.forkSession,
                     onContinueSession: viewModel.continueSession,
                     handoverTargets: viewModel.handoverTargets, onHandOver: viewModel.handOver(_:to:project:),
                     onRemoteProjectSettings: viewModel.remoteProjectSettings,
                     onReattachSession: viewModel.reattachSession,
                     onFocusSession: viewModel.focusSession,
                     gitClientLabel: viewModel.gitClientLabel, onOpenGitClient: viewModel.openGitClient,
                     onRenameChat: viewModel.renameChat(_:to:),
                     onDeleteChat: viewModel.deleteChat(_:),
                     onScrolled: { [weak self] in self?.fade.fades = $0 })
    }

    private func showVoice() {
        guard voice == nil, let control = viewModel.voice else { return }
        let button = VoiceFooterButton(voice: control)
        footer.addArrangedSubview(button)
        voice = button
        card = VoiceCardOverlay(voice: control, state: voiceCard, over: self)
    }
}

/// Fades the rows that scroll under the fixed ones, only while there are any.
final class SidebarFade: NSView {
    private let shade = CAGradientLayer()
    private static let height: CGFloat = 16
    var fades = false {
        didSet {
            guard fades != oldValue else { return }
            let still = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            // A mask costs a pass of its own, so there is none with nothing to fade.
            if fades { layer?.mask = shade }
            CATransaction.begin()
            CATransaction.setAnimationDuration(still ? 0 : 0.15)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
            CATransaction.setCompletionBlock { [weak self] in MainActor.assumeIsolated { if let self, !self.fades { self.layer?.mask = nil } } }
            shade.colors = [NSColor.black.withAlphaComponent(fades ? 0 : 1).cgColor, NSColor.black.cgColor]
            CATransaction.commit()
        }
    }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        shade.colors = [NSColor.black.cgColor, NSColor.black.cgColor]
        shade.startPoint = CGPoint(x: 0.5, y: 1)
        shade.endPoint = CGPoint(x: 0.5, y: 0)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shade.frame = bounds
        shade.locations = [0, NSNumber(value: Double(min(1, Self.height / max(1, size.height))))]
        CATransaction.commit()
    }
}
