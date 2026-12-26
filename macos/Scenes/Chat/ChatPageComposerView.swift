import AppKit
import SwiftUI
import WebKit

/// A chat on screen: its page and, over the page's foot, its message box, the app's own as New Task's is.
/// The conversation scrolls behind the box's glass; the page is told how much of it the box covers, and
/// keeps its last message and its own panels clear of it. A page with nothing to write to (a subagent's
/// thread) is the page alone.
struct ChatPageView: View {
    let page: ChatPageModel
    /// A terminal session's own controls; a chat's come from its page.
    var terminal: ChatPageComposerView.Terminal? = nil
    /// The list its CLI has up in the terminal, in the message box's place while it is.
    var menu: AgentMenuPanel? = nil
    @State private var boxHeight: CGFloat = 0
    @State private var menuHeight: CGFloat = 0

    var body: some View {
        ZStack(alignment: .bottom) {
            if let webView = page.webView {
                ChatPageSurface(webView: webView, transcript: page.transcript)
                if page.context.hasComposer {
                    let zoom = ChatPageZoom.current
                    ChatPageComposerView(composer: page.composer, terminal: terminal, find: { page.find() })
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { boxHeight = $0 }
                        // Kept under a list, with what is written in it.
                        .opacity(menu == nil ? 1 : 0).disabled(menu != nil).accessibilityHidden(menu != nil)
                    if let menu {
                        menu.composerColumn(zoom: zoom)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { menuHeight = $0 }
                            .onDisappear { menuHeight = 0 }
                    }
                }
            }
            if let failure = page.failure {
                ChatPageFailure(message: failure)
                    .frame(maxHeight: .infinity, alignment: page.context.hasComposer ? .top : .bottom)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // In the page's own points, which its zoom scales.
        .onChange(of: (menu != nil && menuHeight > 0 ? menuHeight : boxHeight) / ChatPageZoom.current) { _, height in
            if height > 0 { page.setComposerHeight(height) }
        }
    }
}

extension View {
    /// Where a chat's message box stands: centred over the conversation and a little wider than its column,
    /// close over the window's foot. What the page puts over the box is as wide (`styles.css`).
    func composerColumn(zoom: Double, foot: CGFloat = ComposerMetrics.foot) -> some View {
        frame(maxWidth: ComposerMetrics.width * zoom)
            .padding(.horizontal, 24 * zoom).padding(.bottom, foot)
            .frame(maxWidth: .infinity)
    }
}

/// The message box of every chat, New Task's own sheet: the text, what goes with the message over it, and
/// at its foot "+", the permission and the mode, then the model, how full the conversation is and the round
/// button. Over it, the `/` and `@` menu, which never takes the
/// keyboard from the text. What a terminal session's agent is and does is the app's to know (`Terminal`).
struct ChatPageComposerView: View {
    /// What a terminal session shows where a chat has its permission, context and model.
    struct Terminal {
        var input: SessionInput? = nil
        var agent: SessionAgent
        var model: String
        var effort: String?
        var tokens: Int?
        var window: Int?
        var percent: Double?
        /// Fork Session; none for another Mac's.
        var fork: (() -> Void)?
        var canFork = false
        /// The model panel, handed what closes it; none where the model is only named.
        var panel: ((_ close: @escaping () -> Void) -> AnyView)?
    }

    let composer: ChatPageComposer
    let terminal: Terminal?
    let find: () -> Void
    @Environment(\.isEnabled) private var isEnabled
    @State private var dropTargeted = false
    @State private var picking = false
    @State private var adding = false
    @State private var permitting = false
    @State private var metering = false

    var body: some View {
        let zoom = ChatPageZoom.current
        ComposerSheet {
            VStack(alignment: .leading, spacing: 10) {
                if !composer.attachments.isEmpty || composer.preparing != nil { attachments }
                ChatPageComposerField(composer: composer, text: composer.text, caret: composer.caret, placeholder: composer.placeholder,
                                      editable: composer.editable, fontSize: ComposerMetrics.font * zoom, dropTargeted: $dropTargeted, find: find)
            }
        } below: {
            if let recording = terminal?.input?.recording {
                MobileDictationField(recording: recording)
            }
            DictationFailureLine(dictation: composer.dictation)
        } leading: {
            addButton
        } chips: {
            if !composer.dictation.active {
                if let terminal { fork(terminal) } else { permission }
                if let mode = composer.mode { modeChip(mode) }
            }
        } agent: {
            if composer.dictation.active {
                DictationStrip(capture: composer.dictation.capture) { composer.dictation.cancel() }.layoutPriority(1)
            } else {
                model
                meter
                DictationButton { composer.dictation.start(in: composer) }.disabled(!dictates)
            }
        } start: {
            if composer.dictation.active {
                DictationSendButton(capture: composer.dictation.capture)
            } else if let action = composer.action {
                ComposerStartButton(enabled: action.enabled, busy: action.busy, symbol: Self.symbol(action.kind), label: action.label,
                                    identifier: "chat-composer-\(action.kind.rawValue)") {
                    composer.dictation.clearFailure()
                    composer.act()
                }
            } else if !composer.told {
                ComposerStartButton(enabled: false, label: String(localized: "Send"), identifier: "chat-composer-send") {}
            }
        }
        .dictationEnds(composer.dictation, enabled: dictates)
        .modifier(ChatInputSync(composer: composer, input: terminal?.input))
        .composerDropRing(dropTargeted && composer.takesFiles)
        .composerMenu(composer.menu, highlight: composer.highlight, pick: composer.pick)
        .composerColumn(zoom: zoom)
        .onDrop(of: ChatAttachmentReader.dropTypes, isTargeted: $dropTargeted) { composer.addDropped($0) }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.item, .folder], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { composer.add(urls) }
            composer.takeKeyboard()
        }
        .onChange(of: metering) { _, open in composer.meterOpened(open) }
    }

