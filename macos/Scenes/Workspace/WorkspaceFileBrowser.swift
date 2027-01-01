import AppKit

/// A file tab, or the Files tab with no file yet, as ChatGPT's file viewer is: a row on top with
/// the file's path as a breadcrumb, Save, and the button that shows the worktree's tree; under it
/// the file — or, in the Files tab, what to do — with the tree beside it on the trailing side.
@MainActor final class FileBrowserController: NSViewController {
    private let context: WorkspaceContext
    private let model: SessionWorkspaceViewModel
    /// The Files tab shown, whose tree this is; nil for a file tab.
    private let filesTab: WorkspaceToolTab?
    private let file: () -> EditorDocumentViewModel?
    /// Its own tree and header row; Code's one view has the tree in its panel, and the file's tab and Save in the pane's tab row.
    private let showsTree: Bool

    private let crumbs = Breadcrumb()
    private let readOnly = NSTextField.line(String(localized: "Read Only"), font: .preferredFont(forTextStyle: .callout), color: Theme.palette.textSecondary.nsColor)
    private let spinner = NSProgressIndicator.small()
    private lazy var save = BarButton(String(localized: "Save"), symbol: "FloppyDisk", identifier: "save-file") { [weak self] in
        guard let document = self?.file() else { return }
        Task { await document.save() }
    }
    private lazy var toggle = FileTreeToggle { [weak self] in self?.files.treeShown.toggle() }
    private lazy var actions = BarCluster([save, toggle], inset: 4)
    /// How many changes the gutter marks, the way from one to the next, and what its colours mean.
    private let count = NSTextField.line("", font: .preferredFont(forTextStyle: .callout), color: Theme.palette.textSecondary.nsColor)
    private lazy var previous = BarButton(String(localized: "Previous Change"), symbol: "chevron.up", identifier: "previous-change") { [weak self] in
        self?.file()?.stepChange(forward: false)
    }
    private lazy var next = BarButton(String(localized: "Next Change"), symbol: "chevron.down", identifier: "next-change") { [weak self] in
        self?.file()?.stepChange(forward: true)
    }
    private lazy var steps = BarCluster([previous, next], inset: 4)
    private let legend = ChangeLegend()
    private let rule = PaintedView(Theme.palette.border.nsColor)
    private let main = NSView()
    private var body: NSViewController?
    private var split: Bool?
    private var shown: ObjectIdentifier??
    /// The crumb whose folder is dropped down, its card, and what catches a click outside it.
    private var hung: (index: Int, x: CGFloat, card: WorktreeFolderCard, shield: NSView)?
    private var observing: [Observing] = []

    /// `file` is the file shown; none in the Files tab.
    init(context: WorkspaceContext, model: SessionWorkspaceViewModel, filesTab: WorkspaceToolTab? = nil, showsTree: Bool = true,
         file: @escaping () -> EditorDocumentViewModel? = { nil }) {
        self.context = context
        self.model = model
        self.filesTab = filesTab
        self.showsTree = showsTree
        self.file = file
        super.init(nibName: nil, bundle: nil)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        let root = Root()
        root.controller = self
        view = root
        crumbs.open = { [weak self] index, entry, x in self?.drop(index, entry, at: x) }
        [crumbs, readOnly, spinner, legend, count, steps, actions, rule].forEach(root.addSubview)
        observing = [
            Observing { [weak self] in self?.showHeader() },
            Observing { [weak self] in self?.showFile() },
            Observing { [weak self] in self?.showTree() },
            Observing(changed: { [weak self] in [self?.root, self?.files.treeShown == true ? "shown" : nil] }) { [weak self] now in if now[1] != nil { self?.files.show(root: now[0]) } },
        ]
    }

    private var files: WorktreeFilesViewModel { context.worktreeFiles(for: filesTab) }
    private var root: String? { model.session?.worktree }
    fileprivate func lookAgain() { if files.treeShown { files.show(root: root) } }

    /// The shown file relative to the worktree, when it is inside it.
    private var relative: String? {
        guard let path = file()?.record.path, let root, !root.isEmpty else { return nil }
        let prefix = root.hasSuffix("/") ? root : root + "/"
        return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : nil
    }

