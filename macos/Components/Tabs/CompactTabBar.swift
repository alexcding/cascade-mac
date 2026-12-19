import SwiftUI

/// Safari's compact tab layout, shared by every panel that has tabs: all tabs sit inside one pill,
/// and the selected tab is a raised glass capsule that doubles as the panel's field (an address for
/// the browser, a file search for Files). A panel supplies its own leading control, tab icon,
/// trailing accessories and suggestion rows; the chrome, metrics and focus handling live here.
enum CompactTabMetrics {
    /// A tab is never wider than this; below it, tabs split the available width equally.
    static let maxTabWidth: CGFloat = 400
    /// A web tab's cap, a fifth narrower: an address needs less room than a file's name and search.
    static let maxWebTabWidth: CGFloat = 320
    /// The pane's strip, in its title-bar zone, as Raycast Agents' side panel draws it: a 36pt
    /// track holding capsule tabs that share its whole width, and its "+" after them. Inset as the
    /// review bar's segment pill is (`pillInset`), so the two rows' gaps match.
    static let maxStripTabWidth: CGFloat = .infinity
    static let trackHeight: CGFloat = 36
    static let trackInset: CGFloat = pillInset
    static let trackTabHeight: CGFloat = trackHeight - 2 * trackInset
    static let trackCloseSize: CGFloat = 20
    /// Close sits as far in from a track tab's leading edge as from its top, a circle in its end.
    static let trackCloseInset: CGFloat = (trackTabHeight - trackCloseSize) / 2
    /// A track tab's title stays centred clear of Close.
    static let trackTitleInset: CGFloat = trackCloseInset + trackCloseSize + 2
    /// How far in from a track tab's leading edge a click is a click on Close.
    static let trackCloseHit: CGFloat = 32
    /// How far in a scrolling track's ends fade its tabs.
    static let trackFade: CGFloat = 24
    /// Safari's compact bar: a 36pt field inside a 40pt pill, 15pt text.
    static let pillHeight: CGFloat = 40
    static let tabHeight: CGFloat = 36
    static let barHeight: CGFloat = 56
    /// A bar filling a toolbar section (a `.fill` item, `MainToolbarController`) takes the section's
    /// slack between these: the least that still shows the selected tab, and a ceiling the toolbar
    /// never reaches. No screen has one at present; the pane draws its strip itself.
    static let minToolbarBarWidth: CGFloat = 200
    static let maxToolbarBarWidth: CGFloat = 4000
    static let tabFont = Font.system(size: 15)
    /// A track's titles: the system's standard size and weight.
    static let stripTabFont = Font.system(size: 13)
    /// The same size as the text. AppKit draws a field's prompt in the field's own font whatever
    /// the prompt asks for, so a smaller placeholder on the resting label sat on a different line
    /// box from the focused field and the text jumped off-centre between the two states.
    static let placeholderFont = tabFont
    /// The least a tab can be and still show its title, and the least the selected tab can be and
    /// still be typed into. An icon-only tab is exactly its icon slot.
    static let minTitledTabWidth: CGFloat = 120
    /// A track's tab keeps its title down to this, as Raycast's do; past it, every unselected tab
    /// goes to its icon.
    static let minTrackTitledTabWidth: CGFloat = 120
    static let minActiveTabWidth: CGFloat = 180
    static let iconTabWidth: CGFloat = 36
    static let tabSpacing: CGFloat = 2
    /// A titled tab's side padding, and the leading slot inside it that holds Close.
    static let tabPadding: CGFloat = 6
    static let closeSlotWidth: CGFloat = 24
    static let pillInset: CGFloat = 2
}

/// How the tabs fit the width the pill is given, as Safari degrades: titled tabs sharing the row
/// while they fit; then every unselected tab as its icon alone; then, when even the icons overrun,
/// the leftmost tabs left out until the rest fit. The selected tab is never left out.
struct CompactTabLayout<ID: Hashable>: Equatable {
    let visible: [ID]
    let iconOnly: Bool

    /// `minTitled` is the least an unselected tab may shrink to before every one goes to its icon.
    init(ids: [ID], activeID: ID?, available: CGFloat, minTitled: CGFloat = CompactTabMetrics.minTitledTabWidth) {
        func width(_ count: Int, inactive: CGFloat) -> CGFloat {
            guard count > 0 else { return 0 }
            return CompactTabMetrics.minActiveTabWidth + CGFloat(count - 1) * (inactive + CompactTabMetrics.tabSpacing)
                + 2 * CompactTabMetrics.pillInset
        }
        // Unmeasured yet: lay out as if there were room, rather than flashing the icon-only state.
        guard available > 0, width(ids.count, inactive: minTitled) > available else {
            visible = ids; iconOnly = false; return
        }
        var kept = ids
        while kept.count > 1, width(kept.count, inactive: CompactTabMetrics.iconTabWidth) > available,
              let index = kept.firstIndex(where: { $0 != activeID }) {
            kept.remove(at: index)
        }
        visible = kept; iconOnly = true
    }
}

/// How a bar's tabs are drawn: Safari's — one capsule holding them, the selected tab raised glass,
/// Close leading; the same shapes with no glass (`outlined`, the address row at the top of the pane):
/// the pill tinted with a one-pixel outline, the buttons beside it on the pane's own colour with
/// only the outline; or Raycast Agents' track, for tabs alone: one grey capsule the width of the
/// row, its tabs capsules sharing it equally, the selected one raised in the window's colour, each
/// icon and title centred with Close at the leading edge under the pointer, and "+" ending the track.
enum CompactTabStyle { case capsule, outlined, track }

extension EnvironmentValues {
    @Entry var compactTabStyle = CompactTabStyle.capsule
}

/// Where a compact bar sits: its own row over the panel, or an item in the window toolbar's
/// section over the context pane, which gives it the width the section leaves.
enum CompactTabBarPlacement: Equatable {
    case row
    /// In a column's title-bar zone, `height` tall, as Xcode's inspector draws its own bar: part of
    /// the column, so it slides with it. The toolbar draws its items over the zone's trailing
    /// `trailingInset` points, which the bar keeps clear of.
    case titleBar(height: CGFloat, trailingInset: CGFloat)
}

/// The bar's row: a leading control, the centred pill, and the panel's own actions trailing it —
/// New Tab, where the panel offers one. In its own row the suggestion list hangs under the bar,
/// above whatever the panel shows beneath; in a title-bar zone the bar is the tabs' strip alone,
/// with no field to suggest for.
struct CompactTabBar<Leading: View, Pill: View, Trailing: View, Suggestions: View>: View {
    let newTabTitle: String
    let newTabHelp: String
    let newTab: () -> Void
    /// What a track's "+" offers, as a menu; empty makes it New Tab itself.
    var newTabItems: [CompactTabNewItem] = []
    /// False for the pane's address row, whose tabs are in the strip above with New Tab beside them.
    var showsNewTab = true
    /// A track with no "+" of its own: the toolbar has it.
    var newTabInToolbar = false
    var placement: CompactTabBarPlacement = .row
    @ViewBuilder let leading: Leading
    /// Given the width left between the leading control and the trailing actions.
    @ViewBuilder let pill: (CGFloat) -> Pill
    /// Trailing the pill, beside New Tab: the panel's own action, if it has one.
    @ViewBuilder let trailing: Trailing
    @ViewBuilder let suggestions: Suggestions
    @Environment(\.compactTabStyle) private var tabStyle
    /// A track holds its tabs and "+" inside itself; otherwise the pill is centred and New Tab ends the row.
    private var isTrack: Bool { tabStyle == .track }

