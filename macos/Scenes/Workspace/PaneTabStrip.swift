import AppKit

/// The strip of a session's context pane, every tab in one order: web pages, files and the tools. "+" is the toolbar's. It keeps the
/// pane from being empty: with no tab on screen it opens a New Tab of the pane's own.
final class PaneTabStrip: NSView {
    private let context: WorkspaceContext
    private let model: SessionWorkspaceViewModel
    private let track = TabTrack()
    private let trailing: CGFloat
    private var observing: [Observing] = []

    /// `trailing` is what the toolbar's items take of the row's end.
    init(context: WorkspaceContext, model: SessionWorkspaceViewModel, trailing: CGFloat) {
        self.context = context
        self.model = model
        self.trailing = trailing
        super.init(frame: .zero)
        addSubview(track)
        track.select = { id in context.tab(id).map(model.selectTab) }
        track.close = { id in context.tab(id).map(model.closeTab) }
        track.toggleSound = { id in context.pages.first { $0.id == id }?.controls.toggleMute() }
        track.move = { model.moveTab($0, before: $1) }
        track.tabMenu = { Self.menu($0, context: context, model: model) }
        observing = [
            Observing { [weak self] in self?.show() },
            // Only while the pane is on screen: a blank tab is never saved, so one opened behind a hidden pane showed a pane the
            // person had hidden, at every launch.
            Observing(reading: { context.activeID == nil && model.showsBrowser && model.canOpenTab }) { needed in
                guard needed else { return }
                model.newTab()
                context.fillerPageID = context.activePage?.id
            },
            // Typed in, the pane's own blank page is a page like any other: New Tab no longer takes it.
            Observing(reading: { context.fillerPageID.map { id in context.pages.first { $0.id == id }?.controls.isBlank == true } }) { blank in
                if blank == false { context.fillerPageID = nil }
            },
        ]
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }
    /// A file's icon has a light and a dark variant.
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); show() }
    private func show() {
        let light = !effectiveAppearance.isDark
        track.show(context.stripTabs.map { Self.tab($0, model: model, light: light) }, active: context.activeID, scope: context.id, edits: context.tabEdits)
    }
    override func layout() {
        super.layout()
        track.frame = NSRect(x: 12, y: 0, width: max(0, bounds.width - 12 - trailing), height: bounds.height)
    }
    isolated deinit { observing.forEach { $0.end() } }

    private static func symbol(_ name: String) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 13, weight: .regular))
    }

    private static func tab(_ tab: WorkspaceTab, model: SessionWorkspaceViewModel, light: Bool) -> TabTrack.Tab {
        switch tab {
        case .page(let page):
            let controls = page.controls, host = displayHost(page.url)
            let title = controls.isBlank ? String(localized: "New Tab") : page.title.isEmpty ? host ?? page.url : page.title
            let site = FaviconStore.shared.image(forURL: page.url)
            return .init(id: page.id, title: title, icon: site ?? symbol(controls.isBlank ? "plus" : "globe"),
                         asleep: page.asleep, sound: controls.muted ? .muted : controls.playingAudio ? .playing : nil, closable: model.offersClose(page))
        case .file(let file):
            let image = FileIconStore.shared.image(forFile: file.record.path, light: light)
            return .init(id: file.id, title: file.title, icon: image ?? symbol("doc.text"))
        case .tool(let tool):
            switch tool.tool {
            case .files: return .init(id: tool.id, title: String(localized: "Files"), icon: symbol("folder"))
            case .terminal: return .init(id: tool.id, title: model.shellTitle(tool), icon: symbol(WorkspaceTool.terminal.symbol))
            case .chat:
                // Its chat's title, live, after its agent's mark.
                let cli = model.paneChatCLI(tool), mark = cli.flatMap { PageSessionMark(cli: $0).asset }.flatMap { NSImage(named: $0) }
                mark?.isTemplate = true
                return .init(id: tool.id, title: model.paneChatTitle(tool), icon: mark ?? symbol(WorkspaceTool.chat.symbol),
                             tint: mark == nil ? Theme.palette.textTertiary.nsColor : cli.map { AgentDrivers.driver(for: $0).sidebarTint })
            case .simulator, .changes: return .init(id: tool.id, title: tool.tool.title, icon: symbol(tool.tool.symbol))
            }
        }
    }

    /// The host as Safari shows it: without a leading "www.".
    static func displayHost(_ url: String) -> String? {
        guard let host = URL(string: url)?.host else { return nil }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    /// Raycast's tab menu: this tab, the others, or those either side of it.
    private static func menu(_ id: String, context: WorkspaceContext, model: SessionWorkspaceViewModel) -> NSMenu? {
        let ids = context.stripTabs.map(\.id)
        guard let index = ids.firstIndex(of: id) else { return nil }
        func close(_ title: String, _ closing: [String]) -> NSMenuItem {
            MenuCommand(title, enabled: !closing.isEmpty) { for id in closing { context.tab(id).map(model.closeTab) } }
        }
        var items = [close(String(localized: "Close Tab"), [id])]
        if ids.count > 1 {
            items += [close(String(localized: "Close Other Tabs"), ids.filter { $0 != id }),
                      close(String(localized: "Close Tabs to the Left"), Array(ids[..<index])),
                      close(String(localized: "Close Tabs to the Right"), Array(ids[(index + 1)...]))]
        }
        return NSMenu(items: items)
    }
}
