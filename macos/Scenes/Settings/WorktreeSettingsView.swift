import AppKit

/// Settings → Worktrees: the options that are about the machine rather than the repo — where a
/// session's new worktree is made, whether it fetches first, and the default files it gets. A project's setup script and its own patterns live in its settings.
/// Every field is a config key the backend reads when the next worktree is made
/// (`crates/cascade-backend/src/worktrees.rs`), so none of them touches a worktree that already
/// exists. Those are listed under the form, each with its own Delete (`WorktreeListViewModel`).
@MainActor enum WorktreeSettings {
    static func sections(_ model: SettingsViewModel) -> [FormSection] {
        // The form's Save: its own group, so it reads as the form's footer. The list below it
        // is not saved; each Delete acts at once.
        let save = FormSection()
        SaveRow.add(to: save, model)
        return [location(model), copied(model), save, existing(model.worktrees)]
    }

    private static func location(_ model: SettingsViewModel) -> FormSection {
        let place = ChoiceButton<WorktreeLocation>(label: String(localized: "Worktree location"), identifier: "settings-worktree-location", quiet: true) { [weak model] in model?.draft.worktreeLocation = $0 }
        let root = LineField("~/worktrees", identifier: "settings-worktree-root") { [weak model] in model?.draft.worktreeRoot = $0 }.bare()
        let choose = PressButton(String(localized: "Choose…")) { [weak model] in if let path = folder() { model?.draft.worktreeRoot = path } }
        let fetch = SwitchButton(label: String(localized: "Fetch before creating"), identifier: "settings-worktree-fetch") { [weak model] in model?.draft.worktreeFetch = $0 }
        let where_ = FormRow(String(localized: "New worktrees"), about: " ", [place])
        let custom = FormRow(String(localized: "Folder"), about: String(localized: "Each project gets its own folder inside it."), [root, choose], wide: true)
        let section = FormSection(String(localized: "Location"), rows: [
            where_, custom, FormRow(String(localized: "Always fetch before creating worktrees"),
                                    about: String(localized: "Fetch the base branch before creating a worktree. Stop waiting after eight seconds and use the local branch if fetching fails."), [fetch])])
        section.follow { [weak section] in
            let draft = model.draft, open = model.loaded && !model.saving
            place.show(WorktreeLocation.allCases.map { ($0, $0.title) }, selection: draft.worktreeLocation)
            where_.about = draft.worktreeLocation.example
            root.text = draft.worktreeRoot
            section?.hide(custom, draft.worktreeLocation != .custom)
            fetch.isOn = draft.worktreeFetch
            for control in [place, root, choose, fetch] as [NSControl] { control.isEnabled = open }
        }
        return section
    }
    private static func folder() -> String? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = String(localized: "Choose")
        return panel.runModal() == .OK ? panel.url?.path : nil
    }

    private static func copied(_ model: SettingsViewModel) -> FormSection {
        let patterns = PlainTextBox(font: .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular), lines: 4...12, label: String(localized: "Copy ignored files"), identifier: "settings-worktree-include")
        patterns.color = .textBackgroundColor
        patterns.radius = 6
        patterns.changed = { [weak model] in model?.draft.worktreeInclude = $0 }
        let section = FormSection(String(localized: "Copy ignored files"), rows: [
            NSTextField.caption(String(localized: "Copy ignored files that match these patterns into new worktrees. Use one .gitignore pattern per line. Existing files are never overwritten. A project's patterns override this default; a repository's .worktreeinclude overrides both. Configure setup scripts in project settings.")),
            patterns])
        section.follow {
            patterns.text = model.draft.worktreeInclude
            patterns.isEnabled = model.loaded && !model.saving
        }
        return section
    }

    // MARK: - What there is

    private struct Project: Identifiable {
        let id: String, name: String
        var worktrees: [ExistingWorktree]
    }
    /// Consecutive rows of one project: the model keeps them in the sidebar's order of projects.
    private static func projects(_ worktrees: [ExistingWorktree]) -> [Project] {
        var groups: [Project] = []
        for worktree in worktrees {
            let id = worktree.projectID ?? ""
            if groups.last?.id == id { groups[groups.count - 1].worktrees.append(worktree); continue }
            groups.append(Project(id: id, name: worktree.project.isEmpty ? String(localized: "No project") : worktree.project, worktrees: [worktree]))
        }
        return groups
    }
    private static func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
    private static func amount() -> NSTextField {
        let label = NSTextField.line(font: .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular), color: Theme.palette.textSecondary.nsColor)
        label.alignment = .right
        label.widthAnchor.constraint(greaterThanOrEqualToConstant: 70).isActive = true
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        return label
    }

    /// What the worktree folder holds, as the folder holds it: a heading per project with what its
    /// worktrees take together, then a row per worktree with its own size and Delete, which acts at
    /// once. What no project claims comes last. A session's worktree is not listed (it goes with its
    /// session), nor is one made beside or inside a checkout.
    private static func existing(_ model: WorktreeListViewModel) -> FormSection {
        let total = NSTextField.line(font: .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .bold)), spinner = NSProgressIndicator.small()
        let refresh = PressButton(String(localized: "Refresh")) { [weak model] in model?.refresh() }
        let empty = NSTextField.line(String(localized: "No worktrees."), color: Theme.palette.textSecondary.nsColor)
        let problem = NSTextField.caption(color: Theme.palette.warn.nsColor, selectable: true)
        let headings = LiveRows<Project> { _ in
            let name = NSTextField.line(font: .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)), taken = amount()
            return LiveRow(view: NSStackView.bar([name], [taken], spacing: 12)) { project in
                name.stringValue = project.name
                taken.stringValue = model.total(of: project.worktrees).map(size) ?? "—"
            }
        }
        let rows = LiveRows<ExistingWorktree> { worktree in
            let name = NSTextField.line(cut: .byTruncatingMiddle), taken = amount(), busy = NSProgressIndicator.small()
            let delete = PressButton(String(localized: "Delete")) { [weak model] in
                guard let model, let worktree = model.worktrees.first(where: { $0.id == worktree.id }) else { return }
                Task { await model.remove(worktree) }
            }.destructive().named("settings-worktree-delete-\(worktree.path)")
            let row = NSStackView.bar([name], [taken, busy, delete], spacing: 12)
            row.edgeInsets.left = 16
            row.toolTip = worktree.path
            return LiveRow(view: row) { worktree in
                name.stringValue = worktree.name
                taken.stringValue = model.sizes[worktree.path].map(size) ?? "—"
                busy.turn(model.removing == worktree.path)
                delete.isEnabled = model.removing == nil
            }
        }
        let section = FormSection(String(localized: "Worktree cleanup"), trailing: [spinner, total, refresh])
        section.follow { [weak section] in
            spinner.turn(model.loading || model.measuring)
            total.isHidden = model.total == nil
            total.stringValue = model.total.map(size) ?? ""
            refresh.isEnabled = !model.loading && model.removing == nil
            let groups = projects(model.worktrees), heads = headings.views(groups), each = rows.views(groups.flatMap(\.worktrees))
            var next: [NSView] = model.loaded && model.isEmpty ? [empty] : [], place = 0
            for (group, head) in zip(groups, heads) {
                next.append(head)
                next += each[place..<place + group.worktrees.count]
                place += group.worktrees.count
            }
            problem.stringValue = model.error ?? ""
            section?.set(next + (model.error == nil ? [] : [problem]))
        }
        return section
    }
}
