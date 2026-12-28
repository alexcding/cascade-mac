import AppKit

/// The pull request open: its tabs and buttons in a bar, its title under them, and GitHub's page of it (`PullRequestPage`), which
/// fills the rest. It shows at once what the list knew; the buttons come with its detail.
final class PullRequestDetailView: NSView, NSTextFieldDelegate {
    /// Whether the list has no place beside it, and Back leads there.
    var alone = false { didSet { if alone != oldValue { back.isHidden = !alone; needsLayout = true } } }
    /// Where its page is.
    let surface = ChatSurfaceHost()

    private let model: PullRequestsViewModel
    private let nothing = PullRequestNote()
    private let trouble = PullRequestNote(symbol: NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: nil))

    private let bar = NSView.flipped()
    private let rule = PaintedView(Theme.palette.border.nsColor)
    private lazy var back = GlyphButton("chevron.left", size: 14, side: 28, label: String(localized: "Back"), identifier: "pull-request-back") { [model] in model.closePullRequest() }
    private let tabs = PillBar(label: String(localized: "Pull request"), identifier: "pull-request-tabs")
    private let stack = CapsuleButton("", symbol: "square.stack.3d.up", identifier: "pull-request-stack")
    private lazy var pin = glyph("pin", String(localized: "Pin pull request"), "pull-request-pin") { [weak self] in self?.togglePin() }
    private lazy var unpin = glyph("pin.fill", String(localized: "Unpin pull request"), "pull-request-unpin") { [weak self] in self?.togglePin() }
    private lazy var link = glyph("link", String(localized: "Copy link"), "pull-request-link") { [model] in model.copyLink() }
    private lazy var github = glyph("arrow.up.right.square", String(localized: "Open on GitHub"), "pull-request-github") { [model] in model.openOnGitHub() }
    private let agent = CapsuleButton(String(localized: "Send to Agent"), symbol: "sparkles", identifier: "pull-request-agent")
    private let approve = CapsuleButton(String(localized: "Approve"), symbol: "checkmark", part: .leading, identifier: "pull-request-approve")
    private let approveMore = CapsuleButton(String(localized: "Approve options"), symbol: "chevron.down", part: .trailing, identifier: "pull-request-approve-options")
    private let primary = CapsuleButton(String(localized: "Merge"), symbol: "arrow.triangle.merge", part: .leading, identifier: "pull-request-merge")
    private let primaryMore = CapsuleButton(String(localized: "Merge options"), symbol: "chevron.down", part: .trailing, identifier: "pull-request-merge-options")
    private lazy var more: GlyphButton = glyph("ellipsis", String(localized: "More"), "pull-request-more") { [weak self] in self?.actionsMenu(under: self?.more) }

    private let warning = PullRequestWarning()
    private let state = CapsuleButton("", fontSize: 12, identifier: "pull-request-state")
    private let place = NSTextField(labelWithString: "")
    private let title = NSTextField(wrappingLabelWithString: "")
    private lazy var pencil = glyph("pencil", String(localized: "Edit title"), "pull-request-edit-title") { [weak self] in self?.editTitle() }
    private let face = FaceView()
    private let byline = NSTextField(labelWithString: "")
    /// Over Changes, the title on one line.
    private let small = NSTextField(labelWithString: "")
    private let glyphView = NSImageView()

    /// Whose title is being typed.
    private weak var editing: PullRequestsViewModel.Opened?
    /// How much of the bar's words are left out for want of room, and what its last level leaves to the menu.
    private var tight = 0
    private var observing: Observing?

    static let barHeight: CGFloat = 61
    private static let side: CGFloat = 24

    init(model: PullRequestsViewModel) {
        self.model = model
        super.init(frame: .zero)
        nothing.show(String(localized: "Select a pull request"), String(localized: "Choose one from the list to review it."))
        tabs.select = { [model] in PullRequestPage.Tab(rawValue: $0).map { model.turn(to: $0) } }
        stack.press = { [weak self] in self?.stackMenu() }
        agent.press = { [weak self] in self?.sendToAgent() }
        approve.press = { [model] in model.perform(.approve) }
        approveMore.press = { [weak self] in self?.approveMenu() }
        primary.press = { [weak self] in self?.pressPrimary() }
        primaryMore.press = { [weak self] in self?.actionsMenu(under: self?.primary) }
        warning.again.press = { [model] in model.retryDetail() }
        state.press = { [weak self] in self?.stateMenu() }
        for label in [place, byline] { label.font = .systemFont(ofSize: 12); label.textColor = Theme.palette.ink3.nsColor; label.lineBreakMode = .byTruncatingTail; label.isSelectable = true }
        title.font = .systemFont(ofSize: 24, weight: .semibold)
        title.isSelectable = true
        title.maximumNumberOfLines = 0
        title.delegate = self
        title.setAccessibilityIdentifier("pull-request-title")
        small.font = .systemFont(ofSize: 14, weight: .medium)
        small.lineBreakMode = .byTruncatingTail
        [back, tabs, stack, pin, unpin, link, github, agent, approve, approveMore, primary, primaryMore, more, rule].forEach(bar.addSubview)
        [surface, warning, state, place, title, pencil, face, byline, small, glyphView, bar, nothing, trouble].forEach(addSubview)
        back.isHidden = true
        setAccessibilityElement(false)
        observing = Observing { [weak self] in self?.update() }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    isolated deinit { observing?.end() }
    override var isFlipped: Bool { true }

    private func glyph(_ symbol: String, _ label: String, _ identifier: String, press: @escaping () -> Void) -> GlyphButton {
        GlyphButton(symbol, size: 13, weight: .medium, side: 28, label: label, identifier: identifier, press: press)
    }
    /// The page is given back to its model, as the view goes.
    func leave() { surface.show(nil) }

    // MARK: What it shows

    private var item: ListedPullRequest? {
        guard let pull = model.opened?.pull else { return nil }
        let key = ListedPullRequest.key(pull.repository, pull.number)
        return model.listed.first { $0.key == key } ?? model.opened?.listed
    }

    private func update() {
        let opened = model.opened, detail = opened?.detail, listed = opened?.listed
        nothing.isHidden = opened != nil
        bar.isHidden = opened == nil
        // One nothing is known of but that it could not be read.
        let failed = opened != nil && detail == nil && listed == nil && opened?.failure != nil
        trouble.isHidden = !failed
        if failed, let failure = opened?.failure {
            trouble.show(String(localized: "The pull request could not be loaded"), failure, buttons: [(String(localized: "Try Again"), { [model] in model.retryDetail() })])
        }
        if surface.transcript !== opened?.page { surface.show(opened?.page) }
        surface.isHidden = opened == nil || failed
        let summary = opened?.tab == .summary && !failed, changes = opened?.tab == .changes && !failed
        let parts: [NSView] = [state, place, title, pencil, face, byline]
        parts.forEach { $0.isHidden = !summary }
        [small, glyphView].forEach { $0.isHidden = !changes }
        warning.text = opened == nil || failed ? "" : [
            detail?.stackMetadataIncomplete == true ? String(localized: "Stack details could not be loaded. Refresh before merging.") : nil,
            opened?.failure == nil ? nil : detail == nil ? opened?.failure : String(localized: "Could not refresh pull request details. Showing saved data."),
        ].compactMap { $0 }.joined(separator: "\n")
        // One read before is read again by itself, at the next look.
        warning.again.isHidden = detail != nil || opened?.failure == nil
        if let opened { show(opened, summary: summary) }
        needsLayout = true
    }

    private func show(_ opened: PullRequestsViewModel.Opened, summary: Bool) {
        let detail = opened.detail, listed = opened.listed, busy = model.changing
        let added = detail?.additions ?? listed?.additions, removed = detail?.deletions ?? listed?.deletions
        tabs.show([.init(id: PullRequestPage.Tab.summary.rawValue, title: String(localized: "Summary")),
                   .init(id: PullRequestPage.Tab.changes.rawValue, title: String(localized: "Changes"), added: tight < 3 ? added : nil, removed: tight < 3 ? removed : nil)],
                  selection: opened.tab.rawValue)

        let standing = opened.standing ?? .init(state: .open)
        glyphView.image = PullRequestGlyph.image(standing)
        glyphView.contentTintColor = PullRequestGlyph.color(standing)
        glyphView.toolTip = standing.title
        small.stringValue = opened.title
        if editing !== opened {
            if editing != nil { endTitle() }
            title.stringValue = opened.title
        }
        state.words = standing.title
        state.symbol = detail?.state == .open ? "chevron.down" : nil
        state.isEnabled = busy == nil
        state.isHidden = !summary || opened.standing == nil
        place.stringValue = "\(opened.pull.repository) #\(opened.pull.number)"
        pencil.isHidden = !summary || detail == nil || editing === opened
        let author = detail?.author?.login ?? listed?.author?.login
        face.login = author
        face.isHidden = !summary || author == nil
        let age = (detail?.createdAt ?? listed?.createdAt).flatMap(backendTimestamp)?.formatted(.relative(presentation: .named))
        let head = detail?.headBranch ?? listed?.headBranch, base = detail?.baseBranch ?? listed?.baseBranch
        byline.stringValue = [author, age, head.flatMap { head in base.map { "\(head) → \($0)" } }].compactMap { $0 }.joined(separator: " · ")
        byline.toolTip = byline.stringValue

        // The buttons.
        stack.isHidden = detail?.stack == nil || tight >= 4
        if let of = detail?.stack {
            stack.words = "\(of.position)/\(of.size)"
            stack.hint = String(localized: "Stack: pull request \(of.position) of \(of.size)")
        }
        let item = item, tucked = tight >= 3
        pin.isHidden = tucked || item == nil || item?.isPinned == true
        unpin.isHidden = tucked || item?.isPinned != true
        [link, github].forEach { $0.isHidden = tucked }
        agent.isHidden = detail == nil || model.agentProjects.isEmpty
        agent.showsWords = tight < 1
        let canApprove = detail?.canApprove == true, approveLeads = canApprove && detail?.reviewDecision != "APPROVED"
        approve.words = busy == .approve ? String(localized: "Approving…") : String(localized: "Approve")
        for button in [approve, approveMore] { button.isHidden = !canApprove || tight >= 4; button.prominent = approveLeads; button.isEnabled = busy == nil }
        approve.showsWords = tight < 2
        primary.showsWords = tight < 2
        let leads = detail?.primary
        [primary, primaryMore].forEach { $0.isHidden = leads == nil }
        more.isHidden = detail == nil || leads != nil
        primary.isEnabled = busy == nil
        switch leads {
        case .ready:
            primary.words = String(localized: "Ready for review")
            primary.symbol = "checkmark.circle"
            primary.blocked = nil
        case .merge(let blocker, let count):
            primary.words = busy == .merge ? String(localized: "Merging…") : count.map { String(localized: "Merge stack (\($0))") } ?? String(localized: "Merge")
            primary.symbol = "arrow.triangle.merge"
            primary.blocked = blocker
        case nil: break
        }
        let merges = if case .merge(nil, _) = leads { true } else { leads == .ready }
        for button in [primary, primaryMore] { button.prominent = merges && !approveLeads }
    }

    // MARK: Layout

    private var shownButtons: [[NSView]] {
        // Each split in two is one.
        [[stack], [pin], [unpin], [link], [github], [agent], [approve, approveMore], [primary, primaryMore], [more]]
            .map { $0.filter { !$0.isHidden } }.filter { !$0.isEmpty }
    }
    private func width(of buttons: [[NSView]]) -> CGFloat {
        buttons.reduce(0) { $0 + $1.reduce(0) { $0 + $1.intrinsicContentSize.width } + gap(before: $1[0]) }
    }
    private func gap(before view: NSView) -> CGFloat { view is GlyphButton ? 2 : 8 }

    override func layout() {
        super.layout()
        let width = bounds.width
        nothing.frame = bounds
        trouble.frame = NSRect(x: 0, y: Self.barHeight, width: width, height: max(0, bounds.height - Self.barHeight))
        bar.frame = NSRect(x: 0, y: 0, width: width, height: Self.barHeight)
        rule.frame = NSRect(x: 0, y: Self.barHeight - 1, width: width, height: 1)
        layBar(width)
        var y = Self.barHeight
        if !warning.isHidden {
            let tall = warning.tall(in: width - Self.side * 2)
            warning.frame = NSRect(x: Self.side, y: y + 10, width: width - Self.side * 2, height: tall)
            y += tall + 10
        }
        guard let opened = model.opened else { return }
        let inner = width - Self.side * 2
        if opened.tab == .summary {
            y += 16
            var x = Self.side
            if !state.isHidden {
                state.frame = NSRect(x: x, y: y, width: state.intrinsicContentSize.width, height: 24)
                x = state.frame.maxX + 10
            }
            place.frame = NSRect(x: x, y: y + 4, width: max(0, width - Self.side - x), height: 16)
            y += 34
            let room = inner - 34, tall = title.tall(in: room)
            title.frame = NSRect(x: Self.side - 2, y: y, width: room, height: tall)
            pencil.frame = NSRect(x: Self.side + room + 4, y: y + 2, width: 28, height: 28)
            y += tall + 8
            face.frame = NSRect(x: Self.side, y: y, width: 18, height: 18)
            let shift: CGFloat = face.isHidden ? 0 : 24
            byline.frame = NSRect(x: Self.side + shift, y: y + 1, width: max(0, inner - shift), height: 16)
            y += 18 + 12
        } else {
            glyphView.frame = NSRect(x: Self.side, y: y + 14, width: 16, height: 16)
            small.frame = NSRect(x: Self.side + 24, y: y + 13, width: max(0, inner - 24), height: 18)
            y += 44
        }
        surface.frame = NSRect(x: 0, y: y, width: width, height: max(0, bounds.height - y))
    }

    /// The buttons go to their symbols, and then into the menu, for want of room.
    private func layBar(_ width: CGFloat) {
        guard let opened = model.opened else { return }
        let start = alone ? 16 + 28 + 8 : Self.side
        let were = tight
        for level in 0...4 {
            if tight != level { tight = level; show(opened, summary: opened.tab == .summary && !title.isHidden) }
            if start + tabs.intrinsicContentSize.width + 12 + self.width(of: shownButtons) + Self.side <= width { break }
        }
        if were != tight { needsDisplay = true }
        back.frame = NSRect(x: 16, y: 16, width: 28, height: 28)
        tabs.frame = NSRect(x: start, y: 12, width: tabs.intrinsicContentSize.width, height: Theme.Size.toolbarControl)
        var x = width - Self.side - self.width(of: shownButtons) + (shownButtons.first.map { gap(before: $0[0]) } ?? 0)
        for (index, buttons) in shownButtons.enumerated() {
            if index > 0 { x += gap(before: buttons[0]) }
            for button in buttons {
                let size = button.intrinsicContentSize
                button.frame = NSRect(x: x, y: 12 + (Theme.Size.toolbarControl - size.height) / 2, width: size.width, height: size.height)
                x += size.width
            }
        }
    }

    // MARK: The title

    private func editTitle() {
        guard let opened = model.opened, opened.detail != nil, model.changing == nil else { return }
        editing = opened
        title.isEditable = true
        title.drawsBackground = true
        title.backgroundColor = Theme.palette.surfaceHover.nsColor
        pencil.isHidden = true
        window?.makeFirstResponder(title)
        title.currentEditor()?.selectAll(nil)
    }
    private func endTitle() {
        editing = nil
        title.isEditable = false
        title.isSelectable = true
        title.drawsBackground = false
        title.stringValue = model.opened?.title ?? ""
        pencil.isHidden = title.isHidden || model.opened?.detail == nil
        needsLayout = true
    }
    func controlTextDidChange(_ notification: Notification) { needsLayout = true }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)): window?.makeFirstResponder(nil)
        case #selector(NSResponder.cancelOperation(_:)):
            editing = nil
            window?.makeFirstResponder(nil)
            endTitle()
        default: return false
        }
        return true
    }
    func controlTextDidEndEditing(_ notification: Notification) {
        guard let edited = editing else { return }
        // What was typed is that pull request's, whichever is open by now.
        let words = title.stringValue
        if edited === model.opened { model.rename(words) }
        endTitle()
    }

    // MARK: Menus

    private func togglePin() { if let item { model.setPinned(item, !item.isPinned) } }
    private func pressPrimary() {
        switch model.opened?.detail?.primary {
        case .ready: model.perform(.ready)
        case .merge: if let method = model.opened?.mergeMethod { model.ask(.merge(method)) }
        case nil: break
        }
    }

    private func agentItems() -> [NSMenuItem] {
        model.agentProjects.map { project in MenuCommand(project.projectTitle, symbol: "folder") { [model] in model.sendToAgent(in: project.projectId) } }
    }
    private func sendToAgent() {
        let projects = model.agentProjects
        if projects.count == 1 { model.sendToAgent(in: projects[0].projectId) } else { NSMenu(items: agentItems()).drop(under: agent) }
    }

    private func approveMenu() {
        NSMenu(items: approveItems()).drop(under: approve)
    }
    private func approveItems() -> [NSMenuItem] {
        [MenuCommand(String(localized: "Approve"), symbol: "checkmark", enabled: model.changing == nil) { [model] in model.perform(.approve) },
         MenuCommand(String(localized: "Review on GitHub"), image: SidebarIcons.brand("github", size: 14)) { [model] in model.openOnGitHub(files: true) }]
    }

    private func draftItems(_ detail: PullRequestDetail) -> [NSMenuItem] {
        guard detail.state == .open else { return [] }
        let free = model.changing == nil
        return [MenuCommand(String(localized: "Draft", comment: "A pull request's state"), on: detail.isDraft, enabled: free) { [model] in if !detail.isDraft { model.perform(.draft) } },
                MenuCommand(String(localized: "Ready for review"), on: !detail.isDraft, enabled: free) { [model] in if detail.isDraft { model.perform(.ready) } }]
    }
    private func stateMenu() {
        guard let detail = model.opened?.detail, detail.state == .open else { return }
        NSMenu(items: draftItems(detail)).drop(under: state)
    }

    /// All that can be done to the pull request but what has a button of its own.
    func actions() -> [NSMenuItem] {
        guard let opened = model.opened, let detail = opened.detail else { return [] }
        let free = model.changing == nil
        var groups: [[NSMenuItem]] = []
        if tight >= 3 {
            groups.append([item.map { item in MenuCommand(item.isPinned ? String(localized: "Unpin pull request") : String(localized: "Pin pull request"), symbol: "pin") { [weak self] in self?.togglePin() } },
                           MenuCommand(String(localized: "Copy link"), symbol: "link") { [model] in model.copyLink() },
                           MenuCommand(String(localized: "Open on GitHub"), image: SidebarIcons.brand("github", size: 14)) { [model] in model.openOnGitHub() }].compactMap { $0 })
        }
        if tight >= 4 {
            if detail.canApprove { groups.append(approveItems()) }
            if let stack = detail.stack {
                let item = NSMenuItem(title: String(localized: "Stack: pull request \(stack.position) of \(stack.size)"), action: nil, keyEquivalent: "")
                item.submenu = NSMenu(items: stackItems())
                groups.append([item])
            }
        }
        groups.append(draftItems(detail))
        if detail.state == .open {
            groups.append(detail.mergeMethods.map { method in MenuCommand(method.title, on: opened.mergeMethod == method, enabled: free) { [model] in model.choose(method) } })
            var fixes = [MenuCommand(String(localized: "Fix findings"), symbol: "wrench.and.screwdriver") { [model] in model.fixFindings() }]
            if detail.mergeability == .conflicting { fixes.append(MenuCommand(String(localized: "Resolve conflicts"), symbol: "arrow.triangle.merge") { [model] in model.resolveConflicts() }) }
            groups.append(fixes)
            let close = MenuCommand(String(localized: "Close pull request"), symbol: "xmark.circle", enabled: free) { [model] in model.ask(.close) }
            close.attributedTitle = NSAttributedString(string: close.title, attributes: [.foregroundColor: NSColor.systemRed, .font: NSFont.menuFont(ofSize: 0)])
            groups.append([close])
        } else if detail.state == .closed {
            groups.append([MenuCommand(String(localized: "Reopen pull request"), symbol: "arrow.uturn.backward", enabled: free) { [model] in model.perform(.reopen) }])
        }
        if groups.allSatisfy(\.isEmpty) { groups = [[MenuCommand(String(localized: "Open on GitHub"), image: SidebarIcons.brand("github", size: 14)) { [model] in model.openOnGitHub() }]] }
        return Array(groups.filter { !$0.isEmpty }.joined(separator: [NSMenuItem.separator()]))
    }
    private func actionsMenu(under view: NSView?) { if let view { NSMenu(items: actions()).drop(under: view) } }

    /// The stack, the last on top, over the branch it goes into.
    private func stackMenu() { NSMenu(items: stackItems()).drop(under: stack) }
    private func stackItems() -> [NSMenuItem] {
        guard let opened = model.opened, let stack = opened.detail?.stack else { return [] }
        let assessment = stack.assessment
        let heading = NSMenuItem(title: assessment.title, action: nil, keyEquivalent: "")
        heading.subtitle = String(localized: "Stack #\(String(stack.number)) targets \(stack.baseBranch)")
        heading.isEnabled = false
        let entries = stack.entries.reversed().map { entry in
            let image = PullRequestGlyph.image(entry.standing).map { glyph in
                NSImage(size: glyph.size, flipped: false) { rect in
                    glyph.draw(in: rect)
                    PullRequestGlyph.color(entry.standing).set()
                    rect.fill(using: .sourceAtop)
                    return true
                }
            }
            let item = MenuCommand(PullRequestPrompt.cut(entry.title, to: 70), image: image, on: entry.number == opened.pull.number) { [model] in model.open(number: entry.number) }
            item.subtitle = "#\(entry.number) · \(entry.headBranch ?? "")"
            return item
        }
        return [heading, .separator()] + entries
    }
}

private extension NSView {
    static func flipped() -> NSView {
        final class Flipped: NSView { override var isFlipped: Bool { true } }
        return Flipped()
    }
}
