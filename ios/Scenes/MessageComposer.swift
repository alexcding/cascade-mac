import SwiftUI

extension ComposerTool {

    var title: String {
        switch self {
        case .commands: "Slash commands"
        case .mention: "Mention a file"
        case .code: "Insert code block"
        case .clear: "Clear draft"
        }
    }

    var symbol: String {
        switch self {
        case .commands: "command"
        case .mention: "at"
        case .code: "chevron.left.forwardslash.chevron.right"
        case .clear: "trash"
        }
    }

    static func available(draft: String) -> [Self] {
        allCases.filter {
            switch $0 {
            case .commands: draft.isEmpty
            case .mention, .code: true
            case .clear: !draft.isEmpty
            }
        }
    }
}

struct ComposerTools: View {
    let draft: String
    let select: (ComposerTool) -> Void

    var body: some View {
        ForEach(ComposerTool.available(draft: draft), id: \.self) { tool in
            Button(tool.title, systemImage: tool.symbol, role: tool == .clear ? .destructive : nil) {
                select(tool)
            }
        }
    }
}

/// Grows as the user types.
struct MessageComposer: View {
    @Bindable var model: ComposerViewModel
    let placeholder: String
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.horizontalSizeClass) private var width
    @FocusState private var focused: Bool
    /// One row of words.
    @ScaledMetric(relativeTo: .body) private var row: CGFloat = 22

    private func matches(_ suggestions: ComposerSuggestions, word: ComposerSuggestions.Word) -> some View {
        HStack(alignment: .top) {
            if suggestions.loading {
                ProgressView().frame(maxWidth: .infinity, minHeight: 40)
            } else if suggestions.items.isEmpty {
                Text(suggestions.notice ?? "No matches").font(.subheadline).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(suggestions.items) { item in
                            Button {
                                model.insert(item, for: word)
                            } label: {
                                HStack {
                                    Image(systemName: item.symbol).frame(width: 26).foregroundStyle(.secondary)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.title).font(.subheadline.weight(.medium))
                                        if !item.detail.isEmpty {
                                            Text(item.detail).font(.caption).foregroundStyle(.secondary)
                                        }
                                    }.lineLimit(1).truncationMode(.middle)
                                }.frame(maxWidth: .infinity, minHeight: 48, alignment: .leading).contentShape(Rectangle())
                            }
                        }
                    }
                }.frame(height: CGFloat(min(3, suggestions.items.count)) * 48)
            }
            Button { model.dismissed = word } label: {
                Image(systemName: "xmark").frame(width: 40, height: 40)
            }.accessibilityLabel("Hide suggestions")
        }
        .buttonStyle(.plain).padding(.leading, 14).padding(5)
        .glassEffect(.regular, in: .rect(cornerRadius: 24))
    }

    var body: some View {
        GlassEffectContainer(spacing: 6) {
            VStack(spacing: 8) {
                if model.sync.reviewing {
                    Button("Use reviewed draft") { model.reviewed() }.font(.footnote)
                }
                if model.conflict != nil {
                    VStack {
                        Text("The Mac draft also changed. Choose which one to keep.")
                        HStack {
                            Button("Keep this draft") { model.resolveConflict(keepingThis: true) }
                            Button("Use Mac draft") { model.resolveConflict(keepingThis: false) }
                        }
                    }.font(.footnote)
                }
                if let failure = model.voice.failure {
                    HStack {
                        Text(failure).font(.footnote).foregroundStyle(.secondary)
                        Button("Dismiss") { model.voice.failure = nil }.font(.footnote)
                    }
                }
                if !model.voice.active, let word = model.word, word != model.dismissed, model.suggestions.current == word {
                    matches(model.suggestions, word: word)
                }
                card
            }
        }
        .task(id: phase == .active && model.syncs) {
            if phase == .active { await model.synchronize() }
        }
        .task(id: phase) { if phase == .active { await model.agent.watch() } }
        .onDisappear { model.left() }
        .onChange(of: phase) { _, phase in model.moved(to: phase) }
        .onChange(of: model.sending) { _, sending in if sending { model.voice.cancel() } }
        .onChange(of: model.requestedTool, initial: true) { model.takeRequestedTool() }
        .onChange(of: focused) {
            model.focused = focused
            if model.voice.active { model.dictatesInline = focused }
        }
        .onChange(of: model.focused) { focused = model.focused }
        .task(id: model.pendingTool) { await model.applyPendingTool() }
        .task(id: model.word) { await model.suggest() }
        .frame(maxWidth: 760)
        .padding(.horizontal, 16).padding(.top, 6)
        .padding(.bottom, foot)
    }

    /// What is left under the box: some over the keyboard, and about a row over the screen's edge. An iPhone's home indicator
    /// has most of that already.
    private var foot: CGFloat { focused ? 16 : UIDevice.current.userInterfaceIdiom == .pad ? row : 8 }

    /// The words are over the buttons, and grow, while the cursor is in them.
    private var open: Bool { model.voice.active ? model.dictatesInline : focused }

    /// One row with little room in it.
    private var brief: Bool { !open && width == .compact }

    /// One row at rest, and while it listens unless the cursor was in it. With the cursor in it, as Alma's iPhone app has it: the words over a row of buttons.
    private var card: some View {
        let listens = model.voice.active, row = listens && !open
        return MessageBoxLayout(open: open) {
            ZStack(alignment: .leading) {
                // The same field while it listens, so the cursor stays where it was and the words come in there.
                TextField(listens ? "Listening…" : brief && model.agent.known ? "Message" : placeholder, text: $model.text, selection: $model.cursor, axis: .vertical)
                    .lineLimit(open ? 1...6 : 1...1).textFieldStyle(.plain).font(.body).focused($focused)
                    .opacity(row ? 0 : 1).accessibilityHidden(row)
                if row { heard.transition(.opacity) }
            }
            .padding(.vertical, 7).padding(.leading, open ? 12 : listens ? 10 : 4).padding(.trailing, 8).frame(minHeight: 36)
            ZStack {
                if listens {
                    Button { model.voice.cancel() } label: { round("xmark") }
                        .glassEffect(.regular.interactive(), in: .circle).accessibilityLabel("Cancel").transition(Self.swap)
                } else {
                    Menu {
                        ComposerTools(draft: model.draft, select: model.apply)
                    } label: {
                        Image(systemName: "plus").font(.system(size: 19)).frame(width: 38, height: 38).contentShape(.rect)
                    }
                    .accessibilityLabel("Message options").disabled(model.sending || model.pendingTool != nil).transition(Self.swap)
                }
            }
            HStack(spacing: listens ? 8 : 4) {
                if !listens, model.agent.known {
                    AgentButton(agent: model.agent, brief: brief) { model.switchAgent(to: $0) }.transition(.opacity)
                }
                ZStack {
                    if listens {
                        Button { model.voice.finish() } label: { round("stop.fill") }
                            .glassEffect(.regular.interactive(), in: .circle).accessibilityLabel("Stop and edit")
                            .disabled(model.voice.phase != .listening).transition(Self.swap)
                    } else {
                        Button { model.dictate() } label: { Image(systemName: "mic").frame(width: 38, height: 38).contentShape(.rect) }
                            .accessibilityLabel("Dictate with paired Mac").disabled(!model.canDictate).transition(Self.swap)
                    }
                }
                if focused && !listens && model.draft.isEmpty {
                    Button { focused = false } label: {
                        Image(systemName: "keyboard.chevron.compact.down").frame(width: 38, height: 38)
                    }
                    .accessibilityLabel("Dismiss keyboard").foregroundStyle(.secondary)
                } else { submit }
            }
        }
        .buttonStyle(.plain).padding(8)
        .glassEffect(.regular, in: .rect(cornerRadius: open ? 22 : 27))
        .animation(reduceMotion ? nil : .snappy(duration: 0.25), value: open)
        .animation(reduceMotion ? nil : .snappy(duration: 0.25), value: listens)
    }

    private static let swap = AnyTransition.opacity.combined(with: .scale(scale: 0.7))

    private func round(_ symbol: String) -> some View {
        Image(systemName: symbol).font(.system(size: 14, weight: .semibold)).frame(width: 38, height: 38).contentShape(.circle)
    }

    /// In one row, the end of what was heard, which is what was just said. Tapped, the cursor is put in it to correct it.
    private var heard: some View {
        let voice = model.voice
        return Group {
            if voice.phase == .finishing { Text("Transcribing…").foregroundStyle(.secondary) }
            else if voice.preview.isEmpty { Text("Listening…").foregroundStyle(.secondary) }
            else { Text(voice.preview) }
        }
        .font(.body).lineLimit(1).truncationMode(.head).frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
        .onTapGesture { if voice.phase == .listening { focused = true } }
    }

    /// While it listens, it stops and sends what was said.
    private var submit: some View {
        let listens = model.voice.active, works = model.sending || model.voice.phase == .finishing
        let ready = listens ? model.voice.phase == .listening : model.canSend
        return Button { if listens { model.voice.finish(send: true) } else { model.send() } } label: {
            ZStack {
                Circle().fill(Color.composerButton.opacity(ready || works ? 1 : 0.35))
                if works {
                    ProgressView().controlSize(.small).tint(Color.composerButtonInk)
                } else {
                    Image(systemName: "arrow.up").font(.system(size: 15, weight: .bold)).foregroundStyle(Color.composerButtonInk)
                }
            }.frame(width: 38, height: 38)
        }
        .accessibilityLabel(listens ? "Stop and send" : "Send message").disabled(!ready)
    }
}