    /// The folders down to the file, each with its place in the tree — `Scenes/` for a folder, the
    /// file's own path — so it can drop down its folder. A file outside the worktree shows its last
    /// folders, none of them a place in the tree. The Files tab shows the project's folder alone.
    private var path: [Breadcrumb.Crumb] {
        let document = file()
        func last(_ path: String) -> [Breadcrumb.Crumb] { path.split(separator: "/").suffix(4).map { .init(name: String($0), entry: nil) } }
        guard let root else { return document.map { last($0.record.path) } ?? [.init(name: "/", entry: nil)] }
        // The project's folder, not the worktree's: a worktree is named after its branch, which is
        // long and says nothing about where the file is.
        let folder = model.session.map(\.workspace).flatMap { $0.isEmpty ? nil : $0 } ?? root
        let first = Breadcrumb.Crumb(name: (folder as NSString).lastPathComponent, entry: "")
        guard let document else { return [first] }
        guard let relative else { return last(document.record.path) }
        let parts = relative.split(separator: "/").map(String.init)
        return parts.indices.map { index in
            .init(name: parts[index], entry: parts[...index].joined(separator: "/") + (index < parts.count - 1 ? "/" : ""))
        }
    }

    private func showHeader() {
        let document = file()
        crumbs.show(path)
        readOnly.isHidden = document?.readOnly != true
        spinner.turn(document.map { $0.loading || $0.saving } == true)
        save.isHidden = document == nil
        toggle.isHidden = root == nil || !showsTree
        actions.isHidden = document == nil && (root == nil || !showsTree)
        if let document {
            save.show(String(localized: "Save"), symbol: "FloppyDisk", enabled: document.loaded && !document.readOnly && !document.saving && !document.closing,
                      hint: document.dirty ? String(localized: "Save this file's changes") : String(localized: "Save this file"))
            // Unsaved edits: a dot on Save, the one place the file's state shows.
            save.marked = document.dirty
            save.setAccessibilityHelp(document.dirty ? String(localized: "Unsaved changes") : "")
        }
        toggle.show(files.treeShown, enabled: true)
        let changes = document?.changeCount ?? 0
        count.stringValue = changes == 1 ? String(localized: "1 change") : String(localized: "\(changes) changes")
        for part in [count, steps, legend] as [NSView] { part.isHidden = changes == 0 }
        previous.show(String(localized: "Previous Change"), symbol: "chevron.up", enabled: true, hint: String(localized: "The change before the caret"))
        next.show(String(localized: "Next Change"), symbol: "chevron.down", enabled: true, hint: String(localized: "The change after the caret"))
        // In Code's view the file's tabs end in Save and the tree is beside it: the header keeps what tells of the file.
        if !showsTree { actions.isHidden = true }
        actions.invalidateIntrinsicContentSize()
        actions.needsLayout = true
        view.needsLayout = true
    }

    /// The file, or in the Files tab what to do.
    private func showFile() {
        let document = file(), rooted = root != nil, next = document.map(ObjectIdentifier.init)
        if document != nil, shown == .some(next) { return }
        // Another file or tab: the card was for the last one.
        if shown != nil { closeMenu() }
        shown = .some(next)
        main.subviews.forEach { $0.removeFromSuperview() }
        if let document {
            EditorPane(model: document).fill(main)
        } else {
            // With the tree beside it, there is nothing left to press.
            PaneNote(symbol: "folder", title: String(localized: "No file open"),
                     hint: rooted ? String(localized: "Pick one from the worktree.") : String(localized: "This workspace has no worktree to open files from."),
                     step: rooted && !files.treeShown ? .init(title: String(localized: "Browse Files"), identifier: "browse-files") { [weak self] in self?.files.treeShown = true } : nil).fill(main)
        }
    }

    /// The tree keeps its width as the pane is resized, and its divider can be dragged. The two minimums fit the narrowest pane.
    private func showTree() {
        let next = showsTree && files.treeShown && root != nil
        guard next != split else { return }
        split = next
        body?.view.removeFromSuperview()
        body?.removeFromParent()
        main.removeFromSuperview()
        let part: NSViewController = next
            ? ThinSplitViewController(ViewHolder(main), .init(min: 140), ViewHolder(FileTreePanel(WorktreeFilesSource(files) { [weak self] in self?.relative })),
                                      .init(min: 120, ideal: 240, max: 400))
            : ViewHolder(main)
        body = part
        addChild(part)
        // The split view turned it off for what it held, which would keep its old size out of one.
        part.view.translatesAutoresizingMaskIntoConstraints = true
        view.addSubview(part.view, positioned: .below, relativeTo: crumbs)
        view.needsLayout = true
    }

