import SwiftUI

/// What a new tab shows in place of a web view: a grid of cards in the middle of the pane, two
/// across, for what the tab can become, each with a line on what it is for. A tool picked opens in
/// this tab's place; Web Page makes the tab a web page.
struct BrowserStartPage: View {
    let choices: [CompactTabNewItem]

    static let cardWidth: CGFloat = 176, spacing: CGFloat = 10

    var body: some View {
        ScrollView {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: Self.spacing), count: 2), spacing: Self.spacing) {
                ForEach(choices) { StartPageCard(choice: $0) }
            }
            .frame(maxWidth: Self.cardWidth * 2 + Self.spacing)
            .padding(16)
            .frame(maxWidth: .infinity, minHeight: 0)
            .containerRelativeFrame(.vertical, alignment: .center)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(String(localized: "New Tab"))
        }
        .scrollBounceBehavior(.basedOnSize)
        .background(Theme.paneBackground)
    }
}

/// One thing a new tab can become: its icon over its name and what it is for, filled under the pointer.
private struct StartPageCard: View {
    let choice: CompactTabNewItem
    @State private var hovering = false

    /// Room for a description on two lines, which a narrow pane or a longer language needs.
    static let height: CGFloat = 108

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        Button(action: choice.action) {
            VStack(alignment: .leading, spacing: 2) {
                Image(systemName: choice.symbol).font(.system(size: 17)).frame(height: 22)
                    .foregroundStyle(hovering ? Color.primary : Theme.textSecondary)
                    .accessibilityHidden(true)
                Spacer(minLength: 0)
                Text(choice.title).font(.system(size: 13, weight: .medium)).foregroundStyle(Color.primary).lineLimit(1)
                Text(choice.detail).font(.system(size: 11)).foregroundStyle(Theme.textTertiary)
                    .lineLimit(2).multilineTextAlignment(.leading)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: Self.height)
            .background(hovering ? Theme.surfaceHover : .clear, in: shape)
            .overlay { shape.strokeBorder(Theme.border) }
            .contentShape(shape)
            .animation(.easeOut(duration: 0.12), value: hovering)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityIdentifier("start-tool-\(choice.id)")
    }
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
struct BrowserWebStart: View {
    let context: WorkspaceContext
    let controls: BrowserControlsViewModel
    /// Tiles fold to `tileRows` rows of however many the pane's width fits.
    @State private var tileColumns = 6
    @State private var showingAllFavorites = false

    static let tileRows = 2
    static let tileMinimum: CGFloat = 120, tileSpacing: CGFloat = 8
    static let pagePadding: CGFloat = 24
    static let columnWidth: CGFloat = 680

    /// This session's pages, newest first, without the favorites, so nothing shows twice.
    private func recent(excluding favorites: [BrowserBookmark]) -> [WebPageRecord] {
        let marked = Set(favorites.map(\.url))
        return context.history.reversed().filter { !marked.contains($0.url) }
            .prefix(tileColumns * Self.tileRows)
            .map { WebPageRecord(id: $0.url, url: $0.url, title: $0.title) }
    }