    var body: some View {
        switch placement {
        case .row:
            content
                .padding(.horizontal, 12)
                .frame(height: CompactTabMetrics.barHeight)
                // Above the content beneath, or the list would render under it.
                .zIndex(1)
                .overlay(alignment: .top) { suggestions.padding(.top, 52) }
        case .titleBar(let height, let trailingInset):
            content
                .padding(.leading, 12)
                .padding(.trailing, trailingInset)
                .frame(height: height)
        }
    }

    private var content: some View {
        HStack(spacing: 8) {
            leading
            // The pill is centred in whatever the row has left, and told how much that is: tabs that
            // would overrun it fall back to icons rather than pushing the trailing actions out of the pane.
            GeometryReader { proxy in
                if isTrack {
                    // The tabs share what the track has inside, less "+" after them.
                    let inner = proxy.size.width - 2 * CompactTabMetrics.trackInset
                    let inside = showsNewTab && !newTabInToolbar
                    let button = inside ? CompactTabMetrics.trackTabHeight + CompactTabMetrics.tabSpacing : 0
                    HStack(spacing: CompactTabMetrics.tabSpacing) {
                        // The whole width even with no tab, so "+" always ends the track.
                        pill(max(0, inner - button)).frame(width: max(0, inner - button), alignment: .leading)
                        // Gone with the last tab, not faded out after it.
                        if inside { TrackNewTabButton(title: newTabTitle, help: newTabHelp, items: newTabItems, action: newTab).transition(.identity) }
                    }
                    .padding(CompactTabMetrics.trackInset)
                    .frame(width: proxy.size.width, height: CompactTabMetrics.trackHeight, alignment: .leading)
                    // Only while it holds tabs: the pane's empty state has no strip.
                    .background { if showsNewTab { BackdropFill(color: Theme.surfaceHover, shape: Capsule()).pixelOutline(Capsule()) } }
                    .frame(width: proxy.size.width, height: proxy.size.height)
                } else {
                    pill(proxy.size.width).frame(width: proxy.size.width, height: proxy.size.height)
                }
            }
            trailing
            if showsNewTab, !isTrack { newTabButton }
        }
    }

    /// The 32pt square is the label, not a frame around the button, so the whole capsule takes the
    /// click rather than the 14pt glyph alone.
    private var newTabButton: some View {
        Button(action: newTab) {
            Label(newTabTitle, systemImage: "plus")
                .labelStyle(SquareIconLabelStyle())
                .frame(width: Theme.Size.largeControl, height: Theme.Size.largeControl)
                .contentShape(Rectangle())
        }
        .help(newTabHelp)
        .barGlass()
    }
}

/// Something a track's "+" opens.
struct CompactTabNewItem: Identifiable {
    let id: String
    let title: String
    let symbol: String
    let action: () -> Void
}

/// A track's "+": a circle as tall as a tab at its end, grey under the pointer and while its list is open. It
/// opens Raycast Agents' dropdown (`DropdownMenu`): the list a new tab shows, hung under the "+" and
/// lined up with its trailing edge, 204 points wide; with nothing listed it is New Tab itself.
private struct TrackNewTabButton: View {
    let title: String
    let help: String
    let items: [CompactTabNewItem]
    let action: () -> Void
    @State private var hovering = false
    @State private var open = false

    var body: some View {
        let side = CompactTabMetrics.trackTabHeight
        Button { if items.isEmpty { action() } else { open.toggle() } } label: {
            Image(systemName: "plus").font(.system(size: 14, weight: .regular)).foregroundStyle(Theme.textSecondary)
                .frame(width: side, height: side)
                .background(hovering || open ? Theme.border.opacity(0.5) : .clear, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        // Raycast drops the tooltip while its list is open.
        .help(open ? "" : help)
        .accessibilityLabel(title)
        .accessibilityAddTraits(open ? .isSelected : [])
        .overlay(alignment: .topTrailing) {
            if open {
                CompactTabChoiceMenu(choices: items, close: { open = false })
                    .offset(y: side + 6)
            }
        }
    }
}

/// What a track's "+" and a new tab both offer, as Raycast's dropdown and new tab list them: a symbol
/// and a name per row, grey under the pointer or the keyboard's highlight.
struct CompactTabChoiceRow: View {
    let choice: CompactTabNewItem
    var highlighted = false
    /// The "+" menu's rows: larger, in the label colour, on glass. The new tab's list is Raycast's
    /// quieter chooser.
    var menu = false
    @State private var hovering = false

    var body: some View {
        let lit = hovering || highlighted, shape = RoundedRectangle(cornerRadius: menu ? 12 : 6, style: .continuous)
        Button(action: choice.action) {
            HStack(spacing: menu ? 12 : 8) {
                Image(systemName: choice.symbol).font(.system(size: menu ? 15 : 13, weight: menu ? .medium : .regular)).frame(width: menu ? 20 : 16)
                Text(choice.title).font(.system(size: menu ? 14 : 13)).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 0)
            }
            .foregroundStyle(menu || lit ? Color.primary : Theme.textSecondary)
            .padding(.horizontal, menu ? 12 : 8).frame(minHeight: menu ? 36 : 32)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(lit ? Theme.surfaceHover : .clear, in: shape)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityIdentifier("start-tool-\(choice.id)")
    }
}

@MainActor private final class DrawnTabs<ID: Hashable, Tab> {
    var views: [ID: Tab] = [:]
    /// The strip's ids as of its latest change.
    var ids: Set<ID> = []
    /// How many times each tab has begun to fold, so a fold's end knows whether it is still the latest.
    var folds: [ID: Int] = [:]
}

/// A tab closing: the part of it shown shrinks into its leading edge, so it reads as the tab
/// narrowing rather than squeezing its title. The mask overhangs the tab, so it leaves the rule
/// before the tab alone; a whole tab, dragged or not, it does not cut at all.
private nonisolated struct TabReveal: ViewModifier, Animatable {
    var fraction: CGFloat
    var animatableData: CGFloat {
        get { fraction }
        set { fraction = newValue }
    }
    func body(content: Content) -> some View {
        content.mask(alignment: .leading) {
            Rectangle().padding(fraction < 1 ? -4 : -TabExpand.unclipped).scaleEffect(x: max(fraction, 0.001), anchor: .leading)
        }
    }
}

/// A tab opening: its slot grows from nothing to its whole width, so the tabs after it and New Tab
/// move with its trailing edge, and the tab is drawn at full width, cut at that edge, so its title
/// is uncovered rather than squeezed. The cut overhangs the tab above, below and before it, for the
/// rule before the tab.
private nonisolated struct TabExpand: ViewModifier, Animatable {
    var fraction: CGFloat
    /// An opening tab's cut is rounded; a closing tab's fold stays square.
    var rounded = false
    var animatableData: CGFloat {
        get { fraction }
        set { fraction = newValue }
    }
    func body(content: Content) -> some View {
        WidthFraction(fraction: fraction) { content }
            .mask(alignment: .leading) {
                // A whole tab is not cut at all: the mask stays on it while it is shown, and a tab
                // dragged along the strip is drawn away from its slot.
                // Rounded at its trailing edge, the selected tab's capsule grows out as a capsule
                // rather than cut square.
                if fraction < 1, rounded {
                    UnevenRoundedRectangle(bottomTrailingRadius: Self.edge, topTrailingRadius: Self.edge, style: .continuous)
                        .padding(.vertical, -CompactTabMetrics.trackInset).padding(.leading, -CompactTabMetrics.trackInset)
                } else if fraction < 1 { Rectangle().padding(.vertical, -CompactTabMetrics.trackInset).padding(.leading, -CompactTabMetrics.trackInset) }
                else { Rectangle().padding(-Self.unclipped) }
            }
    }
    /// The cut's trailing radius: a track tab's capsule end, reaching the mask's overhang.
    static let edge = CompactTabMetrics.trackTabHeight / 2 + CompactTabMetrics.trackInset
    /// How far past a whole tab its mask reaches: further than a drag carries it.
    static let unclipped: CGFloat = 10_000

    private struct WidthFraction: Layout {
        var fraction: CGFloat
        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            guard let tab = subviews.first else { return .zero }
            let size = tab.sizeThatFits(proposal)
            return CGSize(width: size.width * fraction, height: size.height)
        }
        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            guard let tab = subviews.first else { return }
            let size = tab.sizeThatFits(proposal)
            tab.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(size))
        }
    }
}

