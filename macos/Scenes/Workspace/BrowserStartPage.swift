import AppKit

/// What a new tab shows in place of a web view: a grid of cards in the middle of the pane, two
/// across, for what the tab can become, each with a line on what it is for. A tool picked opens in
/// this tab's place; Web Page makes the tab a web page.
final class BrowserStartPage: ScrolledPage {
    private let choices: () -> [CompactTabNewItem]
    private var cards: [StartPageCard] = []

    static let cardWidth: CGFloat = 176, spacing: CGFloat = 10

    init(choices: @escaping () -> [CompactTabNewItem]) {
        self.choices = choices
        super.init()
        page.setAccessibilityElement(true)
        page.setAccessibilityRole(.group)
        page.setAccessibilityLabel(String(localized: "New Tab"))
    }

    override func place(in size: NSSize) -> CGFloat {
        let choices = choices()
        if choices.map(\.id) != cards.map(\.choice.id) {
            cards.forEach { $0.removeFromSuperview() }
            cards = choices.map(StartPageCard.init)
            cards.forEach(page.addSubview)
        } else {
            zip(cards, choices).forEach { $0.choice = $1 }
        }
        let width = min(Self.cardWidth, max(0, (size.width - 32 - Self.spacing) / 2)), height = StartPageCard.height
        let rows = CGFloat((cards.count + 1) / 2)
        let tall = rows * height + max(0, rows - 1) * Self.spacing + 32
        let left = (size.width - 2 * width - Self.spacing) / 2, top = max(0, (size.height - tall) / 2) + 16
        for (index, card) in cards.enumerated() {
            card.frame = NSRect(x: left + CGFloat(index % 2) * (width + Self.spacing), y: top + CGFloat(index / 2) * (height + Self.spacing),
                                width: width, height: height)
        }
        return tall
    }
}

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

private func label(_ font: NSFont, _ color: NSColor, lines: Int = 1) -> NSTextField {
    let label = lines == 1 ? NSTextField(labelWithString: "") : NSTextField(wrappingLabelWithString: "")
    label.font = font
    label.textColor = color
    label.isSelectable = false
    label.maximumNumberOfLines = lines
    if lines == 1 { label.lineBreakMode = .byTruncatingTail } else { label.cell?.truncatesLastVisibleLine = true }
    return label
}

private extension NSTextField {
    var lineHeight: CGFloat { ceil(intrinsicContentSize.height) }
    func height(for width: CGFloat) -> CGFloat {
        ceil(cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: .greatestFiniteMagnitude)).height ?? 0)
    }
}

/// One thing a new tab can become: its icon over its name and what it is for, filled under the pointer.
private final class StartPageCard: HoverTile {
    var choice: CompactTabNewItem { didSet { show() } }
    private let icon = NSImageView()
    private let name = label(.systemFont(ofSize: 13, weight: .medium), .labelColor)
    private let detail = label(.systemFont(ofSize: 11), Theme.palette.textTertiary.nsColor, lines: 2)

    /// Room for a description on two lines, which a narrow pane or a longer language needs.
    static let height: CGFloat = 108

    init(choice: CompactTabNewItem) {
        self.choice = choice
        super.init(radius: 12, border: Theme.palette.border.nsColor)
        icon.symbolConfiguration = .init(pointSize: 17, weight: .regular)
        icon.imageAlignment = .alignLeft
        for part in [icon, name, detail] as [NSView] {
            part.setAccessibilityElement(false)
            addSubview(part)
        }
        show()
        hover(false)
    }

    private func show() {
        icon.image = NSImage(systemSymbolName: choice.symbol, accessibilityDescription: nil)
        name.stringValue = choice.title
        detail.stringValue = choice.detail
        describe([choice.title, choice.detail].filter { !$0.isEmpty }.joined(separator: ", "), identifier: "start-tool-\(choice.id)")
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let width = max(0, bounds.width - 28)
        icon.frame = NSRect(x: 14, y: 14, width: width, height: 22)
        let detailHeight = detail.height(for: width)
        detail.frame = NSRect(x: 14, y: bounds.height - 14 - detailHeight, width: width, height: detailHeight)
        name.frame = NSRect(x: 14, y: detail.frame.minY - 2 - name.lineHeight, width: width, height: name.lineHeight)
    }

    override func hover(_ on: Bool) {
        super.hover(on)
        icon.contentTintColor = on ? .labelColor : Theme.palette.textSecondary.nsColor
    }
    override func press() { choice.action() }
}

/// Something a blank tab can open in its place.
struct StartPageTool: Identifiable {
    let id: String
    let title: String
    /// A few words on what it is for.
    let detail: String
    let symbol: String
    let perform: () -> Void
}

