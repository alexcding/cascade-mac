import SwiftUI

/// What the **+** opens, as Claude's does: a card of rows that grows out of it over the message box, the files first.
struct PlusMenu: View, Animatable {
    let draft: String
    let takesFiles: Bool
    let pick: (FileSource) -> Void
    let apply: (ComposerTool) -> Void
    let close: () -> Void
    let opening: Bool
    /// How far it is open.
    nonisolated private var part: Double
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .title2) private var height: CGFloat = 56.5

    /// Its place from the box's lower left corner, and where in it the **+** is.
    static let offset = CGSize(width: -2, height: 4)
    private static let plus = UnitPoint(x: 0.03, y: 0.97)

    nonisolated var animatableData: Double {
        get { part }
        set { part = newValue }
    }

    init(open: Bool, draft: String, takesFiles: Bool, pick: @escaping (FileSource) -> Void, apply: @escaping (ComposerTool) -> Void, close: @escaping () -> Void) {
        (opening, part) = (open, open ? 1 : 0)
        (self.draft, self.takesFiles, self.pick, self.apply, self.close) = (draft, takesFiles, pick, apply, close)
    }

    /// Measured of Claude's: open in a third of a second, gone in half of that.
    static func motion(_ open: Bool) -> Animation { .smooth(duration: open ? 0.28 : 0.2) }

    /// The words go sooner than the card does.
    private var words: Double { opening ? part : max(0, part * 2 - 1) }

    var body: some View {
        if part > 0.005 {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(FileSource.allCases, id: \.self) { source in
                    row(source.title, source.icon) { pick(source) }.disabled(!takesFiles || !source.available)
                }
                Divider().padding(.horizontal, 24).padding(.vertical, 6)
                ForEach(ComposerTool.available(draft: draft), id: \.self) { tool in
                    row(LocalizedStringKey(tool.title), tool == .commands ? Image("Menu/skills") : Image(systemName: tool.symbol)) { apply(tool) }.foregroundStyle(tool == .clear ? .red : .primary)
                }
            }
            .opacity(words)
            .padding(.vertical, 8).frame(minWidth: 270).fixedSize()
            .glassEffect(.regular, in: .rect(cornerRadius: 36))
            .scaleEffect(reduceMotion ? 1 : 0.1 + 0.9 * part, anchor: Self.plus)
            .opacity(reduceMotion ? part : min(1, part * 8))
            .background {
                // A touch anywhere else puts it away and does nothing more.
                if opening {
                    Color.clear.frame(width: 4000, height: 4000).contentShape(.rect)
                        .gesture(DragGesture(minimumDistance: 0).onChanged { _ in close() }).accessibilityHidden(true)
                }
            }
            .allowsHitTesting(opening)
            .offset(Self.offset)
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            .accessibilityElement(children: .contain).accessibilityAddTraits(.isModal).accessibilityAction(.escape, close)
        }
    }

    private func row(_ title: LocalizedStringKey, _ icon: Image, action: @escaping () -> Void) -> some View {
        Button {
            close()
            action()
        } label: {
            HStack(spacing: 16) {
                icon.font(.system(size: 22)).frame(width: 25)
                Text(title).font(.title2).lineLimit(1)
            }
            .padding(.leading, 24).padding(.trailing, 24).frame(maxWidth: .infinity, minHeight: height, alignment: .leading)
        }.buttonStyle(Pressed())
    }

    private struct Pressed: ButtonStyle {
        @Environment(\.isEnabled) private var enabled
        func makeBody(configuration: Configuration) -> some View {
            configuration.label.opacity(enabled ? 1 : 0.35).contentShape(.rect)
                .background { RoundedRectangle(cornerRadius: 28).fill(.primary.opacity(configuration.isPressed ? 0.08 : 0)).padding(.horizontal, 8) }
        }
    }
}