/// The "+"'s list, open: Raycast's dropdown. Nothing is highlighted until an arrow key moves; Return
/// picks the highlighted row, Escape or a click anywhere else closes it, and a pick closes it too.
private struct CompactTabChoiceMenu: View {
    let choices: [CompactTabNewItem]
    let close: () -> Void
    @State private var highlighted: Int?
    @FocusState private var focused: Bool
    static let width: CGFloat = 204

    var body: some View {
        VStack(spacing: 2) {
            ForEach(Array(choices.enumerated()), id: \.element.id) { index, choice in
                CompactTabChoiceRow(choice: CompactTabNewItem(id: choice.id, title: choice.title, symbol: choice.symbol) {
                    close(); choice.action()
                }, highlighted: highlighted == index, menu: true)
            }
        }
        .padding(8)
        .frame(width: Self.width)
        .modifier(ChoiceMenuGlass())
        // A click anywhere else closes it: a layer the size of the window behind the list.
        .background {
            Color.clear.contentShape(Rectangle()).frame(width: 8000, height: 8000).onTapGesture(perform: close)
        }
        .focusable().focused($focused).focusEffectDisabled()
        .onAppear { focused = true }
        .onKeyPress(.downArrow) { highlighted = min((highlighted ?? -1) + 1, choices.count - 1); return .handled }
        .onKeyPress(.upArrow) { highlighted = max((highlighted ?? choices.count) - 1, 0); return .handled }
        .onKeyPress(.return) {
            guard let highlighted, choices.indices.contains(highlighted) else { return .ignored }
            close(); choices[highlighted].action(); return .handled
        }
        .onKeyPress(.escape) { close(); return .handled }
        .onChange(of: focused) { _, now in if !now { close() } }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(String(localized: "New Tab"))
    }
}

/// The outer pill hugs its tabs, each an equal share of the row up to `maxTabWidth`. The raised
/// capsule belongs to the selected tab and moves with it.
struct CompactTabPill<ID: Hashable, Tab: View>: View {
    let allIDs: [ID]
    let activeID: ID?
    let available: CGFloat
    /// Dragging a tab along the pill moves it before the given tab, or to the end for nil.
    let move: (ID, ID?) -> Void
    /// Whether a tab has a place in the order at all. One that does not is not given the drag.
    let canMove: (ID) -> Bool
    let select: (ID) -> Void
    /// The widest a titled tab grows, and so the widest a lone tab's pill is.
    let maxTabWidth: CGFloat
    /// The tab for an id, and whether it is to draw as its icon alone.
    @ViewBuilder let tab: (ID, Bool) -> Tab
    /// Where each tab is laid out in the pill, which is what a drag is measured against.
    @State private var frames: [ID: CGRect] = [:]
    @State private var drag: TabDrag?
    private let pillSpace = "compact-tab-pill"
    /// The tab under the pointer: a track draws no rule beside it, as none beside the selected one.
    @State private var hovered: ID?
    /// Whose tabs these are. A tab is folded away only when it closes among the same ones: another
    /// session's tabs replacing these are not closes.
    let scope: AnyHashable
    /// The owner's count of tabs opened and closed (`WorkspaceContext.tabEdits`). A close that does
    /// not move it is a swap in place — a New Tab replaced by what was picked in it — and folds
    /// nothing: the new tab simply stands where the old one was.
    let edits: Int
    @State private var seenEdits: Int?
    /// A track's closed tabs, still drawn while their slots fold shut. SwiftUI takes a removed
    /// view's slot at once, so its neighbours slid over it while it folded; kept in the row, its slot
    /// narrows as an opening tab's widens, and the tabs after it follow its edge.
    @State private var leaving: [ID: Leaving] = [:]
    /// The tabs as last drawn, and whose they were, to tell where a closed one stood.
    @State private var seen: [ID] = []
    @State private var seenScope: AnyHashable?
    /// Each tab as last drawn. A closed tab is no longer its owner's to draw — the page or file is
    /// gone from the model, and the pane drew nothing for it — and an empty view takes its frame
    /// with it: the slot vanished at once and the tabs after it jumped into it. It folds as it was.
    @State private var lastDrawn = DrawnTabs<ID, Tab>()
    private struct Leaving { let after: ID?; let index: Int; let width: CGFloat?; var folded = false }
    /// A track's tabs opening, held at the width they open to while their slots widen: as a closing
    /// tab keeps the width it had, so the opening's title is uncovered rather than slid along.
    @State private var arriving: Set<ID> = []
    /// The unselected tab a gesture has asked to select, so that it asks once and not per event.
    @State private var picked: ID?
    @Environment(\.compactTabStyle) private var style

    /// A track's rule before a tab: between two tabs neither of which is the selected one.
    private func ruled(_ id: ID, after previous: ID?) -> Bool {
        guard style == .track, let previous else { return false }
        return ![activeID, hovered].contains(id) && ![activeID, hovered].contains(previous)
    }

    /// A tab slides in from the trailing side and out to it, inside the pill whose round ends clip
    /// it. A track's tab opens out from its leading edge, its slot widening so the tabs after it move
    /// with its edge while the others give up their share, and folds back into it on close. The
    /// pane's address row is the selected page alone, not tabs: a page change swaps it in place.
    private var transition: AnyTransition {
        switch style {
        case .capsule: AnyTransition.move(edge: .trailing).combined(with: .opacity)
        // A tab being removed has already given up its slot, so it folds by its mask alone.
        case .track: .asymmetric(insertion: .modifier(active: TabExpand(fraction: 0, rounded: true), identity: TabExpand(fraction: 1, rounded: true)),
                                 removal: .modifier(active: TabReveal(fraction: 0), identity: TabReveal(fraction: 1)))
        case .outlined: .identity
        }
    }

