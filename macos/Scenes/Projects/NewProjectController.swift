import AppKit

/// New Project: a name, where its folder comes from, the IDE and the Jira key, in the grouped cards a project's own settings and the
/// app's Settings have (`FormSection`). Everything else is set later in the project's Settings tab. Each way to a folder takes two rows
/// of the card, so choosing another changes no height and the sheet stays still; Jira, which many do not use, is last.
final class NewProjectController: NSViewController {
    private let model: ProjectEditorViewModel
    private let cancel: () -> Void
    private let name = LineField(String(localized: "Required"), label: String(localized: "Project Name"), identifier: "project-name").plain()
    private let slot = SheetSlot()
    private var preparing: Task<Void, Never>?
    private var observing: Observing?
    private static let width: CGFloat = 520, inset: CGFloat = 20
    /// The width of what is typed at a row's end.
    private static let fieldWidth: CGFloat = 250

    init(model: ProjectEditorViewModel, cancel: @escaping () -> Void) {
        self.model = model
        self.cancel = cancel
        super.init(nibName: nil, bundle: nil)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    isolated deinit { observing?.end(); preparing?.cancel() }

    /// What is typed at a row's end, as a project's settings have it: no bezel, to the right.
    private static func field(_ field: LineField, width: CGFloat = fieldWidth) -> LineField {
        field.alignment = .right
        let wide = field.widthAnchor.constraint(equalToConstant: width)
        wide.priority = .defaultHigh
        wide.isActive = true
        return field
    }
    /// Every row of the folder's card as tall, so that one way to a folder is as tall as another.
    private static func even(_ row: FormRow) -> FormRow {
        row.heightAnchor.constraint(greaterThanOrEqualToConstant: 24).isActive = true
        return row
    }
    private static func note(_ text: String = "", color: NSColor = .secondaryLabelColor) -> NSTextField {
        let note = NSTextField.note(text, font: .preferredFont(forTextStyle: .caption1), color: color)
        note.preferredMaxLayoutWidth = width - 2 * inset - 20
        note.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return note
    }

    override func loadView() {
        let model = model, form = FormStack(width: Self.width, inset: Self.inset, spacing: 18)
        form.title(model.remote.map { String(localized: "New Project on \($0.macName)") } ?? String(localized: "New Project"))
        (form.arrangedSubviews.last as? NSTextField)?.alignment = .center

        // The project, and where its folder comes from.
        let icon = ProjectIconButton { model.draft.icon = $0 }
        name.typed = { model.draft.name = $0 }
        let source = ChoiceSegments([String(localized: "Existing"), String(localized: "New"), String(localized: "Clone")],
                                    label: String(localized: "Project Folder"), identifier: "project-folder-source") {
            model.source = ProjectEditorViewModel.FolderSource(rawValue: $0) ?? .existing
        }
        let repo = Self.field(LineField(String(localized: "owner/repo, or its address"), label: String(localized: "Repository"),
                                        identifier: "project-clone-repo") { model.cloneRepo = $0 }.plain())
        let folder = Self.field(LineField(String(localized: "Choose a folder"), label: String(localized: "Project Folder"),
                                          identifier: "project-workspace") { model.draft.workspace = $0 }.plain(), width: 200)
        folder.submitted = { Task { await model.detectRepository() } }
        let chooseFolder = PressButton(String(localized: "Choose…")) { Task { await model.chooseWorkspace() } }
        let place = Self.field(LineField(label: String(localized: "Location"), identifier: "project-location") { model.location = $0 }.plain(), width: 200)
        let choosePlace = PressButton(String(localized: "Choose…")) { Task { await model.pickLocation() } }
        let told = NSTextField.line(color: .secondaryLabelColor, cut: .byTruncatingMiddle)
        told.alignment = .right
        let folderRow = Self.even(FormRow(String(localized: "Folder"), [folder, chooseFolder]))
        let repoRow = Self.even(FormRow(String(localized: "Repository"), [repo]))
        let placeRow = Self.even(FormRow(String(localized: "Location"), [place, choosePlace]))
        let toldRow = Self.even(FormRow("", [told]))
        let noGit = Self.note(String(localized: "This folder isn’t a git repository. Sessions run in git worktrees."), color: Theme.palette.danger.nsColor)
        let gitWords = String(localized: "Initialize a git repository and commit the folder’s files")
        let makeGit = SwitchButton(label: gitWords, identifier: "project-init-git") { model.draft.initGit = $0 }
        let gitRow = FormRow(gitWords, [makeGit])
        let project = form.add(FormSection(String(localized: "Project"), rows: [
            Self.even(FormRow(String(localized: "Name"), [Self.field(name)])), Self.even(FormRow(String(localized: "Icon"), [icon])),
            Self.even(FormRow(String(localized: "Project Folder"), [source])),
            folderRow, repoRow, placeRow, toldRow, noGit, gitRow]))

        // The editor sessions open in.
        let ide = ChoiceButton<String>(label: String(localized: "IDE"), identifier: "project-ide") { model.draft.ide = $0 }
        let command = Self.field(LineField(label: String(localized: "Command Template")) { model.draft.ideCmd = $0 }.plain())
        let commandRow = FormRow(String(localized: "Command Template"), about: String(localized: "Use {path} for the checkout location."), [command])
        let editor = form.add(FormSection(String(localized: "Editor"), rows: [
            FormRow(String(localized: "IDE"), [ide]), commandRow,
            Self.note(String(localized: "The editor used to open session worktrees. Set a launch target in the project’s Settings tab."))]))

        // Jira, last: not everyone uses it.
        let key = Self.field(LineField(String(localized: "Optional"), label: String(localized: "Project Key")) { model.draft.jiraProjectKey = $0.uppercased() }.plain())
        form.add(FormSection(String(localized: "Jira"), rows: [
            FormRow(String(localized: "Project Key"), [key]),
            Self.note(String(localized: "Sets the Jira project for Tickets and Sprint Board. Use a filter clause, such as component = iOS, to narrow results."))]))

        let failure = form.add(SheetHint.make(bad: true)), spinner = NSProgressIndicator.small()
        let leave = PressButton(String(localized: "Cancel"), press: cancel), save = PressButton(String(localized: "Create Project")) { Task { await model.save() } }
        leave.keyEquivalent = "\u{1b}"
        save.keyEquivalent = "\r"
        for button in [leave, save] { button.controlSize = .large }
        form.row([spinner], [leave, save])
        view = form

        observing = Observing { [weak self] in
            guard let self else { return }
            let draft = model.draft, busy = model.busy, from = model.source
            name.text = draft.name
            icon.icon = draft.icon
            source.selectedSegment = from.rawValue
            repo.text = draft.cloneRepo
            folder.text = draft.workspace
            place.text = model.location
            // Two rows for each: the folder and the repository it has; where the new one goes and its name; the repository and where it goes.
            project.hide(folderRow, from != .existing)
            project.hide(repoRow, from != .clone)
            project.hide(placeRow, from == .existing)
            project.hide(toldRow, from == .clone)
            let made = model.newFolder.map(model.abbreviate)
            if from == .existing {
                toldRow.title.stringValue = String(localized: "GitHub Repository")
                told.stringValue = draft.repo.isEmpty ? String(localized: "Found from the folder’s git origin") : draft.repo
            } else {
                toldRow.title.stringValue = String(localized: "Creates")
                told.stringValue = made ?? String(localized: "A folder named after the project")
            }
            // Where a clone goes is the folder typed beside it; said, it would grow the row as the repository is typed.
            place.toolTip = from == .clone ? made.map { String(localized: "Clones into \($0), with \(model.remote?.macName ?? String(localized: "this Mac"))’s git sign-in.") } : nil
            project.hide(noGit, from != .existing || !model.needsGit)
            project.hide(gitRow, from != .existing || !model.needsGit)
            makeGit.state = draft.initGit ? .on : .off
            key.text = draft.jiraProjectKey
            ide.show(model.ideChoices.map { ($0.id, $0.title) }, selection: draft.ide)
            command.text = draft.ideCmd
            editor.hide(commandRow, draft.ide != "custom")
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
