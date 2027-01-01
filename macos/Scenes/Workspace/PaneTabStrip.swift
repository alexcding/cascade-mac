import AppKit

/// The strip of a session's context pane: an icon for each kind of thing it can show, as Alma's side panel has, on the system's own
/// Liquid Glass tabs (`IconSwitch`). A kind with nothing to show is left out: Simulator where the project has none, Output
/// until something is built. It keeps the pane from being empty: with no tab on screen it opens the changes, or a web page.
final class PaneTabStrip: NSView {
    private let context: WorkspaceContext
    private let model: SessionWorkspaceViewModel
    private let bar = IconSwitch(label: String(localized: "Panel"), identifier: "pane-kind")
    private let trailing: CGFloat
    private var observing: [Observing] = []

    /// `trailing` is what the toolbar's items take of the row's end.
    init(context: WorkspaceContext, model: SessionWorkspaceViewModel, trailing: CGFloat) {
        self.context = context
        self.model = model
        self.trailing = trailing
        super.init(frame: .zero)
        addSubview(bar)
        bar.select = { PaneKind(rawValue: $0).map(model.showKind) }
        observing = [
            Observing { [weak self] in self?.show() },
            // Only while the pane is on screen: a blank tab is never saved, so one opened behind a hidden pane showed a pane the
            // person had hidden, at every launch.
            Observing(reading: { context.activeID == nil && model.showsBrowser && model.canOpenTab }) { needed in
                if needed { model.fillPane() }
            },
            // Typed in, the pane's own blank page is a page like any other: New Tab no longer takes it.
            Observing(reading: { context.fillerPageID.map { id in context.pages.first { $0.id == id }?.controls.isBlank == true } }) { blank in
                if blank == false { context.fillerPageID = nil }
            },
        ]
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }

    private func show() {
        bar.show(model.paneKinds.map { .init(id: $0.rawValue, title: $0.title, symbol: $0.symbol) }, selection: context.kind?.rawValue ?? "", of: context.id)
        needsLayout = true
    }
    override func layout() {
        super.layout()
        let size = bar.intrinsicContentSize
        bar.frame = NSRect(x: 12, y: (bounds.height - size.height) / 2, width: max(0, min(size.width, bounds.width - 12 - trailing)), height: size.height)
    }
    isolated deinit { observing.forEach { $0.end() } }

    /// The host as Safari shows it: without a leading "www.".
    static func displayHost(_ url: String) -> String? {
        guard let host = URL(string: url)?.host else { return nil }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }
}

/// The pane's second row: the tabs of the kind on show in the address bar's capsule, with a round "+" for another of it (`TabRow`). Shells,
/// chats, the files open beside the explorer, and, within `AddressRow`, web pages, whose selected tab is the address. There is never a
/// third row.
final class PaneTabRow: NSView {
    private let context: WorkspaceContext
    private let model: SessionWorkspaceViewModel
    private let add = BarButton(String(localized: "New Tab"), symbol: "plus", identifier: "pane-new-tab")
    private lazy var adding = BarCluster([add], inset: (CompactTabMetrics.pillHeight - BarButton.side) / 2)
    /// Code's row ends in Save for the file shown, where a page's has its Bookmark; a dot on it says what is not saved.
    private lazy var save = BarButton(String(localized: "Save"), symbol: "FloppyDisk", identifier: "save-file") { [context] in
        guard let document = context.activeDocument else { return }
        Task { await document.save() }
    }
    private lazy var saving = BarCluster([save], inset: (CompactTabMetrics.pillHeight - BarButton.side) / 2)
    private let row: TabRow
    /// It is the web pages' own, within their address row.
    private let addressed: Bool
    private var track: TabTrack { row.track }
    private var observing: Observing?
    /// Whether the pointer is over the selected tab.
    /// The selected tab is typed in.
    var held: Bool { get { track.held } set { track.held = newValue } }
    var pointsAtSelected: Bool { track.pointsAtActive }
    /// Told as the tabs move, with where the selected one stands.
    var placed: (NSRect?) -> Void = { _ in }