/// What a tab made a web page shows until it loads one: the favorites as icon tiles, then this
/// session's own pages, newest first. Another session's browsing is never shown here, and the
/// worktree's files are not: a web tab is for the web. Clicking a tile loads it in this tab.
final class BrowserWebStart: ScrolledPage {
    private let context: WorkspaceContext
    private let controls: BrowserControlsViewModel
    private var showingAllFavorites = false
    private let favorites = StartPageSection(String(localized: "Favorites"))
    private let history = StartPageSection(String(localized: "History"))
    private let emptyTitle = label(.systemFont(ofSize: 13, weight: .semibold), Theme.palette.textSecondary.nsColor, lines: 0)
    private let emptyHint = label(.systemFont(ofSize: 12), Theme.palette.textTertiary.nsColor, lines: 0)
    private lazy var more = PressButton("") { [weak self] in
        self?.showingAllFavorites.toggle()
        self?.needsLayout = true
    }

    /// Tiles fold to `tileRows` rows of however many the pane's width fits.
    static let tileRows = 2
    static let pagePadding: CGFloat = 24
    static let columnWidth: CGFloat = 680

    init(context: WorkspaceContext, controls: BrowserControlsViewModel) {
        self.context = context
        self.controls = controls
        super.init()
        emptyTitle.stringValue = String(localized: "No favorites or history yet")
        emptyHint.stringValue = String(localized: "Pages you bookmark or visit in this session appear here.")
        [emptyTitle, emptyHint].forEach { $0.alignment = .center }
        more.isBordered = false
        more.contentTintColor = .linkColor
        [emptyTitle, emptyHint, favorites, history, more].forEach(page.addSubview)
    }

    override func place(in size: NSSize) -> CGFloat {
        let marks = context.bookmarks?.bookmarks ?? []
        let width = min(Self.columnWidth, max(0, size.width - 2 * Self.pagePadding)), left = (size.width - width) / 2
        let folded = StartPageSection.columns(in: width) * Self.tileRows
        // This session's pages without the favorites, so nothing shows twice.
        let marked = Set(marks.map(\.url))
        let recent = context.history.reversed().filter { !marked.contains($0.url) }.prefix(folded)

        let empty = marks.isEmpty && recent.isEmpty
        [emptyTitle, emptyHint].forEach { $0.isHidden = !empty }
        favorites.isHidden = marks.isEmpty
        history.isHidden = recent.isEmpty
        more.isHidden = marks.count <= folded
        if empty {
            let title = emptyTitle.height(for: width), hint = emptyHint.height(for: width)
            emptyTitle.frame = NSRect(x: left, y: 48, width: width, height: title)
            emptyHint.frame = NSRect(x: left, y: 53 + title, width: width, height: hint)
            return 53 + title + hint
        }
        var top = Self.pagePadding
        if !marks.isEmpty {
            favorites.show((showingAllFavorites ? marks : Array(marks.prefix(folded))).map { mark in
                .init(url: mark.url, title: mark.title, open: { [weak self] in self?.open(mark.url) },
                      remove: { [context] in context.bookmarks?.remove(url: mark.url) })
            })
            let height = favorites.place(width: width)
            favorites.frame = NSRect(x: left, y: top, width: width, height: height)
            more.title = showingAllFavorites ? String(localized: "Show Less") : String(localized: "Show More")
            more.describe(more.title, identifier: "toggle-all-bookmarks")
            let button = more.fittingSize
            more.frame = NSRect(x: left + width - button.width, y: top, width: button.width, height: button.height)
            top += height + 12
        }
        if !recent.isEmpty {
            if !marks.isEmpty { top += 16 }
            history.show(recent.map { visit in .init(url: visit.url, title: visit.title, open: { [weak self] in self?.open(visit.url) }) })
            let height = history.place(width: width)
            history.frame = NSRect(x: left, y: top, width: width, height: height)
            top += height + 12
        }
        return top - 12 + Self.pagePadding
    }

    private func open(_ url: String) {
        // Not typed: end editing first, or the address bar treats the URL as text to suggest for.
        controls.setEditingAddress(false)
        controls.address = url
        controls.submitAddress()
    }
}

/// A heading over a grid of tiles.
private final class StartPageSection: NSView {
    static let tileMinimum: CGFloat = 120, tileSpacing: CGFloat = 8
    private let heading = label(.preferredFont(forTextStyle: .body), .labelColor)
    private var tiles: [StartPageTile] = []
    override var isFlipped: Bool { true }

