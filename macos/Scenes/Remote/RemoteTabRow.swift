import AppKit

/// The row under a paired Mac's strip, as `PaneTabRow` and `AddressRow` are under this Mac's own: the tabs of the kind on show, with a "+" where
/// another may be opened there. Over a web page it has Back and Forward, and the selected tab is the address: pressed, it is a field,
/// for the page that is there or, empty, for one to open. That Mac reads what is typed.
final class RemoteTabRow: NSView, NSTextFieldDelegate {
    private let model: RemoteTerminalModel
    private lazy var back = BarButton(String(localized: "Back"), symbol: "chevron.left", identifier: "remote-back") { [model] in model.go("back") }
    private lazy var forward = BarButton(String(localized: "Forward"), symbol: "chevron.right", identifier: "remote-forward") { [model] in model.go("forward") }
    private lazy var navigation = BarCluster([back, forward])
    private let add = BarButton(String(localized: "New Tab"), symbol: "plus", identifier: "remote-new-tab")
    private lazy var adding = BarCluster([add], inset: (CompactTabMetrics.pillHeight - BarButton.side) / 2)
    private lazy var row = TabRow(leading: navigation)
    private var track: TabTrack { row.track }
    private let cover = PaintedView(.windowBackgroundColor)
    private let lead = NSImageView()
    let field = AddressField()
    private lazy var reload = GlyphButton("arrow.clockwise", size: 15, weight: .regular, side: 22, label: String(localized: "Reload Page")) { [weak self] in
        guard let self else { return }
        model.go(loading ? "stop" : "reload")
    }
    private var loading = false, editing = false, asked = false, paged = false
    /// The tab the field is of: what is typed for one is not the next one's.
    private var tab: String?
    /// A page not opened yet has its place among the tabs.
    private static let newPage = "new-page"
    private var observing: Observing?

    /// Whether the kind on show has the row: its tabs to pick from or to close, or another to open.
    static func shows(_ model: RemoteTerminalModel) -> Bool {
        guard let kind = model.kind, !model.showsNoTab || model.newPage else { return false }
        let tabs = model.tabs.filter { $0.pane == kind }
        return tabs.count > 1 || model.showsAddress || adds(kind, in: model) && !tabs.isEmpty || model.canChangeTabs && tabs.contains { $0.shows == "file" || $0.pane == .chat }
    }
    /// Web pages and shells may be several; the others have one tab.
    private static func adds(_ kind: PaneKind, in model: RemoteTerminalModel) -> Bool { (kind == .web || kind == .terminal) && model.newTabKinds.contains(kind) }

    init(model: RemoteTerminalModel) {
        self.model = model
        super.init(frame: .zero)
        cover.border = Theme.palette.accent.nsColor.withAlphaComponent(0.6)
        cover.thick = 3
        lead.imageScaling = .scaleProportionallyDown
        lead.image = NSImage(systemSymbolName: "globe", accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 14, weight: .regular))
        lead.setAccessibilityElement(false)
        field.placeholderString = String(localized: "Search or enter website name")
        field.setAccessibilityLabel(String(localized: "Search or enter website name"))
        field.setAccessibilityIdentifier("remote-address")
        field.delegate = self
        field.ended = { [weak self] in self?.ended() }
        reload.contentTintColor = Theme.palette.textSecondary.nsColor
        row.trailing = adding
        row.fill(self)
        [cover, lead, field, reload].forEach(addSubview)
        track.select = { [weak self] id in
            // The selected page's tab is its address, to press to type.
            if id == Self.newPage || id == model.browser.tab && model.showsAddress && !model.newPage { self?.edit() } else { model.select(id) }
        }
        track.close = { id in if id == Self.newPage { model.leaveNewPage() } else { model.closeTab(id) } }
        track.placed = { [weak self] in self?.place() }
        add.press = { if let kind = model.kind { model.newTab(kind) } }
        observing = Observing { [weak self] in self?.update() }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    isolated deinit { observing?.end() }
    override var isFlipped: Bool { true }

    private func update() {
        // A new page's address is of no tab yet, and not of the one shown when it is given up.
        if tab != model.browser.tab || asked && !model.newPage {
            tab = model.browser.tab
            if editing, !model.newPage { abandon() }
        }
        let page = model.newPage ? nil : model.browser.page, kind = model.kind
        paged = model.showsAddress
        loading = page?.loading == true
        back.show(String(localized: "Back"), symbol: "chevron.left", enabled: page?.back == true)
        forward.show(String(localized: "Forward"), symbol: "chevron.right", enabled: page?.forward == true)
        navigation.isHidden = !paged
        adding.isHidden = !(kind.map { Self.adds($0, in: model) } ?? false)
        add.show(String(localized: "New Tab"), symbol: "plus", enabled: !model.openingTab)
        let words = loading ? String(localized: "Stop") : String(localized: "Reload Page")
        reload.image = NSImage(systemSymbolName: loading ? "xmark" : "arrow.clockwise", accessibilityDescription: words)?.withSymbolConfiguration(.init(pointSize: 15, weight: .regular))
        reload.toolTip = words
        reload.describe(words)
        showTabs(of: kind, page: page)
        row.needsLayout = true

        field.isEnabled = !model.openingTab
        // What is being typed is the person's, whatever the page does meanwhile.
        if !editing, !model.newPage, field.stringValue != page?.address ?? "" { field.stringValue = page?.address ?? "" }
        if model.newPage != asked {
            asked = model.newPage
            if asked {
                field.stringValue = ""
                // Once it is on screen: the row may have been hidden until this.
                DispatchQueue.main.async { [weak self] in if let self, model.newPage { edit() } }
            }
        }
        showField()
    }

