import AppKit

/// Commit and Push, in a popover under the button that asked for it.
final class GitChangesController: NSViewController {
    private let model: GitChangesActions
    private var observing: Observing?

    init(model: GitChangesActions) {
        self.model = model
        super.init(nibName: nil, bundle: nil)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        let model = model, form = FormStack(width: 400, inset: 16, spacing: 12), ink = Theme.palette
        // The branch the commit lands on and how it stands against its upstream, with the worktree's path as its tooltip.
        let caption = NSFont.preferredFont(forTextStyle: .caption1)
        let mark = NSImageView(image: NSImage(systemSymbolName: "arrow.triangle.branch", accessibilityDescription: nil)!)
        let branch = NSTextField.line(font: .preferredFont(forTextStyle: .headline), cut: .byTruncatingMiddle), summary = NSTextField.line(font: caption, color: ink.textSecondary.nsColor)
        let name = NSStackView(views: [mark, branch]), words = NSStackView(views: [name, summary])
        name.spacing = 5
        words.orientation = .vertical
        words.alignment = .leading
        words.spacing = 2
        words.toolTip = model.worktree
        words.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let ahead = CountPill("arrow.up"), behind = CountPill("arrow.down"), spinner = NSProgressIndicator.small()
        let refresh = GlyphButton("arrow.clockwise", size: 13, weight: .regular, side: 24, label: String(localized: "Refresh")) { Task { await model.load() } }
        form.row([words], [ahead, behind, spinner, refresh])

        let message = form.add(PlainTextBox(placeholder: String(localized: "Commit message (blank uses “Update working changes”)"), lines: 4...8,
                                            label: String(localized: "Commit message (blank uses “Update working changes”)"), identifier: "commit-message"))
        message.changed = { model.message = $0 }
        let untracked = Checkbox(String(localized: "Include untracked files")) { model.includeUntracked = $0 }
        form.add(untracked)
        let hint = form.add(NSTextField.note(String(localized: "Commits all tracked changes on disk. Save editor buffers first to include them."),
                                             font: caption, color: ink.textTertiary.nsColor))
        let warn = "exclamationmark.triangle.fill"
        let late = form.add(NoteBanner(symbol: warn, tint: ink.warn.nsColor, width: form.inner))
        let done = form.add(NoteBanner(symbol: "checkmark.circle.fill", tint: ink.success.nsColor, width: form.inner))
        let problem = form.add(NoteBanner(symbol: warn, tint: ink.warn.nsColor, width: form.inner))

        // Commit is the default, as ⌘↩ has always been; Push shows only once there is something to push. The default action
        // sits last, where a dialog puts it: marked by its weight and its key, never tinted with the accent.
        func button(_ title: String, leads: Bool = false, _ press: @escaping () -> Void) -> PressButton {
            let button = PressButton(title, press: press)
            button.controlSize = .large
            button.tintProminence = .none
            button.font = .systemFont(ofSize: NSFont.systemFontSize, weight: leads ? .semibold : .regular)
            return button
        }
        func act(_ action: GitChangesActions.Action) -> () -> Void { { Task { await model.perform(action) } } }
        let next = button(String(localized: "New Commit")) { model.beginNextCommit() }
        let push = button(String(localized: "Push"), act(.push)), lead = button(String(localized: "Push"), leads: true, act(.push))
        let both = button(String(localized: "Commit and Push"), act(.commitAndPush)), commit = button(String(localized: "Commit"), leads: true, act(.commit))
        form.row([], [next, push, both, commit, lead])
        view = form

        observing = Observing {
            let snapshot = model.snapshot, committed = model.committedHash != nil
            branch.stringValue = snapshot?.branch.flatMap { $0.isEmpty ? nil : $0 } ?? String(localized: "Commit and Push")
            summary.stringValue = model.summary
            ahead.show(snapshot?.ahead ?? 0)
            behind.show(snapshot?.behind ?? 0)
            spinner.turn(model.busy || model.loading)
            refresh.isEnabled = !model.busy && !model.loading
            message.text = model.message
            message.isEnabled = !model.busy
            untracked.state = model.includeUntracked ? .on : .off
            untracked.isEnabled = !model.busy && snapshot?.untracked.isEmpty == false
            for part in [message, untracked, hint] as [NSView] { part.isHidden = committed }
            let missing = snapshot?.behind ?? 0
            late.text = missing > 0 ? String(localized: "Behind upstream by \(missing) commits. A push may require updating your branch.") : nil
            done.text = model.status
            problem.text = model.error
            next.isHidden = !committed
            lead.isHidden = !committed
            push.isHidden = committed || (snapshot?.ahead ?? 0) <= 0
            both.isHidden = committed
            commit.isHidden = committed
            next.isEnabled = !model.busy
            for button in [push, lead] { button.isEnabled = model.canPush }
            for button in [both, commit] { button.isEnabled = model.canCommit }
            // The one on show has the key.
            for button in [commit, lead] { button.keyEquivalent = button.isHidden ? "" : "\r"; button.keyEquivalentModifierMask = .command }
        }
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        Task { [model] in await model.load(keepingOutcome: true) }
    }

    isolated deinit { observing?.end() }
}

/// How many commits the branch is ahead or behind.
private final class CountPill: PaintedView {
    private let label = NSTextField(labelWithString: "")
    init(_ symbol: String) {
        super.init(Theme.palette.surfaceHover.nsColor)
        let ink = Theme.palette.textSecondary.nsColor
        let icon = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil)!.withSymbolConfiguration(.init(pointSize: 10, weight: .bold))!)
        icon.contentTintColor = ink
        label.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        label.textColor = ink
        let row = NSStackView(views: [icon, label])
        row.spacing = 2
        row.edgeInsets = NSEdgeInsets(top: 2, left: 6, bottom: 2, right: 6)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([row.leadingAnchor.constraint(equalTo: leadingAnchor), row.trailingAnchor.constraint(equalTo: trailingAnchor),
                                     row.topAnchor.constraint(equalTo: topAnchor), row.bottomAnchor.constraint(equalTo: bottomAnchor)])
    }
    func show(_ count: Int) { label.stringValue = "\(count)"; isHidden = count <= 0 }
    override func layout() { super.layout(); radius = bounds.height / 2 }
}