    /// Whether the kind on show has this row for its own: once there is something in one of its tabs, or more than one. With nothing open there is
    /// only the empty page. Web pages' is in their address's.
    static func shows(_ context: WorkspaceContext) -> Bool {
        switch context.kind {
        case .terminal, .chat:
            let open = context.kind.map(context.tabs(of:)) ?? []
            return open.count > 1 || open.contains { !context.isBlank($0) }
        // Code is one view, with its changes, history and files in its own panel: its files' row stands over the file alone,
        // in that view (`CodeController`), so the panel beside it never moves.
        case .code, .web, .simulator, .output, nil: return false
        }
    }

    /// `leading` stands before the tabs: a page's Back and Forward.
    init(context: WorkspaceContext, model: SessionWorkspaceViewModel, leading: NSView? = nil) {
        self.context = context
        self.model = model
        row = TabRow(leading: leading)
        addressed = leading != nil
        super.init(frame: .zero)
        track.addressed = addressed
        row.trailing = adding
        row.fill(self)
        track.select = { id in
            // The selected page's tab is its address, to press to type.
            if id == context.activeID, let page = context.activePage { page.controls.setEditingAddress(true) }
            // Code's Changes tab is listed before it is opened, and opened through the app, which loads the changes.
            else if id == WorkspaceTool.changes.id, context.tab(id) == nil { model.openChanges() }
            else { context.tab(id).map(model.selectTab) }
        }
        track.placed = { [weak self] in guard let self else { return }; placed(track.activeFrame.map { self.convert($0, from: self.track) }) }
        track.close = { id in context.tab(id).map(model.closeTab) }
        track.toggleSound = { id in context.pages.first { $0.id == id }?.controls.toggleMute() }
        track.move = { [weak self] in self?.move($0, before: $1) }
        track.tabMenu = { Self.menu($0, context: context, model: model) }
        add.toolTip = String(localized: "New Tab")
        add.press = { context.kind.map(model.addTab) }
        observing = Observing { [weak self] in self?.show() }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }
    /// A file's icon has a light and a dark variant.
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); show() }

    private func show() {
        // Kept hidden while the other row, or none, is shown.
        guard let kind = context.kind, (kind == .web) == addressed else { return }
        let light = !effectiveAppearance.isDark
        // Code's row lists its files alone: its changes and history are in its panel's switch.
        let tabs = context.tabs(of: kind).filter { kind != .code || !$0.isChanges }
        add.show(String(localized: "New Tab"), symbol: "plus", enabled: model.canOpenTab)
        // With no worktree there is no explorer to open another of.
        // Code's files are opened from the tree beside them: its row ends in Save instead.
        let end = kind == .code ? saving : adding
        if row.trailing !== end { row.trailing = end }
        if kind == .code, let document = context.activeDocument {
            save.show(String(localized: "Save"), symbol: "FloppyDisk", enabled: document.loaded && !document.readOnly && !document.saving && !document.closing,
                      hint: document.dirty ? String(localized: "Save this file's changes") : String(localized: "Save this file"))
            save.marked = document.dirty
            save.setAccessibilityHelp(document.dirty ? String(localized: "Unsaved changes") : "")
        }
        row.needsLayout = true
        var shown = tabs.map { Self.tab($0, active: $0.id == context.activeID, model: model, light: light) }
        track.show(shown, active: context.activeID, scope: context.id + kind.rawValue, edits: context.tabEdits)
    }
    /// The end of the row is after the last of its kind, not of every tab there is.
    private func move(_ id: String, before target: String?) {
        guard target == nil, let kind = context.kind, let last = context.tabs(of: kind).last(where: { $0.id != id }) else { return model.moveTab(id, before: target) }
        let order = context.tabOrder
        model.moveTab(id, before: order.firstIndex(of: last.id).flatMap { at in order[(at + 1)...].first { $0 != id } })
    }
    isolated deinit { observing?.end() }

    private static func symbol(_ name: String) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 13, weight: .regular))
    }

    private static func tab(_ tab: WorkspaceTab, active: Bool, model: SessionWorkspaceViewModel, light: Bool) -> TabTrack.Tab {
        switch tab {
        case .page(let page):
            let controls = page.controls, host = PaneTabStrip.displayHost(page.url)
            // The selected one is the address: the site, or what to type.
            let title = controls.isBlank ? active ? String(localized: "Search or enter website name") : String(localized: "New Tab")
                : active ? host ?? page.url : page.title.isEmpty ? host ?? page.url : page.title
            let site = FaviconStore.shared.image(forURL: page.url), hint = active && controls.isBlank
            return .init(id: page.id, title: title, icon: hint ? nil : site ?? symbol("globe"),
                         asleep: page.asleep, sound: controls.muted ? .muted : controls.playingAudio ? .playing : nil,
                         closable: model.offersClose(tab), hint: hint,
                         buttons: !active || controls.isBlank ? 0 : (model.canBookmark(page) ? 1 : 0) + (controls.loading ? 1 : 0),
                         hoverButtons: active && !controls.isBlank && !controls.loading ? 1 : 0)
        case .file(let file):
            let image = FileIconStore.shared.image(forFile: file.record.path, light: light)
            return .init(id: file.id, title: file.title, icon: image ?? symbol("doc.text"))
        case .tool(let tool):
            let closable = model.offersClose(tab)
            switch tool.tool {
            case .terminal: return .init(id: tool.id, title: model.shellTitle(tool), icon: symbol(WorkspaceTool.terminal.symbol), closable: closable)
            case .chat:
                // Its chat's title, live, after its agent's mark.
                let cli = model.paneChatCLI(tool), mark = cli.flatMap { PageSessionMark(cli: $0).asset }.flatMap { NSImage(named: $0) }
                mark?.isTemplate = true
                return .init(id: tool.id, title: model.paneChatTitle(tool), icon: mark ?? symbol(WorkspaceTool.chat.symbol),
                             tint: mark == nil ? Theme.palette.textTertiary.nsColor : cli.map { AgentDrivers.driver(for: $0).sidebarTint }, closable: closable)
            case .changes: return .init(id: tool.id, title: ReviewSection.changes.title, icon: symbol(WorkspaceTool.changes.symbol), closable: closable)
            case .files: return .init(id: tool.id, title: String(localized: "Files"), icon: symbol("folder"), closable: closable)
            case .simulator, .output:
                let kind = PaneKind(tab)
                return .init(id: tool.id, title: kind.title, icon: symbol(kind.symbol), closable: closable)
            }
        }
    }

    /// Raycast's tab menu: this tab, the others, or those either side of it.
    private static func menu(_ id: String, context: WorkspaceContext, model: SessionWorkspaceViewModel) -> NSMenu? {
        guard let kind = context.kind else { return nil }
        let ids = context.tabs(of: kind).map(\.id)
        guard let index = ids.firstIndex(of: id) else { return nil }
        func close(_ title: String, _ closing: [String]) -> NSMenuItem {
            MenuCommand(title, enabled: !closing.isEmpty) { for id in closing { context.tab(id).map(model.closeTab) } }
        }
        var items = [close(String(localized: "Close Tab"), context.tab(id).map(model.offersClose) == true ? [id] : [])]
        if ids.count > 1 {
            items += [close(String(localized: "Close Other Tabs"), ids.filter { $0 != id }),
                      close(String(localized: "Close Tabs to the Left"), Array(ids[..<index])),
                      close(String(localized: "Close Tabs to the Right"), Array(ids[(index + 1)...]))]
        }
        return NSMenu(items: items)
    }
}
