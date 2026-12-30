import AppKit

/// The row over a web page: Back and Forward, the web pages' tabs in one pill (`PaneTabRow`) and "+". The selected tab
/// shows its site and icon, centred, with Bookmark at its end, as Safari's does, and Reload before it; pressed, it is a field that searches or goes to an address, its suggestions hung
/// under the row by the pane (`AddressSuggestionList`).
final class AddressRow: NSView, NSTextFieldDelegate {
    private let context: WorkspaceContext
    private let model: SessionWorkspaceViewModel
    private lazy var back = BarButton(String(localized: "Back"), symbol: "chevron.left") { [context] in context.activePage?.controls.back() }
    private lazy var forward = BarButton(String(localized: "Forward"), symbol: "chevron.right") { [context] in context.activePage?.controls.forward() }
    private lazy var bookmark = GlyphButton("star", size: 14, weight: .regular, side: 22, label: String(localized: "Add Bookmark"), identifier: "bookmark-page") { [context] in
        guard let page = context.activePage, !page.controls.isBlank else { return }
        context.bookmarks?.toggle(url: page.url, title: page.title)
    }
    private lazy var navigation = BarCluster([back, forward])
    private lazy var tabs = PaneTabRow(context: context, model: model, leading: navigation)
    /// The selected tab's place in the row, which the field takes.
    private var place: NSRect?
    private let cover = PaintedView(.windowBackgroundColor)
    private let lead = NSImageView()
    let field = AddressField()
    private lazy var reload = GlyphButton("arrow.clockwise", size: 15, weight: .regular, side: 22, label: String(localized: "Reload Page")) { [context] in
        context.activePage?.controls.toggleLoading()
    }
    private var loading = false, blank = true, bookmarkable = false
    /// The page whose address the field is typed into: another page's tab taking its place ends that one's editing, not its own.
    private weak var edited: BrowserPage?
    private var observing: [Observing] = []

    init(context: WorkspaceContext, model: SessionWorkspaceViewModel) {
        self.context = context
        self.model = model
        super.init(frame: .zero)
        cover.border = Theme.palette.accent.nsColor.withAlphaComponent(0.6)
        cover.thick = 3
        lead.imageScaling = .scaleProportionallyDown
        lead.setAccessibilityElement(false)
        field.placeholderString = String(localized: "Search or enter website name")
        field.setAccessibilityLabel(String(localized: "Search or enter website name"))
        field.delegate = self
        field.ended = { [weak self] in self?.endedEditing() }
        // The field over the tabs.
        tabs.fill(self)
        [cover, lead, field, reload, bookmark].forEach(addSubview)
        tabs.placed = { [weak self] in self?.place = $0; self?.placeField() }
        showEditing()
        observing = [
            // Taking and letting go of the field sets the models, so it is done outside what is watched.
            Observing(reading: { [weak self] in self?.show() }) { [weak self] in if let shown = $0 { self?.edit(shown) } },
            Observing(changed: { BrowserAddressSuggestions(context: context).items.map(\.id) }) { _ in if model.addressHighlight != nil { model.addressHighlight = nil } },
        ]
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }

    private var controls: BrowserControlsViewModel? { context.activePage?.controls }

    private struct Shown { let page: BrowserPage?, address: String, editing: Bool }
    private func show() -> Shown {
        let page = context.activePage, controls = page?.controls
        blank = controls?.isBlank ?? true
        loading = controls?.loading == true
        back.show(String(localized: "Back"), symbol: "chevron.left", enabled: controls?.canGoBack == true)
        forward.show(String(localized: "Forward"), symbol: "chevron.right", enabled: controls?.canGoForward == true)
        let marked = !blank && page.map { context.bookmarks?.contains($0.url) == true } == true
        bookmarkable = !blank && page.map { context.bookmarks?.canBookmark($0.url) == true } == true
        let words = marked ? String(localized: "Remove Bookmark") : String(localized: "Add Bookmark")
        bookmark.image = Self.symbol(marked ? "star.fill" : "star")
        bookmark.contentTintColor = marked ? Theme.palette.accent.nsColor : Theme.palette.textSecondary.nsColor
        bookmark.toolTip = marked ? String(localized: "Remove this page from your bookmarks") : String(localized: "Bookmark this page")
        bookmark.describe(words, identifier: "bookmark-page")

        let hosted = page.map { FaviconStore.host(of: $0.url) != nil } == true
        let icon = hosted ? page.flatMap { FaviconStore.shared.image(forURL: $0.url) } ?? Self.symbol("globe") : nil
        // The magnifying glass where there is no site to show an icon of.
        lead.image = icon ?? Self.symbol("magnifyingglass")
        return Shown(page: page, address: controls?.address ?? "", editing: controls?.editingAddress == true && model.isActive && model.showsPage)
    }
    private func edit(_ shown: Shown) {
        // The field first lets go for the page it was typed into, then takes the next one's address.
        if edited != nil, edited !== shown.page { release() }
        if field.stringValue != shown.address { field.stringValue = shown.address }
        if shown.editing { take(shown.page) } else { release() }
        showEditing()
        needsLayout = true
    }

