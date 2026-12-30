import AppKit

/// A page on the pane's surface that scrolls once it is taller than the pane. AppKit watches what `place` reads from
/// the models, since it runs in `layout()`.
class ScrolledPage: PaintedView {
    private final class Page: NSView { override var isFlipped: Bool { true } }
    let page: NSView = Page()
    private let scroll = NSScrollView()

    init() {
        super.init(.windowBackgroundColor)
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.automaticallyAdjustsContentInsets = false
        scroll.documentView = page
        scroll.fill(self)
    }

    override func layout() {
        super.layout()
        let size = scroll.contentSize
        let tall = place(in: size)
        page.setFrameSize(NSSize(width: size.width, height: max(tall, size.height)))
        scroll.verticalScrollElasticity = tall > size.height ? .automatic : .none
    }

    /// Lays the page out for a pane of `size`, and says how tall it is.
    func place(in size: NSSize) -> CGFloat { 0 }
}

private extension NSTextField {
    var lineHeight: CGFloat { ceil(intrinsicContentSize.height) }
}

/// A tool the pane can open, for voice control to name.
struct StartPageTool: Identifiable {
    let id: String
    let perform: () -> Void
}

/// What a new web page shows until it loads one: the favorites, then this session's own pages, newest first, a quiet row each. Another
/// session's browsing is never shown here, and the worktree's files are not: a web tab is for the web. A click loads the page in this tab.
/// With neither, it says so as every empty tab does (`PaneNote`).
final class BrowserWebStart: ScrolledPage {
    private let context: WorkspaceContext
    private let controls: BrowserControlsViewModel
    private var showingAllFavorites = false
    private let favorites = StartPageSection(String(localized: "Favorites"))
    private let history = StartPageSection(String(localized: "History"))
    private let nothing = PaneNote(symbol: PaneKind.web.symbol, title: String(localized: "No page open"), hint: String(localized: "Search, or enter an address above."))
    private lazy var more = PressButton("") { [weak self] in
        self?.showingAllFavorites.toggle()
        self?.needsLayout = true
    }

    /// The rows of a section, of however many there are.
    static let rows = 8

    init(context: WorkspaceContext, controls: BrowserControlsViewModel) {
        self.context = context
        self.controls = controls
        super.init()
        more.isBordered = false
        more.font = .systemFont(ofSize: 12)
        more.contentTintColor = .secondaryLabelColor
        [nothing, favorites, history, more].forEach(page.addSubview)
    }

    override func place(in size: NSSize) -> CGFloat {
        let marks = context.bookmarks?.bookmarks ?? []
        // This session's pages without the favorites, so nothing shows twice.
        let marked = Set(marks.map(\.url))
        let recent = context.history.reversed().filter { !marked.contains($0.url) }.prefix(Self.rows)
        nothing.isHidden = !(marks.isEmpty && recent.isEmpty)
        favorites.isHidden = marks.isEmpty
        history.isHidden = recent.isEmpty
        more.isHidden = marks.count <= Self.rows
        guard nothing.isHidden else {
            nothing.frame = NSRect(origin: .zero, size: size)
            return 0
        }
        // A row's words stand as far in as the pane's own bars do.
        let side: CGFloat = 12, width = min(680, max(0, size.width - 2 * side)), left = (size.width - width) / 2
        var top: CGFloat = 20
        if !marks.isEmpty {
            favorites.show((showingAllFavorites ? marks : Array(marks.prefix(Self.rows))).map { mark in
                .init(url: mark.url, title: mark.title, open: { [weak self] in self?.open(mark.url) },
                      remove: { [context] in context.bookmarks?.remove(url: mark.url) })
            })
            let height = favorites.place(width: width)
            favorites.frame = NSRect(x: left, y: top, width: width, height: height)
            more.title = showingAllFavorites ? String(localized: "Show Less") : String(localized: "Show More")
            more.describe(more.title, identifier: "toggle-all-bookmarks")
            let button = more.fittingSize
            more.frame = NSRect(x: left + width - 10 - button.width, y: top + (StartPageSection.head - button.height) / 2, width: button.width, height: button.height)
            top += height + 20
        }
        if !recent.isEmpty {
            history.show(recent.map { visit in .init(url: visit.url, title: visit.title, open: { [weak self] in self?.open(visit.url) }) })
            let height = history.place(width: width)
            history.frame = NSRect(x: left, y: top, width: width, height: height)
            top += height + 20
        }
        return top
    }

