import AppKit

/// The row over a paired Mac's page: Back and Forward, and its address, typed here and gone to there. The same row takes the
/// address of a page to open there (`RemoteTerminalModel.newPage`).
final class RemoteAddressRow: NSView, NSTextFieldDelegate {
    private let model: RemoteTerminalModel
    private lazy var back = BarButton(String(localized: "Back"), symbol: "chevron.left", identifier: "remote-back") { [model] in model.go("back") }
    private lazy var forward = BarButton(String(localized: "Forward"), symbol: "chevron.right", identifier: "remote-forward") { [model] in model.go("forward") }
    private lazy var navigation = BarCluster([back, forward])
    private let pill = BarCapsule()
    let field = AddressField()
    private lazy var reload = GlyphButton("arrow.clockwise", size: 15, weight: .regular, side: 22, label: String(localized: "Reload Page")) { [weak self] in self?.reloadOrStop() }
    private var loading = false, editing = false, asked = false
    /// The tab the field is of: what is typed for one is not the next one's.
    private var tab: String?
    private var observing: Observing?

    init(model: RemoteTerminalModel) {
        self.model = model
        super.init(frame: .zero)
        field.placeholderString = String(localized: "Search or enter website name")
        field.setAccessibilityLabel(String(localized: "Search or enter website name"))
        field.setAccessibilityIdentifier("remote-address")
        field.delegate = self
        field.ended = { [weak self] in self?.ended() }
        reload.contentTintColor = Theme.palette.textSecondary.nsColor
        [navigation, pill, field, reload].forEach(addSubview)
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
        let page = model.newPage ? nil : model.browser.page
        back.show(String(localized: "Back"), symbol: "chevron.left", enabled: page?.back == true)
        forward.show(String(localized: "Forward"), symbol: "chevron.right", enabled: page?.forward == true)
        loading = page?.loading == true
        let words = loading ? String(localized: "Stop") : String(localized: "Reload Page")
        reload.image = NSImage(systemSymbolName: loading ? "xmark" : "arrow.clockwise", accessibilityDescription: words)?.withSymbolConfiguration(.init(pointSize: 15, weight: .regular))
        reload.toolTip = words
        reload.describe(words)
        reload.isHidden = page == nil
        field.isEnabled = !model.openingTab
        // What is being typed is the person's, whatever the page does meanwhile.
        if !editing, !model.newPage, field.stringValue != page?.address ?? "" { field.stringValue = page?.address ?? "" }
        if model.newPage != asked {
            asked = model.newPage
            if asked {
                field.stringValue = ""
                // Once it is in the window: the row may have been made for this.
                DispatchQueue.main.async { [weak self] in if let self, model.newPage { window?.makeFirstResponder(field) } }
            }
        }
        needsLayout = true
    }

    /// Ends the edit with none of it kept, wherever the keyboard goes next.
    private func abandon() {
        editing = false
        field.abortEditing()
        window?.makeFirstResponder(nil)
    }

    private func reloadOrStop() { model.go(loading ? "stop" : "reload") }

    func controlTextDidBeginEditing(_ notification: Notification) { editing = true }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
        switch command {
        case #selector(NSResponder.insertNewline):
            let typed = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !typed.isEmpty else { return true }
            // Read there, as that Mac's own field reads it. A page not opened keeps what was typed, to be put right.
            if model.newPage { model.openTab("page", address: typed) } else { model.go("address", address: typed); window?.makeFirstResponder(nil) }
            return true
        case #selector(NSResponder.cancelOperation):
            model.setNewPage(false)
            window?.makeFirstResponder(nil)
            return true
        default: return false
        }
    }
    private func ended() {
        editing = false
        // Left with nothing typed, there is no page to open. While it is being opened the field is only off.
        if model.newPage, !model.openingTab, field.stringValue.isEmpty { model.setNewPage(false) }
        DispatchQueue.main.async { [weak self] in self?.update() }
    }

    override func layout() {
        super.layout()
        let height = CompactTabMetrics.pillHeight, y = (bounds.height - height) / 2, side: CGFloat = 12, gap: CGFloat = 8
        navigation.frame = NSRect(x: side, y: y, width: navigation.intrinsicContentSize.width, height: height)
        pill.frame = NSRect(x: navigation.frame.maxX + gap, y: y, width: max(0, bounds.width - side - navigation.frame.maxX - gap), height: height)
        let inside = pill.frame.insetBy(dx: CompactTabMetrics.pillInset + CompactTabMetrics.tabPadding, dy: CompactTabMetrics.pillInset)
        reload.frame = NSRect(x: inside.maxX - 22, y: inside.midY - 11, width: 22, height: 22)
        let tall = ceil(field.fittingSize.height)
        field.frame = NSRect(x: inside.minX + 4, y: inside.midY - tall / 2, width: max(0, reload.frame.minX - inside.minX - 12), height: tall)
    }
}

extension RemoteTerminalModel {
    /// What the "+" after its tabs lists, in the order this Mac's own strip has. One a newer Mac names that this Cascade does not know is left out.
    var newTabKinds: [PaneKind] { PaneKind.allCases.filter { tabKinds.contains($0.tool?.rawValue ?? "page") } }
    func newTab(_ kind: PaneKind) {
        if let tool = kind.tool { openTab(tool.rawValue) } else { setNewPage(true) }
    }
}
