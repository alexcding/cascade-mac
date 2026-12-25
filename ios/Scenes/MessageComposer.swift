import SwiftUI

enum ComposerTool: CaseIterable {
    case commands, mention, code, keys, clear

    var title: String {
        switch self {
        case .commands: "Slash commands"
        case .mention: "Mention a file"
        case .code: "Insert code block"
        case .keys: "Terminal keys"
        case .clear: "Clear draft"
        }
    }

    var symbol: String {
        switch self {
        case .commands: "command"
        case .mention: "at"
        case .code: "chevron.left.forwardslash.chevron.right"
        case .keys: "keyboard"
        case .clear: "trash"
        }
    }

    static func available(draft: String, mode: MessageComposer.Mode, agent: Bool) -> [Self] {
        allCases.filter {
            switch $0 {
            case .commands: agent && draft.isEmpty
            case .mention: agent
            case .code: mode == .chat
            case .keys: mode == .terminal
            case .clear: !draft.isEmpty
            }
        }
    }
}

struct ComposerTools: View {
    let draft: String
    let mode: MessageComposer.Mode
    let agent: Bool
    let select: (ComposerTool) -> Void

    var body: some View {
        ForEach(ComposerTool.available(draft: draft, mode: mode, agent: agent), id: \.self) { tool in
            Button(tool.title, systemImage: tool.symbol, role: tool == .clear ? .destructive : nil) {
                select(tool)
            }
        }
    }
}

/// Chat grows as the user types. In Terminal, Return sends the line to the PTY.
struct MessageComposer: View {
    enum Mode { case chat, terminal }
    let mode: Mode
    @Binding var draft: String
    @Binding var tool: ComposerTool?
    let placeholder: String
    let suggestions: ComposerSuggestions?
    @State private var selection: TextSelection?
    @State private var dismissed: ComposerSuggestions.Word?
    var sending = false
    var enabled = true
    var canSubmit = true
    let send: () -> Void
    @FocusState private var focused: Bool
    @State private var showKeys = false
    var key: ((String) -> Void)?

    private var canSend: Bool {
        enabled && canSubmit && !sending && (mode == .terminal || !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    private var word: ComposerSuggestions.Word? {
        guard focused, suggestions != nil, !sending else { return nil }
        var caret = draft.endIndex
        if let selection {
            guard case .selection(let range) = selection.indices, range.isEmpty,
                  range.lowerBound == draft.endIndex || draft.indices.contains(range.lowerBound) else { return nil }
            caret = range.lowerBound
        }
        return ComposerSuggestions.Word(draft, at: caret)
    }

    private func append(_ text: String) {
        draft += text
        selection = TextSelection(insertionPoint: draft.endIndex)
        focused = true
    }

    private func apply(_ tool: ComposerTool) {
        guard enabled, !sending,
              ComposerTool.available(draft: draft, mode: mode, agent: suggestions != nil).contains(tool) else { return }
        switch tool {
        case .commands: append("/")
        case .mention: append(draft.isEmpty || draft.last?.isWhitespace == true ? "@" : " @")
        case .code:
            let fence = "\u{60}\u{60}\u{60}"
            append((draft.isEmpty ? "" : "\n") + fence + "\n\n" + fence)
            selection = TextSelection(insertionPoint: draft.index(draft.endIndex, offsetBy: -4))
        case .keys: showKeys = true
        case .clear:
            draft = ""
            selection = nil
        }
    }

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
                                guard self.word == word else { return }
                                let head = String(draft[..<word.range.lowerBound]) + item.insert
                                draft = head + draft[word.range.upperBound...]
                                selection = TextSelection(insertionPoint: draft.index(draft.startIndex, offsetBy: head.count))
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
            Button { dismissed = word } label: {
                Image(systemName: "xmark").frame(width: 40, height: 40)
            }.accessibilityLabel("Hide suggestions")
        }
        .buttonStyle(.plain).padding(.leading, 14).padding(5)
        .glassEffect(.regular, in: .rect(cornerRadius: 24))
    }