    /// A track's tab's share of the row once all its tabs are open: the row less its gaps, over them.
    private var trackShare: CGFloat? {
        guard style == .track, !allIDs.isEmpty, available > 0 else { return nil }
        return (available - CompactTabMetrics.tabSpacing * CGFloat(allIDs.count - 1)) / CGFloat(allIDs.count)
    }

    /// A tab opening among the same tabs, before `fold` has recorded it too.
    private func opening(_ id: ID) -> Bool {
        guard style == .track, seenScope == scope else { return false }
        return arriving.contains(id) || (edits != seenEdits && !seen.contains(id) && allIDs.contains(id))
    }

    /// A track's tabs: each an equal share of the row, down to `minTrackTitledTabWidth`; past that
    /// they keep it and the row scrolls. Nil when they fit.
    private func trackScrollWidth(_ count: Int) -> CGFloat? {
        guard style == .track, count > 0, available > 0 else { return nil }
        let spacing = CompactTabMetrics.tabSpacing * CGFloat(count - 1)
        let share = (available - spacing) / CGFloat(count)
        return share < CompactTabMetrics.minTrackTitledTabWidth ? CompactTabMetrics.minTrackTitledTabWidth : nil
    }

    /// A drag in progress: the tab, where the pointer was when it took hold, how far the tab's slot
    /// has moved along the row since, and where the pointer is.
    private struct TabDrag { let id: ID; let origin: CGFloat; var shift: CGFloat; var pointer: CGFloat }

    init(ids: [ID], activeID: ID?, available: CGFloat, maxTabWidth: CGFloat = CompactTabMetrics.maxTabWidth,
         select: @escaping (ID) -> Void, move: @escaping (ID, ID?) -> Void,
         canMove: @escaping (ID) -> Bool = { _ in true }, scope: AnyHashable = 0, edits: Int = 0, @ViewBuilder tab: @escaping (ID, Bool) -> Tab) {
        allIDs = ids; self.activeID = activeID; self.available = available; self.maxTabWidth = maxTabWidth; self.scope = scope; self.edits = edits
        self.select = select; self.move = move; self.canMove = canMove; self.tab = tab
    }

    var body: some View {
        // A track never drops a tab or draws one as its icon: past its least width it scrolls.
        let layout = style == .track ? CompactTabLayout(ids: allIDs, activeID: activeID, available: 0)
            : CompactTabLayout(ids: allIDs, activeID: activeID, available: available)
        let ids = drawn(layout.visible)
        if ids.isEmpty, style != .track {
            // Momentarily empty while the blank tab is created; holds the row's shape.
            BackdropFill(color: Theme.surfaceHover, shape: Capsule())
                .pixelOutline(Capsule())
                .frame(maxWidth: maxTabWidth).frame(height: CompactTabMetrics.pillHeight)
        } else if let width = trackScrollWidth(ids.count) {
            ScrollViewReader { scroller in
                ScrollView(.horizontal) { row(ids, layout: layout, width: width) }
                    .scrollIndicators(.never)
                    .mask(EdgeFade())
                    .onChange(of: activeID, initial: true) { _, active in
                        guard let active else { return }
                        // The selected tab is always in view, as a new one is.
                        withAnimation(.snappy(duration: 0.2)) { scroller.scrollTo(active) }
                    }
            }
            .frame(width: available)
            .modifier(PillShape(style: style))
            .onChange(of: allIDs, initial: true) { _, _ in fold(layout.visible) }
        } else {
            row(ids, layout: layout, width: nil).modifier(PillShape(style: style))
                .onChange(of: allIDs, initial: true) { _, _ in fold(layout.visible) }
        }
    }

    private func row(_ ids: [ID], layout: CompactTabLayout<ID>, width: CGFloat?) -> some View {
        HStack(spacing: CompactTabMetrics.tabSpacing) {
            ForEach(ids, id: \.self) { id in
                let iconOnly = layout.iconOnly && id != activeID
                let previous = ids.firstIndex(of: id).flatMap { $0 > 0 ? ids[$0 - 1] : nil }
                let gone = closed(id)
                drawnTab(id, iconOnly: iconOnly, gone: gone)
                    .allowsHitTesting(!gone)
                    .frame(maxWidth: iconOnly ? CompactTabMetrics.iconTabWidth : maxTabWidth)
                    // A closing tab keeps the width it had, so its title is cut as its slot
                    // narrows rather than squeezed into an ellipsis.
                    .frame(width: gone ? departing(id)?.width ?? width : opening(id) ? width ?? trackShare : width)
                    // Behind its own tab, inside the transition, so a tab that slides in or out
                    // carries its capsule with it. One capsule gliding between slots arrives
                    // after the tab does, and the field's text shows outside it on the way.
                    .background { if id == activeID { if style == .track { TrackActiveTab().transition(.identity) } else { ActiveTabCapsule() } } }
                    // In the gap before the tab, so it moves with it. It goes at once: faded out, it
                    // stayed where it stood while the tab slid on without it.
                    .overlay(alignment: .leading) {
                        if ruled(id, after: previous) {
                            Rectangle().fill(Theme.border).frame(width: 1, height: 16)
                                .offset(x: -(CompactTabMetrics.tabSpacing + 1) / 2)
                                .transition(.identity)
                        }
                    }
                    .onHover { inside in
                        if inside { hovered = id } else if hovered == id { hovered = nil }
                    }
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(pillSpace)) } action: { frames[id] = $0 }
                    // The dragged tab stays under the pointer: its slot changes as it passes its
                    // neighbours, and the offset makes up the difference. It takes each new slot
                    // at once, so that only the tabs making way are seen to slide.
                    .offset(x: drag.flatMap { $0.id == id ? $0.pointer - $0.origin - $0.shift : nil } ?? 0)
                    .transaction { if drag?.id == id { $0.animation = nil } }
                    .simultaneousGesture(reorder(id, titled: !iconOnly, among: ids), including: canMove(id) && !gone ? .all : .subviews)
                    // Always applied, so a tab closing keeps its identity and only its fraction moves.
                    .modifier(TabExpand(fraction: leaving[id]?.folded == true ? 0 : 1))
                    // After the modifiers above: set before them, it never reached the ForEach,
                    // and every tab came and went by the default fade.
                    .transition(transition)
                    // Outside the transition's wrapper, so the stack sees it and the dragged tab
                    // draws over its neighbours.
                    .zIndex(drag?.id == id ? 1 : 0)
                    .id(id)
            }
        }
        .padding(.horizontal, width == nil ? 0 : CompactTabMetrics.trackFade)
        .coordinateSpace(.named(pillSpace))
        .onChange(of: ids) { _, ids in frames = frames.filter { ids.contains($0.key) } }
    }
}

/// A scrolling track's ends fade its tabs out, as Raycast's do, so a cut tab reads as more beyond.
private struct EdgeFade: View {
    var body: some View {
        let fade = CompactTabMetrics.trackFade
        HStack(spacing: 0) {
            LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing).frame(width: fade)
            Rectangle()
            LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing).frame(width: fade)
        }
    }
}