    init(_ title: String) {
        super.init(frame: .zero)
        heading.stringValue = title
        addSubview(heading)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(title)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    static func columns(in width: CGFloat) -> Int { max(1, Int((width + tileSpacing) / (tileMinimum + tileSpacing))) }

    func show(_ pages: [StartPageTile.Page]) {
        var kept = Dictionary(tiles.map { ($0.shown.url, $0) }, uniquingKeysWith: { first, _ in first })
        let last = tiles
        tiles = pages.map { page in
            guard let tile = kept.removeValue(forKey: page.url) else { return StartPageTile(page) }
            tile.shown = page
            return tile
        }
        for tile in last where !tiles.contains(where: { $0 === tile }) { tile.removeFromSuperview() }
        for tile in tiles where tile.superview !== self { addSubview(tile) }
    }

    /// Lays the tiles out, and says how tall the section is.
    func place(width: CGFloat) -> CGFloat {
        heading.frame = NSRect(x: 0, y: 0, width: width, height: heading.lineHeight)
        let columns = Self.columns(in: width), top = heading.frame.maxY + 12, height = StartPageTile.height
        let side = (width - CGFloat(columns - 1) * Self.tileSpacing) / CGFloat(columns)
        for (index, tile) in tiles.enumerated() {
            tile.frame = NSRect(x: CGFloat(index % columns) * (side + Self.tileSpacing), y: top + CGFloat(index / columns) * (height + Self.tileSpacing),
                                width: side, height: height)
        }
        let rows = CGFloat((tiles.count + columns - 1) / columns)
        return top + rows * height + max(0, rows - 1) * Self.tileSpacing
    }
}

/// A page to open: its icon bare, its title on one line under it, and a soft fill behind both while hovered.
private final class StartPageTile: HoverTile {
    struct Page {
        let url: String
        let title: String
        let open: () -> Void
        /// Set for a bookmark, which can be removed from its context menu.
        var remove: (() -> Void)?
    }
    var shown: Page { didSet { show() } }
    private let icon = NSImageView()
    private let name = label(.preferredFont(forTextStyle: .callout), .labelColor)
    private static let iconSize: CGFloat = 36
    static var height: CGFloat { 14 + iconSize + 12 + ceil(NSFont.preferredFont(forTextStyle: .callout).boundingRectForFont.height) + 14 }

    init(_ page: Page) {
        shown = page
        super.init(radius: 10)
        name.alignment = .center
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.wantsLayer = true
        icon.layer?.masksToBounds = true
        icon.layer?.cornerCurve = .continuous
        for part in [icon, name] as [NSView] {
            part.setAccessibilityElement(false)
            addSubview(part)
        }
        show()
    }

    private func show() {
        name.stringValue = shown.title.isEmpty ? URL(string: shown.url)?.host ?? shown.url : shown.title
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
        icon.frame = NSRect(x: (bounds.width - Self.iconSize) / 2, y: 14, width: Self.iconSize, height: Self.iconSize)
        name.frame = NSRect(x: 8, y: icon.frame.maxY + 12, width: max(0, bounds.width - 16), height: name.lineHeight)
        let image = FaviconStore.shared.image(forURL: shown.url)
        let next = image ?? Self.globe
        guard icon.image !== next else { return }
        icon.image = next
        icon.contentTintColor = image == nil ? .secondaryLabelColor : nil
        // Square artwork gets the app-icon corners; a small favicon is only softened, and anything else is drawn as it is.
        icon.layer?.cornerRadius = image.map { Self.isTileArtwork($0) ? (Self.bleedsToEdges($0) ? 8 : 0) : 3 } ?? 0
    }

    private static let globe = NSImage(systemSymbolName: "globe", accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: iconSize - 2, weight: .regular))

    /// A touch icon is artwork made for a tile; a small favicon sits centred on the tile instead.
    private static func isTileArtwork(_ image: NSImage) -> Bool {
        (image.representations.map(\.pixelsWide).max() ?? 0) >= 96
    }

    @MainActor private static let bleeds = NSCache<NSImage, NSNumber>()

    /// Whether the artwork is opaque out to every edge of a square. A circle, a wide logo or a
    /// pre-rounded icon is not, and gets a margin instead of being cut by the tile's corners.
    private static func bleedsToEdges(_ image: NSImage) -> Bool {
        if let hit = bleeds.object(forKey: image) { return hit.boolValue }
        let side = 16
        var result = false
        if image.size.width > 0, image.size.height > 0,
           let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
           let context = NSGraphicsContext(bitmapImageRep: bitmap) {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            // Aspect-fit, as the tile draws it, so a wide logo's empty bands count as gaps.
            let scale = CGFloat(side) / max(image.size.width, image.size.height)
            let fitted = NSSize(width: image.size.width * scale, height: image.size.height * scale)
            image.draw(in: NSRect(x: (CGFloat(side) - fitted.width) / 2, y: (CGFloat(side) - fitted.height) / 2,
                                  width: fitted.width, height: fitted.height))
            NSGraphicsContext.restoreGraphicsState()
            let last = side - 1
            result = (0..<side).allSatisfy { i in
                [(i, 0), (i, last), (0, i), (last, i)].allSatisfy { (bitmap.colorAt(x: $0.0, y: $0.1)?.alphaComponent ?? 0) > 0.9 }
            }
        }
        bleeds.setObject(NSNumber(value: result), forKey: image)
        return result
    }

    override func press() { shown.open() }
    @objc private func removeBookmark() { shown.remove?() }
}