    /// Not while a paired phone is dictating here, or a list of the agent's stands in the box's place.
    private var dictates: Bool { isEnabled && composer.editable && terminal?.input?.recording == nil }

    // MARK: "+" and the arrow

    private static func symbol(_ kind: ChatPageComposer.Action.Kind) -> String {
        switch kind {
        case .send: "arrow.up"
        case .stop: "stop.fill"
        case .resume: "play.fill"
        case .next: "arrow.right"
        }
    }

    /// Files and folders, and the modes the next message can go in; with files alone, their panel at once.
    private var addButton: some View {
        Button { if composer.extras.isEmpty { picking = true } else { adding.toggle() } } label: {
            ComposerPlus(active: adding)
        }
        .buttonStyle(.plain)
        .disabled(!composer.takesFiles && composer.extras.isEmpty)
        .floatingPanel(isPresented: $adding) {
            VStack(spacing: 1) {
                if composer.takesFiles {
                    PickerRow(symbol: "paperclip", title: composer.filesLabel) { adding = false; picking = true }
                }
                ForEach(composer.extras) { extra in
                    PickerRow(title: extra.label, accessory: extra.on ? AnyView(check) : nil) {
                        Image(systemName: Self.symbol(mode: extra.id)).font(.system(size: 13)).foregroundStyle(.secondary)
                    } action: {
                        composer.toggle(extra)
                        adding = false
                    }
                    .accessibilityAddTraits(extra.on ? .isSelected : [])
                }
            }
            .padding(6).frame(width: 230)
        }
        .help(String(localized: "Attach files or folders. Images go with the message; other files are named by their path."))
        .accessibilityLabel(String(localized: "Attach"))
        .accessibilityIdentifier("chat-composer-attach")
    }

    private var check: some View { Image(systemName: "checkmark").font(.system(size: 11, weight: .semibold)) }

    private static func symbol(mode: String) -> String {
        switch mode {
        case "plan": "checklist"
        case "debug": "ladybug"
        default: "bolt"
        }
    }

    // MARK: What goes with the message

