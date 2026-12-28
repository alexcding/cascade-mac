import AppKit
import SwiftUI

// The composer, in pieces: one sheet of Liquid Glass with the text on it, and at its foot one row of
// "+", the agent and its model, and the round arrow, with what New Task starts in on a tray over it
// (`ComposerTray`). New Task's Start
// (`ProjectComposerView`, `NewTaskChatComposer`), a pane's Chat tab (`PaneChatComposer`) and every chat's
// message box (`ChatPageComposerView`) are built from them.

/// The sheet: the `field`, anything the message needs besides `below` it, and the row of controls:
/// `leading`, `chips`, then at its end `agent` and `start`. Too narrow for them all, as a pane may be, the
/// chips take a row of their own.
struct ComposerSheet<Field: View, Below: View, Leading: View, Chips: View, Agent: View, Start: View>: View {
    @ViewBuilder let field: Field
    @ViewBuilder let below: Below
    @ViewBuilder let leading: Leading
    @ViewBuilder let chips: Chips
    @ViewBuilder let agent: Agent
    @ViewBuilder let start: Start

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                field.frame(maxWidth: .infinity, minHeight: ComposerMetrics.fieldHeight, alignment: .topLeading)
                below
            }
            .padding(.horizontal, 8)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 4) { leading; chips; Spacer(minLength: 8); agent; start }
                VStack(spacing: 6) {
                    HStack(spacing: 4) { chips; Spacer(minLength: 0) }
                    HStack(spacing: 4) { leading; Spacer(minLength: 0); agent; start }
                }
            }
        }
        .padding(.top, 18).padding([.horizontal, .bottom], ComposerMetrics.inset)
        .background { ComposerGlass() }
    }
}

/// New Task's sheet with what it starts in on a grey tray that comes out from behind its top: the project, and a
/// task's branch. While something is dictated they wait: another project is another box, and what was said would be lost.
struct ComposerTray<Chips: View, Sheet: View>: View {
    var dictating = false
    @ViewBuilder let chips: Chips
    @ViewBuilder let sheet: Sheet

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) { chips; Spacer(minLength: 0) }
                .disabled(dictating)
                .padding(.horizontal, 8).padding(.vertical, 8)
                .background(Theme.composerFill, in: TrayShape())
                .padding(.horizontal, TrayShape.inset)
            sheet
        }
    }
}

/// The tray: it meets the sheet's round corners and stops there: under the glass it would show through.
private struct TrayShape: Shape {
    static let inset: CGFloat = 14

    func path(in rect: CGRect) -> Path {
        let behind = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height + 24)
        let sheet = CGRect(x: rect.minX - Self.inset, y: rect.maxY, width: rect.width + 2 * Self.inset, height: 110)
        return UnevenRoundedRectangle(topLeadingRadius: 18, topTrailingRadius: 18, style: .continuous).path(in: behind)
            .subtracting(ComposerMetrics.shape.path(in: sheet))
    }
}

extension Glass {
    /// The message box's and the session's glass menu's: clear, in the page's own colour, as clear glass alone is grey on a plain page.
    @MainActor static var sheet: Glass { .clear.tint(Theme.paneBackground.opacity(0.3)) }
}

/// A soft shadow round a sheet of clear glass, the message box's and the session's glass menu's. Only outside the shape:
/// under it, it would show through the glass and grey it.
struct GlassShadow: View {
    let shape: RoundedRectangle

