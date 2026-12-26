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
    @FocusState private var focused: Bool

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
                if model.voice.active {
                    recording
                } else {
                    writing
                }
            }
        }
        .task(id: phase == .active && model.syncs) {
            if phase == .active { await model.synchronize() }
        }
        .onDisappear { model.left() }
        .onChange(of: phase) { _, phase in model.moved(to: phase) }
        .onChange(of: model.sending) { _, sending in if sending { model.voice.cancel() } }
        .onChange(of: model.requestedTool, initial: true) { model.takeRequestedTool() }
        .onChange(of: focused) { model.focused = focused }
        .onChange(of: model.focused) { focused = model.focused }
        .task(id: model.pendingTool) { await model.applyPendingTool() }
        .task(id: model.word) { await model.suggest() }
        .frame(maxWidth: 760)
        .padding(.horizontal, 16).padding(.top, 6)
        // Over the home indicator there is room enough.
        .padding(.bottom, focused ? 8 : 0)
    }

    private var recording: some View {
        @Bindable var capture = model.voice
        return VStack(alignment: .leading, spacing: 4) {
            TextField("Listening…", text: $capture.preview, axis: .vertical)
                .lineLimit(1...6).disabled(model.voice.phase != .listening)
                .padding(.horizontal, 10).padding(.top, 8)
            HStack {
                Button("Cancel", systemImage: "xmark") { model.voice.cancel() }
                    .labelStyle(.iconOnly).frame(width: 40, height: 44)
                Image(systemName: "waveform").symbolEffect(.variableColor, isActive: model.voice.phase == .listening)
                Text(model.voice.phase == .finishing ? "Transcribing…" : "GPT-6.3 Astra")
                    .font(.footnote).foregroundStyle(.secondary)
                Spacer()
                if model.voice.phase == .listening {
                    Button("Stop and edit", systemImage: "stop.circle") { model.voice.finish() }
                        .labelStyle(.iconOnly).font(.title2).frame(width: 40, height: 44)
                    Button("Stop and send", systemImage: "arrow.up.circle.fill") { model.voice.finish(send: true) }
                        .labelStyle(.iconOnly).font(.largeTitle).frame(width: 44, height: 44)
                } else { ProgressView().frame(width: 44) }
            }
        }
        .padding(8).glassEffect(.regular, in: .rect(cornerRadius: 22))
    }

    @ViewBuilder private var writing: some View {
        if let word = model.word, word != model.dismissed, model.suggestions.current == word {
            matches(model.suggestions, word: word)
        }
        card
    }

    /// As Alma's iPhone app has it: one card of glass, the words over a row of buttons.
    private var card: some View {
        VStack(alignment: .leading, spacing: 2) {
            TextField(placeholder, text: $model.draft, selection: $model.selection, axis: .vertical)
                .lineLimit(1...6).textFieldStyle(.plain).font(.body).focused($focused)
                .padding(.vertical, 7).padding(.leading, 12).padding(.trailing, 8).frame(minHeight: 36)
            HStack(spacing: 4) {
                Menu {
                    ComposerTools(draft: model.draft, select: model.apply)
                } label: {
                    Image(systemName: "plus").font(.system(size: 19)).frame(width: 38, height: 38).contentShape(.rect)
                }
                .accessibilityLabel("Message options").disabled(model.sending || model.pendingTool != nil)
                Spacer(minLength: 0)
                Button { model.dictate() } label: { Image(systemName: "mic").frame(width: 38, height: 38).contentShape(.rect) }
                    .accessibilityLabel("Dictate with paired Mac").disabled(!model.canDictate)
                if focused && model.draft.isEmpty {
                    Button { focused = false } label: {
                        Image(systemName: "keyboard.chevron.compact.down").frame(width: 38, height: 38)
                    }
                    .accessibilityLabel("Dismiss keyboard").foregroundStyle(.secondary)
                } else { submit }
            }
        }
        .buttonStyle(.plain).padding(8)
        .glassEffect(.regular, in: .rect(cornerRadius: 22))
    }

    private var submit: some View {
        Button(action: model.send) {
            ZStack {
                Circle().fill(Color.composerButton.opacity(model.canSend || model.sending ? 1 : 0.35))
                if model.sending {
                    ProgressView().controlSize(.small).tint(Color.composerButtonInk)
                } else {
                    Image(systemName: "arrow.up").font(.system(size: 15, weight: .bold)).foregroundStyle(Color.composerButtonInk)
                }
            }.frame(width: 38, height: 38)
        }
        .accessibilityLabel("Send message").disabled(!model.canSend)
    }
}

private extension Color {
    /// Alma's send button, dark on light and light on dark.
    static let composerButton = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.776, green: 0.784, blue: 0.808, alpha: 1) : UIColor(red: 0.271, green: 0.278, blue: 0.306, alpha: 1) })
    static let composerButtonInk = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.09, green: 0.094, blue: 0.106, alpha: 1) : .white })
}
