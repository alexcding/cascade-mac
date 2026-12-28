import AppKit

/// What the address field offers, hung under the row over the page: no larger than its rows, so the page under it takes its clicks.
/// Headings are not rows: the highlight counts items alone.
final class AddressSuggestionList: NSView {
    private let context: WorkspaceContext
    private let model: SessionWorkspaceViewModel
    private let panel = PaintedView(.windowBackgroundColor)
    private var headings: [(label: NSTextField, before: Int)] = []
    private var rows: [Row] = []
    private var items: [AddressSuggestion] = []
    private var observing: Observing?
    /// Told as its height changes.
    var resized: () -> Void = {}
    private(set) var height: CGFloat = 0
    private static let inset: CGFloat = 8, spacing: CGFloat = 2

    init(context: WorkspaceContext, model: SessionWorkspaceViewModel) {
        self.context = context
        self.model = model
        super.init(frame: .zero)
        panel.radius = 18
        panel.border = Theme.palette.border.nsColor
        panel.layer?.cornerCurve = .continuous
        panel.fill(self)
        wantsLayer = true
        layer?.shadowOpacity = 0.18
        layer?.shadowRadius = 14
        layer?.shadowOffset = CGSize(width: 0, height: -6)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(String(localized: "Address suggestions"))
        isHidden = true
        observing = Observing { [weak self] in self?.update() }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }

    private func update() {
        let next = context.activePage?.controls.editingAddress == true ? BrowserAddressSuggestions(context: context).items : []
        if next != items {
            items = next
            (rows + headings.map(\.label)).forEach { $0.removeFromSuperview() }
            rows = items.map { item in Row(item) { [weak self] in self?.pick(item) } }
            headings = items.indices.compactMap { index in
                guard let words = items[index].heading, index == 0 || items[index - 1].heading != words else { return nil }
                let label = NSTextField(labelWithString: words)
                label.font = .systemFont(ofSize: 12, weight: .semibold)
                label.textColor = Theme.palette.textTertiary.nsColor
                return (label, index)
            }
            (rows + headings.map(\.label)).forEach(addSubview)
            isHidden = items.isEmpty
            height = place(width: bounds.width)
            resized()
        }
        for (index, row) in rows.enumerated() { row.show(highlighted: model.addressHighlight == index) }
    }

    private func pick(_ item: AddressSuggestion) {
        guard let controls = context.activePage?.controls else { return }
        if BrowserAddressSuggestions.open(item, in: controls, context: context) { controls.setEditingAddress(false) }
    }

    /// Places the rows for `width`, and says how tall they stand.
    private func place(width: CGFloat) -> CGFloat {
        guard !items.isEmpty else { return 0 }
        var y = Self.inset
        for (index, row) in rows.enumerated() {
            if index > 0 { y += Self.spacing }
            if let label = headings.first(where: { $0.before == index })?.label {
                let size = label.fittingSize
                y += index == 0 ? 4 : 8
                label.frame = NSRect(x: Self.inset + 10, y: y, width: max(0, width - 2 * Self.inset - 20), height: ceil(size.height))
                y += ceil(size.height) + 2 + Self.spacing
            }
            row.frame = NSRect(x: Self.inset, y: y, width: max(0, width - 2 * Self.inset), height: Row.height)
            y += Row.height
        }
        return y + Self.inset
    }
    override func layout() { super.layout(); _ = place(width: bounds.width) }

    isolated deinit { observing?.end() }

    final class Row: NSButton {
        private let press: () -> Void
        private let plate = PaintedView()
        private let tile = PaintedView()
        private let icon = NSImageView()
        private let name: NSTextField, detail: NSTextField
        private let item: AddressSuggestion
        static let height: CGFloat = 44

        init(_ item: AddressSuggestion, press: @escaping () -> Void) {
            self.item = item
            self.press = press
            name = NSTextField(labelWithString: item.title)
            detail = NSTextField(labelWithString: item.isSearch || item.detail == item.title ? "" : item.detail)
            super.init(frame: .zero)
            title = ""
            isBordered = false
            imagePosition = .noImage
            // The field keeps the keyboard while a row is pressed: losing it takes the list away.
            refusesFirstResponder = true
            plate.radius = 10
            tile.radius = 7
            name.font = .systemFont(ofSize: 15)
            name.lineBreakMode = .byTruncatingTail
            detail.font = .systemFont(ofSize: 12)
            detail.textColor = Theme.palette.textTertiary.nsColor
            detail.lineBreakMode = .byTruncatingHead
            icon.imageScaling = .scaleProportionallyUpOrDown
            [icon, name, detail].forEach { $0.setAccessibilityElement(false) }
            [plate, tile, icon, name, detail].forEach(addSubview)
            describe([item.title, detail.stringValue].filter { !$0.isEmpty }.joined(separator: ", "))
            target = self
            action = #selector(pressed)
        }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
        @objc private func pressed() { press() }

        func show(highlighted: Bool) {
            plate.color = highlighted ? Theme.palette.accentBackground.nsColor : nil
            // A site's icon comes when it has loaded, a symbol on a tile standing in for one.
            let picture: NSImage? = item.isSearch ? nil : item.kind == .file
                ? FileIconStore.shared.image(forFile: item.title, light: !effectiveAppearance.isDark) : FaviconStore.shared.image(forURL: item.url)
            let symbol = item.isSearch ? "magnifyingglass" : item.kind == .file ? "doc.text" : "globe"
            icon.image = picture ?? NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 14, weight: .medium))
            icon.imageScaling = picture == nil ? .scaleNone : .scaleProportionallyUpOrDown
            icon.contentTintColor = Theme.palette.textSecondary.nsColor
            tile.color = picture == nil && (item.isSearch || item.kind == .file) ? Theme.palette.surfaceHover.nsColor : nil
        }
        override func layout() {
            super.layout()
            plate.frame = bounds
            tile.frame = NSRect(x: 10, y: (bounds.height - 28) / 2, width: 28, height: 28)
            icon.frame = item.kind == .file ? tile.frame.insetBy(dx: 3, dy: 3) : tile.frame
            let x = tile.frame.maxX + 10, width = max(0, bounds.width - x - 10)
            let tall = ceil(name.fittingSize.height), low = detail.stringValue.isEmpty ? 0 : ceil(detail.fittingSize.height) + 1
            let top = (bounds.height - tall - low) / 2
            name.frame = NSRect(x: x, y: top, width: width, height: tall)
            detail.frame = NSRect(x: x, y: top + tall + 1, width: width, height: max(0, low - 1))
        }
    }
}
