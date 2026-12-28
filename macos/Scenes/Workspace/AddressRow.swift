import AppKit

/// The row over a web page: Back and Forward, the address in a pill, and the page's own buttons. At rest the pill shows the site
/// and its icon, centred; pressed, it is a field over them that searches or goes to an address, its suggestions hung under the row
/// by the pane (`AddressSuggestionList`).
final class AddressRow: NSView, NSTextFieldDelegate {
    private let context: WorkspaceContext
    private let model: SessionWorkspaceViewModel
    private lazy var back = BarButton(String(localized: "Back"), symbol: "chevron.left") { [context] in context.activePage?.controls.back() }
    private lazy var forward = BarButton(String(localized: "Forward"), symbol: "chevron.right") { [context] in context.activePage?.controls.forward() }
    private lazy var bookmark = BarButton(String(localized: "Add Bookmark"), symbol: "star", identifier: "bookmark-page") { [context] in
        guard let page = context.activePage, !page.controls.isBlank else { return }
        context.bookmarks?.toggle(url: page.url, title: page.title)
    }
    private lazy var outside = BarButton(String(localized: "Open in Browser"), symbol: "arrow.up.forward.square", identifier: "open-in-browser") { [context] in
        if let page = context.activePage, let url = safeWebURL(page.url) { NSWorkspace.shared.open(url) }
    }
    private lazy var navigation = BarCluster([back, forward])
    private lazy var actions = BarCluster([bookmark, outside])
    private let pill = BarCapsule()
    private let ring = PaintedView()
    private let site = SiteLabel()
    private let lead = NSImageView()
    let field = AddressField()
    private lazy var reload = GlyphButton("arrow.clockwise", size: 15, weight: .regular, side: 22, label: String(localized: "Reload Page")) { [context] in
        context.activePage?.controls.toggleLoading()
    }
    private lazy var speaker = GlyphButton("speaker.wave.2.fill", size: 13, weight: .regular, side: 22, label: "", identifier: "mute-tab") { [context] in
        context.activePage?.controls.toggleMute()
    }
    private var hovering = false { didSet { showReload() } }
    /// The page whose address the field is typed into: another page's tab taking its place ends that one's editing, not its own.
    private weak var edited: BrowserPage?
    private var observing: [Observing] = []

