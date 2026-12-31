import AppKit
import WebKit

/// Voice control's hold on the window: what a phrase may name, and showing it. A spoken command
/// goes where the same thing does by key or click, so it is refused wherever those are.
extension AppViewModel: VoiceHosting {
    /// The pane's tools by the names voice control offers them under.
    private static let offers: [String: WorkspaceTool] = [
        "files": .files, "terminal": .terminal, "diff": .changes, "chat": .chat, "simulator": .simulator, "output": .output, "tests": .tests,
    ]

    /// The session on screen, with its pane: nil on any other screen, and while it may not present.
    private var voiceWorkspace: (context: WorkspaceContext, model: SessionWorkspaceViewModel)? {
        guard coordinator.canPresent, case .session = selection, let context = viewer.active,
              let model = coordinator.activeWorkspaceModel else { return nil }
        return (context, model)
    }

    func voiceTargets(_ look: VoiceLook) async -> VoiceTargets { await targets(on: AppControl.voice, for: look) }

    func liveDictationFocus(offer: Bool) async -> VoiceDictation.Focus? {
        if offer { return await VoiceDictation.offer(live: true)?.identity }
        return await VoiceDictation.target(live: true)?.identity
    }

    /// What can be named now, with the elements as `control` sees them.
    func targets(on control: AppControl, for look: VoiceLook = .task) async -> VoiceTargets {
        var targets = VoiceTargets()
        let keys = root.sessionShortcuts
        targets.sessions = sidebarSessions.compactMap { id in
            sessions.first { $0.id == id }.map { .init(id: id, name: $0.label, key: keys[id]) }
        }
        // A task and cascade-control should only be offered commands they can run.
        // Recheck at execution too, since the screen may have changed.
        targets.commands = ShellCommand.allCases.filter {
            VoiceWire.offered($0) && (look != .task || Self.unattendedCommands.contains($0)) && canPerform($0)
        }
        targets.elements = await control.look(terminals: look != .task)
        if look != .task, VoicePictures.allowed {
            targets.views = control.views
            if look == .step(pictures: true) { targets.pictures = await control.takePictures() }
        }
        // Dictation is a spoken phrase's alone: never offered to a task or a program.
        let dictation = look == .phrase ? await VoiceDictation.offer(live: voice.liveControl) : nil
        targets.dictation = dictation != nil
        targets.dictationFocus = dictation?.identity
        targets.screen = screenSummary(dictation: dictation)
        guard let (context, model) = voiceWorkspace else { return targets }
        if case .session(let id) = selection { targets.current = id }
        var tools: [WorkspaceTool] = []
        for tab in context.stripTabs {
            if case .tool(let tool) = tab { tools.append(tool.tool) } else { targets.tabs.append(.init(id: tab.id, name: tab.title)) }
        }
        tools += model.startPageTools().compactMap { Self.offers[$0.id] }
        targets.tools = WorkspaceTool.allCases.filter(tools.contains)
        return targets
    }