    private var attachments: some View {
        FlowRow(spacing: 6, lineSpacing: 6) {
            ForEach(composer.attachments) { attachment in
                ComposerAttachmentChip(attachment: attachment, thumbnail: composer.thumbnails[attachment.id],
                                       open: { composer.open(attachment) }, remove: { composer.remove(attachment) })
            }
            if let preparing = composer.preparing {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(preparing).font(.system(size: 12)).foregroundStyle(.secondary)
                }
                .frame(height: 26)
            }
        }
    }

    // MARK: The row

    @ViewBuilder private var permission: some View {
        if let permission = composer.permission {
            Button { permitting.toggle() } label: {
                ComposerChip(symbol: Self.symbol(permission: permission.rows.first(where: \.selected)?.id), title: permission.label,
                             chevron: true, active: permitting,
                             tint: permission.rows.first(where: \.selected)?.id == "full-access" ? Theme.attentionText : nil)
            }
            .buttonStyle(.plain)
            .floatingPanel(isPresented: $permitting) {
                VStack(spacing: 1) {
                    ForEach(permission.rows) { row in
                        ComposerDetailRow(symbol: Self.symbol(permission: row.id), title: row.label, detail: row.detail, selected: row.selected) {
                            composer.setPermission(row.id)
                            permitting = false
                        }
                    }
                }
                .padding(6).frame(width: 320)
            }
            .help(permission.help)
            .accessibilityIdentifier("chat-composer-permission")
        }
    }

    private static func symbol(permission mode: String?) -> String {
        switch mode {
        case "full-access": "exclamationmark.shield"
        case "auto": "checkmark.shield"
        default: "hand.raised"
        }
    }

    private func modeChip(_ mode: ChatPageComposer.Mode) -> some View {
        Button { composer.leaveMode() } label: { ComposerChip(symbol: Self.symbol(mode: mode.id), title: mode.label, active: true) }
            .buttonStyle(.plain).help(mode.help).accessibilityIdentifier("chat-composer-mode")
    }

    @ViewBuilder private func fork(_ terminal: Terminal) -> some View {
        if let fork = terminal.fork {
            Button(action: fork) { ComposerChip(symbol: "arrow.triangle.branch", title: String(localized: "Fork Session"), interactive: terminal.canFork) }
                .buttonStyle(.plain)
                .disabled(!terminal.canFork).opacity(terminal.canFork ? 1 : 0.5)
                .help(String(localized: "Fork Session: a new session that carries this conversation on"))
                .accessibilityIdentifier("chat-composer-fork")
        }
    }

    /// How full the conversation is.
    @ViewBuilder private var meter: some View {
        if let shown = terminal.map(Self.meter) ?? composer.meter {
            Button { metering.toggle() } label: {
                ContextRing(percent: shown.percent).frame(width: 14, height: 14).composerRowControl().contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .floatingPanel(isPresented: $metering) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(shown.title).font(.system(size: 12, weight: .semibold))
                    ForEach(shown.lines, id: \.self) { Text($0).font(.system(size: 12)).foregroundStyle(.secondary) }
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(12).frame(maxWidth: 280, alignment: .leading)
            }
            .help(shown.label)
            .accessibilityLabel(shown.label)
            .accessibilityIdentifier("chat-composer-context")
        }
    }

    private static func meter(_ terminal: Terminal) -> ChatPageComposer.Meter? {
        guard terminal.percent != nil || terminal.tokens != nil else { return nil }
        let percent = terminal.percent.map { ($0 / 100).formatted(.percent.precision(.fractionLength(0))) }
        let count = { (value: Int) in value.formatted(.number.notation(.compactName)) }
        let tokens = terminal.tokens.map { used in terminal.window.map { "\(count(used)) / \(count($0))" } ?? count(used) }
        let line = [percent, tokens].compactMap { $0 }.joined(separator: " · ")
        let title = String(localized: "Context window")
        return .init(percent: terminal.percent, label: "\(title): \(line)", title: title, lines: [line])
    }

    @ViewBuilder private var model: some View {
        if let terminal {
            if let panel = terminal.panel {
                ComposerAgentButton(agent: terminal.agent, title: terminal.model, detail: terminal.effort,
                                    help: String(localized: "Switch the agent’s model and effort"), identifier: "chat-composer-model",
                                    opened: choosingModel) { panel($0) }
            } else {
                HStack(spacing: 6) {
                    StartAgentMark(agent: terminal.agent)
                    Text(terminal.model).lineLimit(1)
                }
                .font(.system(size: 13)).composerRowControl()
            }
        } else if let model = composer.model {
            if let notice = model.fastNotice {
                Text(notice.label).font(.system(size: 12)).foregroundStyle(Theme.warn).help(notice.detail)
            }
            ComposerAgentButton(agent: AgentDrivers.of(chatProvider: model.provider).flatMap { SessionAgent(rawValue: $0.cli) } ?? .shell,
                                title: model.label,
                                detail: [model.status, model.contextLabel].compactMap { $0 }.joined(separator: " ").nilIfEmpty,
                                help: String(localized: "Switch the agent’s model and effort"), identifier: "chat-composer-model",
                                opened: choosingModel) { close in
                ChatPageModelChooser(composer: composer, model: model, done: close)
            }
        }
    }

    private var choosingModel: Binding<Bool> { Binding { composer.choosingModel } set: { composer.choosingModel = $0 } }
}