    // MARK: A crumb's folder

    private func drop(_ index: Int, _ entry: String, at x: CGFloat) {
        let again = hung?.index == index
        closeMenu()
        guard !again else { return }
        let card = WorktreeFolderCard(model: files, root: root, entry: entry, selected: relative) { [weak self] in self?.closeMenu() }
        let shield = Shield { [weak self] in self?.closeMenu() }
        hung = (index, x, card, shield)
        card.resized = { [weak self] in self?.view.needsLayout = true }
        view.addSubview(shield)
        view.addSubview(card)
        card.alphaValue = 0
        view.layoutSubtreeIfNeeded()
        NSAnimationContext.runAnimationGroup { $0.duration = 0.12; card.animator().alphaValue = 1 }
    }
    fileprivate func closeMenu() {
        hung?.shield.removeFromSuperview()
        hung?.card.removeFromSuperview()
        hung = nil
    }

    fileprivate func layout() {
        let bounds = view.bounds, height = CompactTabMetrics.rowHeight, pill = CompactTabMetrics.pillHeight
        var end = bounds.width - 12
        func place(_ part: NSView, _ size: NSSize) {
            guard !part.isHidden else { return }
            part.frame = NSRect(x: end - size.width, y: (height - size.height) / 2, width: size.width, height: size.height)
            end = part.frame.minX - 8
        }
        place(actions, actions.intrinsicContentSize)
        place(steps, steps.intrinsicContentSize)
        place(count, count.fittingSize)
        // The legend only where the whole path still fits beside it.
        if !count.isHidden { legend.isHidden = end - legend.fittingSize.width - 8 < 12 + crumbs.whole }
        place(legend, legend.fittingSize)
        place(spinner, NSSize(width: 16, height: 16))
        place(readOnly, readOnly.fittingSize)
        crumbs.frame = NSRect(x: 12, y: (height - pill) / 2, width: max(0, end - 12), height: pill)
        rule.frame = NSRect(x: 0, y: height, width: bounds.width, height: Theme.Size.hairline)
        let top = rule.frame.maxY
        body?.view.frame = NSRect(x: 0, y: top, width: bounds.width, height: max(0, bounds.height - top))
        if let hung {
            hung.shield.frame = bounds
            hung.card.frame = NSRect(x: max(8, min(hung.x, bounds.width - WorktreeFolderCard.width - 8)), y: height - 4,
                                     width: WorktreeFolderCard.width, height: hung.card.height)
        }
    }

    isolated deinit { observing.forEach { $0.end() } }

    private final class Root: PaintedView {
        weak var controller: FileBrowserController?
        init() { super.init(.windowBackgroundColor) }
        override func layout() { super.layout(); controller?.layout() }
        override func viewDidHide() { super.viewDidHide(); controller?.closeMenu() }
        /// Back on screen, the worktree is looked at again, as by one just made.
        override func viewDidUnhide() { super.viewDidUnhide(); controller?.lookAgain() }
        override func cancelOperation(_ sender: Any?) {
            if controller?.hung == nil { nextResponder?.tryToPerform(#selector(cancelOperation(_:)), with: sender) } else { controller?.closeMenu() }
        }
    }
    /// A click anywhere else closes the card, and goes no further.
    private final class Shield: NSView {
        private let press: () -> Void
        init(press: @escaping () -> Void) { self.press = press; super.init(frame: .zero) }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func mouseDown(with event: NSEvent) { press() }
        override func rightMouseDown(with event: NSEvent) { press() }
        override func scrollWheel(with event: NSEvent) {}
    }
}

/// The file's path as a quiet row of folders, the file itself a little bolder at the end. Clicking a crumb
/// drops down the folder it is in, as ChatGPT's does (`WorktreeFolderCard`), hung under the crumb.
private final class Breadcrumb: NSView {
    /// Its name, and its place in the worktree's tree if it has one.
    struct Crumb: Equatable { let name: String; let entry: String? }
    /// The crumb clicked, its place in the tree, and where its card's leading edge goes, in the browser.
    var open: (Int, String, CGFloat) -> Void = { _, _, _ in }
    private var crumbs: [Crumb] = []
    private var names: [PathButton] = [], chevrons: [NSImageView] = []

