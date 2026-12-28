import AppKit

/// New Task: the picked project's Start, whose project chip switches between projects, or on its
/// Chat side a chat's composer. A Project | Chat switch stands under the question on either side.
@MainActor final class NewSessionController: NSViewController {
    private let model: NewSessionViewModel
    private enum Shown: Equatable { case chat(ObjectIdentifier), noChat, task(ObjectIdentifier, project: String, name: String, workspace: String), noProject, offline }
    private var shown: Shown?
    private var page: NSView?
    /// The one switch of both sides, handed from page to page, so its thumb slides from where it stood.
    private let mode = PillBar(label: String(localized: "Start"), identifier: "new-task-mode", height: 40, padding: 22, fontSize: 15, fill: Theme.palette.composerFill.nsColor)
    private var observing: Observing?

    init(_ model: NewSessionViewModel) {
        self.model = model
        super.init(nibName: nil, bundle: nil)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        view = PaintedView(.windowBackgroundColor)
        mode.toolTip = String(localized: "Start a task with a worktree of its own, or a chat in a folder as it is")
        mode.select = { [model] in if let mode = NewSessionViewModel.Mode(rawValue: $0) { model.setMode(mode) } }
        observing = Observing { [weak self] in self?.update() }
    }

    private func update() {
        let next: Shown = if model.mode == .chat { model.chat.map { .chat(ObjectIdentifier($0)) } ?? .noChat }
            // Of the project only what the page shows: a new page closes what is open on this one and ends its dictation.
            else if let project = model.project, let composer = model.composer {
                .task(ObjectIdentifier(composer), project: project.id, name: project.name, workspace: project.workspace)
            }
            // Nothing to start a task in yet: Start as it is with a project, its chip offering New Project.
            else if model.projects.isEmpty { .noProject } else { .offline }
        if next != shown {
            shown = next
            let last = page
            page = make(next)
            page?.fill(view)
            last?.removeFromSuperview()
        }
        mode.show(NewSessionViewModel.Mode.allCases.map { .init(id: $0.rawValue, title: $0.title) }, selection: model.mode.rawValue)
    }

    private func make(_ shown: Shown) -> NSView? {
        switch shown {
        case .chat: model.chat.map { NewTaskChatPage(model, chat: $0, mode: mode) }
        case .task: model.project.flatMap { project in model.composer.map { NewTaskPage(model, project: project, composer: $0, mode: mode) } }
        case .noProject: NoProjectPage(model, mode: mode)
        case .noChat: PlainNote(String(localized: "Connect to start chats."))
        case .offline: PlainNote(String(localized: "Connect to start sessions."))
        }
    }
    isolated deinit { observing?.end() }

    private final class PlainNote: NSView {
        init(_ text: String) {
            super.init(frame: .zero)
            let label = NSTextField(labelWithString: text)
            label.textColor = .secondaryLabelColor
            label.translatesAutoresizingMaskIntoConstraints = false
            addSubview(label)
            NSLayoutConstraint.activate([label.centerXAnchor.constraint(equalTo: centerXAnchor), label.centerYAnchor.constraint(equalTo: centerYAnchor)])
        }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    }
}

/// The margin at each side of New Task's pages.
private let newTaskMargin: CGFloat = ComposerMetrics.page + 24

/// Start: the question in the middle of the page, and at its foot the field, on its tray what the session
/// starts in — the project and the branch — and in its row what with: the agent, its model and effort.
private final class NewTaskPage: StartPage {
    private let model: ProjectComposerModel
    private let project: Project
    private let chip: ProjectPill
    private let branch = ComposerPill(.init(symbol: "arrow.triangle.branch", title: "", chevron: true), identifier: "project-composer-branch")
    private let tray: ComposerTray
    private let branches = DropPopover(), titleProjects = DropPopover()
    private var observing: Observing?

