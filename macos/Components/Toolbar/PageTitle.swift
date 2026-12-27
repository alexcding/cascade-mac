import SwiftUI

/// The page name at the toolbar's leading edge, drawn flat with no glass capsule, in the size and
/// colour a unified toolbar sets its own title (measured from an `NSWindow` with
/// `titleVisibility = .visible`) and a lighter weight. The window's own title
/// is hidden, so every screen names itself in its toolbar. An optional accessory (the session's IDE,
/// say) sits before the title. It starts where AppKit starts a visible title, `leadingInset` in from
/// where the toolbar puts a first item after the sidebar's divider (measured the same way).
struct PageTitle<Accessory: View>: View {
    let title: String
    @ViewBuilder let accessory: () -> Accessory

    init(title: String, @ViewBuilder accessory: @escaping () -> Accessory) {
        self.title = title
        self.accessory = accessory
    }

    var body: some View {
        HStack(spacing: 8) {
            accessory()
            Text(title).font(.windowTitle).foregroundStyle(.primary).lineLimit(1).truncationMode(.tail)
                .frame(maxWidth: Self.maxWidth, alignment: .leading)
        }
        .buttonStyle(.plain)
        .padding(.leading, Self.leadingInset)
    }

    /// The text of a visible title starts 21.5 points past the sidebar's divider; a first item, 5.5.
    static var leadingInset: CGFloat { 16 }
    /// The longest a title is drawn, before it is cut.
    static var maxWidth: CGFloat { 400 }
}

extension PageTitle where Accessory == EmptyView {
    init(title: String) { self.init(title: title) { EmptyView() } }
}

extension Font {
    /// Every screen's title, a session's too: 15 points, as `NSWindow` sets its visible title, but medium where that is semibold.
    static let windowTitle = Font.system(size: 15, weight: .medium)
}
