import AppKit
import SwiftUI

/// The session's conversation as a chat, drawn opaquely over its terminal (prototype). The
/// terminal keeps running underneath at its own size, so switching back shows it unchanged.
///
/// The conversation is the shared view's and the message box the app's, as in any chat (`ChatSurface`),
/// what is written there typed into the terminal (`TranscriptChatModel`). The agent, its model and how
/// full it is are the session's own.
///
/// It covers the terminal from the moment it is shown, even while the agent is still starting: a
/// message sent before then is typed once it has, and never into a question it asks first in the
/// terminal (`TranscriptChatModel.asksNow`).
struct TranscriptChatOverlay: View {
    let chat: TranscriptChatModel
    /// The session, for its agent's model: the message box's model button opens the model panel on
    /// it. None for another Mac's session, whose model is named only, as switching it is that Mac's.
    let workspace: SessionWorkspaceViewModel?
    let agent: SessionAgent
    let busy: Bool
    /// Known to be at its prompt, where typing is safe.
    let idle: Bool
    /// May be showing an approval or a question in the terminal, which typing would answer.
    let asking: Bool
    /// When this app started the agent, if it did.
    let startedAt: Date?
    /// The workspace is the one on screen. A hidden page cannot take the keyboard, so a focus
    /// request waits for this.
    let active: Bool
    /// Shown anew, until it is active to take the keyboard from the terminal under it.
    @State private var appearing = true
    /// Wide enough for the glass menu beside the conversation.
    @State private var roomy = false

    private struct AgentState: Equatable { let busy: Bool, idle: Bool, asking: Bool, startedAt: Date? }
    private struct Keyboard: Equatable { let active: Bool, request: Int, shown: Bool }

    var body: some View {
        Group {
            if let native = chat.native {
                TerminalChatView(chat: native, session: chat, terminal: controls, menu: panel)
            } else { Color.clear }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.paneBackground)
        .onGeometryChange(for: Bool.self) { SessionQuickMenu.fits($0.size.width) } action: { roomy = $0 }
        .overlay(alignment: .topTrailing) {
            // Once the conversation is drawn: glass put up over a view with nothing in it yet stays grey.
            if roomy, chat.native?.inSight == true, let workspace, workspace.session != nil {
                SessionQuickMenu(model: workspace).padding(.top, 12).padding(.trailing, SessionQuickMenu.trailing)
            }
        }
        .onAppear { chat.appear() }
        .onDisappear { chat.disappear() }
        .onChange(of: AgentState(busy: busy, idle: idle, asking: asking, startedAt: startedAt), initial: true) { _, state in
            chat.setAgentState(busy: state.busy, idle: state.idle, asking: state.asking, startedAt: state.startedAt)
        }
        .onChange(of: Keyboard(active: active, request: chat.focusRequest, shown: chat.native != nil), initial: true) { takeKeyboard() }
        .accessibilityIdentifier("transcript-chat")
    }

    /// Takes the keyboard from the terminal when it appears, and again when a session switched to by
    /// its shortcut asks for it: the terminal stays in the window underneath and would otherwise keep it.
    private func takeKeyboard() {
        guard active, let native = chat.native, appearing || chat.focusRequest != chat.focusTaken else { return }
        appearing = false
        // After this update: the pass that shows the chat unhides it, and a hidden view cannot take
        // the keyboard.
        DispatchQueue.main.async {
            // A list or a question in the message box's place has the keyboard.
            if chat.menus?.menu != nil || chat.permission != nil || native.box.takeKeyboard() { chat.focusWasTaken() }
        }
    }

    /// The list the agent has up in its terminal, to pick from here.
    private var panel: AgentMenuPanel? {
        chat.menus.flatMap { menus in
            menus.menu.map { AgentMenuPanel(menu: $0, menus: menus, agentName: chat.agentName, openTerminal: { chat.openTerminal() }) }
        }
    }

    // MARK: The agent's model

    private var running: AgentSelection? { workspace?.agentSelection }
    private var listed: AgentCatalog.Model? { running.flatMap { workspace?.agentCatalog.model($0.model) } }

    /// The model, its effort, and how full its context is, as the session knows them.
    private var controls: ChatPageComposerView.Terminal {
        let status = workspace?.agentStatus
        return .init(input: workspace?.terminal?.chatInput, agent: agent, model: listed?.name ?? running?.model ?? chat.turns.last { $0.model != nil }?.model ?? chat.agentName,
                     effort: running?.effort.flatMap { effort in listed?.efforts.first { $0.id == effort }?.name },
                     tokens: status?.tokens, window: status?.window, percent: status?.percent,
                     panel: workspace.map { workspace in { close in AnyView(modelPanel(workspace, close: close)) } })
    }

    private func modelPanel(_ workspace: SessionWorkspaceViewModel, close: @escaping () -> Void) -> some View {
        AgentModelPanel(agents: [.init(agent: agent, catalog: workspace.agentCatalog)], currentAgent: agent, current: running,
                               canChoose: workspace.canSendAgentCommand, offersDefault: false, editsShortcuts: true,
                               isCurrent: { _, selection in workspace.isRunning(selection) }, chooseAgent: { _ in },
                               choose: { _, selection in if let selection { workspace.switchAgent(to: selection) } },
                               dismiss: close,
                               traits: listed.map { AgentModelTraits(model: $0, effort: running?.effort) },
                               onEffort: { level in if let listed { workspace.switchAgent(to: AgentSelection(model: listed.id, effort: level)) } },
                               onReset: { if let listed { workspace.switchAgent(to: AgentSelection(model: listed.id, effort: listed.defaultEffort)) } })
    }
}