extension View {
    /// The `/` and `@` menu over a message box.
    func composerMenu(_ menu: ChatPageComposer.Menu?, highlight: @escaping (ChatPageComposer.Menu.Row) -> Void,
                      pick: @escaping (ChatPageComposer.Menu.Row) -> Void) -> some View {
        overlay(alignment: .top) {
            // The guide is the group's: one set inside the `if` never reaches the overlay.
            Group {
                if let menu { ComposerSuggestions(menu: menu, highlight: highlight, pick: pick) }
            }
            .alignmentGuide(.top) { $0[.bottom] + 6 }
        }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

/// The model panel over a chat's own models: every agent the chat may still go on with, or the one it is
/// with, and the current model's effort, speed, thinking and context.
struct ChatPageModelChooser: View {
    let composer: ChatPageComposer
    let model: ChatPageComposer.Model
    let done: () -> Void

    private func agent(_ provider: String) -> SessionAgent? {
        AgentDrivers.of(chatProvider: provider).flatMap { SessionAgent(rawValue: $0.cli) }
    }

    var body: some View {
        let agents = model.agents.compactMap { listed -> AgentModelPanel.Agent? in
            guard let mark = agent(listed.provider) else { return nil }
            var catalog = AgentCatalog()
            catalog.models = listed.models.map { model in
                AgentCatalog.Model(id: model.slug, alias: model.slug, name: model.name, efforts: model.levels.map { .init(id: $0.value, name: $0.label) },
                                   defaultEffort: model.defaultEffort)
            }
            return .init(agent: mark, catalog: listed.models.isEmpty ? nil : catalog, loading: listed.loading)
        }
        let current = agent(model.provider) ?? agents.first?.agent ?? .shell
        AgentModelPanel(agents: agents, currentAgent: current, current: AgentSelection(model: model.model, effort: model.traits.effort),
                        canChoose: true, offersDefault: false, editsShortcuts: false,
                        isCurrent: { agent, selection in
                            agent == current && selection.model == model.model && (selection.effort == nil || selection.effort == model.traits.effort)
                        },
                        // A tab only shows its models: the chat goes on with an agent once one of them is picked.
                        chooseAgent: { _ in },
                        choose: { agent, selection in if let selection { composer.choose(agent, selection) } },
                        dismiss: done, traits: AgentModelTraits(model.traits),
                        onEffort: composer.setEffort, onFastMode: composer.setFastMode, onThinking: composer.setThinking,
                        onContext: composer.setContext, onReset: composer.resetTraits)
            .onAppear { composer.modelsOpened() }
    }
}

/// How full the conversation is, as a ring.
private struct ContextRing: View {
    let percent: Double?

    var body: some View {
        let share = min(max((percent ?? 0) / 100, 0), 1)
        ZStack {
            Circle().stroke(Theme.textTertiary.opacity(0.35), lineWidth: 2)
            Circle().trim(from: 0, to: share).stroke(share >= 0.9 ? Theme.warn : Theme.textSecondary, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
    }
}

/// A row that says what it does under its name.
private struct ComposerDetailRow: View {
    let symbol, title, detail: String
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: symbol).font(.system(size: 13)).foregroundStyle(.secondary).frame(width: 18)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 13))
                    Text(detail).font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
                Image(systemName: "checkmark").font(.system(size: 11, weight: .semibold)).opacity(selected ? 1 : 0)
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(hovering ? Theme.surfaceHover : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Something that goes with the message: an image as itself, anything else by name.
private struct ComposerAttachmentChip: View {
    let attachment: ChatPageComposer.Attachment
    let thumbnail: NSImage?
    let open: () -> Void
    let remove: () -> Void

    private var opens: Bool { attachment.kind == "image" || attachment.show != nil }

    var body: some View {
        Group {
            if attachment.kind == "image" {
                Button(action: open) {
                    ZStack {
                        Theme.surfaceHover
                        if let thumbnail {
                            Image(nsImage: thumbnail).resizable().scaledToFill()
                        } else {
                            Image(systemName: "photo").foregroundStyle(.secondary)
                        }
                    }
                    .frame(width: 52, height: 52)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Theme.border))
                    .overlay(alignment: .bottomLeading) {
                        if attachment.warning != nil {
                            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 10)).foregroundStyle(Theme.warn).padding(4)
                        }
                    }
                }
                .buttonStyle(.plain)
                .overlay(alignment: .topTrailing) { removeButton.background(Circle().fill(Theme.chatPanel)).padding(3) }
            } else {
                HStack(spacing: 6) {
                    Button(action: open) {
                        HStack(spacing: 6) {
                            icon.frame(width: 14)
                            Text(attachment.label).font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).disabled(!opens)
                    removeButton
                }
                .frame(maxWidth: 240).fixedSize()
                .padding(.leading, 8).padding(.trailing, 5).frame(height: 26)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.surfaceHover))
            }
        }
        .help([attachment.label, attachment.detail, attachment.warning, attachment.show].compactMap { $0 }.joined(separator: "\n"))
        .accessibilityLabel(attachment.label)
    }

    @ViewBuilder private var icon: some View {
        if attachment.kind == "file" {
            FileIcon(name: attachment.label, size: 14) { Image(systemName: "doc").font(.system(size: 11)).foregroundStyle(.secondary) }
        } else {
            Image(systemName: symbol).font(.system(size: 11)).foregroundStyle(.secondary)
        }
    }

    private var symbol: String {
        switch attachment.kind {
        case "selections": "text.quote"
        case "annotation": "scope"
        case "comments": "text.bubble"
        case "pullRequest": "arrow.triangle.pull"
        default: "doc.plaintext"
        }
    }

    private var removeButton: some View {
        Button(action: remove) {
            Image(systemName: "xmark").font(.system(size: 8, weight: .bold)).foregroundStyle(.secondary)
                .frame(width: 16, height: 16).contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(String(localized: "Remove"))
        .accessibilityLabel(String(localized: "Remove"))
    }
}

