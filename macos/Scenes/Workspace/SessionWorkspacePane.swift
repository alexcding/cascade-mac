import SwiftUI

/// A session's context pane, beside its terminal: the window's inspector column, which reaches the
/// window's top (`MainSplitViewController`). The pane draws its tab strip in the title-bar zone, as
/// Xcode's inspector does — AppKit reports the zone as the safe area — clear of the toolbar's pane
/// toggle at its trailing end. The strip is part of the column, so it slides with it, and showing
/// or hiding the pane changes no toolbar item. Over a web page the next row is its navigation and
/// address, the field's suggestions hanging under it over the page; a new tab has none until it is
/// made a web page, as Raycast Agents' panel has no address. Over Diff, its review controls.
struct SessionWorkspacePane: View {
    let context: WorkspaceContext
    let model: SessionWorkspaceViewModel

    /// What the toolbar's pane section takes of the zone's trailing end — New Tab and the pane's
    /// toggle — and a gap before it, so the track's end stays in sight. Neither item has a view to
    /// measure: the two end 6pt from the window's edge, the first's leading edge 90pt
    /// in (measured from a capture of the window, with Maximize where New Tab is).
    private static let toggleInset: CGFloat = 90 + 8

    var body: some View {
        GeometryReader { proxy in
            VStack(spacing: 0) {
                BrowserCompactTabBar(context: context, model: model,
                                     placement: .titleBar(height: proxy.safeAreaInsets.top, trailingInset: Self.toggleInset), part: .tabs)
                    // Over the rows under it: the "+"'s list hangs from the strip over the pane. Above
                    // the address row too, which raises itself (1) over the page for its suggestions.
                    .zIndex(2)
                if model.showsChanges {
                    ReviewBar(context: context, diff: model.diff)
                    Divider()
                } else if context.activePage?.controls.showsAddressRow == true {
                    BrowserCompactTabBar(context: context, model: model, part: .address)
                    Divider()
                }
                SessionWorkspaceContextBody(context: context, model: model)
            }
            .ignoresSafeArea(.container, edges: .top)
        }
        .onChange(of: model.simulator == nil, initial: true) { _, ended in if ended { model.leaveEndedSimulator() } }
    }
}
