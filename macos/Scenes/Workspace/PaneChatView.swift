import SwiftUI

/// A Chat tab of a session's pane: the new-chat form until a chat is started in it, then the chat's
/// page, edge to edge under the pane's bar.
struct PaneChatView: View {
    let tab: WorkspaceToolTab
    let workspace: SessionWorkspaceViewModel

    var body: some View {
        let chat = workspace.paneChat(for: tab)
        Group {
            if let page = chat?.chat?.page {
                ChatPageView(page: page)
            } else if let form = chat?.form {
                PaneChatComposer(model: form, existing: workspace.paneExistingChats(tab),
                                open: { workspace.openExistingPaneChat($0, in: tab) })
            } else {
                switch workspace.paneChatPhase(tab) {
                case .missing:
                    ContentUnavailableView(String(localized: "Chat not found"), systemImage: WorkspaceTool.chat.symbol,
                                           description: Text(String(localized: "This chat was deleted.")))
                case .offline:
                    ContentUnavailableView(String(localized: "Not connected"), systemImage: WorkspaceTool.chat.symbol,
                                           description: Text(String(localized: "Connect to the backend to chat.")))
                case .loading: ProgressView().controlSize(.small)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Under the pane's bar, not behind it: a background into the top safe area hides its tabs.
        .background(Theme.paneBackground, ignoresSafeAreaEdges: [])
        // Made as the tab appears, and again when what it waits on arrives: the backend, or a
        // restored tab's chat once the list has it.
        .task(id: workspace.paneChatKey(tab)) { workspace.preparePaneChat(tab) }
        .accessibilityIdentifier("workspace-chat-panel")
    }
}

/// New Chat inside a tab, as New Task's Start: the question, and the composer under it — the
/// worktree, the session-knowledge option, and the agent and model in its row. Start makes the
/// chat in the session's worktree and sends what is typed as its first message; closing the tab is
/// how it is cancelled. Under the composer, the worktree's chats no tab shows, which lists leave out:
/// one is opened in this tab instead.
struct PaneChatComposer: View {
    @Bindable var model: NewChatViewModel
    var existing: [ChatThreadShell] = []
    var open: (String) -> Void = { _ in }

    private var chosen: NewChatViewModel.Agent? { model.agents.first { $0.cli == model.agent } }

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 24)
            Text("What should we chat about?").font(.system(size: 24)).tracking(-0.4)
                .multilineTextAlignment(.center).lineLimit(2).minimumScaleFactor(0.7)
            Spacer(minLength: 20)
            VStack(alignment: .leading, spacing: ComposerMetrics.messageGap) {
                StartChatSheet(model: model, placeholder: AgentDrivers.of(model.agent)?.chatPlaceholder ?? String(localized: "Ask anything"),
                               name: "pane-chat") {
                    ComposerChip(symbol: "folder", title: (model.folder as NSString).lastPathComponent, interactive: false)
                        .help(model.folder)
                        .accessibilityIdentifier("pane-chat-folder")
                    if model.offersKnowledge { knowledgeChip }
                } agent: {
                    ComposerAgentButton(agent: model.agentMark, title: model.agentTitle,
                                        help: String(localized: "The agent and model the chat starts with"),
                                        identifier: "pane-chat-agent", openLabel: String(localized: "Select effort")) { close in
                        PaneChatAgentChooser(model: model, done: close)
                    }
                }
                .zIndex(1)
                ComposerMessageLine {
                    if let error = model.error {
                        Text(error).foregroundStyle(Theme.danger).textSelection(.enabled)
                    } else if let reason = model.knowledgeUnavailableReason {
                        Text(reason).foregroundStyle(.secondary)
                    } else if let chosen, !chosen.usable, let note = chosen.note {
                        Text(note).foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: ComposerMetrics.width)
            if !existing.isEmpty { existingChats.frame(maxWidth: ComposerMetrics.width).padding(.top, 14) }
            Spacer(minLength: 24)
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { model.requestFocus() }
        .task { await model.load() }
    }

    /// Start with what the session's agent knows: off until turned on, and greyed with its reason
    /// beneath when the agent has nothing to start from.
    private var knowledgeChip: some View {
        Toggle(String(localized: "What \(model.knowledgeAgentName) knows"),
               isOn: Binding(get: { model.includeKnowledge }, set: { model.includeKnowledge = $0 }))
        .toggleStyle(ComposerCheckStyle())
        .disabled(!model.canIncludeKnowledge)
        .onChange(of: model.includeKnowledge) { _, _ in model.requestFocus() }
        .help(model.knowledgeUnavailableReason
              ?? String(localized: "The chat starts knowing what \(model.knowledgeAgentName) knows in the terminal, without showing its messages. The session is not changed."))
        .accessibilityIdentifier("pane-chat-knowledge")
    }

    /// The worktree's chats no tab shows, as rows of Start's pickers.
    private var existingChats: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text("Chats in This Worktree").font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                .padding(.horizontal, 10).padding(.bottom, 4)
            ScrollView {
                VStack(spacing: 1) {
                    ForEach(existing) { shell in
                        PickerRow(title: shell.label, accessory: status(of: shell)) {
                            AgentMark(key: shell.cli ?? "", size: 16)
                        } action: { open(shell.id) }
                        .accessibilityIdentifier("pane-chat-existing-\(shell.id)")
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            // As tall as its rows, up to a limit, so the composer keeps its place.
            .frame(height: min(CGFloat(existing.count) * 35, 35 * 5))
        }
    }

    private func status(of shell: ChatThreadShell) -> AnyView? {
        if shell.needsInput {
            return AnyView(Text(String(localized: "Needs input")).font(.system(size: 11)).foregroundStyle(Theme.warn))
        }
        return shell.working ? AnyView(ProgressView().controlSize(.mini)) : nil
    }
}

/// The message box that starts something, a chat's or New Task's: the message with its files as chips, "+",
/// what it starts with and the arrow. Files paste and drop into it; Return starts, and with a modifier a new line.
struct StartSheet<Below: View, Chips: View, Agent: View>: View {
    let model: any ChatComposing
    let placeholder: String
    /// The accessibility identifiers of its field, and of "+" and the arrow, which begin with `name`.
    let name: String
    let field: String
    let enabled: Bool
    let busy: Bool
    let label: String
    @ViewBuilder var below: Below
    @ViewBuilder var chips: Chips
    @ViewBuilder var agent: Agent
    @State private var dropTargeted = false

    var body: some View {
        ComposerSheet {
            ChatComposerField(chat: model, text: model.draft, files: model.attachments, caret: model.caret,
                              focusRequest: model.focusRequest, active: true, placeholder: placeholder,
                              dropTargeted: $dropTargeted, fontSize: ComposerMetrics.font, editable: model.canEdit,
                              identifier: field)
        } below: {
            below
            DictationFailureLine(dictation: model.dictation)
        } leading: {
            ChatAttachButton(chat: model,
                             help: String(localized: "Attach files or folders. Images go with the message; other files are named by their path."),
                             identifier: "\(name)-attach")
        } chips: {
            if !model.dictation.active { chips }
        } agent: {
            if model.dictation.active {
                DictationStrip(capture: model.dictation.capture) { model.dictation.cancel() }.layoutPriority(1)
            } else {
                agent
                DictationButton { model.dictation.start(in: model) }.disabled(!model.canEdit || busy)
            }
        } start: {
            if model.dictation.active {
                DictationSendButton(capture: model.dictation.capture)
            } else {
                ComposerStartButton(enabled: enabled, busy: busy, label: label, identifier: "\(name)-create") {
                    model.dictation.clearFailure()
                    Task { await model.submit() }
                }
            }
        }
        .dictationEnds(model.dictation, enabled: model.canEdit)
        // Files and images dropped anywhere on the box land in its message, the box ringed while they are over it.
        .composerDropRing(dropTargeted)
        .chatAttachmentDrop(into: model, targeted: $dropTargeted)
        .composerMenu(model.completion.menu, highlight: { model.completion.highlight($0) }, pick: { model.complete(with: $0) })
    }
}

/// `StartSheet` for a new chat, New Task's or a pane's.
struct StartChatSheet<Chips: View, Agent: View>: View {
    let model: NewChatViewModel
    let placeholder: String
    let name: String
    @ViewBuilder var chips: Chips
    @ViewBuilder var agent: Agent

    var body: some View {
        StartSheet(model: model, placeholder: placeholder, name: name, field: "\(name)-prompt", enabled: model.canStart,
                   busy: model.busy || (model.loading && model.agents.isEmpty), label: String(localized: "Start Chat")) {
        } chips: {
            chips
        } agent: {
            agent
        }
    }
}

/// A chat composer's agent menu, a pane's and New Task's: the model panel (`AgentModelPanel`) with
/// a tab per chat agent and the chosen one's models under its tab, the ones the chat page would
/// list (`NewChatViewModel.loadModels`). A tab click picks that agent; a pick closes it.
struct PaneChatAgentChooser: View {
    let model: NewChatViewModel
    let done: () -> Void

    var body: some View {
        let agents = model.agents.compactMap { agent -> AgentModelPanel.Agent? in
            guard let mark = SessionAgent(rawValue: agent.cli) else { return nil }
            let chosen = agent.cli == model.agent
            var catalog: AgentCatalog?
            if chosen, !model.models.isEmpty {
                var listed = AgentCatalog()
                listed.models = model.models.map { option in
                    let ladder = model.ladders[option.slug]
                    return AgentCatalog.Model(id: option.slug, alias: option.slug, name: option.title,
                                              efforts: ladder?.levels.map { .init(id: $0.value, name: $0.label) } ?? [],
                                              defaultEffort: ladder?.defaultEffort)
                }
                catalog = listed
            }
            // Another agent's models are read once it is picked; its tab says so until then.
            return .init(agent: mark, catalog: catalog, loading: chosen ? model.loadingModels : agent.usable,
                         unavailable: agent.usable ? nil : agent.note ?? String(localized: "Not available"))
        }
        AgentModelPanel(agents: agents,
                        currentAgent: SessionAgent(rawValue: model.agent ?? "") ?? agents.first?.agent ?? .shell,
                        current: model.model.map { AgentSelection(model: $0, effort: nil) },
                        canChoose: true, offersDefault: false, editsShortcuts: false,
                        isCurrent: { agent, selection in
                            agent.rawValue == model.agent && selection.model == model.model
                                && (selection.effort == nil || selection.effort == model.traits?.effort)
                        },
                        chooseAgent: { model.agent = $0.rawValue },
                        choose: { agent, selection in
                            model.agent = agent.rawValue
                            model.model = selection?.model
                            // A preset's effort comes with it; a model row's is the one carried.
                            if let effort = selection?.effort { Task { await model.setEffort(effort) } }
                        },
                        dismiss: done,
                        traits: model.traits.map(AgentModelTraits.init),
                        onEffort: { value in Task { await model.setEffort(value) } },
                        onFastMode: { on in Task { await model.setTrait(["fastMode": .bool(on)]) } },
                        onThinking: { on in Task { await model.setTrait(["thinking": .bool(on)]) } },
                        onContext: { value in Task { await model.setContext(value) } },
                        onReset: { Task { await model.resetTraits() } })
    }
}
