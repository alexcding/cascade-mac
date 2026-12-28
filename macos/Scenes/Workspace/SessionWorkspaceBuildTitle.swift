import AppKit

/// A buildable session's title: its project's name and its own, a button that drops its build menu. Beside it, what its IDE or its last Run has to say.
final class SessionWorkspaceBuildTitle: NSView, NSPopoverDelegate {
    /// The session named. One view names each session gone to.
    var model: SessionWorkspaceViewModel {
        didSet {
            guard model !== oldValue else { return }
            log?.close()
            follow()
        }
    }
    private lazy var name = TitleButton { [weak self] in self?.drop() }
    private let status = NSStackView(), spinner = NSProgressIndicator(), glyph = NSImageView(), words = NSTextField(labelWithString: "")
    private let project = TitleProject()
    private var turning = false
    private var log: NSPopover?
    private var observing: [Observing] = []

    init(model: SessionWorkspaceViewModel) {
        self.model = model
        super.init(frame: .zero)
        words.font = .preferredFont(forTextStyle: .subheadline)
        words.lineBreakMode = .byTruncatingTail
        glyph.setContentHuggingPriority(.required, for: .horizontal)
        glyph.setAccessibilityElement(false)
        // Short of room, what is beside the name gives way first. Both under what the toolbar measures an item's least width at.
        words.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        name.setContentCompressionResistancePriority(.init(2), for: .horizontal)
        status.spacing = 4
        spinner.style = .spinning
        spinner.controlSize = .mini
        project.press = { [weak self] in self?.name.performClick(nil) }
        [spinner, glyph, words].forEach(status.addArrangedSubview)
        let row = NSStackView(views: [project, name, status])
        row.spacing = 8
        row.setCustomSpacing(TitleProject.gap, after: project)
        row.detachesHiddenViews = true
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            // Where every screen's title starts.
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: PageTitle.leadingInset), row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: topAnchor), row.bottomAnchor.constraint(equalTo: bottomAnchor),
            name.widthAnchor.constraint(lessThanOrEqualToConstant: PageTitle.maxWidth + 16), status.widthAnchor.constraint(lessThanOrEqualToConstant: 280)])
        follow()
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    private func follow() {
        observing.forEach { $0.end() }
        observing = [
            Observing { [weak self] in self?.model.reading { self?.show() } },
            Observing(changed: { [model] in model.canRun }) { [model] _ in model.prepareRun() },
        ]
    }
    isolated deinit {
        observing.forEach { $0.end() }
        log?.close()
    }

    /// Beside the name, why Run is slow or did not start, and how Auto Rename goes: nothing else shows it.
    private func show() {
        name.words = model.title
        project.show(model.projectName)
        let whole = model.projectName.map { "\($0) / \(model.title)" } ?? model.title
        name.toolTip = whole
        project.toolTip = whole
        spinner.isHidden = !model.naming
        glyph.isHidden = model.naming
        if model.naming { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        let warmup = model.warmup, error = model.build?.quietError == false ? model.build?.error : nil
        // A fresh checkout resolves its package graph before anything can build, and a build that waits on it
        // silently reads as a hang; the glyph turns for as long as the work is real.
        if model.naming {
            say(String(localized: "Asking the agent for a name…"), symbol: "sparkles", size: 10, ink: Theme.palette.textSecondary.nsColor, tint: Theme.palette.accent.nsColor, help: "")
        } else if let error = model.namingError {
            say(error, symbol: "exclamationmark.triangle.fill", size: 11, ink: Theme.palette.danger.nsColor, tint: Theme.palette.danger.nsColor, help: error)
        } else if warmup.running || warmup.failed {
            say(warmup.failed ? String(localized: "\(warmup.displayLabel) failed") : String(localized: "\(warmup.displayLabel)…"),
                symbol: warmup.failed ? "exclamationmark.triangle.fill" : "arrow.triangle.2.circlepath", size: 10, ink: Theme.palette.textSecondary.nsColor,
                tint: warmup.failed ? Theme.palette.danger.nsColor : Theme.palette.accent.nsColor,
                help: warmup.failed ? warmup.message : String(localized: "\(warmup.displayLabel) in this worktree, so the first build does not wait on it"))
        } else if let error {
            // The title's menu is where another scheme or destination is picked.
            say(error, symbol: "exclamationmark.triangle.fill", size: 11, ink: Theme.palette.danger.nsColor, tint: Theme.palette.danger.nsColor, help: error)
        } else { status.isHidden = true }
        turn(warmup.running && !model.naming && model.namingError == nil)
    }
    private func say(_ text: String, symbol: String, size: CGFloat, ink: NSColor, tint: NSColor, help: String) {
        status.isHidden = false
        status.toolTip = help
        words.stringValue = text
        words.textColor = ink
        glyph.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: size, weight: .semibold))
        glyph.contentTintColor = tint
    }
    private func turn(_ on: Bool) {
        guard on != turning else { return }
        turning = on
        if on { glyph.addSymbolEffect(.rotate, options: .repeating) } else { glyph.removeAllSymbolEffects() }
    }

    // MARK: Its menu

    private func drop() {
        let menu = SessionBuildMenu(model: model) { [weak self] in self?.showLog() }
        guard window != nil else { return }
        // Under where the title starts, its project's name where there is one.
        let start: NSView = project.isHidden ? name : project
        menu.popUp(positioning: nil, at: NSPoint(x: -8, y: start.isFlipped ? start.bounds.maxY + 6 : -6), in: start)
    }
    private func showLog() {
        guard let build = model.buildTerminal, name.window != nil else { return }
        let popover = NSPopover()
        popover.contentViewController = TerminalPaneController(session: build)
        popover.contentSize = BuildLog.size
        popover.behavior = .transient
        popover.delegate = self
        log = popover
        popover.show(relativeTo: name.bounds, of: name, preferredEdge: name.isFlipped ? .maxY : .minY)
    }

    /// The log's terminal goes with it.
    func popoverDidClose(_ notification: Notification) { if notification.object as? NSPopover === log { log = nil } }

    /// The name and a chevron. What it drops hangs under its leading edge, as wide as its own items make it.
    private final class TitleButton: NSButton {
        private let dropped: () -> Void
        var words = "" { didSet { if words != oldValue { show() } } }

        init(dropped: @escaping () -> Void) {
            self.dropped = dropped
            super.init(frame: .zero)
            isBordered = false
            setButtonType(.momentaryChange)
            image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 8, weight: .semibold))
            contentTintColor = Theme.palette.textSecondary.nsColor
            imagePosition = .imageTrailing
            imageHugsTitle = true
            target = self
            action = #selector(pressed)
        }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        private func show() {
            let cut = NSMutableParagraphStyle()
            cut.lineBreakMode = .byTruncatingTail
            attributedTitle = NSAttributedString(string: words, attributes: [.font: PageTitle.font, .foregroundColor: NSColor.labelColor, .paragraphStyle: cut])
            describe(words, identifier: "build-menu")
        }
        /// From the run loop, not from the press: an open menu holds its caller until it closes, and one that is
        /// a task of the main actor's would hold every other with it, the loading of the menu's own lists included.
        @objc private func pressed() {
            RunLoop.main.perform(inModes: [.common]) { [weak self] in MainActor.assumeIsolated { self?.dropped() } }
        }
    }
}