extension CompactTabPill {
    /// Whether `id` is a tab that has closed and is folding away.
    private func closed(_ id: ID) -> Bool { !allIDs.contains(id) }

    /// A shown tab, kept as drawn; a closed one, as it was last drawn. Kept outside SwiftUI's
    /// observation: what it holds is only ever read back for a tab that is no longer shown. Only a
    /// track folds its closed tabs, so only it keeps them: the others would hold every page
    /// they ever showed.
    /// One path either way: two branches would make the closing tab a new view mid-fold, faded in
    /// over its own copy.
    @ViewBuilder private func drawnTab(_ id: ID, iconOnly: Bool, gone: Bool) -> some View {
        let view: Tab? = gone ? lastDrawn.views[id] : tab(id, iconOnly)
        let _ = { if style == .track, !gone, let view { lastDrawn.views[id] = view } }()
        if let view { view }
    }

    /// Where a closed tab stood and how wide it was, before `fold` has recorded it too.
    private func departing(_ id: ID) -> Leaving? {
        if let place = leaving[id] { return place }
        guard let index = seen.firstIndex(of: id) else { return nil }
        return Leaving(after: index > 0 ? seen[index - 1] : nil, index: index, width: frames[id]?.width)
    }

    /// The tabs to draw: those shown, and each closed one still folding, where it stood. Asked before
    /// `fold` hears of a close too, so a closed tab never leaves its slot for a frame first.
    private func drawn(_ visible: [ID]) -> [ID] {
        guard style == .track, seenScope == scope else { return visible }
        var gone = leaving
        for (index, id) in seen.enumerated() where edits != seenEdits && !allIDs.contains(id) && gone[id] == nil {
            gone[id] = Leaving(after: index > 0 ? seen[index - 1] : nil, index: index, width: frames[id]?.width)
        }
        var ids = visible
        for (id, place) in gone.sorted(by: { $0.value.index < $1.value.index }) where !ids.contains(id) {
            let at = place.after.flatMap { ids.firstIndex(of: $0).map { $0 + 1 } } ?? min(place.index, ids.count)
            ids.insert(id, at: at)
        }
        return ids
    }

    /// Folds the tabs that just closed, and forgets them once folded. Another scope's tabs fold nothing.
    private func fold(_ visible: [ID]) {
        guard style == .track else { return }
        // The ids now, for a fold's completion: the copy of `allIDs` it captured is from its start.
        lastDrawn.ids = Set(allIDs)
        guard seenScope == scope else {
            leaving = [:]; seen = visible; seenScope = scope; seenEdits = edits
            lastDrawn.views = lastDrawn.views.filter { allIDs.contains($0.key) }
            return
        }
        // A closed tab opened again before it folded is a tab again.
        leaving = leaving.filter { !allIDs.contains($0.key) }
        // A swap in place folds nothing.
        guard edits != seenEdits else {
            seen = visible
            lastDrawn.views = lastDrawn.views.filter { allIDs.contains($0.key) || leaving[$0.key] != nil }
            return
        }
        let shown = drawn(visible)
        let closing = shown.filter { !allIDs.contains($0) && leaving[$0] == nil }
        for id in closing {
            let index = seen.firstIndex(of: id) ?? 0
            leaving[id] = Leaving(after: index > 0 ? seen[index - 1] : nil, index: index, width: frames[id]?.width)
        }
        // Tabs just opened are held at their width until they have opened out.
        let opened = visible.filter { !seen.contains($0) }
        if !opened.isEmpty {
            arriving.formUnion(opened)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { arriving.subtract(opened) }
        }
        seen = visible; seenEdits = edits
        // A tab gone without folding (closed while out of view) keeps no view.
        lastDrawn.views = lastDrawn.views.filter { allIDs.contains($0.key) || leaving[$0.key] != nil }
        guard !closing.isEmpty else { return }
        // Each fold is its own: a tab closed, opened and closed again within one fold's time is
        // folding again when the first fold ends, and that ending must not take it away.
        for id in closing { lastDrawn.folds[id, default: 0] += 1 }
        let folds = closing.map { ($0, lastDrawn.folds[$0] ?? 0) }
        withAnimation(.snappy(duration: 0.3)) {
            for id in closing { leaving[id]?.folded = true }
        } completion: {
            // A tab opened again before its fold ended is a tab again: its view stays.
            for (id, fold) in folds where !lastDrawn.ids.contains(id) && lastDrawn.folds[id] == fold {
                leaving[id] = nil; lastDrawn.views[id] = nil; lastDrawn.folds[id] = nil
            }
        }
    }

    /// Safari's tab drag. The tab follows the pointer along the pill and takes the place of each
    /// neighbour whose middle the pointer crosses. It needs a few points of travel to begin, so a
    /// click still selects.
    private func reorder(_ id: ID, titled: Bool, among ids: [ID]) -> some Gesture {
        DragGesture(minimumDistance: 8, coordinateSpace: .named(pillSpace))
            .onChanged { value in
                // A press that began on Close is a click on Close, however far it wanders: it must
                // not turn into a drag that selects the tab it was meant to close.
                // Asked only before the drag takes hold: once the tab moves, so does its frame.
                if drag == nil, titled, let frame = frames[id] {
                    // Close leads every tab: Safari's in its slot, a track's `trackCloseInset` in.
                    let closeEnd = style == .track ? CompactTabMetrics.trackCloseHit
                        : CompactTabMetrics.tabPadding + CompactTabMetrics.closeSlotWidth
                    if value.startLocation.x - frame.minX < closeEnd { return }
                }
                // A dragged tab is the selected tab, as in Safari. Selecting can change widths, so
                // the drag takes hold only once this tab is the selected one, and asks just once.
                guard id == activeID else {
                    if picked != id { picked = id; select(id) }
                    return
                }
                if drag == nil { drag = TabDrag(id: id, origin: value.location.x, shift: 0, pointer: value.location.x) }
                guard drag?.id == id, let from = ids.firstIndex(of: id) else { return }
                drag?.pointer = value.location.x
                let others = ids.filter { $0 != id }
                let to = others.filter { (frames[$0]?.midX ?? .infinity) < value.location.x }.count
                guard to != from else { return }
                // The slot moves by exactly the tabs it passes. Worked out here rather than measured:
                // a measurement lands a frame after the swap, and the tab shook for that frame. A
                // neighbour not measured yet would throw the sum off for the rest of the drag, so
                // the swap waits for it.
                let widths = (to > from ? ids[(from + 1)...to] : ids[to..<from]).map { frames[$0]?.width }
                guard !widths.contains(nil) else { return }
                let distance = widths.reduce(0) { $0 + ($1 ?? 0) + CompactTabMetrics.tabSpacing }
                drag?.shift += to > from ? distance : -distance
                move(id, to < others.count ? others[to] : nil)
            }
            .onEnded { _ in
                picked = nil
                withAnimation(.snappy(duration: 0.2)) { drag = nil }
            }
    }
}