    private func showTabs(of kind: PaneKind?, page: RemoteBrowserFrame.Page?) {
        let active = model.newPage ? Self.newPage : model.browser.tab
        var tabs = model.tabs.filter { $0.pane == kind }.map { tab in
            let addressed = paged && tab.id == active
            return TabTrack.Tab(id: tab.id, title: addressed ? page.flatMap { PaneTabStrip.displayHost($0.address) } ?? tab.title : tab.title,
                                icon: NSImage(systemSymbolName: tab.symbol, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 13, weight: .regular)),
                                closable: model.canChangeTabs, buttons: addressed && loading ? 1 : 0, hoverButtons: addressed && page != nil && !loading ? 1 : 0)
        }
        if model.newPage { tabs.append(.init(id: Self.newPage, title: String(localized: "Search or enter website name"), hint: true)) }
        track.addressed = paged
        track.show(tabs, active: active, scope: model.sessionID + (kind?.rawValue ?? ""), edits: model.tabEdits)
    }

    // MARK: The address

    /// The field takes the keyboard, over the selected tab.
    func edit() {
        guard model.showsAddress, !model.openingTab, let window, !isHiddenOrHasHiddenAncestor else { return }
        field.isHidden = false
        if field.currentEditor() == nil { _ = window.makeFirstResponder(field) }
        editing = field.currentEditor() != nil
        showField()
    }
    /// Ends the edit with none of it kept, wherever the keyboard goes next.
    private func abandon() {
        editing = false
        field.abortEditing()
        window?.makeFirstResponder(nil)
    }
    private func ended() {
        editing = false
        // Left with nothing typed, there is no page to open. While it is being opened the field is only off.
        if model.newPage, !model.openingTab, field.stringValue.isEmpty { model.leaveNewPage() }
        DispatchQueue.main.async { [weak self] in self?.update() }
    }
    /// An address that could not be opened stays, to be put right.
    private var showsField: Bool { editing || model.newPage }
    private func showField() {
        for part in [cover, lead, field] { part.isHidden = !showsField }
        track.held = showsField
        place()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
        switch command {
        case #selector(NSResponder.insertNewline):
            let typed = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard showsField, !typed.isEmpty else { return true }
            // Read there, as that Mac's own field reads it.
            if model.newPage { model.openTab("page", address: typed) } else { model.go("address", address: typed); window?.makeFirstResponder(nil) }
            return true
        case #selector(NSResponder.cancelOperation):
            model.leaveNewPage()
            window?.makeFirstResponder(nil)
            return true
        default: return false
        }
    }

    /// The field stands on the selected tab, and goes where it goes.
    private func place() {
        let frame = track.activeFrame
        reload.isHidden = frame == nil || !paged || showsField || model.browser.page == nil
        // Drawn clear, it is still there to VoiceOver.
        reload.alphaValue = track.pointsAtActive || loading ? 1 : 0
        guard let frame else { return }
        let tab = convert(frame, from: track), tall = ceil(field.fittingSize.height)
        cover.frame = tab
        cover.radius = tab.height / 2
        lead.frame = NSRect(x: tab.minX + 10, y: tab.midY - 8, width: 16, height: 16)
        reload.frame = NSRect(x: tab.maxX - CompactTabMetrics.buttons(1), y: tab.midY - 11, width: 22, height: 22)
        field.frame = NSRect(x: tab.minX + 34, y: tab.midY - tall / 2, width: max(0, tab.width - 34 - 12), height: tall)
    }
}

extension RemoteBrowserFrame.Tab {
    /// Which of the strip's icons it is under.
    var pane: PaneKind { shows == "file" ? .files : WorkspaceTool(rawValue: shows).map { PaneKind(.tool(.init($0))) } ?? .web }
}

extension RemoteTerminalModel {
    /// What may be opened there, in the order this Mac's own strip has. One a newer Mac names that this Cascade does not know is left out.
    var newTabKinds: [PaneKind] { PaneKind.allCases.filter { tabKinds.contains($0.tool?.rawValue ?? "page") } }
    func newTab(_ kind: PaneKind) {
        if let tool = kind.tool { openTab(tool.rawValue) } else { setNewPage(true) }
    }
}