    init() {
        super.init(frame: .zero)
        // Each crumb stays its own button: merged, VoiceOver could not open a folder.
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(String(localized: "Path"))
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }

    func show(_ crumbs: [Crumb]) {
        guard crumbs != self.crumbs else { return }
        self.crumbs = crumbs
        (names + chevrons).forEach { $0.removeFromSuperview() }
        names = crumbs.enumerated().map { index, crumb in
            PathButton(crumb.name, last: index == crumbs.count - 1, enabled: crumb.entry != nil) { [weak self] button in
                guard let self, let entry = crumb.entry else { return }
                open(index, entry, frame.minX + button.frame.minX - 8)
            }
        }
        chevrons = crumbs.dropFirst().map { _ in
            let image = NSImageView()
            image.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
            image.contentTintColor = Theme.palette.textTertiary.nsColor
            image.setAccessibilityElement(false)
            return image
        }
        (names + chevrons).forEach(addSubview)
        needsLayout = true
    }

    private static let inset: CGFloat = 4, mark: CGFloat = 8, gap: CGFloat = 5
    /// How wide it is with every name whole.
    var whole: CGFloat { 2 * Self.inset + names.map(\.whole).reduce(0, +) + CGFloat(chevrons.count) * (Self.mark + 2 * Self.gap) }

    override func layout() {
        super.layout()
        guard !names.isEmpty else { return }
        let inset = Self.inset, mark = Self.mark, gap = Self.gap
        let room = max(0, bounds.width - 2 * inset - CGFloat(chevrons.count) * (mark + 2 * gap))
        var widths = names.map(\.whole)
        // The folders give way first, together; the file's name last.
        let last = min(widths[widths.count - 1], room), folders = widths.dropLast().reduce(0, +)
        if folders + last > room {
            let part = folders == 0 ? 0 : max(0, room - last) / folders
            for index in widths.indices.dropLast() { widths[index] *= part }
            widths[widths.count - 1] = last
        }
        var x = inset
        for (index, button) in names.enumerated() {
            if index > 0 {
                chevrons[index - 1].frame = NSRect(x: x + gap, y: bounds.midY - 8, width: mark, height: 16)
                x += mark + 2 * gap
            }
            button.frame = NSRect(x: x, y: 2, width: widths[index], height: bounds.height - 4)
            x += widths[index]
        }
    }

    private final class PathButton: NSButton {
        private let press: (PathButton) -> Void
        let whole: CGFloat
        init(_ name: String, last: Bool, enabled: Bool, press: @escaping (PathButton) -> Void) {
            self.press = press
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byTruncatingMiddle
            let text = NSAttributedString(string: name, attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: last ? .medium : .regular),
                .foregroundColor: last ? NSColor.labelColor : Theme.palette.textSecondary.nsColor, .paragraphStyle: style])
            whole = ceil(text.size().width) + 2
            super.init(frame: .zero)
            isBordered = false
            attributedTitle = text
            cell?.lineBreakMode = .byTruncatingMiddle
            refusesFirstResponder = true
            // One with no place in the tree is only read.
            setButtonType(.momentaryChange)
            describe(name)
            target = enabled ? self : nil
            action = enabled ? #selector(pressed) : nil
        }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        @objc private func pressed() { press(self) }
    }
}

/// What the gutter's colours mean: lines added, lines changed, and where lines were taken out.
private final class ChangeLegend: NSStackView {
    init() {
        super.init(frame: .zero)
        orientation = .horizontal
        spacing = 12
        let parts: [(String, NSColor, Bool)] = [
            (String(localized: "Added"), Theme.palette.success.nsColor, false),
            (String(localized: "Changed"), Theme.palette.accent.nsColor, false),
            (String(localized: "Removed"), Theme.palette.danger.nsColor, true),
        ]
        for (name, color, dot) in parts {
            let swatch = PaintedView(color)
            swatch.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([swatch.widthAnchor.constraint(equalToConstant: dot ? 6 : 3), swatch.heightAnchor.constraint(equalToConstant: dot ? 6 : 12)])
            if dot { swatch.radius = 3 }
            let item = NSStackView(views: [swatch, NSTextField.line(name, font: .systemFont(ofSize: NSFont.smallSystemFontSize), color: Theme.palette.textSecondary.nsColor)])
            item.spacing = 5
            addArrangedSubview(item)
        }
        setAccessibilityElement(false)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}