/// What `/` and `@` offer, over the box. It is drawn, not a window: the text keeps the keyboard, whose
/// arrows, Return and Tab the menu's owner answers with the row they are on.
struct ComposerSuggestions: View {
    let menu: ChatPageComposer.Menu
    let highlight: (ChatPageComposer.Menu.Row) -> Void
    let pick: (ChatPageComposer.Menu.Row) -> Void
    @State private var height: CGFloat = 0
    /// Where the pointer was last: rows moving under a still one highlight nothing.
    @State private var pointer: CGPoint?
    private static let tallest: CGFloat = 288

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        VStack(spacing: 0) {
            if let status = menu.status {
                Text(status).font(.system(size: 12)).foregroundStyle(Theme.chatPanelMuted)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 14).padding(.vertical, 12)
            } else {
                ScrollViewReader { scroll in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 1) {
                            ForEach(menu.groups) { group in
                                if let label = group.label {
                                    Text(label).font(.system(size: 11, weight: .medium)).foregroundStyle(Theme.chatPanelMuted)
                                        .padding(.horizontal, 10).padding(.top, 6).padding(.bottom, 2)
                                }
                                ForEach(group.rows) { row in self.row(row).id(row.id) }
                            }
                        }
                        .padding(6)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(height: min(height, Self.tallest))
                    .onChange(of: menu.activeId, initial: true) { _, id in if let id { scroll.scrollTo(id) } }
                }
            }
            if let footer = menu.footer {
                Rectangle().fill(Theme.chatPanelBorder).frame(height: 1)
                Text(footer).font(.system(size: 11)).foregroundStyle(Theme.chatPanelMuted)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 14).padding(.vertical, 7)
            }
        }
        .foregroundStyle(Theme.chatPanelText)
        .clipShape(shape)
        // The shadow is the panel's alone, not each row's.
        .background(shape.fill(Theme.chatPanel).shadow(color: Theme.chatPanelShadow, radius: 7, x: 0, y: 4))
        .overlay(shape.stroke(Theme.chatPanelBorder, lineWidth: 1))
        .accessibilityIdentifier("chat-composer-menu")
    }

    private func row(_ row: ChatPageComposer.Menu.Row) -> some View {
        Button { pick(row) } label: {
            HStack(spacing: 8) {
                icon(row).frame(width: 18)
                Text(row.title).font(.system(size: 13)).lineLimit(1).layoutPriority(1)
                if let detail = row.detail { Text(detail).font(.system(size: 12)).foregroundStyle(Theme.chatPanelMuted).lineLimit(1) }
                Spacer(minLength: 8)
                if let trailing = row.trailing {
                    Text(trailing).font(.system(size: 12)).foregroundStyle(Theme.chatPanelMuted).lineLimit(1).truncationMode(.head)
                }
            }
            .padding(.horizontal, 10).frame(height: 30)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(row.id == menu.activeId ? Theme.surfaceHover : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onContinuousHover(coordinateSpace: .global) { phase in
            guard case .active(let place) = phase else { return }
            defer { pointer = place }
            if let pointer, pointer != place { highlight(row) }
        }
        .help(row.notice ?? row.detail ?? row.title)
        .accessibilityAddTraits(row.id == menu.activeId ? .isSelected : [])
    }

    @ViewBuilder private func icon(_ row: ChatPageComposer.Menu.Row) -> some View {
        if row.kind == "path", row.folder != true {
            FileIcon(name: ((row.name ?? row.title) as NSString).lastPathComponent, size: 15) { symbol("doc") }
        } else {
            symbol(Self.symbol(row))
        }
    }

    private func symbol(_ name: String) -> some View { Image(systemName: name).font(.system(size: 12)).foregroundStyle(Theme.chatPanelMuted) }

    private static func symbol(_ row: ChatPageComposer.Menu.Row) -> String {
        switch row.kind {
        case "path", "local-root": "folder"
        case "slash-command", "provider-native-command":
            switch row.name {
            case "clear": "eraser"
            case "compact": "arrow.down.right.and.arrow.up.left"
            case "model": "cpu"
            case "fast": "bolt"
            case "plan": "checklist"
            case "debug": "ladybug"
            case "review": "eye"
            case "fork": "arrow.triangle.branch"
            case "status": "info.circle"
            default: "command"
            }
        case "fork-target": "arrow.triangle.branch"
        case "review-target": "eye"
        case "model": "cpu"
        case "plugin", "connector": "puzzlepiece.extension"
        case "thread": "bubble.left"
        case "skill": "sparkles"
        case "agent", "mate": "person"
        default: "circle"
        }
    }
}

/// Bind only a session's own page, once it has restored its Synara draft.
/// An incoming edit is never interpreted as a button press.
private struct ChatInputSync: ViewModifier {
    let composer: ChatPageComposer
    let input: SessionInput?

    private struct Drafts: Equatable {
        let id: UUID
        let page: String
        let shared: String
    }

    func body(content: Content) -> some View {
        let drafts = composer.sharingDraft ? input.map {
            Drafts(id: composer.draftID, page: composer.text, shared: $0.text)
        } : nil
        content.onChange(of: drafts, initial: true) { _, drafts in
            guard let drafts, let input else { return }
            let value = input.reconcile(drafts.page)
            if composer.text != value {
                composer.edit(value, cursor: value.utf16.count, collapsed: true)
            }
        }
    }
}