    private static func symbol(_ name: String, size: CGFloat = 14) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: size, weight: .regular))
    }

    /// Reload is there under the pointer; Stop, the same button while a page loads, always: a slow load must have a way to be stopped.
    private func showReload() {
        let words = loading ? String(localized: "Stop") : String(localized: "Reload Page")
        reload.image = Self.symbol(loading ? "xmark" : "arrow.clockwise", size: 15)
        reload.toolTip = loading ? String(localized: "Stop loading this page") : String(localized: "Reload this page")
        reload.describe(words)
        reload.contentTintColor = Theme.palette.textSecondary.nsColor
        reload.isHidden = blank || isEditing || place == nil
        bookmark.isHidden = !bookmarkable || isEditing || place == nil
        // Drawn clear, it is still there to VoiceOver.
        reload.alphaValue = tabs.pointsAtSelected || loading ? 1 : 0
    }

    // MARK: Editing

    private var isEditing: Bool { edited != nil }

    private func take(_ page: BrowserPage?) {
        // Not on screen yet: taken as it comes there.
        guard edited == nil, let page, let window, !isHiddenOrHasHiddenAncestor else { return }
        field.isHidden = false
        guard window.makeFirstResponder(field) else { field.isHidden = true; return }
        edited = page
    }
    private func release() {
        guard edited != nil else { return }
        if field.currentEditor() != nil { window?.makeFirstResponder(nil) }
        endedEditing()
    }
    private func endedEditing() {
        guard let page = edited else { return }
        edited = nil
        page.controls.setEditingAddress(false)
        model.addressHighlight = nil
        context.fileSearch.reset()
        showEditing()
    }
    private func showEditing() {
        field.isHidden = !isEditing
        lead.isHidden = !isEditing
        cover.isHidden = !isEditing
        tabs.held = isEditing
        placeField()
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { arrived() }
    }
    /// Made or shown because the address was asked for: the field takes the keyboard once it can.
    private func arrived() { DispatchQueue.main.async { [weak self] in if let self, window != nil { edit(show()) } } }
    override func viewDidUnhide() { super.viewDidUnhide(); arrived() }
    override func viewDidHide() { super.viewDidHide(); release() }
    override func viewWillMove(toWindow window: NSWindow?) {
        super.viewWillMove(toWindow: window)
        if window == nil, self.window != nil { release() }
    }

    func controlTextDidChange(_ notification: Notification) {
        guard let controls = edited?.controls else { return }
        controls.address = field.stringValue
        if controls.addressEdited, webAddress(field.stringValue) == nil { SearchSuggestionStore.shared.prefetch(field.stringValue) }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
        guard let controls = edited?.controls else { return false }
        switch command {
        case #selector(NSResponder.moveDown), #selector(NSResponder.moveUp):
            let items = BrowserAddressSuggestions(context: context).items
            guard !items.isEmpty else { return false }
            model.addressHighlight = compactHighlight(model.addressHighlight, moving: command == #selector(NSResponder.moveDown) ? 1 : -1, count: items.count)
            return true
        case #selector(NSResponder.insertNewline):
            // The highlighted suggestion, else what was typed: an address or a search.
            let items = BrowserAddressSuggestions(context: context).items
            let taken = model.addressHighlight.flatMap { items.indices.contains($0) ? items[$0] : nil }
                .map { BrowserAddressSuggestions.open($0, in: controls, context: context) } ?? controls.submitAddress()
            if taken { release() }
            return true
        case #selector(NSResponder.cancelOperation):
            release()
            return true
        default: return false
        }
    }

    // MARK: Places

    /// The field stands on the selected tab, and goes where it goes.
    private func placeField() {
        showReload()
        guard let place else { return }
        let tab = convert(place, from: tabs), tall = ceil(field.fittingSize.height)
        cover.frame = tab
        cover.radius = tab.height / 2
        lead.frame = NSRect(x: tab.minX + 10, y: tab.midY - 8, width: 16, height: 16)
        bookmark.frame = NSRect(x: tab.maxX - CompactTabMetrics.buttons(1), y: tab.midY - 11, width: 22, height: 22)
        reload.frame = NSRect(x: tab.maxX - CompactTabMetrics.buttons(bookmarkable ? 2 : 1), y: tab.midY - 11, width: 22, height: 22)
        field.frame = NSRect(x: tab.minX + 34, y: tab.midY - tall / 2, width: max(0, tab.width - 34 - 12), height: tall)
    }

    isolated deinit { observing.forEach { $0.end() } }
}

/// A plain field that says when the keyboard leaves it.
final class AddressField: NSTextField {
    var ended: () -> Void = {}
    init() {
        super.init(frame: .zero)
        font = .systemFont(ofSize: 15)
        isBordered = false
        drawsBackground = false
        focusRingType = .none
        usesSingleLineMode = true
        cell?.isScrollable = true
        cell?.wraps = false
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func textDidEndEditing(_ notification: Notification) { super.textDidEndEditing(notification); ended() }
}