    private func tileGrid<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: Self.tileMinimum), spacing: Self.tileSpacing, alignment: .top)], spacing: 8, content: content)
            .onGeometryChange(for: Int.self) { proxy in
                max(1, Int((proxy.size.width + Self.tileSpacing) / (Self.tileMinimum + Self.tileSpacing)))
            } action: { tileColumns = $0 }
    }

    var body: some View {
        let favorites = context.bookmarks?.bookmarks ?? [], recent = recent(excluding: favorites)
        ScrollView {
            if favorites.isEmpty && recent.isEmpty {
                VStack(spacing: 5) {
                    Text(String(localized: "No favorites or history yet")).font(Theme.Typography.emptyTitle).foregroundStyle(Theme.textSecondary)
                    Text(String(localized: "Pages you bookmark or visit in this session appear here."))
                        .font(Theme.Typography.emptyHint).foregroundStyle(Theme.textTertiary)
                }
                .frame(maxWidth: .infinity).padding(.top, 48)
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    if !favorites.isEmpty {
                        let folded = tileColumns * Self.tileRows
                        HStack {
                            StartPageHeading(title: String(localized: "Favorites"))
                            Spacer()
                            if favorites.count > folded {
                                Button(showingAllFavorites ? String(localized: "Show Less") : String(localized: "Show More")) { showingAllFavorites.toggle() }
                                    .buttonStyle(.link)
                                    .accessibilityIdentifier("toggle-all-bookmarks")
                            }
                        }
                        tileGrid {
                            ForEach(showingAllFavorites ? favorites : Array(favorites.prefix(folded))) { bookmark in
                                StartPageTile(record: WebPageRecord(id: bookmark.url, url: bookmark.url, title: bookmark.title),
                                              open: { open(bookmark.url) }, remove: { context.bookmarks?.remove(url: bookmark.url) })
                            }
                        }
                        .accessibilityLabel(String(localized: "Favorites"))
                    }
                    if !recent.isEmpty {
                        StartPageHeading(title: String(localized: "History")).padding(.top, favorites.isEmpty ? 0 : 16)
                        tileGrid {
                            ForEach(recent) { record in StartPageTile(record: record, open: { open(record.url) }) }
                        }
                        .accessibilityLabel(String(localized: "History"))
                    }
                }
                .padding(.vertical, Self.pagePadding)
                .frame(maxWidth: Self.columnWidth)
                .padding(.horizontal, Self.pagePadding)
                .frame(maxWidth: .infinity)
            }
        }
        .background(Theme.paneBackground)
    }

    private func open(_ url: String) {
        // Not typed: end editing first, or the address bar treats the URL as text to suggest for.
        controls.setEditingAddress(false)
        controls.address = url
        controls.submitAddress()
    }
}

private struct StartPageTile: View {
    let record: WebPageRecord
    let open: () -> Void
    /// Set for a bookmark tile, which can be removed from its context menu.
    var remove: (() -> Void)?
    @State private var hovering = false

    private var store: FaviconStore { .shared }

    private var host: String { URL(string: record.url)?.host ?? record.url }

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

    var body: some View {
        Button(action: open) {
            StartPageTileLabel(title: record.title.isEmpty ? host : record.title, hovering: hovering) {
                if let image = store.image(forURL: record.url), Self.isTileArtwork(image) {
                    // Square artwork gets the app-icon corners; anything else is drawn as it is.
                    Image(nsImage: image).resizable().interpolation(.high).scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: Self.bleedsToEdges(image) ? 8 : 0, style: .continuous))
                } else {
                    FaviconImage(url: record.url, size: startPageIconSize)
                }
            }
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(record.url)
        .contextMenu { if let remove { Button(String(localized: "Remove Bookmark"), action: remove) } }
    }
}


/// How big a tile's icon is, page or file.
private let startPageIconSize: CGFloat = 36

/// A tile's look, shared by pages and files: the icon bare, its title on one line under it, and
/// a soft fill behind both while hovered.
private struct StartPageTileLabel<Icon: View>: View {
    let title: String
    let hovering: Bool
    @ViewBuilder let icon: () -> Icon

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        VStack(spacing: 12) {
            icon().frame(width: startPageIconSize, height: startPageIconSize)
            Text(title).font(.callout).lineLimit(1).truncationMode(.tail)
        }
        .padding(.vertical, 14).padding(.horizontal, 8)
        .frame(maxWidth: .infinity)
        .background(hovering ? Theme.surfaceHover : .clear, in: shape)
        .contentShape(shape)
        .animation(.easeOut(duration: 0.12), value: hovering)
    }
}

/// A section's heading: plain text, as the tools' is.
private struct StartPageHeading: View {
    let title: String
    var body: some View { Text(title).font(.body) }
}