    func perform(voice command: VoiceCommand, unattended: Bool, followUp: Bool) async -> String? {
        do {
            if followUp { try refuseUnseen(command, on: AppControl.voice) }
            try await run(command, on: AppControl.voice, unattended: unattended)
            return nil
        } catch {
            voiceLog.error("voice: \(command.logged, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            return error.localizedDescription
        }
    }

    /// Does it as the same key or click would, or says why it could not: voice control's actions
    /// and `cascade-control`'s alike.
    /// `unattended`: nobody asked for it just then (a woken task, a program). It then never presses
    /// what approves, allows or deletes, nor types into a terminal whose agent waits for a permission
    /// answer: those are a person's, and text on screen may be written to trick the model.
    func run(_ command: VoiceCommand, on control: AppControl, unattended: Bool = false) async throws {
        guard unattended else { return try await act(command, on: control) }
        try refuseForAPerson(command, on: control)
        // While it runs, and a moment after, a chat's answer to a permission prompt is refused.
        try await VoiceGuard.unattended { try await act(command, on: control) }
    }

    private func act(_ command: VoiceCommand, on control: AppControl) async throws {
        try Task.checkCancellation()
        if let line = command.spokenCaption { voice.speakPointer(line) }
        // A reply touches nothing on screen.
        if case .say(let text) = command {
            await FakeCursor.shared.say(FakeCursor.shared.ownArrow ? String(localized: "Task: \(text)") : text)
            return
        }
        // Written where the person is typing, at once: no pointer goes anywhere, and nothing comes forward.
        // Never into a terminal while an agent waits, or may wait, for a permission answer: a stray
        // "yes" from the room would answer it.
        if case .dictate(let text) = command {
            return try await VoiceDictation.dictate(text, live: voice.liveControl) { [terminals] target in
                guard case .terminal = target, terminals.values.contains(where: { $0.agentTurns.mayBeAsking }) else { return nil }
                return String(localized: "An agent waits for a permission answer: nothing was dictated.")
            }
        }
        // The AI's pointer goes first to what is about to be clicked or typed into.
        // This copy of the app comes forward first, so what it acts on is its own window, on top,
        // and never another app's (another copy of Cascade's included) drawn over it.
        // The window it acts in: an element's own (Settings' fields are in Settings), else the main one.
        var window = Self.elementID(command).flatMap { control.window(of: $0) } ?? AppControl.windows().first
        if case .click(let target, _) = command, let spot = control.spot(target) { window = spot.window }
        if !NSApp.isActive || !(window?.isKeyWindow ?? false) {
            NSApp.activate()
            window?.makeKeyAndOrderFront(nil)
            try await Task.sleep(for: .milliseconds(200))
        }
        let frame = await pointedAt(command, on: control) ?? Self.windowMiddle
        try Task.checkCancellation()
        await FakeCursor.shared.click(at: frame, saying: Self.caption(command, on: control))
        // Hangup can arrive while the cursor is moving or showing the click.
        try Task.checkCancellation()
        func refuse(_ reason: String) -> Error { BackendError.operation(reason) }
        func shell(_ command: ShellCommand) throws {
            guard VoiceWire.offered(command), canPerform(command) else { throw refuse(String(localized: "\(command.title) is not possible now.")) }
            perform(command)
        }
        switch command {
        case .session(let id):
            guard coordinator.canPresent, sessions.contains(where: { $0.id == id }) else { throw refuse(String(localized: "No session \(id) can be shown now.")) }
            showSession(id)
        case .nextSession: guard canPerform(.nextSession) else { throw refuse(String(localized: "There is no next session.")) }; perform(.nextSession)
        case .previousSession: guard canPerform(.previousSession) else { throw refuse(String(localized: "There is no previous session.")) }; perform(.previousSession)
        case .nextTab: guard canPerform(.nextPage) else { throw refuse(String(localized: "There is no next tab.")) }; perform(.nextPage)
        case .previousTab: guard canPerform(.previousPage) else { throw refuse(String(localized: "There is no previous tab.")) }; perform(.previousPage)
        case .tab(let id):
            guard let (context, model) = voiceWorkspace, let tab = context.tab(id) else { throw refuse(String(localized: "No tab \(id) in the pane on screen.")) }
            model.selectTab(tab)
        case .command(let command): try shell(command)
        case .press(let id): try await control.press(id)
        case .type(let text, let id, let submit):
            try await control.type(text, into: id, submit: submit)
            VoiceDictation.forget()
        case .menu(let id, let item): try await control.choose(item, inMenuOf: id, pointer: FakeCursor.shared)
        case .click(let target, let words):
            try await control.click(target, words: words)
            VoiceDictation.forget()
        case .say, .dictate, .look: break
        case .tool(let tool):
            guard let (context, model) = voiceWorkspace else { throw refuse(String(localized: "No session is on screen.")) }
            // Its tab when it has one, one with something in it first; else opened as its icon in the pane's strip would.
            let tabs = context.stripTabs.filter { if case .tool(let tab) = $0 { tab.tool == tool } else { false } }
            if let open = tabs.first(where: { !context.isBlank($0) }) ?? tabs.first { model.selectTab(open) }
            else if let offer = model.startPageTools().first(where: { Self.offers[$0.id] == tool }) { offer.perform() }
            else { throw refuse(String(localized: "The pane cannot show \(tool.rawValue) now.")) }
            // Asked for by name, it is not left at its empty page.
            if case .tool(let shown)? = context.activeID.flatMap(context.tab), shown.tool == tool { model.begin(shown) }
        }
    }

    private static func elementID(_ command: VoiceCommand) -> String? {
        switch command {
        case .press(let id): id
        case .type(_, let id?, _): id
        case .menu(let id, _): id
        default: nil
        }
    }

    /// A step after a phrase's first acts on what its own actions opened, which the person has not
    /// seen: a dialog's button that removes, deletes, merges or pushes (a session's Remove, a chat's
    /// Delete) is pressed only on their next phrase, so a request misheard from the room, or one the
    /// screen's text led on, stops at the question.
    func refuseUnseen(_ command: VoiceCommand, on control: AppControl) throws {
        // Dictation is the phrase's first step's: a later one acts on what no one said to be written.
        if case .dictate = command { throw BackendError.operation(String(localized: "Only a phrase's first step is dictated.")) }
        // A choice in a terminal may let its agent do something, and nobody has seen this one yet.
        if control.mayAnswer(command) {
            throw BackendError.operation(String(localized: "An agent waits for a permission answer: only you can give it."))
        }
        // The same words in a picture are a prompt's choice.
        if case .click(_, let words) = command, AppControl.needsPerson(words) {
            throw BackendError.operation(String(localized: "Say “yes” to press “\(words)”."))
        }
        guard case .press(let id) = command, let element = control.element(id), control.inDialog(id),
              AppControl.needsPerson(element.label) else { return }
        throw BackendError.operation(String(localized: "Say “yes” to press “\(element.label)”."))
    }

    func refuseForAPerson(_ command: VoiceCommand, on control: AppControl) throws {
        if control.inTerminal(command) { throw BackendError.operation(String(localized: "Only you can click in a terminal.")) }
        switch command {
        case .click, .look: throw BackendError.operation(String(localized: "Only a spoken phrase looks at a terminal or a chat."))
        case .press(let id):
            // The words count on what presses (a row or a tab names a session, a chat, a page).
            if let element = control.element(id),
               !["row", "tab", "cell"].contains(element.kind) && AppControl.needsPerson(element.label) || control.inDialog(id) || control.runsBuild(id) {
                throw BackendError.operation(String(localized: "Only you can press “\(element.label)”."))
            }
        case .type(_, let id, _):
            // Into a terminal, named or focused, while any agent waits, or may wait, for a permission
            // answer: with the events stream down nothing says when one is asked, so it may.
            let terminal = id.map(control.isTerminal) ?? AppControl.isTerminal(NSApp.keyWindow?.firstResponder)
            if terminal, terminals.values.contains(where: { $0.agentTurns.mayBeAsking }) {
                throw BackendError.operation(String(localized: "An agent waits for a permission answer: only you can give it."))
            }
            if let id, control.inDialog(id) {
                throw BackendError.operation(String(localized: "Only you can answer a dialog."))
            }
        case .dictate:
            throw BackendError.operation(String(localized: "Only a spoken phrase is dictated."))
        case .menu(_, let item):
            // A row's menu renames, removes, forks and reattaches: the person's, as Run and Close are.
            throw BackendError.operation(item.isEmpty ? String(localized: "Only you can open a right-click menu.")
                                         : String(localized: "Only you can choose “\(item.replacingOccurrences(of: "…", with: ""))”."))
        case .command(let command):
            // What changes or ends work (a build, a tab, a conversation, a session) is the person's;
            // on its own voice control only moves about and changes what is shown.
            guard Self.unattendedCommands.contains(command) else {
                throw BackendError.operation(String(localized: "Only you can choose “\(command.title.replacingOccurrences(of: "…", with: ""))”."))
            }
        default: break
        }
    }

    /// The commands a task or `cascade-control` may give: going somewhere and changing what is shown.
    static let unattendedCommands: Set<ShellCommand> = [
        .overview, .terminal, .activity, .sidebar, .refresh, .biggerFont, .smallerFont, .resetFont,
        .newTab, .findPage, .back, .forward, .nextPage, .previousPage, .zoomIn, .zoomOut, .resetZoom, .reloadPage,
        .toggleChat, .nextSession, .previousSession,
    ]

    /// Where on screen an action acts: its element, or the row or tab it names.
    private func pointedAt(_ command: VoiceCommand, on control: AppControl) async -> NSRect? {
        switch command {
        case .press(let id): await control.frame(of: id)
        case .type(_, let id?, _): await control.frame(of: id)
        case .menu(let id, _): await control.frame(of: id)
        case .click(let target, _): control.spot(target)?.frame
        case .session(let id): sessions.first { $0.id == id }.flatMap { control.frame(labelled: $0.label) }
        case .tab(let id): viewer.active?.tab(id).flatMap { control.frame(labelled: $0.title) }
        case .tool(let tool): control.frame(labelled: PaneKind(.tool(WorkspaceToolTab(tool))).title)
        case .command(let command): control.frame(labelled: command.title.replacingOccurrences(of: "…", with: ""))
        default: nil
        }
    }

    /// What the person sees now, for the model to read "this", "here" and an unnamed field by.
    private func screenSummary(dictation: VoiceDictation.Target? = nil) -> String {
        var lines: [String] = []
        let front = NSApp.keyWindow ?? NSApp.mainWindow
        if let front, front != AppControl.windows().first { lines.append("Window in front: \(front.title.isEmpty ? "a panel" : front.title)") }
        let shown: String = switch selection {
        case .newSession: "New Task (starting a session)"
        case .overview: "Dashboard"
        case .pullRequests: "Pull Requests"
        case .automation: "Automation"
        case .terminal: "Terminal"
        case .project(let id): "the project \(projects.first { $0.id == id }?.name ?? id)"
        case .session(let id): "the session \(sessions.first { $0.id == id }?.label ?? id)"
        case .chat: "a chat"
        case .remoteChat: "a chat on another Mac"
        case .remoteSession: "a session on another Mac"
        }
        lines.append("Main window shows: \(shown)")
        if let (context, _) = voiceWorkspace {
            if let id = context.activeID, let tab = context.tab(id) { lines.append("Its pane shows the tab: \(tab.title)") }
            else { lines.append("Its pane shows no tab") }
        }
        lines.append("Keyboard focus: \(Self.focusName(front?.firstResponder))")
        if let dictation { lines.append("The keyboard focus takes dictation: \(dictation.name), at its caret") }
        // What is selected is often what "this" means (Skydive tells its model the same).
        if let editor = front?.firstResponder as? NSTextView, editor.selectedRange().length > 0,
           let selected = editor.attributedSubstring(forProposedRange: editor.selectedRange(), actualRange: nil)?.string {
            lines.append("Selected text: “\(selected.count > 200 ? selected.prefix(200) + "…" : selected)”")
        }
        return lines.joined(separator: "\n")
    }

    /// What has the keyboard focus, in plain words.
    private static func focusName(_ responder: NSResponder?) -> String {
        guard let responder, !(responder is NSWindow) else { return "nothing" }
        if let editor = responder as? NSTextView, let field = editor.delegate as? NSTextField {
            let name = [field.accessibilityLabel(), field.placeholderString].compactMap { $0 }.first { !$0.isEmpty }
            return "the text field \(name.map { "“\($0)”" } ?? "(unnamed)")\(field.stringValue.isEmpty ? ", empty" : " = \(field.stringValue.prefix(60))")"
        }
        let kind = String(describing: type(of: responder))
        if AppControl.isTerminal(responder) { return "the terminal" }
        if responder is WKWebView { return "a web page (the diff or a site): type into \"\" goes there" }
        if responder is ComposerTextView { return "a message box" }
        if responder is NSTextView { return "a text area" }
        return "a \(kind)"
    }

    /// Where the pointer goes for what nothing on screen stands for (a menu command, the next tab):
    /// the middle of the main window.
    private static var windowMiddle: NSRect {
        let window = NSApp.mainWindow ?? AppControl.windows().first
        guard let frame = window?.frame else { return .zero }
        return NSRect(x: frame.midX - 1, y: frame.midY - 1, width: 2, height: 2)
    }

    /// What the pointer's caption says it is doing, whole: what it clicks or types into by name,
    /// and every word it types.
    private static func caption(_ command: VoiceCommand, on control: AppControl) -> String {
        func name(_ id: String) -> String? { control.element(id).map { $0.label.isEmpty ? $0.kind : $0.label } }
        return switch command {
        case .session, .nextSession, .previousSession, .tab, .nextTab, .previousTab, .tool, .command, .say:
            command.spokenCaption ?? ""
        case .press(let id): name(id).map { String(localized: "Click “\($0)”") } ?? String(localized: "Click")
        case .type(let text, let id, _) where text.isEmpty:
            id.flatMap(name).map { String(localized: "Press Return in “\($0)”") } ?? String(localized: "Press Return")
        case .type(let text, let id, _):
            id.flatMap(name).map { String(localized: "Type “\(text)” into “\($0)”") } ?? String(localized: "Type “\(text)”")
        // The menu itself shows what is chosen.
        case .menu(let id, _): name(id).map { String(localized: "Right-click “\($0)”") } ?? String(localized: "Right-click")
        case .click(_, let words): words.isEmpty ? String(localized: "Click") : String(localized: "Click “\(words)”")
        case .look: ""
        case .dictate(let text): text
        }
    }

    func voiceCall(_ request: CallRequest) async throws -> String {
        if request.control { AppControl.prepare() }
        guard let api else { throw BackendError.configuration(String(localized: "Cascade's backend is not running.")) }
        let data = try await voicePost(api, Routes.VOICE_CALL, request, timeout: request.offer == nil ? 5 : 35)
        guard request.offer != nil else { return "" }
        struct Answer: Decodable { let sdp: String }
        return try JSONDecoder().decode(Answer.self, from: data).sdp
    }

    func voiceConversation(_ agent: VoiceAgent?, model: String?) async throws {
        // A phrase begun at a terminal whose dictation would be refused is a command's, held to its length.
        VoiceDictation.refusesTerminal = { [weak self] in self?.terminals.values.contains { $0.agentTurns.mayBeAsking } ?? false }
        // Left on at launch, voice control starts before the backend does: it waits for it a while.
        if agent != nil {
            // The first phrase's look then finds everything on screen.
            AppControl.prepare()
            for _ in 0..<300 where api == nil { try await Task.sleep(for: .milliseconds(100)) }
        }
        guard let api else { throw BackendError.configuration(String(localized: "Cascade's backend is not running.")) }
        if let agent {
            try await voicePost(api, Routes.VOICE_START, VoiceWire.Start(cli: agent.rawValue, model: model ?? "", fast: VoiceControl.fast), timeout: 45)
        } else {
            try await voicePost(api, Routes.VOICE_STOP, [String: String](), timeout: 10)
        }
    }

    func understand(_ heard: [String], audio: URL?, step: String?, wake: String?, targets: VoiceTargets, agent: VoiceAgent, model: String?) async throws -> VoiceIntent {
        guard let api else { throw BackendError.configuration(String(localized: "Cascade's backend is not running.")) }
        var request = VoiceWire.request(cli: agent, model: model, heard: heard, audio: audio, targets: targets)
        request.listening_id = voice.listeningID
        request.step = step
        request.fast = VoiceControl.fast
        request.wake = wake
        request.background = wake != nil
        let data = try await voicePost(api, Routes.VOICE_INTENT, request, timeout: 45)
        return VoiceWire.intent(try JSONDecoder().decode(VoiceWire.Reply.self, from: data))
    }

    func prepareTasks(agent: VoiceAgent, model: String?) async {
        guard let api else { return }
        let start = VoiceWire.Start(cli: agent.rawValue, model: model ?? "", fast: VoiceControl.fast, background: true)
        do { try await voicePost(api, Routes.VOICE_START, start, timeout: 15) } catch {
            voiceLog.error("voice: the tasks' conversation did not open: \(error.localizedDescription, privacy: .public)")
        }
    }

    func voiceRuns() -> [VoiceRun] {
        buildModels.compactMap { key, model in
            guard key.hasPrefix("task:") else { return nil }
            let id = String(key.dropFirst("task:".count))
            return VoiceRun(session: id, name: sessions.first { $0.id == id }?.label ?? id, running: model.running,
                            launched: model.launched, error: model.quietError ? nil : model.error)
        }
    }

    /// A voice route's answer; a failure carries the backend's own words.
    @discardableResult
    private func voicePost(_ api: APIClient, _ path: String, _ body: some Encodable, timeout: TimeInterval) async throws -> Data {
        let (data, status) = try await api.post(path, json: try JSONEncoder().encode(body), timeout: timeout)
        guard (200..<300).contains(status) else {
            let message = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
            throw BackendError.configuration(message ?? String(localized: "The voice request failed (\(status))."))
        }
        return data
    }
}