    private func open(_ url: String) {
        // Not typed: end editing first, or the address bar treats the URL as text to suggest for.
        controls.setEditingAddress(false)
        controls.address = url
        controls.submitAddress()
    }
}

/// A heading over rows.
private final class StartPageSection: NSView {
    static let head: CGFloat = 24, row: CGFloat = 34
    private let heading: NSTextField
    private var rows: [StartPageRow] = []
    override var isFlipped: Bool { true }

    init(_ title: String) {
        heading = .line(title, font: .systemFont(ofSize: 12, weight: .semibold), color: .secondaryLabelColor)
        super.init(frame: .zero)
        addSubview(heading)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(title)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ pages: [StartPageRow.Page]) {
        var kept = Dictionary(rows.map { ($0.shown.url, $0) }, uniquingKeysWith: { first, _ in first })
        let last = rows
        rows = pages.map { page in
            guard let row = kept.removeValue(forKey: page.url) else { return StartPageRow(page) }
            row.shown = page
            return row
        }
        for row in last where !rows.contains(where: { $0 === row }) { row.removeFromSuperview() }
        for row in rows where row.superview !== self { addSubview(row) }
    }

    /// Lays the rows out, and says how tall the section is.
    func place(width: CGFloat) -> CGFloat {
        let tall = heading.lineHeight
        heading.frame = NSRect(x: 10, y: (Self.head - tall) / 2, width: max(0, width - 20), height: tall)
        for (index, row) in rows.enumerated() { row.frame = NSRect(x: 0, y: Self.head + CGFloat(index) * Self.row, width: width, height: Self.row) }
        return Self.head + CGFloat(rows.count) * Self.row
    }
}

/// A page to open: its icon, its title and, quiet at the end, where it is.
private final class StartPageRow: HoverTile {
    struct Page {
        let url: String
        let title: String
        let open: () -> Void
        /// Set for a bookmark, which can be removed from its context menu.
        var remove: (() -> Void)?
    }
    var shown: Page { didSet { show() } }
    private let icon = NSImageView()
    private let name = NSTextField.line("", font: .systemFont(ofSize: 14), color: .labelColor)
    private let place = NSTextField.line("", font: .systemFont(ofSize: 12), color: .secondaryLabelColor)

    init(_ page: Page) {
        shown = page
        super.init(radius: 8)
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.wantsLayer = true
        icon.layer?.masksToBounds = true
        icon.layer?.cornerRadius = 3
        for part in [icon, name, place] as [NSView] {
            part.setAccessibilityElement(false)
            addSubview(part)
        }
        show()
    }

    private func show() {
        let url = URL(string: shown.url), host = url?.host.map { $0.hasPrefix("www.") ? String($0.dropFirst(4)) : $0 }
        let at = host.map { host in url?.port.map { "\(host):\($0)" } ?? host } ?? shown.url
        name.stringValue = shown.title.isEmpty ? at : shown.title
        place.stringValue = name.stringValue == at ? "" : at
        toolTip = shown.url
        describe(name.stringValue)
        if shown.remove == nil { menu = nil } else if menu == nil {
            menu = NSMenu()
            menu?.addItem(withTitle: String(localized: "Remove Bookmark"), action: #selector(removeBookmark), keyEquivalent: "").target = self
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let side: CGFloat = 16, inset: CGFloat = 10, start = inset + side + inset, room = max(0, bounds.width - start - inset)
        icon.frame = NSRect(x: inset, y: (bounds.height - side) / 2, width: side, height: side)
        // The title keeps the most of a narrow row.
        let at = place.stringValue.isEmpty ? 0 : min(ceil(place.fittingSize.width), room * 0.4)
        place.frame = NSRect(x: bounds.width - inset - at, y: (bounds.height - place.lineHeight) / 2, width: at, height: place.lineHeight)
        name.frame = NSRect(x: start, y: (bounds.height - name.lineHeight) / 2, width: max(0, room - (at > 0 ? at + 12 : 0)), height: name.lineHeight)
        let image = FaviconStore.shared.image(forURL: shown.url), next = image ?? Self.globe
        guard icon.image !== next else { return }
        icon.image = next
        icon.contentTintColor = image == nil ? .secondaryLabelColor : nil
    }

    private static let globe = NSImage(systemSymbolName: "globe", accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 14, weight: .regular))

    override func press() { shown.open() }
    @objc private func removeBookmark() { shown.remove?() }
}