    init(_ page: NewSessionViewModel, project: Project, composer model: ProjectComposerModel, mode: NSView) {
        self.model = model
        self.project = project
        let link = LineField(String(localized: "Branch for that pull request"), identifier: "project-composer-pr-branch") { model.pullRequestBranch = $0 }
        link.submitted = { Task { await model.submit() } }
        let agent = StartAgentButton(help: String(localized: "The agent, model and effort the session starts with"), identifier: "project-composer-agent",
                                     look: { (model.agent, model.agentTitle, model.effortName) }) { AgentModelPanel.newSession(model, done: $0) }
        // Creates the session and sends the field as its first message.
        let box = StartBox(model, name: "project-composer", field: "project-composer", label: String(localized: "Create Session"), agent: agent.button, below: [link]) {
            _ = agent
            link.isHidden = !model.showsPullRequestBranch
            link.text = model.pullRequestBranch
            return .init(enabled: model.canStart, busy: model.busy, placeholder: model.placeholderText)
        }
        let sheetTray = ComposerTray(box)
        tray = sheetTray
        chip = ProjectPill(title: project.name, help: String(localized: "The project the session starts in"), identifier: "project-composer-project", closed: { model.requestFocus() }) { done in
            ProjectPicker(projects: page.projects, current: project.id, choose: page.choose, newProject: page.newProject, done: done)
        }
        var pressTitle: () -> Void = {}
        let question = StartQuestion(String(localized: "What should we build in \(StartQuestion.mark)?"), name: project.name) { pressTitle() }
        super.init(head: [question, mode], foot: sheetTray, box: box, margin: newTaskMargin)
        question.link?.toolTip = String(localized: "The project the session starts in")
        question.link?.describe(project.name, identifier: "project-composer-title-project")
        pressTitle = { [weak self, weak question] in
            guard let self, let link = question?.link else { return }
            titleProjects.toggle(ProjectPicker(projects: page.projects, current: project.id, choose: page.choose, newProject: page.newProject) { [weak self] in self?.titleProjects.close() },
                                 from: link, edge: .maxY)
        }
        titleProjects.closed = { model.requestFocus() }
        // Back to the field when the popover closes, so Return starts the session.
        branches.closed = { [weak self] in
            self?.show()
            model.requestFocus()
        }
        branch.press = { [weak self] in
            guard let self else { return }
            branches.toggle(BranchChooser(model) { [weak self] in self?.branches.close() }, from: branch, edge: .minY)
            show()
        }
        tray.row.show(chips: [chip, branch])
        observing = Observing { [weak self] in self?.show() }
    }
    isolated deinit { observing?.end() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { model.requestFocus() }
        model.setShown(window != nil)
    }

    private func show() {
        message.look = if let error = model.error ?? model.referenceError { .init(text: error, failed: true, selectable: true) }
            else if let hint = model.hint { .init(text: hint.text, symbol: hint.isError ? "exclamationmark.triangle" : "arrow.turn.down.right", failed: hint.isError, identifier: "project-composer-hint") }
            else if project.workspace.isEmpty { .init(text: String(localized: "Choose the project folder in Settings to start sessions.")) } else { .init() }
        let free = !model.dictation.active
        chip.isEnabled = free
        // The chosen branch: the one a new branch forks from, or, with New branch off, the one the session works on.
        branch.isHidden = model.branches.isEmpty
        branch.isEnabled = free
        let own = model.usesExistingBranch, none = model.workBranch.isEmpty
        branch.look = .init(symbol: "arrow.triangle.branch", title: own ? (none ? String(localized: "Choose branch") : model.workBranch) : String(localized: "New from \(model.base)"),
                            chevron: true, active: branches.isOpen)
        branch.toolTip = own ? String(localized: "The branch this session works on") : String(localized: "The branch a new branch forks from")
        branch.describe(!own ? String(localized: "Branch from \(model.base)") : none ? String(localized: "Choose branch") : String(localized: "Work on \(model.workBranch)"))
        tray.row.changed()
    }
}

private extension ProjectComposerModel {
    var agentTitle: String {
        guard let driver = agent.driver else { return SessionAgent.shell.label }
        guard let name = model?.name else { return driver.shortName }
        return name.localizedCaseInsensitiveContains(driver.shortName) ? name : "\(driver.shortName) \(name)"
    }
    var effortName: String? { effort.flatMap { effort in model?.efforts.first { $0.id == effort }?.name } }
}

/// New Task's Project side with no project to start a session in: Start's composer as it is with one,
/// whose project chip opens the projects (none yet) and New Project. Nothing starts until one is made.
private final class NoProjectPage: StartPage {
    init(_ page: NewSessionViewModel, mode: NSView) {
        let words = NSTextField.line(String(localized: "Describe a task or branch, or paste a pull request, issue or Jira link"), font: .systemFont(ofSize: ComposerMetrics.font), color: .tertiaryLabelColor)
        words.setAccessibilityIdentifier("project-composer")
        let sheet = ComposerSheet(field: words), plus = ComposerDisc(), start = ComposerDisc()
        plus.plus(enabled: false, label: String(localized: "Attach"), help: "", identifier: "project-composer-attach")
        start.start(enabled: false, label: String(localized: "Create Session"), identifier: "project-composer-create")
        sheet.row.show(leading: [plus], start: [start])
        let tray = ComposerTray(sheet)
        tray.row.show(chips: [ProjectPill(title: String(localized: "Choose Project"), help: String(localized: "The project the session starts in"), identifier: "project-composer-project") {
            ProjectPicker(projects: [], current: nil, choose: { _ in }, newProject: page.newProject, done: $0)
        }])
        super.init(head: [StartQuestion(String(localized: "What should we build?")), mode], foot: tray, box: nil, margin: newTaskMargin)
        message.look = .init(text: String(localized: "Add a project with a folder to start sessions in it."))
    }
}