/// What the build title drops: the worktree in its IDE, Run, and a menu each for the scheme and the
/// run destination. Run turns into Stop while a build holds the terminal, as Xcode's does, so one
/// place both starts and stops it. It follows its model while it is open.
@MainActor final class SessionBuildMenu: NSMenu {
    private let model: SessionWorkspaceViewModel
    private let showLog: () -> Void
    private let schemes = NSMenu(), destinations = NSMenu()
    private var observing: [Observing] = []

    init(model: SessionWorkspaceViewModel, showLog: @escaping () -> Void) {
        self.model = model
        self.showLog = showLog
        super.init(title: "")
        [self, schemes, destinations].forEach { $0.autoenablesItems = false }
        observing = [
            Observing { [weak self] in self.map { $0.items = $0.first() } },
            Observing { [weak self] in self.map { $0.schemes.items = $0.schemeItems() } },
            Observing { [weak self] in self.map { $0.destinations.items = $0.destinationItems() } },
        ]
    }
    @available(*, unavailable) required nonisolated init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    isolated deinit { observing.forEach { $0.end() } }

    private func first() -> [NSMenuItem] {
        let build = model.build, running = build?.running == true
        // Started, or still finding its lists.
        let starting = build?.starting == true || build?.preparing == true
        func named(_ item: NSMenuItem, _ identifier: String) -> NSMenuItem {
            item.identifier = NSUserInterfaceItemIdentifier(identifier)
            item.setAccessibilityIdentifier(identifier)
            return item
        }
        var items: [NSMenuItem] = []
        if let title = model.editorLabel {
            items.append(named(MenuCommand(title, symbol: "hammer", image: InstalledAppIcon.menuImage(forEditor: model.editorID), enabled: model.canOpenExternal) { [model] in model.openEditor() }, "build-open-editor"))
        }
        items.append(running
            ? named(MenuCommand(String(localized: "Stop"), symbol: "stop.fill") { [model] in Task { await model.stopBuild() } }, "build-stop")
            : named(MenuCommand(String(localized: "Run \(model.runScheme)"), symbol: "play.fill", enabled: !starting && model.canRun) { [model] in model.run() }, "build-run"))
        // A build never takes a pane, so this is the way to its log, where a failure is read: there once a build
        // has made one. Not while one is starting: the viewer and the build would both find no shell and each create one.
        if model.buildTerminal != nil {
            items.append(named(MenuCommand(String(localized: "Show Build Log"), symbol: "text.alignleft", enabled: build?.starting != true, run: showLog), "build-log"))
        }
        items.append(.separator())
        for (title, symbol, menu, identifier) in [(String(localized: "Scheme"), "square.stack.3d.up", schemes, "build-scheme"),
                                                  (String(localized: "Run Destination"), "iphone", destinations, "build-destination")] {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            // A menu hangs from one item at a time.
            menu.supermenu?.items.first { $0.submenu === menu }?.submenu = nil
            item.submenu = menu
            item.isEnabled = model.canRun && !starting && !running
            items.append(named(item, identifier))
        }
        // The session itself, as its sidebar row's menu has it, and Auto Rename, which has the agent name it.
        items += [.separator(),
                  named(MenuCommand(model.pinned ? String(localized: "Unpin") : String(localized: "Pin"), symbol: model.pinned ? "pin.slash" : "pin") { [model] in model.togglePin() }, "session-pin"),
                  named(MenuCommand(String(localized: "Rename…"), symbol: "pencil") { [model] in
                      guard let id = model.session?.id else { return }
                      SessionRenamePrompt.show(name: model.title, over: NSApp.mainWindow, suggest: { try await model.suggestName(id) }) { model.rename(id, to: $0) }
                  }, "session-rename"),
                  named(MenuCommand(String(localized: "Auto Rename"), symbol: "sparkles", enabled: !model.naming) { [model] in Task { await model.autoRename() } }, "session-auto-rename")]
        return items
    }