    var body: some View {
        GlassEffectContainer(spacing: 6) {
            VStack(spacing: 8) {
                if let suggestions, let word, word != dismissed, suggestions.current == word {
                    matches(suggestions, word: word)
                }
                if showKeys, let key {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 3) {
                            if suggestions != nil {
                                if draft.isEmpty { shortcut("/", "/", append) }
                                shortcut("@", draft.isEmpty ? "@" : " @", append)
                            }
                            shortcut("Esc", "\u{1b}", key)
                            shortcut("Tab", "\t", key)
                            shortcut("←", "\u{1b}[D", key)
                            shortcut("↑", "\u{1b}[A", key)
                            shortcut("↓", "\u{1b}[B", key)
                            shortcut("→", "\u{1b}[C", key)
                            shortcut("⌫", "\u{7f}", key)
                            shortcut("Ctrl C", "\u{3}", key)
                        }
                        .padding(4)
                    }
                    .glassEffect(.regular, in: .capsule).disabled(!enabled || !canSubmit || sending)
                }
                HStack(alignment: .bottom, spacing: 9) {
                    accessory
                    HStack(alignment: .bottom, spacing: 4) {
                        Group {
                            if mode == .chat {
                                TextField(placeholder, text: $draft, selection: $selection, axis: .vertical)
                                    .lineLimit(1...6)
                            } else {
                                TextField(placeholder, text: $draft, selection: $selection)
                                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                                    .onSubmit { if canSend { send() } }
                            }
                        }
                        .textFieldStyle(.plain).font(.body)
                        .focused($focused).padding(.vertical, 8).padding(.leading, 11)
                        .frame(minHeight: 38)
                        // Disabling a focused field makes iOS hide the keyboard
                        // and show it again when the Mac acknowledges the send.
                        .disabled(!enabled)
                        if focused && draft.isEmpty && mode == .chat {
                            Button { focused = false } label: {
                                Image(systemName: "keyboard.chevron.compact.down").frame(width: 38, height: 38)
                            }
                            .accessibilityLabel("Dismiss keyboard").foregroundStyle(.secondary)
                        } else {
                            Button(action: send) {
                                ZStack {
                                    Circle().fill(Color(uiColor: .label).opacity(canSend || sending ? 1 : 0.12))
                                    if sending {
                                        ProgressView().controlSize(.small).tint(Color(uiColor: .systemBackground))
                                    } else {
                                        Image(systemName: mode == .terminal ? "return" : "arrow.up")
                                            .font(.system(size: 18, weight: .semibold))
                                            .foregroundStyle(canSend ? Color(uiColor: .systemBackground) : .secondary)
                                    }
                                }.frame(width: 38, height: 38)
                            }
                            .accessibilityLabel(mode == .chat ? "Send message" : "Enter")
                            .disabled(!canSend)
                        }
                    }
                    .buttonStyle(.plain).padding(6)
                    .glassEffect(.regular, in: .rect(cornerRadius: 25))
                }
            }
        }
        .onChange(of: tool, initial: true) { _, next in
            if let next {
                tool = nil
                apply(next)
            }
        }
        .task(id: word) {
            if dismissed != word { dismissed = nil }
            await suggestions?.update(word)
        }
        .frame(maxWidth: 760)
        .padding(.horizontal, 14).padding(.vertical, 8)
    }

    @ViewBuilder private var accessory: some View {
        if mode == .terminal {
            Button {
                withAnimation(.snappy) { showKeys.toggle() }
            } label: {
                Image(systemName: showKeys ? "chevron.down" : "keyboard")
                    .frame(width: 50, height: 50).glassEffect(.regular.interactive(), in: .circle)
            }
            .accessibilityLabel(showKeys ? "Hide terminal keys" : "Show terminal keys")
            .buttonStyle(.plain)
        } else {
            Menu {
                ComposerTools(draft: draft, mode: mode, agent: suggestions != nil, select: apply)
            } label: {
                Image(systemName: "plus").font(.title2.weight(.medium))
                    .frame(width: 50, height: 50).glassEffect(.regular.interactive(), in: .circle)
            }
            .accessibilityLabel("Message options").buttonStyle(.plain).disabled(sending || !enabled)
        }
    }

    private func shortcut(_ label: String, _ value: String, _ key: @escaping (String) -> Void) -> some View {
        Button(label) { key(value) }.buttonStyle(.plain).font(.subheadline.weight(.medium))
            .frame(minWidth: 36, minHeight: 36)
    }
}
