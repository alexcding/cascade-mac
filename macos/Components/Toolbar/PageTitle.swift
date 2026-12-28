import SwiftUI

/// The page name at the toolbar's leading edge, drawn flat with no glass capsule, in the size and
/// colour a unified toolbar sets its own title (measured from an `NSWindow` with
/// `titleVisibility = .visible`) and a lighter weight. The window's own title
/// is hidden, so every screen names itself in its toolbar. An optional accessory (the session's IDE,
/// say) sits before the title. It starts where AppKit starts a visible title, `leadingInset` in from
/// where the toolbar puts a first item after the sidebar's divider (measured the same way).
struct PageTitle<Accessory: View>: View {
    var project: String? = nil
    let title: String
    @ViewBuilder let accessory: () -> Accessory

    init(project: String? = nil, title: String, @ViewBuilder accessory: @escaping () -> Accessory) {
        self.project = project
        self.title = title
        self.accessory = accessory
    }

    var body: some View {
        HStack(spacing: 8) {
            accessory()
            HStack(spacing: 6) {
                if let project { TitleProject(name: project) }
                // No wider than its words: a frame's `maxWidth` would take the project's room.
                TitleCap(width: Self.maxWidth) {
                    Text(title).font(.windowTitle).foregroundStyle(.primary).lineLimit(1).truncationMode(.tail)
                }
                .layoutPriority(1)
            }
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
    init(project: String? = nil, title: String) { self.init(project: project, title: title) { EmptyView() } }
}

/// The project a session is in, quiet before its name with a slash between. Short of room, it gives way first.
struct TitleProject: View {
    let name: String

    var body: some View {
        HStack(spacing: 6) {
            TitleCap(width: 160) { Text(name).lineLimit(1).truncationMode(.tail) }
            Text(verbatim: "/").foregroundStyle(Theme.textTertiary).fixedSize().accessibilityHidden(true)
        }
        .font(.windowTitle).foregroundStyle(Theme.textSecondary)
    }
}

extension Font {
    /// Every screen's title, a session's too: 15 points, as `NSWindow` sets its visible title, but medium where that is semibold.
    static let windowTitle = Font.system(size: 15, weight: .medium)
}
