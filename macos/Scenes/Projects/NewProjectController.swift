import AppKit

/// New Project: a name, the local checkout with its detected GitHub repo as a hint, the Jira key
/// and the IDE. Everything else is set later in the project's own Settings tab.
final class NewProjectController: NSViewController {
    private let model: ProjectEditorViewModel
    private let cancel: () -> Void
    private let name = LineField(label: String(localized: "Project Name"), identifier: "project-name")
    private let slot = SheetSlot()
    private var preparing: Task<Void, Never>?
    private var observing: Observing?

    init(model: ProjectEditorViewModel, cancel: @escaping () -> Void) {
        self.model = model
        self.cancel = cancel
        super.init(nibName: nil, bundle: nil)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    isolated deinit { observing?.end(); preparing?.cancel() }

    override func loadView() {
        let model = model, form = FormStack(width: 440, inset: 24, spacing: 6)
        form.title(model.remote.map { String(localized: "New Project on \($0.macName)") } ?? String(localized: "New Project"))

        form.label(String(localized: "Project Name"))
        let icon = ProjectIconButton { model.draft.icon = $0 }
        name.typed = { model.draft.name = $0 }
        form.add(NSStackView(views: [icon, name]), after: 14)

        form.label(String(localized: "Project Folder"))
        let source = ChoiceSegments([String(localized: "Existing Folder"), String(localized: "New Folder"), String(localized: "Clone Repository")],
                                    label: String(localized: "Project Folder"), identifier: "project-folder-source") {
            model.source = ProjectEditorViewModel.FolderSource(rawValue: $0) ?? .existing
        }
        form.add(NSStackView.bar([source]), after: 8)
        let repo = LineField(String(localized: "owner/repo, or its address"), label: String(localized: "Repository"), identifier: "project-clone-repo") { model.cloneRepo = $0 }
        let repoRow = form.add(repo)
        let folder = LineField(label: String(localized: "Project Folder"), identifier: "project-workspace") { model.draft.workspace = $0 }
        folder.submitted = { Task { await model.detectRepository() } }
        let chooseFolder = PressButton(String(localized: "Choose…")) { Task { await model.chooseWorkspace() } }
        let place = LineField(label: String(localized: "Location"), identifier: "project-location") { model.location = $0 }
        let choosePlace = PressButton(String(localized: "Choose…")) { Task { await model.pickLocation() } }
        let folderRow = form.add(NSStackView(views: [folder, chooseFolder])), placeRow = form.add(NSStackView(views: [place, choosePlace]))
        let hint = form.add(SheetHint.make())
        let noGit = form.add(SheetHint.make(String(localized: "This folder isn’t a git repository. Sessions run in git worktrees."), bad: true))
        let makeGit = Checkbox(String(localized: "Initialize a git repository and commit the folder’s files")) { model.draft.initGit = $0 }
        makeGit.setAccessibilityIdentifier("project-init-git")
        form.add(makeGit)
        let gap = NSView()
        gap.heightAnchor.constraint(equalToConstant: 6).isActive = true
        form.add(gap)

        form.section(String(localized: "Jira"))
        form.label(String(localized: "Project Key"))
        let key = LineField(label: String(localized: "Project Key")) { model.draft.jiraProjectKey = $0.uppercased() }
        form.add(key)
        form.add(SheetHint.make(String(localized: "Sets the Jira project for Tickets and Sprint Board. Use a filter clause, such as \("component = iOS"), to narrow results."),
                                code: ["component = iOS"]), after: 18)

        form.section(String(localized: "Editor"))
        form.label(String(localized: "IDE"))
        let ide = ChoiceButton<String>(label: String(localized: "IDE"), identifier: "project-ide") { model.draft.ide = $0 }
        form.add(NSStackView.bar([ide]))
        let ideHint = form.add(SheetHint.make(String(localized: "The editor used to open session worktrees. Set a launch target in the project’s Settings tab.")))
        form.label(String(localized: "Command Template"))
        let commandLabel = form.arrangedSubviews.last!
        let command = form.add(LineField(label: String(localized: "Command Template")) { model.draft.ideCmd = $0 })
        let commandHint = form.add(SheetHint.make(String(localized: "Use \("{path}") for the checkout location."), code: ["{path}"]))

        let failure = form.add(SheetHint.make(bad: true)), spinner = NSProgressIndicator.small()
        let leave = PressButton(String(localized: "Cancel"), press: cancel), save = PressButton(String(localized: "Save")) { Task { await model.save() } }
        leave.keyEquivalent = "\u{1b}"
        save.keyEquivalent = "\r"
        for button in [leave, save] { button.controlSize = .large }
        let space = NSView()
        space.heightAnchor.constraint(equalToConstant: 8).isActive = true
        form.add(space)
        form.row([spinner], [leave, save])
        view = form

        observing = Observing { [weak self] in
            guard let self else { return }
            let draft = model.draft, busy = model.busy, from = model.source, makes = from != .existing
            name.text = draft.name
            icon.icon = draft.icon
            source.selectedSegment = from.rawValue
            repo.text = draft.cloneRepo
            repoRow.isHidden = from != .clone
            folder.text = draft.workspace
            place.text = model.location
            folderRow.isHidden = makes
            placeRow.isHidden = !makes
            if from == .clone, let made = model.newFolder.map(model.abbreviate) {
                hint.show(String(localized: "Clones into \(made), with \(model.remote?.macName ?? String(localized: "this Mac"))’s git sign-in."), code: [made])
            } else if from == .clone {
                hint.show(String(localized: "Clones a GitHub repository, named as owner/repo, or any address git can clone."))
            } else if makes, let made = model.newFolder.map(model.abbreviate) {
                hint.show(String(localized: "Creates \(made) as a git repository with a first commit."), code: [made])
            } else if makes {
                hint.show(String(localized: "Creates a folder named after the project, as a git repository with a first commit."))
            } else if draft.repo.isEmpty {
                hint.show(String(localized: "Sets the terminal's working directory; the GitHub repo is auto-detected from its \("git") origin."), code: ["git"])
            } else {
                hint.show(String(localized: "GitHub repo: \(draft.repo)"), code: [draft.repo])
            }
            noGit.isHidden = makes || !model.needsGit
            makeGit.isHidden = noGit.isHidden
            makeGit.state = draft.initGit ? .on : .off
            key.text = draft.jiraProjectKey
            ide.show(model.ideChoices.map { ($0.id, $0.title) }, selection: draft.ide)
            command.text = draft.ideCmd
            form.setCustomSpacing(draft.ide == "custom" ? 14 : 6, after: ideHint)
            for part in [commandLabel, command, commandHint] { part.isHidden = draft.ide != "custom" }
            for control in [source, repo, folder, chooseFolder, place, choosePlace, makeGit] as [NSControl] { control.isEnabled = !busy }
            failure.show(model.error ?? "", bad: true)
            failure.isHidden = model.error == nil
            spinner.turn(busy)
            leave.isEnabled = !busy
            save.isEnabled = model.canSave
            browse()
        }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.makeFirstResponder(name)
        preparing = preparing ?? Task { [model] in await model.prepareRemote() }
        browse()
    }
    override func viewDidDisappear() {
        super.viewDidDisappear()
        preparing?.cancel()
    }

    /// A paired Mac's folders, while one is being chosen there.
    private func browse() {
        let remote = model.remote, browser = remote?.browser
        slot.show(browser.map { AnyHashable(ObjectIdentifier($0)) }, over: view) {
            browser.map { RemoteFolderController(model: $0) { remote?.finish($0) } }
        }
    }
}

/// The system's segmented control, one of its segments chosen.
final class ChoiceSegments: NSSegmentedControl {
    private let chosen: (Int) -> Void
    init(_ titles: [String], label: String, identifier: String, chosen: @escaping (Int) -> Void) {
        self.chosen = chosen
        super.init(frame: .zero)
        segmentCount = titles.count
        for (index, title) in titles.enumerated() { setLabel(title, forSegment: index) }
        trackingMode = .selectOne
        setAccessibilityLabel(label)
        setAccessibilityIdentifier(identifier)
        target = self
        action = #selector(picked)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    @objc private func picked() { chosen(selectedSegment) }
}
