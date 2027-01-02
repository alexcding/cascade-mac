import AppKit

/// A project's screen: its Settings, and the sheet that asks before the project is deleted.
final class ProjectController: NSViewController {
    private let coordinator: ProjectCoordinator
    private let slot = SheetSlot()
    private var observing: Observing?

    init(coordinator: ProjectCoordinator) {
        self.coordinator = coordinator
        super.init(nibName: nil, bundle: nil)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    isolated deinit { observing?.end() }

    override func loadView() {
        view = NSView()
        let editor = ProjectEditorView(model: coordinator.model.editor)
        editor.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(editor)
        let wide = editor.widthAnchor.constraint(equalTo: view.widthAnchor, constant: -56)
        // Under the window's own hold on its size, or the page would draw the window in to it.
        wide.priority = .dragThatCannotResizeWindow
        NSLayoutConstraint.activate([
            editor.centerXAnchor.constraint(equalTo: view.centerXAnchor), editor.widthAnchor.constraint(lessThanOrEqualToConstant: Theme.Size.readableColumn),
            editor.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, constant: -56).belowRequired, wide,
            editor.topAnchor.constraint(equalTo: view.topAnchor, constant: 28), view.bottomAnchor.constraint(equalTo: editor.bottomAnchor, constant: 44).belowRequired])
        observing = Observing { [weak self] in self?.ask() }
    }
    override func viewDidAppear() { super.viewDidAppear(); ask() }
    override func viewDidDisappear() {
        super.viewDidDisappear()
        coordinator.endPresentation()
        slot.show(nil, over: view) { nil }
    }

    private func ask() {
        let request = coordinator.deletionConfirmation
        slot.show(request.map { AnyHashable($0.id) }, over: view) { request.map { ProjectDeletionController(coordinator: coordinator, request: $0) } }
    }
}

/// Asks before a project is deleted, telling what goes with it.
final class ProjectDeletionController: NSViewController {
    private let coordinator: ProjectCoordinator
    private let request: ProjectEditorViewModel.DeletionRequest
    private var observing: Observing?

    init(coordinator: ProjectCoordinator, request: ProjectEditorViewModel.DeletionRequest) {
        self.coordinator = coordinator
        self.request = request
        super.init(nibName: nil, bundle: nil)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    isolated deinit { observing?.end() }

    override func loadView() {
        let form = FormStack(width: 480, inset: 24, spacing: 16), coordinator = coordinator, request = request
        form.add(NSTextField.note(String(localized: "Delete this project?"), font: .dialogTitle))
        form.add(NSTextField.note(request.name, font: .systemFont(ofSize: NSFont.systemFontSize, weight: .medium)))
        form.add(NSTextField.note(String(localized: "This removes the project configuration and PR/Jira links. The project folder is kept.")))
        let warning = NSTextField.note(color: .systemOrange), icon = NSImageView(), lost = NSStackView(views: [icon, warning])
        icon.image = .glyph("exclamationmark.triangle", size: 13)
        icon.contentTintColor = .systemOrange
        icon.setContentHuggingPriority(.required, for: .horizontal)
        warning.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        warning.preferredMaxLayoutWidth = form.inner - 28
        lost.alignment = .firstBaseline
        form.add(lost)
        let error = form.add(NSTextField.note(color: .systemOrange, selectable: true)), spinner = NSProgressIndicator.small()
        let cancel = PressButton(String(localized: "Cancel")) { coordinator.cancelDeletion(id: request.id) }
        cancel.keyEquivalent = "\u{1b}"
        let delete = PressButton(String(localized: "Delete Project")) { Task { await coordinator.confirmDeletion(id: request.id) } }
        delete.hasDestructiveAction = true
        form.row([cancel], [spinner, delete])
        view = form
        observing = Observing {
            let sessions = coordinator.model.composer.sessions.count, busy = coordinator.deleting
            lost.isHidden = sessions == 0
            warning.stringValue = String(AttributedString(localized: "This also removes ^[\(sessions) session](inflect: true): terminals stop and worktrees are deleted, and anything not committed there is lost.").characters)
            let failure = coordinator.removalError ?? coordinator.model.editor.deletionError(for: request)
            error.stringValue = failure ?? ""
            error.isHidden = failure == nil
            spinner.turn(busy)
            cancel.isEnabled = !busy
            delete.isEnabled = !busy && coordinator.model.editor.canDelete(request)
        }
    }
}

/// A project's settings: a card of rows for each part, and under them what saves, reverts or deletes.
final class ProjectEditorView: NSView {
    private let model: ProjectEditorViewModel
    private let form = GroupedForm()
    private var observing: Observing?