/// The field, the button before it and the ones after it: in one row, or the field over the others when `open`. One layout
/// for both, so the field stays the same view and keeps its cursor.
struct MessageBoxLayout: Layout {
    let open: Bool
    /// Between the words and the buttons under them.
    private static let gap: CGFloat = 2

    private func measure(_ width: CGFloat, _ parts: Subviews) -> (field: CGSize, lead: CGSize, tail: CGSize) {
        let lead = parts[1].sizeThatFits(.unspecified), tail = parts[2].sizeThatFits(.unspecified)
        let room = max(0, open ? width : width - lead.width - tail.width)
        return (CGSize(width: room, height: parts[0].sizeThatFits(.init(width: room, height: nil)).height), lead, tail)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.replacingUnspecifiedDimensions(by: CGSize(width: 320, height: 0)).width
        let (field, lead, tail) = measure(width, subviews)
        let buttons = max(lead.height, tail.height)
        return CGSize(width: width, height: open ? field.height + Self.gap + buttons : max(field.height, buttons))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let (field, lead, tail) = measure(bounds.width, subviews)
        let row = open ? bounds.maxY - max(lead.height, tail.height) / 2 : bounds.midY
        subviews[0].place(at: open ? bounds.origin : CGPoint(x: bounds.minX + lead.width, y: row), anchor: open ? .topLeading : .leading, proposal: .init(field))
        subviews[1].place(at: CGPoint(x: bounds.minX, y: row), anchor: .leading, proposal: .init(lead))
        subviews[2].place(at: CGPoint(x: bounds.maxX, y: row), anchor: .trailing, proposal: .init(tail))
    }
}

private extension Color {
    /// Alma's send button, dark on light and light on dark.
    static let composerButton = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.776, green: 0.784, blue: 0.808, alpha: 1) : UIColor(red: 0.271, green: 0.278, blue: 0.306, alpha: 1) })
    static let composerButtonInk = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.09, green: 0.094, blue: 0.106, alpha: 1) : .white })
}