/// New Task's Chat side: the question, the Project | Chat switch, and Start's composer with the chat's
/// project on its tray and the agent and model in its row. The chat works in the picked project's folder,
/// or, of no project, in a scratch folder of its own; never on a branch or worktree of its own. Start makes the chat, sends what is typed as its first message, and goes to it.
private final class NewTaskChatPage: StartPage {
    private let model: NewChatViewModel
    private let chip: ProjectPill
    private var observing: Observing?
    private var loading: Task<Void, Never>?

    init(_ page: NewSessionViewModel, chat model: NewChatViewModel, mode: NSView) {
        self.model = model
        let box = StartBox.chat(model, name: "new-task-chat", placeholder: { model.askPlaceholder }), tray = ComposerTray(box)
        // The project the chat starts in, or none: Task's project chip, with No Project.
        chip = ProjectPill(title: "", help: String(localized: "The project the chat works in"), identifier: "new-task-chat-project", closed: { model.requestFocus() }) { done in
            ProjectPicker(projects: page.projects, current: model.projectID, choose: { page.chooseChatProject($0) }, newProject: page.newChatProject,
                          noProject: { page.chooseChatProject(nil) }, noneSelected: model.standalone, done: done)
        }
        super.init(head: [StartQuestion(String(localized: "What should we ask?")), mode], foot: tray, box: box, margin: newTaskMargin)
        tray.row.show(chips: [chip])
        observing = Observing { [weak self] in self?.show() }
        loading = Task { await model.load() }
    }
    isolated deinit {
        observing?.end()
        loading?.cancel()
    }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); if window != nil { model.requestFocus() } }

    private func show() {
        var look = model.message
        if look.text.isEmpty {
            look.text = model.projectName.map { String(localized: "The agent works in \($0)’s folder as it is. It asks before running tools.") }
                ?? String(localized: "The agent works in a folder of the chat's own. It asks before running tools.")
        }
        message.look = look
        chip.look.symbol = model.standalone ? "bubble.left" : "folder"
        chip.look.title = model.projectName ?? String(localized: "No Project")
        chip.isEnabled = model.canMove && !model.dictation.active
    }
}

/// New Task's project chip, opening the projects to pick from (`ProjectPicker`): Start's, and New
/// Task's chat's, which offers no project too. `closed` gives the keyboard back to the field.
private final class ProjectPill: ComposerPill {
    private let projects = DropPopover()

    init(title: String, help: String, identifier: String, closed: @escaping () -> Void = {}, picker: @escaping (_ done: @escaping () -> Void) -> NSView) {
        super.init(.init(symbol: "folder", title: title), identifier: identifier)
        toolTip = help
        press = { [weak self] in
            guard let self else { return }
            projects.toggle(picker { [weak self] in self?.projects.close() }, from: self, edge: .minY)
            look.active = projects.isOpen
        }
        projects.closed = { [weak self] in
            self?.look.active = false
            closed()
        }
    }
}

/// A symbol and a line to filter by, over a list.
private func filterLine(_ field: LineField, trailing: [NSView] = []) -> NSStackView {
    let glass = NSImageView(image: NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)!)
    glass.contentTintColor = .tertiaryLabelColor
    glass.setAccessibilityElement(false)
    glass.setContentHuggingPriority(.required, for: .horizontal)
    field.font = .systemFont(ofSize: 14)
    let line = NSStackView(views: [glass, field.plain()] + trailing)
    line.detachesHiddenViews = true
    return line
}

/// The project chip's popover: the projects, filtered by what is typed, and New Project under them.
/// A chat's chip offers no project too.
final class ProjectPicker: NSStackView {
    private let projects: [Project], current: String?
    private let pick: (String) -> Void
    private let search = LineField(String(localized: "Search projects"))
    private let list = Flipped(), scroll = NSScrollView()
    private let none = NSTextField.line(font: .systemFont(ofSize: 12), color: .secondaryLabelColor)
    private var tall: NSLayoutConstraint?
    private final class Flipped: NSStackView { override var isFlipped: Bool { true } }

