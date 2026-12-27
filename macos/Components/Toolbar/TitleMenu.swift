import AppKit
import SwiftUI

/// A label that drops a menu under its leading edge, as wide as the menu's own items make it. A SwiftUI
/// `Menu` makes its menu as wide as its label at least, and a title can be as long as the toolbar.
struct TitleMenu<Items: View, Title: View>: View {
    @ViewBuilder let items: () -> Items
    @ViewBuilder let label: () -> Title
    @State private var anchor = MenuAnchor()

    var body: some View {
        Button { anchor.drop(items()) } label: { label().contentShape(Rectangle()) }
            .buttonStyle(.plain)
            .background { MenuAnchorView(anchor: anchor) }
    }
}

/// The view the menu hangs from.
@MainActor private final class MenuAnchor {
    weak var view: NSView?

    func drop(_ items: some View) {
        nonisolated(unsafe) let menu = NSHostingMenu(rootView: items)
        // From the run loop, not from the press: an open menu holds its caller until it closes, and one that is
        // a task of the main actor's would hold every other with it, the loading of the menu's own lists included.
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            MainActor.assumeIsolated {
                guard let view = self?.view, view.window != nil else { return }
                menu.popUp(positioning: nil, at: NSPoint(x: -8, y: view.isFlipped ? view.bounds.maxY + 6 : -6), in: view)
            }
        }
    }
}

private struct MenuAnchorView: NSViewRepresentable {
    let anchor: MenuAnchor

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        anchor.view = view
        return view
    }
    func updateNSView(_ view: NSView, context: Context) { anchor.view = view }
}