/// One tab in the pill. Unselected: icon and title, a close button on hover. Selected: close,
/// icon and label, the panel's accessories, and the field over the label while editing. Both
/// states share the same slots, so the label never moves; only what fills the slots crossfades.
struct CompactTabShell<Icon: View, Accessories: View>: View {
    /// Empty shows `placeholder` in its place.
    let label: String
    let placeholder: String
    let closeTitle: String
    let help: String
    let active: Bool
    let closable: Bool
    /// The row has no room for titles: an unselected tab draws as its icon, and Close takes the
    /// icon's place under the pointer.
    var iconOnly = false
    /// False for a tab whose title is fixed once opened: selecting it never turns it into a field.
    var editable = true
    @Binding var text: String
    @FocusState.Binding var editing: Bool
    let moveHighlight: (Int) -> Bool
    /// Enter: true when the text was accepted and the field should be released.
    let submit: () -> Bool
    let select: () -> Void
    let close: () -> Void
    /// Whether the leading slot shows a magnifying glass rather than the icon while editing:
    /// true for a tab with no site icon to show. Defaults to the magnifying glass.
    var searching = true
    @ViewBuilder let icon: Icon
    /// Trailing buttons, given whether the pointer is over the tab.
    @ViewBuilder let accessories: (Bool) -> Accessories
    @State private var hovering = false
    @State private var hoveringClose = false
    /// What the trailing buttons take: the title is inset by as much on both sides, so it sits in
    /// the horizontal center of the tab, as Safari's does, and never runs under a button.
    @State private var accessoriesWidth: CGFloat = 0

    private var isEditing: Bool { active && editing }
    /// The selected tab shows Close; a titled tab also shows it under the pointer, since the title
    /// beside it is still there to select with. A tab shrunk to its icon never does: Close would
    /// cover the only place to click. While the field is edited the slot holds the magnifying glass,
    /// and Close comes back under the pointer.
    private var showsClose: Bool { closable && (isEditing ? hoveringClose : active || hovering) }

    @Environment(\.compactTabStyle) private var style

    var body: some View {
        if iconOnly && !active { iconTab } else if style == .track { trackTab } else { titledTab }
    }