    init(model: ProjectEditorViewModel) {
        self.model = model
        super.init(frame: .zero)
        build()
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    isolated deinit { observing?.end() }

    /// A form's text: no bezel, at the row's end.
    private func field(_ name: String, prompt: String = "", identifier: String? = nil, typed: @escaping (String) -> Void) -> LineField {
        let field = LineField(prompt, label: name, identifier: identifier, typed: typed).plain()
        field.alignment = .right
        let width = field.widthAnchor.constraint(equalToConstant: 380)
        width.priority = .defaultHigh
        width.isActive = true
        return field
    }
    private func box(_ name: String, prompt: String, identifier: String, typed: @escaping (String) -> Void) -> PlainTextBox {
        let box = PlainTextBox(placeholder: prompt, font: .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular), lines: 1 ... 6, label: name, identifier: identifier)
        box.changed = typed
        let width = box.widthAnchor.constraint(equalToConstant: 380)
        width.priority = .defaultHigh
        width.isActive = true
        return box
    }
    private func note(_ text: String, color: NSColor = .secondaryLabelColor) -> NSTextField {
        let note = NSTextField.note(text, font: .preferredFont(forTextStyle: .caption1), color: color)
        note.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return note
    }

    private func build() {
        let model = model
        let name = field(String(localized: "Name"), identifier: "project-name") { model.draft.name = $0 }
        let icon = ProjectIconButton { model.draft.icon = $0 }
        let folder = field(String(localized: "Workspace folder"), identifier: "project-workspace") { model.draft.workspace = $0 }
        let choose = PressButton(String(localized: "Choose…")) { Task { await model.pickFolder() } }
        let noGit = note(String(localized: "This folder isn’t a git repository. Sessions run in git worktrees."), color: Theme.palette.danger.nsColor)
        let gitWords = String(localized: "Initialize a git repository and commit the folder’s files")
        let makeGit = SwitchButton(label: gitWords, identifier: "project-settings-init-git") { model.draft.initGit = $0 }
        let gitRow = FormRow(gitWords, [makeGit])
        let repo = field(String(localized: "GitHub repository")) { model.draft.repo = $0 }
        repo.toolTip = String(localized: "owner/repo or a GitHub URL")
        let detect = PressButton(String(localized: "Detect")) { Task { await model.detectRepository() } }
        let hooksWords = String(localized: "Forward GitHub webhooks")
        let hooks = SwitchButton(label: hooksWords, identifier: "project-forward-webhooks") { model.draft.forwardWebhooks = $0 }
        let project = form.add(FormSection(String(localized: "Project"), rows: [
            FormRow(String(localized: "Name"), [name]), FormRow(String(localized: "Icon"), [icon]), FormRow(String(localized: "Workspace folder"), [folder, choose]),
            noGit, gitRow, FormRow(String(localized: "GitHub repository"), [repo, detect]), FormRow(hooksWords, [hooks]),
            note(String(localized: "Pull request events reach Cascade as they happen: this project's pull requests refresh and automations run at once. While Cascade runs, this adds a webhook to the repository, which needs admin access to it. GitHub allows one per repository, so only one person can forward it at a time. When off, this project's pull requests refresh when you look at them."))]))

        let key = field(String(localized: "Project key")) { model.draft.jiraProjectKey = $0 }
        let board = SwitchButton(label: String(localized: "Show board"), identifier: "project-board-enabled") { model.draft.boardEnabled = $0 }
        form.add(FormSection(String(localized: "Jira"), rows: [
            FormRow(String(localized: "Project key"), [key]), FormRow(String(localized: "Show board"), [board]),
            note(String(localized: "Shows this project’s Jira sprint board on the Board tab in Projects."))]))

        let issuesWords = String(localized: "Show the repository's issues in Tickets")
        let issues = SwitchButton(label: issuesWords, identifier: "project-issues-enabled") { model.draft.issuesEnabled = $0 }
        form.add(FormSection(String(localized: "GitHub Issues"), rows: [
            FormRow(issuesWords, [issues]), note(String(localized: "Open issues assigned to you appear beside your Jira tickets in Projects."))]))

        let ide = ChoiceButton<String>(label: String(localized: "IDE")) { model.draft.ide = $0 }
        let command = field(String(localized: "Command template")) { model.draft.ideCmd = $0 }
        let commandRow = FormRow(String(localized: "Command template"), [command]), commandNote = note(String(localized: "Use {path} for the checkout location."))
        let target = field(String(localized: "Relative launch target")) { model.draft.ideTarget = $0 }
        let editor = form.add(FormSection(String(localized: "Editor"), rows: [
            FormRow(String(localized: "IDE"), [ide]), commandRow, commandNote, FormRow(String(localized: "Relative launch target"), [target]),
            note(String(localized: "For example, App/App.xcworkspace. Leave blank to detect the Xcode target."))]))

        let setup = box(String(localized: "Setup script"), prompt: String(localized: "./scripts/setup.sh or npm ci"), identifier: "project-worktree-setup") { model.draft.worktreeSetup = $0 }
        let chooseSetup = PressButton(String(localized: "Choose…")) { Task { await model.pickSetupScript() } }
        let include = box(String(localized: "Copy ignored files"), prompt: String(localized: ".env*  (the default)"), identifier: "project-worktree-include") { model.draft.worktreeInclude = $0 }
        form.add(FormSection(String(localized: "New session worktrees"), rows: [
            FormRow(String(localized: "Setup script"), [setup, chooseSetup]),
            note(String(localized: "Runs in the new worktree in the background, using its branch’s script. $CASCADE_ROOT_PATH is the project folder; $CASCADE_WORKTREE_PATH is the worktree. Failures appear in Activity.")),
            FormRow(String(localized: "Copy ignored files"), [include]),
            note(String(localized: "Copy ignored files from the project folder before setup runs. Enter one pattern per line, such as .env or config/*.local. Leave blank to use Settings → Worktrees defaults."))]))

        let failure = IconWords(gap: 6, font: .systemFont(ofSize: NSFont.systemFontSize)), saved = NSTextField.line(String(localized: "Saved"), color: .secondaryLabelColor)
        failure.words.isSelectable = true
        failure.words.lineBreakMode = .byWordWrapping
        failure.words.maximumNumberOfLines = 3
        // Deleting is the form's last card, a row of its own as Settings has it, away from what saves.
        let delete = PressButton(String(localized: "Delete…")) { model.requestDeletion() }
        delete.hasDestructiveAction = true
        delete.attributedTitle = NSAttributedString(string: delete.title, attributes: [
            .foregroundColor: Theme.palette.danger.nsColor, .font: delete.font ?? .systemFont(ofSize: NSFont.systemFontSize)])
        delete.setAccessibilityLabel(String(localized: "Delete Project…"))
        if model.id != nil {
            form.add(FormSection(rows: [FormRow(String(localized: "Delete Project"),
                                                about: String(localized: "Removes the project from Cascade, with its sessions and their worktrees. Its folder stays."),
                                                [delete])]))
        }
        let revert = PressButton(String(localized: "Revert")) { model.revert() }, spinner = NSProgressIndicator.small()
        let save = PressButton(model.id == nil ? String(localized: "Create Project") : String(localized: "Save Project")) { Task { await model.save() } }
        // Under the form, level with its sections' edges: what saves, there only while there is something to save.
        let foot = NSStackView.bar([], model.id == nil ? [spinner, save] : [saved, revert, spinner, save]), under = ColumnStack(spacing: 12)
        foot.heightAnchor.constraint(greaterThanOrEqualToConstant: 32).isActive = true
        under.add(failure)
        under.add(foot)
        form.translatesAutoresizingMaskIntoConstraints = false
        addSubview(form)
        addSubview(under)
        NSLayoutConstraint.activate([
            form.leadingAnchor.constraint(equalTo: leadingAnchor), form.trailingAnchor.constraint(equalTo: trailingAnchor), form.topAnchor.constraint(equalTo: topAnchor),
            under.topAnchor.constraint(equalTo: form.bottomAnchor, constant: 12), under.leadingAnchor.constraint(equalTo: leadingAnchor, constant: GroupedForm.inset),
            trailingAnchor.constraint(equalTo: under.trailingAnchor, constant: GroupedForm.inset).belowRequired, bottomAnchor.constraint(equalTo: under.bottomAnchor)])

        observing = Observing {
            let draft = model.draft, busy = model.busy
            name.text = draft.name
            icon.icon = draft.icon
            folder.text = draft.workspace
            repo.text = draft.repo
            key.text = draft.jiraProjectKey
            command.text = draft.ideCmd
            target.text = draft.ideTarget
            setup.text = draft.worktreeSetup
            include.text = draft.worktreeInclude
            for (button, on) in [(makeGit, draft.initGit), (hooks, draft.forwardWebhooks), (board, draft.boardEnabled), (issues, draft.issuesEnabled)] { button.isOn = on }
            ide.show(model.ideChoices.map { ($0.id, $0.title) }, selection: draft.ide)
            project.hide(noGit, !model.needsGit)
            project.hide(gitRow, !model.needsGit)
            editor.hide(commandRow, draft.ide != "custom")
            editor.hide(commandNote, draft.ide != "custom")
            for control in [name, icon, folder, choose, makeGit, repo, key, ide, command, target] as [NSControl] { control.isEnabled = !busy }
            setup.isEnabled = !busy
            include.isEnabled = !busy
            detect.isEnabled = !busy && !draft.workspace.isEmpty
            chooseSetup.isEnabled = !busy && !draft.workspace.isEmpty
            hooks.isEnabled = !busy && !draft.repo.isEmpty
            issues.isEnabled = !busy && !draft.repo.isEmpty
            board.isEnabled = !busy && !JiraKeys.parse(draft.jiraProjectKey).isEmpty
            failure.tell("exclamationmark.triangle", model.error ?? "", .systemOrange)
            failure.isHidden = model.error == nil
            delete.isEnabled = model.canDelete
            saved.isHidden = !model.saved || model.dirty
            let changed = model.id == nil || model.dirty || busy
            revert.isHidden = model.id == nil || !changed
            revert.isEnabled = model.dirty && !busy
            spinner.turn(busy)
            save.isHidden = !changed
            save.isEnabled = model.canSave
            // Blue only when it can be pressed: a disabled blue button's words are lost in it.
            save.bezelColor = save.isEnabled ? .controlAccentColor : nil
        }
    }
}