    init(context: WorkspaceContext, model: SessionWorkspaceViewModel) {
        self.context = context
        self.model = model
        super.init(frame: .zero)
        ring.border = Theme.palette.accent.nsColor.withAlphaComponent(0.6)
        ring.thick = 3
        lead.imageScaling = .scaleProportionallyDown
        lead.setAccessibilityElement(false)
        field.placeholderString = String(localized: "Search or enter website name")
        field.setAccessibilityLabel(String(localized: "Search or enter website name"))
        field.delegate = self
        field.ended = { [weak self] in self?.endedEditing() }
        site.press = { [context] in context.activePage?.controls.setEditingAddress(true) }
        [navigation, pill, ring, site, lead, field, speaker, reload, actions].forEach(addSubview)
        pill.addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
        observing = [
            // Taking and letting go of the field sets the models, so it is done outside what is watched.
            Observing(reading: { [weak self] in self?.show() }) { [weak self] in if let shown = $0 { self?.edit(shown) } },
            Observing(changed: { BrowserAddressSuggestions(context: context).items.map(\.id) }) { _ in if model.addressHighlight != nil { model.addressHighlight = nil } },
        ]
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    private var controls: BrowserControlsViewModel? { context.activePage?.controls }
    private var loading = false, blank = true

    private struct Shown { let page: BrowserPage?, address: String, editing: Bool }
    private func show() -> Shown {
        let page = context.activePage, controls = page?.controls
        blank = controls?.isBlank ?? true
        loading = controls?.loading == true
        back.show(String(localized: "Back"), symbol: "chevron.left", enabled: controls?.canGoBack == true)
        forward.show(String(localized: "Forward"), symbol: "chevron.right", enabled: controls?.canGoForward == true)
        let marked = !blank && page.map { context.bookmarks?.contains($0.url) == true } == true
        bookmark.show(marked ? String(localized: "Remove Bookmark") : String(localized: "Add Bookmark"), symbol: marked ? "star.fill" : "star",
                      enabled: !blank && page.map { context.bookmarks?.canBookmark($0.url) == true } == true,
                      hint: marked ? String(localized: "Remove this page from your bookmarks") : String(localized: "Bookmark this page"),
                      tint: marked ? Theme.palette.accent.nsColor : nil)
        outside.show(String(localized: "Open in Browser"), symbol: "arrow.up.forward.square", enabled: !blank && page.flatMap { safeWebURL($0.url) } != nil,
                     hint: String(localized: "Open this page in your default browser"))

        let hosted = page.map { FaviconStore.host(of: $0.url) != nil } == true
        let icon = hosted ? page.flatMap { FaviconStore.shared.image(forURL: $0.url) } ?? Self.symbol("globe") : nil
        let words = blank ? "" : page.map { PaneTabStrip.displayHost($0.url) ?? ($0.title.isEmpty ? $0.url : $0.title) } ?? ""
        site.show(words, icon: icon, hint: page?.url)
        // The magnifying glass where there is no site to show an icon of.
        lead.image = icon ?? Self.symbol("magnifyingglass")
        let sound: Bool? = controls?.muted == true ? true : controls?.playingAudio == true ? false : nil
        speaker.isHidden = sound == nil
        if let muted = sound {
            let words = muted ? String(localized: "Unmute this tab") : String(localized: "Mute this tab")
            speaker.image = Self.symbol(muted ? "speaker.slash.fill" : "speaker.wave.2.fill", size: 13)
            speaker.toolTip = words
            speaker.describe(words, identifier: "mute-tab")
        }
        showReload()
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
        reload.isHidden = blank
        // Drawn clear, it is still there to VoiceOver.
        reload.alphaValue = hovering || loading ? 1 : 0
    }

    // MARK: Editing

    private var isEditing: Bool { edited != nil }

    private func take(_ page: BrowserPage?) {
        // Not in a window yet: taken as it comes into one.
        guard edited == nil, let page, let window else { return }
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
        ring.isHidden = !isEditing
        site.isHidden = isEditing
        needsLayout = true
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Made because the address was asked for: the field takes the keyboard once it can.
        if window != nil { DispatchQueue.main.async { [weak self] in if let self, self.window != nil { edit(show()) } } }
    }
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

    override func layout() {
        super.layout()
        let height = CompactTabMetrics.pillHeight, y = (bounds.height - height) / 2, side: CGFloat = 12, gap: CGFloat = 8
        let first = navigation.intrinsicContentSize.width, last = actions.intrinsicContentSize.width
        navigation.frame = NSRect(x: side, y: y, width: first, height: height)
        actions.frame = NSRect(x: bounds.width - side - last, y: y, width: last, height: height)
        pill.frame = NSRect(x: navigation.frame.maxX + gap, y: y, width: max(0, actions.frame.minX - navigation.frame.maxX - 2 * gap), height: height)
        ring.frame = pill.frame.insetBy(dx: 1, dy: 1)
        ring.radius = ring.frame.height / 2
        let inside = pill.frame.insetBy(dx: CompactTabMetrics.pillInset + CompactTabMetrics.tabPadding, dy: CompactTabMetrics.pillInset)
        func button(_ view: NSView, before x: CGFloat) -> CGFloat {
            guard !view.isHidden else { return x }
            view.frame = NSRect(x: x - 22, y: inside.midY - 11, width: 22, height: 22)
            return x - 22
        }
        let trailing = button(reload, before: button(speaker, before: inside.maxX))
        let slot = CompactTabMetrics.closeSlotWidth
        lead.frame = NSRect(x: inside.minX + (slot - 16) / 2, y: inside.midY - 8, width: 16, height: 16)
        // The site is centred in the pill; the field runs from its icon to the buttons.
        let margin = max(slot, inside.maxX - trailing) + 4
        site.frame = NSRect(x: inside.minX + margin, y: inside.minY, width: max(0, inside.width - 2 * margin), height: inside.height)
        let tall = ceil(field.fittingSize.height)
        field.frame = NSRect(x: inside.minX + slot + 4, y: inside.midY - tall / 2, width: max(0, trailing - inside.minX - slot - 8), height: tall)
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

/// The site at rest, its icon and host centred, to press to type.
private final class SiteLabel: NSButton {
    var press: () -> Void = {}
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")

    init() {
        super.init(frame: .zero)
        title = ""
        isBordered = false
        imagePosition = .noImage
        refusesFirstResponder = true
        label.font = .systemFont(ofSize: 15)
        label.lineBreakMode = .byTruncatingMiddle
        icon.imageScaling = .scaleProportionallyDown
        icon.contentTintColor = .secondaryLabelColor
        [icon, label].forEach { $0.setAccessibilityElement(false); addSubview($0) }
        target = self
        action = #selector(pressed)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    @objc private func pressed() { press() }

    func show(_ words: String, icon: NSImage?, hint: String?) {
        let shown = words.isEmpty ? String(localized: "Search or enter website name") : words
        self.icon.image = icon
        label.stringValue = shown
        label.textColor = words.isEmpty ? Theme.palette.textTertiary.nsColor : .labelColor
        toolTip = hint
        describe(shown)
        setAccessibilityHelp(String(localized: "Edit"))
        needsLayout = true
    }
    override func layout() {
        super.layout()
        let size = label.fittingSize, lead: CGFloat = icon.image == nil ? 0 : 22
        let width = min(ceil(size.width), max(0, bounds.width - lead)), x = (bounds.width - lead - width) / 2
        icon.frame = NSRect(x: x, y: bounds.midY - 8, width: lead == 0 ? 0 : 16, height: 16)
        label.frame = NSRect(x: x + lead, y: bounds.midY - ceil(size.height) / 2, width: width, height: ceil(size.height))
    }
}