    var body: some View {
        ZStack {
            shape.fill(.black).shadow(color: Theme.glassShadow, radius: 12, y: 4)
            shape.fill(.black).blendMode(.destinationOut)
        }
        .compositingGroup()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// The top and bottom edge of a sheet of glass on a light page. Glass lights them white, which a white page hides, while its
/// sides show: a fine line stands in for them, gone by the end of the corners, where the glass's own edge goes on.
struct GlassRim: View {
    let shape: RoundedRectangle
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if colorScheme == .light {
            // The glass draws less of its own edge the further round a corner, as measured on the page.
            let corner = shape.cornerSize.height
            let fade = Gradient(stops: [.init(color: .black, location: 0), .init(color: .black.opacity(0.6), location: 0.12),
                                        .init(color: .black.opacity(0.36), location: 0.5), .init(color: .clear, location: 1)])
            shape.strokeBorder(Theme.glassRim, lineWidth: 0.5)
                .mask {
                    VStack(spacing: 0) {
                        LinearGradient(gradient: fade, startPoint: .top, endPoint: .bottom).frame(height: corner)
                        Spacer(minLength: 0)
                        LinearGradient(gradient: fade, startPoint: .bottom, endPoint: .top).frame(height: corner)
                    }
                }
                // Out over the glass's white rim, which is just outside its shape and would show as a white line round this one.
                .padding(.vertical, -0.5)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

/// What a message box, or what stands in its place, is made of. Behind the content, not around it, so the text and marks on
/// it keep their own colours. The system's clear glass, lightly in the page's colour (`Glass.sheet`), with a soft shadow round it
/// (`GlassShadow`) and, on a light page, a line for the edges that page hides (`GlassRim`). How frosted it is, is the person's own (System Settings, Appearance, Liquid Glass). What is behind it is
/// faint in the glass's own shape, so nothing of that shows past its corners.
struct ComposerGlass: View {
    var body: some View {
        ZStack {
            GlassShadow(shape: ComposerMetrics.shape)
            ComposerMetrics.shape.fill(Theme.paneBackground.opacity(0.7))
            Color.clear.glassEffect(.sheet, in: ComposerMetrics.shape)
            GlassRim(shape: ComposerMetrics.shape)
        }
    }
}

enum ComposerMetrics {
    static let shape = RoundedRectangle(cornerRadius: 24, style: .continuous)
    /// The sheet's rim around the row.
    static let inset: CGFloat = 10
    /// "+" and the arrow.
    static let control: CGFloat = 32
    /// The row's other controls: their height and side padding.
    static let rowControl: CGFloat = 28
    static let rowPadding: CGFloat = 10
    static let font: CGFloat = 15
    /// The widest a sheet is, in every chat, New Task and a pane's form. With one line in it, it is 110 high. The conversation over it is as wide
    /// (`chat.rs` `row`).
    static let width: CGFloat = 810
    /// The text's room before it grows: two lines (`ComposerScrollView.minLines`).
    static let fieldHeight: CGFloat = 36
    /// The margin of a page a sheet stands on, and the message line beside the sheet with the gap between.
    static let page: CGFloat = 28
    static let messageGap: CGFloat = 6
    static let messageLine: CGFloat = 16
    /// Under a sheet at the foot of its page, a chat's and New Task's alike: close to it, as ChatGPT's is.
    static let foot: CGFloat = 16
}

extension View {
    /// The ring round a message box while files are over it.
    func composerDropRing(_ shown: Bool) -> some View {
        overlay(ComposerMetrics.shape.strokeBorder(Theme.accent, lineWidth: 2).opacity(shown ? 1 : 0).allowsHitTesting(false))
    }
}

/// Reserve a line above the sheet in New Task and New Chat so a message doesn't shift the layout.
struct ComposerMessageLine<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        ZStack(alignment: .leading) { content }
            .font(.system(size: 12)).lineLimit(2)
            .frame(maxWidth: .infinity, minHeight: ComposerMetrics.messageLine, alignment: .leading)
            .padding(.horizontal, 10)
    }
}

extension View {
    /// The margins of a page whose sheet stands at its foot.
    func composerPage() -> some View {
        padding([.top, .horizontal], ComposerMetrics.page).padding(.bottom, ComposerMetrics.foot)
    }

    /// The one size of the row's controls.
    func composerRowControl() -> some View {
        padding(.horizontal, ComposerMetrics.rowPadding).frame(height: ComposerMetrics.rowControl)
    }
}

/// The sheet's "+", at its leading corner.
struct ComposerPlus: View {
    var active = false

    var body: some View {
        Image(systemName: "plus").font(.system(size: 14, weight: .medium)).foregroundStyle(Theme.textSecondary)
            .frame(width: ComposerMetrics.control, height: ComposerMetrics.control)
            .background(Circle().fill(Theme.composerFill)).background(Circle().fill(active ? Theme.composerFill : .clear)).contentShape(Circle())
    }
}

/// Start: the round arrow at the sheet's corner.
struct ComposerStartButton: View {
    let enabled: Bool
    /// Something is on its way, a list or the start itself: a spinner in the arrow's place.
    var busy = false
    var symbol = "arrow.up"
    /// Its tooltip and accessibility label.
    let label: String
    let identifier: String
    let action: () -> Void

    /// Stop's square is drawn as large as the "+" (`ComposerPlus`).
    private var glyphSize: CGFloat {
        switch symbol {
        case "arrow.up": 15
        case "stop.fill": 14
        default: 12
        }
    }

    var body: some View {
        Button(action: action) {
            // Start's own colour is the text's, not the accent: black on a light page, white on a dark one.
            Image(systemName: symbol).font(.system(size: glyphSize, weight: .semibold))
                .foregroundStyle(Theme.onProminent)
                .frame(width: ComposerMetrics.control, height: ComposerMetrics.control)
                .background(Circle().fill(enabled ? Theme.prominent : Color(nsColor: .tertiaryLabelColor)))
                .opacity(busy ? 0 : 1)
                .overlay { if busy { ProgressView().controlSize(.small) } }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .help(label)
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
    }
}

/// The row's agent menu: the agent's mark, its model and effort, opening `chooser` under it.
struct ComposerAgentButton<Chooser: View>: View {
    let agent: SessionAgent
    let title: String
    var detail: String?
    let help: String
    let identifier: String
    /// Read in place of the title while the panel is open, as the page's trigger reads "Select
    /// effort" while its picker is: the label does not change width under the panel.
    var openLabel: String? = nil
    /// Who else opens the panel, when something besides the button does.
    var opened: Binding<Bool>? = nil
    /// The panel that hangs under the button; it is handed what closes it.
    @ViewBuilder let chooser: (_ close: @escaping () -> Void) -> Chooser
    @State private var open = false
    @State private var hovering = false

    var body: some View {
        let open = opened ?? $open
        Button { open.wrappedValue.toggle() } label: {
            HStack(spacing: 6) {
                StartAgentMark(agent: agent)
                if open.wrappedValue, let openLabel {
                    Text(openLabel).foregroundStyle(.secondary).lineLimit(1)
                } else {
                    Text(title).foregroundStyle(.primary).lineLimit(1)
                    if let detail { Text(detail).foregroundStyle(.secondary).lineLimit(1) }
                }
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(.tertiary)
            }
            .font(.system(size: 13))
            .composerRowControl()
            .background(Capsule().fill(open.wrappedValue || hovering ? Theme.composerFill : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).fixedSize()
        .onHover { hovering = $0 }
        .floatingPanel(isPresented: open) { chooser { open.wrappedValue = false } }
        .help(help)
        .accessibilityIdentifier(identifier)
    }
}

/// One of the quiet controls on New Task's tray and in a box's row: a symbol and a name, on a soft fill under the
/// pointer or while what it opens is open.
struct ComposerChip: View {
    let symbol: String
    let title: String
    var chevron = false
    var active = false
    var interactive = true
    /// A choice to keep an eye on, as full access is; the row's own quiet ink otherwise.
    var tint: Color? = nil
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).font(.system(size: 12)).foregroundStyle(tint ?? Theme.textSecondary)
            // Capped, not framed: a `.frame(maxWidth:)` takes the whole 220 whenever it is offered it.
            WidthCap(limit: 220) { Text(title).lineLimit(1).truncationMode(.middle) }
            if chevron { Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(.tertiary) }
        }
        .font(.system(size: 13))
        .foregroundStyle(tint ?? Color.primary.opacity(0.8))
        .composerRowControl()
        .background(Capsule()
            .fill(interactive && (active || hovering) ? Theme.composerFill : .clear))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
}

/// Its one view at its own width, but never wider than `limit`: a longer one is offered `limit` and truncates.
private struct WidthCap: Layout {
    let limit: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews.first?.sizeThatFits(ProposedViewSize(width: min(proposal.width ?? .infinity, limit), height: proposal.height)) ?? .zero
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

/// An agent's own mark, in its colour; a shell's is the terminal symbol.
struct StartAgentMark: View {
    let agent: SessionAgent
    var body: some View {
        if agent == .shell {
            Image(systemName: "terminal").font(.system(size: 13)).foregroundStyle(.secondary)
        } else {
            AgentMark(key: agent.rawValue, size: 16)
        }
    }
}

/// A model or an effort: its full name, and a check on the one chosen.
struct ChoiceRow: View {
    let title: String
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(title).font(.system(size: 14)).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Image(systemName: "checkmark").font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary).opacity(selected ? 1 : 0)
            }
            .padding(.horizontal, 10).frame(minHeight: 32)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(selected || hovering ? Theme.surfaceHover : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// A row of Start's pickers: an icon and a name, filled under the pointer and when it is the one
/// picked; `accessory` trails it.
struct PickerRow<Icon: View>: View {
    let title: String
    var selected = false
    let icon: Icon
    var accessory: AnyView?
    let action: () -> Void
    @State private var hovering = false

    init(title: String, selected: Bool = false, accessory: AnyView? = nil, @ViewBuilder icon: () -> Icon,
         action: @escaping () -> Void) {
        self.title = title; self.selected = selected; self.accessory = accessory; self.icon = icon(); self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                icon.frame(width: 18)
                Text(title).font(.system(size: 14)).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                if let accessory { accessory }
            }
            .padding(.horizontal, 10).frame(height: 34)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(selected || hovering ? Theme.surfaceHover : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

extension PickerRow where Icon == AnyView {
    init(symbol: String, title: String, selected: Bool = false, action: @escaping () -> Void) {
        self.init(title: title, selected: selected, icon: {
            AnyView(Image(systemName: symbol).font(.system(size: 14)).foregroundStyle(.secondary))
        }, action: action)
    }
}