    /// `noProject` is No Project, where what starts can belong to none; `noneSelected` marks it as the pick.
    init(projects: [Project], current: String?, choose: @escaping (String) -> Void, newProject: (() -> Void)?, noProject: (() -> Void)? = nil, noneSelected: Bool = false,
         done: @escaping () -> Void) {
        self.projects = projects
        self.current = current
        pick = { choose($0); done() }
        super.init(frame: .zero)
        orientation = .vertical
        spacing = 0
        let line = filterLine(search)
        line.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
        search.typed = { [weak self] _ in self?.show() }
        search.submitted = { [weak self] in if let self, let first = matches.first { pick(first.id) } }
        list.orientation = .vertical
        list.spacing = 1
        list.edgeInsets = NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
        list.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = list
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        none.stringValue = projects.isEmpty ? String(localized: "No projects yet") : String(localized: "No project matches")
        none.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(none)
        var parts: [NSView] = [line, Self.rule(), scroll]
        var more: [NSView] = []
        if let noProject {
            more.append(PickRow(.init(title: String(localized: "No Project"), symbol: "bubble.left", selected: noneSelected), identifier: "project-picker-no-project") { noProject(); done() })
        }
        if let newProject {
            more.append(PickRow(.init(title: String(localized: "New Project"), symbol: "plus"), identifier: "project-composer-new-project") { done(); newProject() })
        }
        if !more.isEmpty { parts += [Self.rule(), pickList(more, width: 300, inset: 8)] }
        let tall = scroll.heightAnchor.constraint(equalToConstant: 51)
        self.tall = tall
        for part in parts {
            addArrangedSubview(part)
            part.widthAnchor.constraint(equalToConstant: 300).isActive = true
        }
        NSLayoutConstraint.activate([tall, list.widthAnchor.constraint(equalToConstant: 300), none.centerXAnchor.constraint(equalTo: scroll.centerXAnchor), none.centerYAnchor.constraint(equalTo: scroll.centerYAnchor)])
        show()
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    private static func rule() -> NSView {
        let rule = PaintedView(.separatorColor)
        rule.heightAnchor.constraint(equalToConstant: 1).isActive = true
        return rule
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        DispatchQueue.main.async { [weak self] in if let self { window?.makeFirstResponder(search) } }
    }

    private var matches: [Project] {
        let query = search.stringValue.trimmingCharacters(in: .whitespaces)
        return query.isEmpty ? projects : projects.filter { $0.name.localizedCaseInsensitiveContains(query) }
    }
    private func show() {
        let matches = matches
        list.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for project in matches {
            let row = PickRow(.init(title: project.name, symbol: "folder", selected: project.id == current)) { [pick] in pick(project.id) }
            list.addArrangedSubview(row)
            row.widthAnchor.constraint(equalToConstant: 284).isActive = true
        }
        none.isHidden = !matches.isEmpty
        // As tall as its rows, up to a limit: filtering shrinks it rather than leave a gap.
        tall?.constant = min(CGFloat(max(matches.count, 1)) * 35 + 16, 340)
    }
}

/// Start's branch popover: which branch, filtered by what is typed. Whether the session forks it or
/// works on it is the New branch switch over it.
private final class BranchChooser: NSStackView, NSTableViewDataSource, NSTableViewDelegate {
    private let model: ProjectComposerModel
    private let done: () -> Void
    private let search = LineField(String(localized: "Filter branches"))
    private let fetching = NSProgressIndicator.small()
    private let table = NSTableView(), none = NSTextField.line(String(localized: "No branch matches"), font: .systemFont(ofSize: 12), color: .secondaryLabelColor)
    private let says = NSTextField.note(font: .systemFont(ofSize: 12), color: .secondaryLabelColor)
    private lazy var fork = SwitchButton(label: String(localized: "New branch"), identifier: "project-composer-branch-mode") { [model] in model.branchMode = $0 ? .newBranch : .existing }
    private struct Row: Equatable { let name: String, selected: Bool, owner: String?, note: String?, noteHelp: String? }
    private var rows: [Row] = []
    private var applying = false
    private var observing: Observing?