    /// Raycast's tab: a capsule sharing the track, its icon and title centred, Close at the leading
    /// edge under the pointer only, and its title as a tooltip. Never a field. Option-click closes it.
    private var trackTab: some View {
        ZStack(alignment: .leading) {
            Button {
                if closable, NSEvent.modifierFlags.contains(.option) { close() } else { select() }
            } label: {
                trackRow(accessoriesOnly: false)
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help(label.isEmpty ? placeholder : label)
            .accessibilityLabel(label.isEmpty ? placeholder : label)
            .accessibilityHint(active ? "" : "Select tab")
            // The accessories (a page's mute) are their own buttons beside the tab's, at the place
            // the row above keeps for them: inside the tab's button its click selected the tab.
            trackRow(accessoriesOnly: true)
                .accessibilityElement(children: .contain)
            if closable { trackClose }
        }
        .frame(height: CompactTabMetrics.trackTabHeight)
        // Close and the hover's grey come and go at once, as Raycast's do.
        .background(hovering && !active ? Theme.border.opacity(0.5) : .clear, in: Capsule())
        .onHover { hovering = $0 }
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityAction(named: closeTitle, close)
    }

    /// The track tab's icon, title and accessories, centred. Drawn twice: as the tab's button, its
    /// accessories held as empty room, and over it with only the accessories shown and clickable.
    private func trackRow(accessoriesOnly: Bool) -> some View {
        HStack(spacing: 6) {
            icon.opacity(accessoriesOnly ? 0 : 1).accessibilityHidden(accessoriesOnly)
            Text(label.isEmpty ? placeholder : label)
                .font(CompactTabMetrics.stripTabFont)
                .lineLimit(1)
                .foregroundStyle(active ? .primary : Theme.textSecondary)
                // Its colour switches with the selection, but it moves with its icon: a
                // crossfaded title drifted apart from it, and one held still was left behind.
                .contentTransition(.identity)
                .opacity(accessoriesOnly ? 0 : 1).accessibilityHidden(accessoriesOnly)
            accessories(hovering).opacity(accessoriesOnly ? 1 : 0).accessibilityHidden(!accessoriesOnly)
        }
        // A part drawn clear takes no clicks and is not read out: each is drawn once.
        .padding(.horizontal, closable ? CompactTabMetrics.trackTitleInset : 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private var trackClose: some View {
        let side = CompactTabMetrics.trackCloseSize, hit = CompactTabMetrics.trackCloseHit
        // Drawn as a 20pt circle, clicked anywhere in the tab's height from its leading edge: the
        // circle alone was a small target to hit.
        Button(action: close) {
            Image(systemName: "xmark")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(hoveringClose ? .primary : Theme.textSecondary)
                .frame(width: side, height: side)
                .background(hoveringClose ? Theme.border : .clear, in: Circle())
                .padding(.leading, CompactTabMetrics.trackCloseInset)
                .frame(width: hit, height: CompactTabMetrics.trackTabHeight, alignment: .leading)
                .contentShape(Rectangle())
        }
            .buttonStyle(.plain)
            .accessibilityLabel(closeTitle)
            .onHover { hoveringClose = $0 }
            .help("Close Tab")
            .opacity(hovering ? 1 : 0)
            .allowsHitTesting(hovering)
            .accessibilityHidden(!hovering)
    }

    private var iconTab: some View {
        Button(action: select) {
            icon.frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label.isEmpty ? placeholder : label)
        .accessibilityHint("Select tab")
        .frame(width: CompactTabMetrics.iconTabWidth, height: style == .track ? CompactTabMetrics.trackTabHeight : CompactTabMetrics.tabHeight)
        .background(hovering ? Theme.border.opacity(0.5) : .clear,
                    in: Capsule())
        .onHover { hovering = $0 }
        .help(label.isEmpty ? help : label)
        .accessibilityAction(named: closeTitle, close)
        .animation(.easeOut(duration: 0.12), value: hovering)
    }

    private var titledTab: some View {
        ZStack {
            // The title is centered in the tab; the field, while typed into, runs from the close slot
            // to the buttons and reads from the left, as Safari's address field does.
            titleAndField
                .padding(.leading, (isEditing ? CompactTabMetrics.closeSlotWidth : max(CompactTabMetrics.closeSlotWidth, accessoriesWidth)) + 4)
                .padding(.trailing, (isEditing ? accessoriesWidth : max(CompactTabMetrics.closeSlotWidth, accessoriesWidth)) + 4)
            HStack(spacing: 4) {
                closeSlot
                Spacer(minLength: 0)
                HStack(spacing: 0) { accessories(hovering) }
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { accessoriesWidth = $0 }
            }
        }
        .padding(.horizontal, CompactTabMetrics.tabPadding)
        .frame(height: CompactTabMetrics.tabHeight)
        .background(hovering && !active ? Theme.border.opacity(0.5) : .clear, in: Capsule())
        // Safari's focus ring while the field is being edited.
        .overlay { if isEditing { Capsule().strokeBorder(Theme.accent.opacity(0.6), lineWidth: 3).padding(-1) } }
        .onHover { hovering = $0 }
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityAction(named: closeTitle, close)
        .animation(.easeInOut(duration: 0.15), value: active)
        .animation(.easeOut(duration: 0.12), value: hovering)
    }

    /// Safari's leading slot: one 24pt position that holds Close at rest and the magnifying glass
    /// while the field is edited, so neither ever pushes the text sideways.
    private var closeSlot: some View {
            ZStack {
                Button(closeTitle, systemImage: Theme.Symbol.close, action: close)
                    .labelStyle(.iconOnly).buttonStyle(.plain)
                    .font(.system(size: 17))
                    .foregroundStyle(hoveringClose ? Theme.textSecondary : Theme.textTertiary)
                    .help("Close tab")
                    .opacity(showsClose ? 1 : 0)
                    .allowsHitTesting(showsClose)
                    .accessibilityHidden(!showsClose)
                // A tab with a site icon keeps it while its address is edited; the magnifying glass
                // belongs to a blank tab, or one whose site has no icon.
                if isEditing && !showsClose {
                    if searching {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 14))
                            .foregroundStyle(Theme.textTertiary)
                            .accessibilityHidden(true)
                    } else {
                        icon.accessibilityHidden(true)
                    }
                }
            }
            .frame(width: CompactTabMetrics.closeSlotWidth, height: CompactTabMetrics.closeSlotWidth)
            // On the slot, not the button: a hidden button does not hit-test, so it never hovers.
            .contentShape(Rectangle())
            .onHover { hoveringClose = $0 }
    }

    private var titleAndField: some View {
            ZStack {
                Button(action: { if !active { select() } else if editable { editing = true } }) {
                    HStack(spacing: 6) {
                        icon
                        Text(label.isEmpty ? placeholder : label)
                            .font(label.isEmpty ? CompactTabMetrics.placeholderFont : CompactTabMetrics.tabFont)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundStyle(label.isEmpty ? Theme.textTertiary : active ? .primary : Theme.textSecondary)
                            .contentTransition(.interpolate)
                    }
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(help)
                .accessibilityLabel(label.isEmpty ? placeholder : label)
                .accessibilityHint(!active ? "Select tab" : editable ? "Edit" : "")
                .opacity(isEditing ? 0 : 1)
                .allowsHitTesting(!isEditing)
                if active && editable {
                    // Mounted for the whole time the tab is selected, never inserted on demand: a
                    // focus binding set before its field exists is silently reset. Nothing here may
                    // depend on the typed text; a modifier flipping on the first character rebuilds
                    // the field and drops first responder mid-word.
                    TextField("", text: $text, prompt: Text(placeholder).font(CompactTabMetrics.placeholderFont))
                        .textFieldStyle(.plain)
                        .font(CompactTabMetrics.tabFont)
                        .multilineTextAlignment(.leading)
                        .focused($editing)
                        .onKeyPress(.downArrow) { moveHighlight(1) ? .handled : .ignored }
                        .onKeyPress(.upArrow) { moveHighlight(-1) ? .handled : .ignored }
                        .onSubmit { if submit() { editing = false } }
                        .onExitCommand { editing = false }
                        .opacity(isEditing ? 1 : 0)
                        .allowsHitTesting(isEditing)
                        .accessibilityHidden(!isEditing)
                }
            }
    }

}

/// A trailing button inside the selected tab: 24pt, icon only, faded out rather than removed so
/// the label beside it never shifts.
struct CompactTabAccessory: View {
    let title: String
    let systemImage: String
    var size: CGFloat = 15
    var tint: Color = Theme.textSecondary
    /// The slot the button occupies; a bar with several accessories packs them tighter.
    var width: CGFloat = 24
    let visible: Bool
    /// Hover is a pointer affordance: a button hidden only by hover stays reachable to VoiceOver.
    var accessible: Bool? = nil
    let action: () -> Void

    var body: some View {
        Button(title, systemImage: systemImage, action: action)
            .labelStyle(.iconOnly).buttonStyle(.plain)
            .font(.system(size: size))
            .foregroundStyle(tint)
            .frame(width: width, height: 24)
            .opacity(visible ? 1 : 0)
            .allowsHitTesting(visible)
            .accessibilityHidden(!(accessible ?? visible))
    }
}

/// One control in the bar's leading cluster: a 32pt circle that tints on hover, as Safari's do.
struct HoverCircleButton: View {
    let title: String
    let systemImage: String
    /// An icon of the app's own asset catalog, for a glyph SF Symbols lacks: drawn in place of the
    /// symbol at the symbol's size.
    var asset: String? = nil
    let enabled: Bool
    /// The glyph's colour while enabled, where it says something — a page already bookmarked.
    let tint: Color?
    let action: () -> Void
    @State private var hovering = false

    init(_ title: String, systemImage: String, enabled: Bool, tint: Color? = nil, action: @escaping () -> Void) {
        self.title = title; self.systemImage = systemImage; self.enabled = enabled; self.tint = tint; self.action = action
    }

    init(_ title: String, asset: String, enabled: Bool, tint: Color? = nil, action: @escaping () -> Void) {
        self.init(title, systemImage: "", enabled: enabled, tint: tint, action: action)
        self.asset = asset
    }

    var body: some View {
        // The circle is the button's label, so the whole 32pt disc takes the click, not just the
        // glyph inside it.
        Button(action: action) {
            Label {
                Text(title)
            } icon: {
                if let asset { Image(asset).resizable().scaledToFit().frame(width: 17, height: 17) } else { Image(systemName: systemImage) }
            }
                .labelStyle(.iconOnly)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(enabled ? tint ?? Theme.textSecondary : Theme.textTertiary.opacity(0.6))
                .frame(width: Theme.Size.largeControl, height: Theme.Size.largeControl)
                .background(hovering && enabled ? Theme.border.opacity(0.6) : .clear, in: Circle())
                .contentShape(Circle())
        }
            .buttonStyle(.plain)
            .disabled(!enabled)
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.12), value: hovering)
    }
}

