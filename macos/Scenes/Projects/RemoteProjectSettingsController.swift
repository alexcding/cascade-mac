import AppKit

/// A paired Mac's project's settings, as a sheet: what may be changed from here (its name and icon, its GitHub
/// repository, its Jira key and its IDE), saved there; and Delete Project…, done there as its own is, its sessions
/// first. Its folder and anything run there are that Mac's to change.
final class RemoteProjectSettingsController: NSViewController {
    private let model: ProjectEditorViewModel
    private let cancel: () -> Void
    private let name = LineField(label: String(localized: "Project Name"), identifier: "remote-project-name")
    private var observing: Observing?

    init(model: ProjectEditorViewModel, cancel: @escaping () -> Void) {
        self.model = model
        self.cancel = cancel
        super.init(nibName: nil, bundle: nil)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    isolated deinit { observing?.end() }

    override func loadView() {
        let model = model, name = name, form = FormStack(width: 440, inset: 24, spacing: 6), mac = model.remote?.macName ?? ""
        form.title(String(localized: "Project Settings on \(mac)"))

        form.label(String(localized: "Project Name"))
        let icon = ProjectIconButton { model.draft.icon = $0 }
        name.typed = { model.draft.name = $0 }
        form.add(NSStackView(views: [icon, name]), after: 14)

        form.label(String(localized: "Project Folder"))
        let folder = form.add(NSTextField.note(color: .secondaryLabelColor, selectable: true), after: 14)

        form.label(String(localized: "GitHub Repository"))
        let repo = form.add(LineField(String(localized: "owner/repo"), label: String(localized: "GitHub Repository"), identifier: "remote-project-repo") { model.draft.repo = $0 }, after: 14)

        form.label(String(localized: "Jira Project Key"))
        let key = form.add(LineField(label: String(localized: "Jira Project Key")) { model.draft.jiraProjectKey = $0.uppercased() }, after: 14)

        form.label(String(localized: "IDE"))
        let ide = ChoiceButton<String>(label: String(localized: "IDE"), identifier: "remote-project-ide") { model.draft.ide = $0 }
        form.add(NSStackView.bar([ide]))
        form.add(SheetHint.make(String(localized: "Its folder, worktree setup and launch target are set on \(mac).")), after: 14)

        let failure = form.add(SheetHint.make(bad: true)), spinner = NSProgressIndicator.small()
        let delete = PressButton(String(localized: "Delete Project…")) { [weak self] in self?.confirmDeletion() }
        delete.hasDestructiveAction = true
        let leave = PressButton(String(localized: "Cancel"), press: cancel), save = PressButton(String(localized: "Save")) { Task { await model.save() } }
        leave.keyEquivalent = "\u{1b}"
        save.keyEquivalent = "\r"
        for button in [delete, leave, save] { button.controlSize = .large }
        let space = NSView()
        space.heightAnchor.constraint(equalToConstant: 8).isActive = true
        form.add(space)
        form.row([delete], [spinner, leave, save])
        view = form

        observing = Observing {
            let draft = model.draft, busy = model.busy
            name.text = draft.name
            icon.icon = draft.icon
            folder.stringValue = model.abbreviate(draft.workspace)
            repo.text = draft.repo
            key.text = draft.jiraProjectKey
            ide.show(model.ideChoices.map { ($0.id, $0.title) }, selection: draft.ide)
            for control in [name, repo, key, ide] as [NSControl] { control.isEnabled = !busy }
            failure.show(model.error ?? "", bad: true)
            failure.isHidden = model.error == nil
            spinner.turn(busy)
            leave.isEnabled = !busy
            delete.isEnabled = model.canDelete
            save.isEnabled = model.canSave
        }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.makeFirstResponder(name)
    }

    /// Asks over the sheet, telling what goes with the project there.
    private func confirmDeletion() {
        guard let request = model.makeDeletionRequest(), let window = view.window else { return }
        let mac = model.remote?.macName ?? ""
        let alert = NSAlert()
        alert.window.setAccessibilityIdentifier("remote-project-delete-dialog")
        alert.messageText = String(localized: "Delete “\(request.name)” on \(mac)?")
        alert.informativeText = String(localized: "This removes the project’s configuration there, and its sessions there with it: their terminals stop and their worktrees are deleted, and anything not committed in them is lost. The project folder is kept.")
        alert.alertStyle = .warning
        alert.addButton(withTitle: String(localized: "Delete Project")).hasDestructiveAction = true
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.beginSheetModal(for: window) { [model] response in
            guard response == .alertFirstButtonReturn else { return }
            Task { await model.delete(request) }
        }
    }
}