    init(_ model: ProjectComposerModel, done: @escaping () -> Void) {
        self.model = model
        self.done = done
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 10
        edgeInsets = NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)
        // Whether the session forks a new branch from the one picked, or works on that branch itself. Either
        // way it gets a worktree of its own. A link names its own branch, so it has no say then.
        says.preferredMaxLayoutWidth = 290
        let words = NSStackView(views: [NSTextField.line(String(localized: "New branch"), font: .systemFont(ofSize: 13, weight: .medium)), says])
        words.orientation = .vertical
        words.alignment = .leading
        words.spacing = 2
        // Two lines whichever it says, so the list under it never moves.
        says.heightAnchor.constraint(equalToConstant: 32).isActive = true
        fork.controlSize = .small
        let head = NSStackView.bar([words], [fork])
        head.edgeInsets = NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 4)
        fetching.toolTip = String(localized: "Fetching branches from origin")
        search.typed = { [weak self] _ in self?.show() }
        search.submitted = { [weak self] in if let self, let first = rows.first(where: { $0.owner == nil }) { pick(first.name) } }
        let face = PaintedView(.controlBackgroundColor), line = filterLine(search, trailing: [fetching])
        face.radius = 8
        face.border = Theme.palette.border.nsColor
        line.translatesAutoresizingMaskIntoConstraints = false
        face.addSubview(line)
        table.addTableColumn(NSTableColumn(identifier: .init("branch")))
        table.headerView = nil
        table.style = .plain
        table.backgroundColor = .clear
        table.selectionHighlightStyle = .none
        table.intercellSpacing = NSSize(width: 0, height: 1)
        table.rowHeight = 34
        table.dataSource = self
        table.delegate = self
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        none.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(none)
        for part in [head, face, scroll] as [NSView] {
            addArrangedSubview(part)
            part.widthAnchor.constraint(equalToConstant: 352).isActive = true
        }
        NSLayoutConstraint.activate([
            line.leadingAnchor.constraint(equalTo: face.leadingAnchor, constant: 10), line.trailingAnchor.constraint(equalTo: face.trailingAnchor, constant: -10),
            line.centerYAnchor.constraint(equalTo: face.centerYAnchor), face.heightAnchor.constraint(equalToConstant: 34),
            // A fixed height: filtering never resizes the popover under the pointer.
            scroll.heightAnchor.constraint(equalToConstant: 306),
            none.centerXAnchor.constraint(equalTo: scroll.centerXAnchor), none.centerYAnchor.constraint(equalTo: scroll.centerYAnchor)])
        observing = Observing { [weak self] in self?.show() }
        model.pickerOpened()
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    isolated deinit { observing?.end() }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        DispatchQueue.main.async { [weak self] in if let self { window?.makeFirstResponder(search) } }
    }

    private func show() {
        fork.isOn = !model.usesExistingBranch
        fork.isEnabled = !model.linkTyped
        says.stringValue = model.linkTyped ? String(localized: "A link names its own branch. A new one forks from the branch you pick.")
            : model.usesExistingBranch ? String(localized: "The session works on the branch you pick, in a worktree of its own.")
            : String(localized: "The session gets a new branch, forked from the one you pick.")
        fetching.turn(model.fetching)
        let query = search.stringValue.trimmingCharacters(in: .whitespaces), checkouts = model.checkouts, remote = model.remoteBranches
        let next = (query.isEmpty ? model.branches : model.branches.filter { $0.localizedCaseInsensitiveContains(query) }).map { name in
            let owner = model.owner(of: name), checkout = checkouts[name]
            let note: (String, String)? = if let owner { (String(localized: "In session"), String(localized: "“\(owner.title)” already works on this branch")) }
                else if let checkout { (checkout.main ? String(localized: "main checkout") : (checkout.path as NSString).lastPathComponent, checkout.main ? String(localized: "Checked out in the project folder") : checkout.path) }
                else if remote.contains(name) { (String(localized: "on origin"), String(localized: "Not checked out here yet; the session takes it from origin")) } else { nil }
            return Row(name: name, selected: name == model.chosenBranch, owner: owner?.id, note: note?.0, noteHelp: note?.1)
        }
        none.isHidden = !next.isEmpty
        guard next != rows else { return }
        rows = next
        applying = true
        table.reloadData()
        applying = false
    }
    private func pick(_ branch: String) { if model.choose(branch) { done() } }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { rows[row].owner == nil }
    /// Choosing a row, with a press or as voice control does, is picking it.
    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !applying, rows.indices.contains(table.selectedRow) else { return }
        let name = rows[table.selectedRow].name
        applying = true
        table.deselectAll(nil)
        applying = false
        pick(name)
    }
    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        let row = rows[row]
        var trailing: [NSView] = []
        if let note = row.note {
            let tag = StatusTag(note)
            tag.toolTip = row.noteHelp
            trailing = [tag]
        }
        let view = PickRow(.init(title: row.name, symbol: "arrow.triangle.branch", selected: row.selected, checks: true, trailing: trailing)) { [weak self] in self?.pick(row.name) }
        view.isEnabled = row.owner == nil
        view.alphaValue = row.owner == nil ? 1 : 0.55
        return view
    }
}
