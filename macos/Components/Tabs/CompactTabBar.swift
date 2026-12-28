import Foundation

/// The sizes of the pane's strip (`TabTrack`) and of the bars drawn as Safari's compact one is, a field in a pill.
enum CompactTabMetrics {
    /// The pane's strip, in its title-bar zone, as Raycast Agents' side panel draws it: a 36pt
    /// track holding capsule tabs that share its whole width, Inset as the
    /// review bar's segment pill is (`pillInset`), so the two rows' gaps match.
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
    /// Safari's compact bar: a 36pt field inside a 40pt pill, 15pt text.
    static let pillHeight: CGFloat = 40
    static let tabHeight: CGFloat = 36
    static let barHeight: CGFloat = 56
    /// The least a tab can be and still show its title, and the least the selected tab can be and
    /// still be typed into. An icon-only tab is exactly its icon slot.
    static let minTitledTabWidth: CGFloat = 120
    /// A track's tab keeps its title down to this, as Raycast's do; past it, every unselected tab
    /// goes to its icon.
    static let minTrackTitledTabWidth: CGFloat = 120
    static let minActiveTabWidth: CGFloat = 180
    static let iconTabWidth: CGFloat = 36
    static let tabSpacing: CGFloat = 2
    /// The address's side padding, and the leading slot inside it that holds its icon while it is typed.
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

/// Something a track's "+" opens.
struct CompactTabNewItem: Identifiable {
    let id: String
    let title: String
    /// A few words on what it is for, shown on a new tab's card and not in the menu.
    var detail = ""
    let symbol: String
    let action: () -> Void
}

/// Down/Up over a suggestion list of `count` rows: positions nil (none) through count-1, wrapping.
func compactHighlight(_ highlighted: Int?, moving delta: Int, count: Int) -> Int? {
    // Shift to 0-based, step, wrap, shift back.
    let next = ((highlighted ?? -1) + 1 + delta + count + 1) % (count + 1) - 1
    return next == -1 ? nil : next
}