/// The completion list under the field. Headings are not rows: `highlighted` indexes `items` only.
struct CompactSuggestionList<Item: Identifiable, Icon: View>: View {
    let items: [Item]
    let highlighted: Int?
    let accessibilityLabel: String
    /// The section a row sits under; nil for none.
    let heading: (Item) -> String?
    let title: (Item) -> String
    /// A second line; empty for a single-line row.
    let detail: (Item) -> String
    let pick: (Item) -> Void
    @ViewBuilder let icon: (Item) -> Icon
    static var iconSide: CGFloat { 28 }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                if let heading = heading(item), index == 0 || self.heading(items[index - 1]) != heading {
                    Text(heading).font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.textTertiary)
                        .padding(.horizontal, 10).padding(.top, index == 0 ? 4 : 8).padding(.bottom, 2)
                }
                Button { pick(item) } label: {
                    HStack(spacing: 10) {
                        icon(item).frame(width: Self.iconSide, height: Self.iconSide)
                        if detail(item).isEmpty {
                            Text(title(item)).lineLimit(1)
                        } else {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(title(item)).lineLimit(1)
                                Text(detail(item)).font(.system(size: 12)).lineLimit(1).truncationMode(.head).foregroundStyle(Theme.textTertiary)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .font(CompactTabMetrics.tabFont)
                    .padding(.horizontal, 10)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .background(highlighted == index ? Theme.accentBackground : .clear, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(8)
        // Up to its width, and no wider than the panel it hangs in.
        .frame(maxWidth: 560)
        .suggestionGlass()
        .accessibilityLabel(accessibilityLabel)
    }
}

/// A symbol standing in for a favicon in a suggestion row: a search, or a file.
struct CompactSuggestionSymbol: View {
    let systemImage: String

    var body: some View {
        Image(systemName: systemImage).font(.system(size: 14, weight: .medium)).foregroundStyle(Theme.textSecondary)
            .frame(width: 28, height: 28)
            .background(Theme.surfaceHover, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }
}

/// Down/Up over a suggestion list of `count` rows: positions nil (none) through count-1, wrapping.
func compactHighlight(_ highlighted: Int?, moving delta: Int, count: Int) -> Int? {
    // Shift to 0-based, step, wrap, shift back.
    let next = ((highlighted ?? -1) + 1 + delta + count + 1) % (count + 1) - 1
    return next == -1 ? nil : next
}

/// The suggestion list's panel: Liquid Glass in a glass bar, the window surface with a
/// hairline otherwise.
private extension View {
    func suggestionGlass() -> some View { modifier(SuggestionGlass()) }
}

/// The "+" menu's panel: Liquid Glass with wide corners.
private struct ChoiceMenuGlass: ViewModifier {
    func body(content: Content) -> some View {
        content.glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }
}

private struct SuggestionGlass: ViewModifier {
    @Environment(\.compactTabStyle) private var style
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        if style == .capsule {
            content.glassEffect(.regular, in: shape)
        } else {
            content.background(Color(nsColor: .windowBackgroundColor), in: shape)
                .overlay(shape.strokeBorder(Theme.border, lineWidth: Theme.Size.hairline))
                .shadow(color: .black.opacity(0.18), radius: 14, y: 6)
        }
    }
}

/// The bar's chrome buttons share one look: 32pt tall, icon-only at 20pt, plain buttons over a
/// Liquid Glass capsule. In a bar drawn without
/// glass (`outlined`) they sit on the pane's own colour with a one-pixel outline.
extension View {
    func barGlass(iconOnly: Bool = true) -> some View { modifier(BarGlass(iconOnly: iconOnly)) }
    /// A round button's label beside the pane's strip: as tall as the track, all of it clickable.
    func paneRoundLabel() -> some View {
        frame(width: CompactTabMetrics.trackHeight, height: CompactTabMetrics.trackHeight).contentShape(Circle())
    }
    /// The round button's glass beside the pane's strip, each its own, as the toolbar's are.
    func paneRoundGlass() -> some View { modifier(PaneRoundGlass()) }
}

private struct PaneRoundGlass: ViewModifier {
    func body(content: Content) -> some View {
        content.glassEffect(.regular.interactive(), in: Circle())
    }
}

private struct BarGlass: ViewModifier {
    let iconOnly: Bool
    @Environment(\.compactTabStyle) private var style
    func body(content: Content) -> some View {
        let base = content.labelStyle(iconOnly ? AnyLabelStyle(SquareIconLabelStyle()) : AnyLabelStyle(.titleAndIcon))
            .buttonStyle(.plain)
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(Theme.textSecondary)
            .frame(height: Theme.Size.largeControl)
        if style == .capsule {
            base.glassEffect(.regular.interactive(), in: Capsule())
        } else if style == .outlined {
            // Beside the address's pill, as tall as it: the 32pt buttons sit inside, as the
            // selected tab sits inside the pill. On the pane's own colour, with only the outline to
            // set it apart: a grey fill read as a disabled control.
            let inset = (CompactTabMetrics.pillHeight - Theme.Size.largeControl) / 2
            base.padding(.horizontal, inset)
                .frame(minWidth: CompactTabMetrics.pillHeight, minHeight: CompactTabMetrics.pillHeight)
                .backdropFill(Theme.paneBackground, in: Capsule())
                .pixelOutline(Capsule())
        } else {
            base.backdropFill(Theme.surfaceHover, in: Capsule())
                .pixelOutline(Capsule())
        }
    }
}

/// The outline of the bar's shapes drawn without glass — the pill, its buttons' capsules, the
/// pane's address and file rows: one display pixel, lighter than the theme's one-point hairline.
private struct PixelOutline<S: InsettableShape>: ViewModifier {
    let shape: S
    @Environment(\.displayScale) private var scale
    func body(content: Content) -> some View {
        content.overlay(shape.strokeBorder(Theme.border, lineWidth: 1 / max(scale, 1)))
    }
}

extension View {
    func pixelOutline<S: InsettableShape>(_ shape: S) -> some View { modifier(PixelOutline(shape: shape)) }
}

/// The pill's clip for tabs sliding in and out. Tabs only ever travel sideways, so the pill's round
/// ends are what has to cut them. Between the ends it is open above and below, for what the
/// selected tab draws past its own edge: the capsule's shadow and the focus ring.
private struct PillSlideClip: Shape {
    func path(in rect: CGRect) -> Path {
        let slack = (CompactTabMetrics.barHeight - CompactTabMetrics.pillHeight) / 2
        return Capsule().path(in: rect).union(Path(rect.insetBy(dx: rect.height / 2, dy: -slack)))
    }
}

/// The selected tab of a track: Liquid Glass, as the toolbar's buttons are.
struct TrackActiveTab: View {
    var body: some View {
        Color.clear.glassEffect(.regular.interactive(), in: Capsule())
    }
}

/// The outer pill around Safari's tabs; a track's is drawn by the bar around its "+" too.
private struct PillShape: ViewModifier {
    let style: CompactTabStyle
    func body(content: Content) -> some View {
        if style == .track {
            content.frame(height: CompactTabMetrics.trackTabHeight)
        } else {
            content
                .padding(CompactTabMetrics.pillInset)
                .frame(height: CompactTabMetrics.pillHeight)
                // Outlined, the pane's own colour: one hairline, as its buttons have, not a grey band
                // between the outline and the selected tab.
                .backdropFill(style == .outlined ? Theme.paneBackground : Theme.surfaceHover, in: Capsule())
                // A tab sliding in starts a full width to the right: keep it inside the pill.
                .clipShape(PillSlideClip())
                .pixelOutline(Capsule())
        }
    }
}

/// The raised background of the selected tab: Liquid Glass in a capsule bar, a lifted capsule otherwise.
struct ActiveTabCapsule: View {
    @Environment(\.compactTabStyle) private var style
    var body: some View {
        if style == .capsule {
            Color.clear.glassEffect(.regular.interactive(), in: Capsule())
        } else if style == .outlined {
            // Nothing raised: the outlined pill is the field, its outline the only edge.
            Color.clear
        } else {
            BackdropFill(color: Color(nsColor: .controlBackgroundColor), shape: Capsule())
                .shadow(color: .black.opacity(0.12), radius: 2, y: 1)
        }
    }
}

/// Type-erased label style, so one modifier can pick between two.
private struct AnyLabelStyle: LabelStyle {
    private let make: (Configuration) -> AnyView
    init<S: LabelStyle>(_ style: S) { make = { AnyView(style.makeBody(configuration: $0)) } }
    func makeBody(configuration: Configuration) -> some View { make(configuration) }
}
