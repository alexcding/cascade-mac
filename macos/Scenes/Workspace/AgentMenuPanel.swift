import SwiftUI

/// The list or prompt an agent's CLI has up in its terminal, on the message box's own glass and in its
/// place: its choices to click or go through with the arrow keys, its search, or its field to write in.
/// Escape goes back a list, as it does in the terminal.
struct AgentMenuPanel: View {
    let menu: AgentMenu
    let menus: AgentMenuModel
    let agentName: String
    let openTerminal: () -> Void
    @State private var text = ""
    @FocusState private var focused: Bool
    /// A list with no field takes the keys itself.
    @FocusState private var listFocused: Bool
    private var hasField: Bool { menu.kind == .text || menu.placeholder != nil }

    private struct Screen: Equatable { let kind: AgentMenu.Kind, title: String, detail: String? }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(menu.kind == .other ? String(localized: "\(agentName) opened a screen that only its terminal can show.") : menu.title)
                        .font(.system(size: 14, weight: .semibold))
                    if let detail = menu.detail { Text(detail).font(.system(size: 12)).foregroundStyle(.secondary) }
                }
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button(String(localized: "Back")) { menus.back() }
                    .buttonStyle(.plain).font(.system(size: 13)).foregroundStyle(.secondary)
                    .composerRowControl().contentShape(Rectangle())
                    .accessibilityIdentifier("agent-menu-back")
                if menu.kind == .other {
                    Button(String(localized: "Open Terminal"), action: openTerminal).accessibilityIdentifier("agent-menu-terminal")
                }
            }
            .padding(.horizontal, 10)
            switch menu.kind {
            case .choices: choices
            case .text: prompt
            case .other: EmptyView()
            }
            if let error = menus.error {
                Text(error).font(.system(size: 12)).foregroundStyle(Theme.warn).padding(.horizontal, 10)
            }
        }
        .padding(.top, 12).padding([.horizontal, .bottom], ComposerMetrics.inset)
        .background { Color.clear.glassEffect(.regular, in: ComposerMetrics.shape) }
        .disabled(menus.acting)
        .focusable(!hasField).focusEffectDisabled()
        .focused($listFocused)
        .onKeyPress(.upArrow) { arrow(-1) }
        .onKeyPress(.downArrow) { arrow(1) }
        .onKeyPress(.return) { if menu.kind == .choices, menu.placeholder == nil { menus.pick(); return .handled }; return .ignored }
        .onExitCommand { menus.back() }
        .onChange(of: Screen(kind: menu.kind, title: menu.title, detail: menu.detail), initial: true) {
            text = menu.written
            takeKeyboard()
        }
        .onChange(of: menus.acting) { _, acting in if !acting { takeKeyboard() } }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("agent-menu")
    }

    private func arrow(_ by: Int) -> KeyPress.Result {
        guard menu.kind == .choices else { return .ignored }
        menus.move(by)
        return .handled
    }

    /// Once the list is drawn: what is not there yet cannot take it.
    private func takeKeyboard() { DispatchQueue.main.async { if hasField { focused = true } else { listFocused = true } } }

    private var choices: some View {
        VStack(spacing: 1) {
            if let placeholder = menu.placeholder {
                TextField(placeholder.isEmpty ? String(localized: "Search") : placeholder, text: $text)
                    .textFieldStyle(.plain).font(.system(size: 14)).focused($focused)
                    .onChange(of: text) { _, text in menus.search(text) }
                    .onSubmit { menus.pick() }
                    .padding(.horizontal, 10).frame(height: 32)
                    .background(Theme.composerFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .padding(.bottom, 6)
                    .accessibilityIdentifier("agent-menu-search")
                if menu.choices.isEmpty {
                    Text(String(localized: "No matches")).font(.system(size: 13)).foregroundStyle(.secondary)
                        .padding(.horizontal, 10).frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                }
            }
            if menu.before { more(-1) }
            ForEach(Array(menu.choices.enumerated()), id: \.offset) { index, choice in
                AgentMenuRow(choice: choice, marked: index == menu.marked) { menus.pick(index) }
            }
            if menu.after { more(1) }
        }
    }

    private func more(_ by: Int) -> some View {
        Button { menus.more(by) } label: {
            Image(systemName: by > 0 ? "chevron.down" : "chevron.up").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity).frame(height: 22).contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(String(localized: "Show More")).accessibilityLabel(String(localized: "Show More"))
    }

    private var prompt: some View {
        let empty = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return HStack(alignment: .bottom, spacing: 8) {
            TextField(menu.placeholder ?? "", text: $text, axis: .vertical)
                .textFieldStyle(.plain).font(.system(size: ComposerMetrics.font)).lineLimit(1...8).focused($focused)
                .onSubmit { menus.submit(text) }
                .padding(.leading, 10).padding(.bottom, 7)
                .accessibilityIdentifier("agent-menu-text")
            ComposerStartButton(enabled: !empty, busy: menus.acting, label: String(localized: "Send"), identifier: "agent-menu-send") { menus.submit(text) }
        }
    }
}

/// A choice, with what the CLI says of it beside its name.
private struct AgentMenuRow: View {
    let choice: AgentMenu.Choice
    let marked: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(choice.label).font(.system(size: 14)).layoutPriority(1)
                if let detail = choice.detail { Text(detail).font(.system(size: 12)).foregroundStyle(.secondary) }
                Spacer(minLength: 0)
            }
            .lineLimit(1).truncationMode(.middle)
            .padding(.horizontal, 10).frame(height: 32)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(marked ? Theme.accent.opacity(0.18) : hovering ? Theme.composerFill : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(choice.label)
        .accessibilityAddTraits(marked ? .isSelected : [])
    }
}