    /// The schemes, a check on the chosen one. A pick is saved at once; there is nothing to confirm.
    private func schemeItems() -> [NSMenuItem] {
        guard let build = model.build, !build.schemes.isEmpty else { return status() }
        return build.schemes.map { name in MenuCommand(name, on: name == build.scheme) { [model] in model.chooseScheme(name) } }
    }

    /// The chosen scheme's destinations, a check on the chosen one. A pick is saved at once.
    private func destinationItems() -> [NSMenuItem] {
        guard let build = model.build else { return status() }
        // Apart, as Xcode lists them: a device and its namesake simulator read alike.
        return [(String(localized: "Devices"), build.hardware), (String(localized: "Simulators"), build.simulatorsOnly)].flatMap { title, list -> [NSMenuItem] in
            list.isEmpty ? [] : [.sectionHeader(title: title)] + list.map { destination in
                MenuCommand(destination.label, on: build.simulator == destination.udid) { [model] in model.chooseDestination(destination.udid) }
            }
        } + status()
    }

    /// How the lists of schemes and destinations stand, and Refresh, which reads both again.
    private func status() -> [NSMenuItem] {
        func note(_ text: String) -> NSMenuItem {
            let item = NSMenuItem(title: text, action: nil, keyEquivalent: "")
            item.isEnabled = false
            return item
        }
        guard let build = model.build else { return [note(String(localized: "Loading destinations…"))] }
        var items: [NSMenuItem] = []
        if let error = build.error { items.append(note(error)) }
        // Run's own error says this already.
        else if build.destinationUnavailable { items.append(note(String(localized: "This destination is not connected. Refresh, or choose another."))) }
        if build.loading || build.warmingLists { items.append(note(String(localized: "Loading destinations…"))) } else if build.schemes.isEmpty, build.error == nil {
            items.append(note(build.listsLoaded ? String(localized: "The project has no scheme to run.") : String(localized: "Refresh to list the schemes and destinations.")))
        }
        return items + [.separator(), MenuCommand(String(localized: "Refresh Destinations"), enabled: !build.loading) { [model] in model.refreshRunDestinations() }]
    }
}
