import AppKit
import SwiftUI

/// A segmented switch: the options share one grey pill, and the chosen one is the pane strip's
/// selected tab (`TrackActiveTab`), in Liquid Glass. As tall as the toolbar's own controls
/// (`Theme.Size.toolbarControl`), so it lines up with the toolbar's controls. The glass slides to the
/// next choice, whatever made it: a click, a key or the app.
struct SegmentedPicker<Option: Hashable & Identifiable>: View {
    let title: String
    let options: [Option]
    let label: (Option) -> String
    /// Each option's symbol, drawn in place of its name; the name is then its tooltip.
    var symbol: ((Option) -> String)? = nil
    @Binding var selection: Option
    @Namespace private var slide
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 0) {
            ForEach(options) { option in
                let selected = option == selection
                // The padded capsule is the label, so all of it takes the click.
                Button { selection = option } label: {
                    Group {
                        // A symbol at the toolbar's own size and weight, as the native segmented
                        // control drew it: each segment 43pt, as that control's were.
                        if let symbol {
                            Image(systemName: symbol(option)).font(.system(size: 16)).frame(width: 23)
                        } else {
                            Text(label(option)).font(.system(size: 13, weight: .medium))
                        }
                    }
                    .foregroundStyle(selected ? AnyShapeStyle(.primary) : AnyShapeStyle(Theme.textSecondary))
                    .padding(.horizontal, symbol == nil ? 12 : 10)
                    .frame(maxHeight: .infinity)
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help(symbol == nil ? "" : label(option))
                .matchedGeometryEffect(id: option, in: slide)
            }
        }
        // One thumb, which stands where the chosen side is: glass taken away and put in would fade.
        .background { TrackActiveTab().matchedGeometryEffect(id: selection, in: slide, isSource: false) }
        .animation(reduceMotion ? nil : segmentSlide, value: selection)
        .modifier(SegmentPill())
        .fixedSize()
        // To VoiceOver and UI tests it is what it stands for: a segmented control of radio buttons.
        .accessibilityRepresentation {
            Picker(title, selection: $selection) {
                ForEach(options) { Text(label($0)).tag($0) }
            }
            .pickerStyle(.segmented)
        }
    }
}

/// How a switch's thumb goes to the next choice.
let segmentSlide = Animation.snappy(duration: 0.22)

/// A page's tabs (`PillSwitch`) at the head of a row; `trailing` sits at the row's far end, outside
/// the pill. `id` is the row's accessibility id and prefixes each tab's, as `<id>-<value id>`.
struct PillTabs<Value: Hashable & Identifiable, Trailing: View>: View {
    let values: [Value]
    let selection: Value
    let title: (Value) -> String
    /// How many a tab lists, beside its title; nil says nothing.
    var count: (Value) -> Int? = { _ in nil }
    let id: String
    let select: (Value) -> Void
    /// What sits at the row's far end: controls that apply to every tab.
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: 12) {
            PillSwitch(values: values, selection: selection, title: title, count: count, id: id, select: select)
            Spacer(minLength: 0)
            trailing
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(id)
    }
}

/// A choice of one in one grey pill, the chosen one a raised thumb, as the system's segmented
/// control draws it, sliding to the next choice. `id` prefixes each one's accessibility id, as
/// `<id>-<value id>`.
struct PillSwitch<Value: Hashable & Identifiable>: View {
    let values: [Value]
    let selection: Value
    let title: (Value) -> String
    /// How many a tab lists, beside its title; nil says nothing.
    var count: (Value) -> Int? = { _ in nil }
    let id: String
    var height = Theme.Size.toolbarControl
    var fontSize: CGFloat = 13
    /// Either side of each title.
    var padding: CGFloat = 12
    var track = Theme.surfaceHover
    let select: (Value) -> Void
    @Namespace private var slide
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 0) {
            ForEach(values) { value in
                let selected = value == selection
                Button {
                    withAnimation(reduceMotion ? nil : segmentSlide) { select(value) }
                } label: {
                    HStack(spacing: 5) {
                        Text(title(value))
                            .fontWeight(.medium)
                            .foregroundStyle(selected ? AnyShapeStyle(.primary) : AnyShapeStyle(Theme.ink2))
                        if let count = count(value) {
                            Text(count, format: .number).monospacedDigit()
                                .foregroundStyle(selected ? Theme.ink2 : Theme.ink3)
                        }
                    }
                    .font(.system(size: fontSize))
                    .padding(.horizontal, padding)
                    .frame(maxHeight: .infinity)
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .matchedGeometryEffect(id: value, in: slide)
                .accessibilityIdentifier("\(id)-\(value.id)")
                .accessibilityAddTraits(selected ? [.isSelected, .isButton] : .isButton)
            }
        }
        // One thumb, behind every title, so it covers none on its way.
        .background {
            Capsule()
                .fill(Theme.segmentSelected)
                .shadow(color: Theme.segmentThumbShadow, radius: 1, y: 1)
                .pixelOutline(Capsule())
                .matchedGeometryEffect(id: selection, in: slide, isSource: false)
        }
        // A choice made elsewhere than on the switch slides too.
        .animation(reduceMotion ? nil : segmentSlide, value: selection)
        .modifier(SegmentPill(height: height, track: track))
        .fixedSize()
    }
}

extension PillTabs where Trailing == EmptyView {
    init(values: [Value], selection: Value, title: @escaping (Value) -> String,
         count: @escaping (Value) -> Int? = { _ in nil }, id: String, select: @escaping (Value) -> Void) {
        self.init(values: values, selection: selection, title: title, count: count, id: id, select: select) { EmptyView() }
    }
}

/// Buttons that go together, beside a segmented pill: one capsule as tall as the pill, on the
/// pane's own colour with an outline round it and a divider between them — the run controls'
/// shape, without glass. A grey fill read as disabled. The outline is one display pixel, as the
/// bar's other buttons' are (`barGlass`, outlined).
struct ButtonGroup<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        HStack(spacing: 0) { content() }
            .padding(.horizontal, 2)
            .frame(height: Theme.Size.toolbarControl)
            .background(Theme.paneBackground, in: Capsule())
            .pixelOutline(Capsule())
    }
}

/// The pill a segmented switch sits in: the toolbar's control height and the theme's hover grey
/// unless told otherwise, a one-pixel outline round it.
private struct SegmentPill: ViewModifier {
    var height = Theme.Size.toolbarControl
    var track = Theme.surfaceHover

    func body(content: Content) -> some View {
        content
            .padding(CompactTabMetrics.pillInset)
            .frame(height: height)
            .background(track, in: Capsule())
            .pixelOutline(Capsule())
    }
}

