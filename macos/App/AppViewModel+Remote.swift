import AppKit
import Foundation

/// Other Macs: the sidebar's section per paired Mac, its chats shown read-only, and the events its
/// backend relays (`docs/remote/05-mac-to-mac.md`).
extension AppViewModel {
    func connectRemote(_ service: (any RemoteServing)?) {
        // Each terminal reaches its Mac through the service it was made with: a new one, or none,
        // makes them anew.
        for model in remoteTerminals.values { model.retire() }
        remoteTerminals = [:]
        reportingStates?.cancel(); reportingStates = nil
        reportedStates = nil
        tellingDraft?.cancel(); tellingDraft = nil
        toldDrafts = [:]
        remotePeers.onRead = { [weak self] in self?.remoteRead() }
        remotePeers.connect(service)
        settings?.remote.onStatus = { [weak self] in self?.advertiseHost($0) }
        settings?.remote.meeting = remoteMeeting
        settings?.remote.onAnywhere = { [weak self] in self?.meetDevices(); self?.allowTunnels() }
        settings?.remote.connect(service)
        advertiseHost(nil)
        guard let service else { return }
        allowTunnels()
        let daemon = platformFactory.terminalDaemonSocket()
        Task { [weak self] in
            // Before anything else: a paired Mac may open a session's terminal as soon as it can.
            if let daemon { try? await service.setTerminalDaemon(socket: daemon) }
            self?.reportSessionStates()
            self?.reportDrafts()
            guard let status = try? await service.status(), let self, remotePeers.service != nil else { return }
            advertiseHost(status)
        }
    }

    /// A paired Mac's session row's id (`SidebarEntry.sessionKey`), read back as the Mac and session.
    static func remoteSession(_ key: String) -> (peer: String, session: String)? {
        remoteRow(key, kind: "remote-session").map { ($0.peer, $0.id) }
    }

    /// A paired Mac's row id, `<kind>:<peer>:<id>`, read back as the Mac and the session or project.
    static func remoteRow(_ key: String, kind: String) -> (peer: String, id: String)? {
        let parts = key.split(separator: ":", maxSplits: 2).map(String.init)
        guard parts.count == 3, parts[0] == kind, !parts[1].isEmpty, !parts[2].isEmpty else { return nil }
        return (parts[1], parts[2])
    }

    /// Opens a session just made on a paired Mac, which its list may not have yet.
    func selectWhenListed(peer: String, session: String) {
        if remotePeers.sessions[peer]?.contains(where: { $0.id == session }) != true { awaitingListing["\(peer)/\(session)"] = Date() }
        select(.remoteSession(peer: peer, session: session))
    }

    /// New Project on a paired Mac: this Mac's sheet, its folders and the project that Mac's own.
    func newRemoteProject(on peer: String) {
        guard remotePeers.service != nil, let mac = remotePeers.peer(peer), mac.reach == .online else { return }
        let store = remotePeers
        coordinator.presentNewRemoteProject(service: remoteProjects(on: peer, named: mac.name)) { [weak self] project in
            store.made(RemoteProject(id: project.id, name: project.name, icon: project.icon, repo: project.repo), on: peer)
            self?.listRemoteProject(project.id, on: peer)
        }
    }

    /// A paired Mac's projects, read, made, changed and deleted by its app.
    private func remoteProjects(on peer: String, named name: String) -> RemoteProjectService {
        let store = remotePeers
        // Setting git up in a folder commits all its files, and a clone takes as long as the repository is large.
        return RemoteProjectService(macName: name, perform: { command in
            try await store.perform(peer: peer, command, wait: RemoteProjectService.wait(for: command))
        })
    }

    /// Project Settings… for a paired Mac's folder: read from that Mac, shown here, saved or deleted there.
    func openRemoteProjectSettings(_ key: String) {
        guard let (peer, id) = Self.remoteRow(key, kind: "remote-project"), remotePeers.service != nil,
              let mac = remotePeers.peer(peer), mac.reach == .online else { return }
        let store = remotePeers, service = remoteProjects(on: peer, named: mac.name)
        Task { [weak self] in
            do {
                let project = try await service.load(id)
                guard let self else { return }
                coordinator.presentRemoteProjectSettings(project: project, service: service) { action in
                    switch action {
                    case .saved(let project): store.changed(RemoteProject(id: project.id, name: project.name, icon: project.icon, repo: project.repo), on: peer)
                    case .deleted(let id):
                        store.removed(project: id, on: peer)
                        if case .remoteSession(let shown, let session) = self.selection, shown == peer,
                           store.sessions[peer]?.contains(where: { $0.id == session }) != true { self.select(.overview) }
                    case .requestDeletion: break
                    }
                }
            } catch {
                self?.remoteFailed(String(localized: "Could not open the project’s settings: \(error.localizedDescription)"))
            }
        }
    }

    /// Where a session of this Mac's may go: each paired Mac that answers, with its projects of the same GitHub
    /// repository; or all of them, for a project with none, as the person then picks which.
    func handoverTargets(_ id: String) -> [HandoverTarget] {
        guard remotePeers.service != nil, let session = sessions.first(where: { $0.id == id }),
              let project = projects.first(where: { $0.id == session.projectId }) else { return [] }
        let repo = project.repo.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return remotePeers.peers.filter { $0.reach == .online }.map { mac in
            let listed = (remotePeers.projects[mac.id] ?? []).filter { other in
                guard let theirs = other.repo else { return false }
                return repo.isEmpty || theirs.lowercased() == repo
            }
            return HandoverTarget(peer: mac.id, macName: mac.name, projects: listed)
        }
    }

    /// Hand Over to …, confirmed: the session's agent here stops, its branch and work go to a new session in that
    /// Mac's project, started there with what was said here, and opened.
    func handOverSession(_ id: String, to peer: String, project: String) {
        Task { [weak self] in
            guard let self else { return }
            do {
                let (_, warning) = try await handOver(id, to: peer, project: project)
                if let warning { remoteFailed(warning) }
            } catch {
                showSession(id, saying: String(localized: "Could not hand the task over: \(error.localizedDescription)"))
            }
        }
    }


    func remoteLists() -> [String: SidebarRemoteList] {
        Dictionary(uniqueKeysWithValues: Set(remotePeers.peers.map(\.id)).map {
            ($0, SidebarRemoteList(options: sidebarOrder.list(on: $0), projects: remotePeers.projects[$0] ?? []))
        })
    }

    /// Asks a paired Mac to start a session's terminal and agent there, off its screen.
    func startRemoteSession(peer: String, session: String) async throws {
        _ = try await remotePeers.perform(peer: peer, RemoteCommand(op: "start", task: session), wait: .seconds(40))
    }

    /// Remove… for a paired Mac's session: that Mac's own confirmation, shown here, and its own
    /// removal, done there. Its list says when the session is gone.
    func remoteRemoval(peer: String, session id: String) -> SessionRemovalViewModel? {
        guard remotePeers.service != nil, let sessions = remotePeers.sessions[peer],
              let record = sessions.first(where: { $0.id == id }) else { return nil }
        let store = remotePeers
        // As listed when asked: that Mac's list may come without it before its answer does.
        let listed = unfoldedEntries
        let owners = Dictionary(sessions.map { (SidebarDestination.remoteSession(peer: peer, session: $0.id), $0.projectId) },
                                uniquingKeysWith: { first, _ in first })
        let service = RemoteSessionRemoval(perform: { command in try await store.perform(peer: peer, command) })
        return workspaceFactory.removal(service: service, record: record, projects: [], sessions: sessions, didRemove: { [weak self] removed in
            guard let self else { return }
            let gone = Set(removed.map { SidebarDestination.remoteSession(peer: peer, session: $0.id) })
            guard gone.contains(selection) else { return }
            select(SidebarEntry.successor(of: selection, without: gone, in: listed, project: { owners[$0] }) ?? .overview)
        }, finished: {})
    }

    /// What this Mac keeps of paired Macs' sessions and folders, Chat or Terminal and the projects listed, goes
    /// with them: a Mac forgotten takes all of its, a list read takes those of what it no longer has.
    private func pruneRemoteChoices() {
        let paired = Set(remotePeers.peers.map(\.id))
        pruneRemoteLists(paired: paired)
        func listed(_ key: String) -> Bool {
            if let (peer, id) = Self.remoteRow(key, kind: "remote-session") {
                guard paired.contains(peer) else { return false }
                return remotePeers.sessions[peer].map { $0.contains { $0.id == id } } ?? true
            }
            return false
        }
        // Chat or Terminal choices are looked through only when a Mac's sessions changed.
        var sessions = remotePeers.sessions.mapValues { Set($0.map(\.id)) }.filter { paired.contains($0.key) }
        // The paired Macs count too: one forgotten unread changes nothing else.
        for peer in paired where sessions[peer] == nil { sessions[peer] = [] }
        guard sessions != prunedRemoteSessions else { return }
        prunedRemoteSessions = sessions
        let defaults = UserDefaults.standard
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(RemoteTerminalModel.chatModePrefix) {
            let rest = key.dropFirst(RemoteTerminalModel.chatModePrefix.count).split(separator: ".", maxSplits: 1).map(String.init)
            guard rest.count == 2, !listed("remote-session:\(rest[0]):\(rest[1])") else { continue }
            defaults.removeObject(forKey: key)
        }
    }

    /// Tells the backend this Mac's sessions' agent states, as the sidebar draws them, when they
    /// changed: a paired Mac draws its row of each session the same. One report at a time, so they
    /// arrive in order; a change made meanwhile is told when it is done. One that fails is told
    /// again with the next change.
    func reportSessionStates() {
        guard reportingStates == nil, let service = remotePeers.service else { return }
        let states = RemoteSessionReport(sessions: toldStates(), sidebar: sidebarLayout)
        guard reportedStates != states else { return }
        reportedStates = states
        reportingStates = Task { [weak self] in
            let told = (try? await service.setSessionStatus(states)) != nil
            // Cancelled by a new backend, which has its own report.
            guard let self, !Task.isCancelled else { return }
            reportingStates = nil
            if !told, reportedStates == states { reportedStates = nil; return }
            reportSessionStates()
        }
    }

    /// Tells the backend what is in each session's message box as it changes, whoever writes it, one after another. The draft is
    /// this app's (`SessionInput`), and the backend tells it to every screen with the rest of the session.
    private func reportDrafts() {
        draftReports = Observing(reading: { [weak self] in self?.drafts ?? [:] }, then: { [weak self] _ in self?.tellDraft() })
    }

    private var drafts: [String: SharedDraft] {
        Dictionary(uniqueKeysWithValues: sessions.compactMap { session in
            guard let terminal = terminals["task:\(session.id)"], terminal.termID != nil else { return nil }
            return (session.id, terminal.chatInput.shared)
        })
    }

    private func tellDraft() {
        guard tellingDraft == nil, let service = remotePeers.service else { return }
        let now = drafts
        guard let id = now.keys.first(where: { now[$0] != toldDrafts[$0] }) ?? toldDrafts.keys.first(where: { now[$0] == nil }) else { return }
        tellingDraft = Task { [weak self] in
            let told = (try? await service.setSessionDraft(now[id], task: id)) != nil
            // Not told, it is told again: a draft that was sent would stay on the other screens.
            if !told { try? await Task.sleep(for: .seconds(2)) }
            guard let self, !Task.isCancelled else { return }
            tellingDraft = nil
            if told { toldDrafts[id] = now[id] }
            tellDraft()
        }
    }

    /// The states with what each agent asks or last said, for the row's second line there, and when.
    private func toldStates() -> [String: RemoteSessionStatus] {
        var states = sidebarStates
        let kinds = Dictionary(sessions.map { ($0.id, tabKinds(for: $0)) }, uniquingKeysWith: { first, _ in first })
        for id in states.keys {
            states[id]?.promptCheck = true
            states[id]?.hasTabs = sharedTabs[id] != nil
            states[id]?.tabs = sharedTabs[id]
            states[id]?.opens = kinds[id]
            states[id]?.desktop = DesktopShare.allowed
            let terminal = terminals["task:\(id)"]
            let turns = terminal?.agentTurns, said = latestSaid["session:\(id)"]
            if let terminal, let launched = terminal.launchedAgent, launched == states[id]?.cli,
               let run = terminal.termID, run == states[id]?.runID {
                states[id]?.agentPGID = terminal.launchedAgentForeground?.pgid
            }
            let text: String?, at: Date?
            if states[id]?.needsInput == true {
                (text, at) = (turns?.asked, turns?.heardAt)
            } else if states[id]?.busy == true {
                let now = said.flatMap { $0.isSaid(since: turns?.turnStarted) ? $0 : nil }
                (text, at) = (now?.text, now?.at ?? turns?.turnStarted)
            } else {
                (text, at) = (said?.text, [turns?.heardAt, said?.at].compactMap { $0 }.max())
            }
            states[id]?.said = String((text ?? "").prefix(200))
            states[id]?.active = at?.timeIntervalSince1970.rounded(.down)
        }
        return states
    }

    /// Resolve the agent and folder here, exactly as for the workspace's own composer.
    func remoteCompose(_ request: ComposerRequest) async throws -> ComposerReply {
        let target = request.target
        guard let session = sessions.first(where: { $0.id == target.task }),
              let terminal = terminals["task:\(target.task)"], terminal.ready, terminal.termID == target.run,
              let cli = session.cli, AgentDrivers.of(cli) != nil, session.worktree.hasPrefix("/") else { throw PtyError.closed }
        let query = request.text
        if request.action == .edit {
            guard target.mode == .chat, query.utf8.count <= 64 * 1024, let edit = request.tool?.edit(query) else {
                throw BackendError.operation("This action is unavailable for the current draft.")
            }
            return edit
        }
        guard query.utf8.count <= 512 else { throw BackendError.operation("Search text is too long.") }
        let items: [ComposerReply.Item]
        if request.action == .commands {
            let commands = await agentCommands(cli: cli, worktree: session.worktree)
            items = ComposerCompletion.commandItems(query, commands: commands)
        } else {
            let answer = try await chatFolderRead("projects.searchEntries", params: [
                "cwd": .string(session.worktree), "query": .string(query), "limit": 40
            ])
            items = ComposerCompletion.fileItems(answer, mode: target.mode)
        }
        guard terminal.ready, terminal.termID == target.run else { throw PtyError.closed }
        return ComposerReply(items: items)
    }

    /// Submit the synchronized draft as the Mac's own chat does, even when its tab isn't mounted: typed at once, mid-turn too,
    /// whatever is at the agent's prompt. Only a question or a list up in the terminal stops it, as its Return would answer that.
    func sendRemoteChat(_ target: InputTarget, text: String, files: [ChatAttachment] = [], was: [String]? = nil) async throws {
        let key = "task:\(target.task)"
        guard target.mode == .chat, let record = sessions.first(where: { $0.id == target.task }),
              let terminal = terminals[key], terminal.termID == target.run,
              let cli = terminal.launchedAgent, let driver = AgentDrivers.of(cli),
              let group = terminal.launchedAgentForeground?.pgid, group > 0 else { throw PtyError.closed }
        let turns = terminal.agentTurns
        let chat = viewer.contexts[key].flatMap { coordinator.workspaceCoordinator(for: $0)?.model.chat }
        try await terminal.chatInput.sendChat(text, withFiles: !files.isEmpty, was: was) { @MainActor _ in
            var transcript: AgentTranscript?, promptSeen = false
            @MainActor func atPrompt() -> Bool { turns.idle || RemoteAgentPrompt.returned(transcript, since: turns.turnStarted) }
            /// The terminal's rows, once they show nothing the message would answer.
            @MainActor func look(typed: Bool) async throws -> [String] {
                let conversation = [turns.sessionID, record.sessionId].compactMap { $0 }.first { !$0.isEmpty }
                transcript = (try? await agentTranscript(cli: cli, worktree: record.worktree, since: nil, conversation: conversation)) ?? transcript
                // A screen being drawn anew may be empty for a moment.
                var seen = RemoteAgentPrompt.rows(await terminal.liveGridText()), looks = 1
                while seen == nil, looks < 10 {
                    try await Task.sleep(for: .milliseconds(100))
                    seen = RemoteAgentPrompt.rows(await terminal.liveGridText())
                    looks += 1
                }
                guard terminals[key] === terminal, terminal.termID == target.run else { throw PtyError.closed }
                guard let rows = seen else {
                    throw DictationFailure(typed
                        ? String(localized: "The terminal couldn’t be checked as this message was typed. It was not sent: what was typed is in \(driver.shortName)'s prompt there.")
                        : String(localized: "The Mac can’t check the terminal right now. Try again when it reconnects."))
                }
                guard chat?.permission == nil, !RemoteAgentPrompt.asks(driver: driver, turns: turns, rows: rows, transcriptAsking: transcript?.asking == true,
                                              atPrompt: atPrompt(), promptSeen: &promptSeen, typed: typed ? text : nil) else {
                    throw DictationFailure(typed
                        ? String(localized: "\(driver.shortName) asked something in the terminal as this message was typed. It was not sent: what was typed is in \(driver.shortName)'s prompt there.")
                        : String(localized: "\(driver.shortName) is asking something in the terminal. Answer that first, then send this again."))
                }
                return rows
            }
            // An agent that is only starting would lose what is typed. One with a draft at its prompt has started.
            let until = Date().addingTimeInterval(TranscriptChatModel.startsWithin)
            while true {
                let rows = try await look(typed: false)
                guard let started = terminal.agentStartedAt, !turns.busy, !turns.idle, driver.promptLine(rows) == nil, !driver.hasPromptDraft(rows),
                      !RemoteAgentPrompt.returned(transcript, since: started), Date() < until else { break }
                try await Task.sleep(for: .milliseconds(200))
            }
            // Mid-turn a message goes into the turn at work, as one sent here does; a command goes to the CLI's queue (Codex's Tab),
            // since a CLI may refuse mid-turn what it would run at its prompt.
            let command = ChatCommand.parse(text) != nil
            let submit = command && turns.busy && !atPrompt() ? transcript?.agent?.queueKey ?? "\r" : "\r"
            try await TranscriptChatModel.sendShared(text, files: files, in: chat, submit: submit,
                                                     deliver: TranscriptChatModel.typing(into: { terminal }, agentPgid: group)) { typed in
                _ = try await look(typed: typed)
            }
        }
    }

    /// Switches a session's agent to another model for a paired device, as its own model panel here does.
    func switchRemoteAgent(task: String, run: String, to asked: AgentSelection) async throws {
        let key = "task:\(task)", busy = BackendError.operation(String(localized: "The model was not switched: the agent is busy."))
        let mirror = terminals[key]?.promptMirror
        await mirror?.hold()
        defer { mirror?.release() }
        var prompt = try await remoteAgentPrompt(task: task, run: run, pasted: nil)
        // The draft just taken out of it may show a moment more.
        for _ in 0..<10 where prompt.draft && mirror != nil {
            try await Task.sleep(for: .milliseconds(100))
            prompt = try await remoteAgentPrompt(task: task, run: run, pasted: nil)
        }
        // Typed after a draft, the command would be sent with it as a message.
        guard !prompt.draft else { throw BackendError.operation(String(localized: "Check Terminal for an unfinished message before sending.")) }
        guard prompt.ready, !prompt.busy, !prompt.screenWorking else { throw busy }
        guard let terminal = terminals[key], let cli = terminal.launchedAgent, let driver = AgentDrivers.of(cli),
              let catalog = await agentCatalog(cli: cli) else { throw PtyError.closed }
        guard let model = catalog.model(asked.model) else {
            throw BackendError.operation(String(localized: "\(asked.model) is not a model this CLI lists."))
        }
        let effort = model.efforts.contains { $0.id == asked.effort } ? asked.effort : nil
        let inputs = try driver.switchInputs(to: model, effort: effort, in: catalog)
        guard terminals[key] === terminal, terminal.termID == run, terminal.launchedAgent == cli,
              String(terminal.agentTurns.revision) == prompt.revision, !terminal.agentBusy else { throw busy }
        let shown = viewer.contexts[key].flatMap { coordinator.workspaceCoordinator(for: $0)?.model }
        shown?.switching(to: AgentSelection(model: model.id, effort: effort ?? model.defaultEffort))
        do { try await terminal.submitToAgent(inputs) } catch {
            shown?.switching(to: nil)
            throw error
        }
    }

    /// Stops a session's agent's turn for a paired device, as Stop in its Chat here does. The key that does it also
    /// answers what an agent asks, so none is pressed while it may be asking, nor once its turn is over.
    func interruptRemoteAgent(task: String, run: String) async throws {
        let prompt = try await remoteAgentPrompt(task: task, run: run, pasted: nil)
        guard !prompt.atPrompt else { return }
        guard !prompt.asking || prompt.screenWorking else { throw BackendError.operation(String(localized: "Answer it in the terminal.")) }
        guard let terminal = terminals["task:\(task)"], terminal.termID == run,
              String(terminal.agentTurns.revision) == prompt.revision, !terminal.agentTurns.needsInput else {
            throw BackendError.operation(String(localized: "The task changed. Reopen it from the task list."))
        }
        try await TranscriptChatModel.interrupting { terminal }()
    }

    /// Read the same screen and driver as Mac chat. Only the verdict and the
    /// identity of the running turn go back to the requesting device.
    func remoteAgentPrompt(task: String, run: String, pasted: String?) async throws -> RemoteAgentPrompt.Status {
        let key = "task:\(task)"
        guard let record = sessions.first(where: { $0.id == task }),
              let terminal = terminals[key], terminal.termID == run, terminal.isLive, terminal.ready,
              let cli = terminal.launchedAgent, let driver = AgentDrivers.of(cli),
              let pid = terminal.launchedAgentForeground?.pgid, pid > 0 else {
            throw BackendError.operation(String(localized: "The Mac can’t verify the launched agent. Check Terminal."))
        }
        let turns = terminal.agentTurns
        let revision = turns.revision
        // Some CLI questions have no permission hook. Read again after paste
        // before allowing Return, even when the turn revision did not change.
        let conversation = [turns.sessionID, record.sessionId].compactMap { $0 }.first { !$0.isEmpty }
        let transcript = try await agentTranscript(cli: cli, worktree: record.worktree, since: nil, conversation: conversation)
        let screen = await terminal.liveGridText()
        guard terminals[key] === terminal, terminal.termID == run, terminal.isLive, terminal.ready,
              terminal.launchedAgent == cli, terminal.launchedAgentForeground?.pgid == pid,
              (turns.cli ?? cli) == cli, turns.revision == revision else {
            throw BackendError.operation(String(localized: "The task changed. Reopen it from the task list."))
        }
        let ready = try RemoteAgentPrompt.ready(driver: driver, turns: turns, screen: screen,
                                                transcriptAsking: transcript.asking == true, pasted: pasted)
        // The empty prompt can show work before the first hook arrives.
        // Keep it separate from hook state: the paste hides that prompt.
        let rows = screen?.components(separatedBy: "\n") ?? []
        let working = driver.promptLine(rows) == .working
        return .init(runId: run, agentPgid: pid, ready: ready, screenWorking: working,
                     draft: pasted == nil && driver.hasPromptDraft(rows), revision: String(revision),
                     busy: turns.busy, asking: turns.mayBeAsking,
                     atPrompt: turns.idle || !turns.busy && !working || RemoteAgentPrompt.returned(transcript, since: turns.turnStarted))
    }

    /// A device invited to this Mac asks to be let in: the person here decides, wherever in the app they are.
    func askAboutGuests() {
        guard let service = remotePeers.service else { return }
        Task { [weak self] in
            guard let invitations = try? await service.invitations(), let self else { return }
            for guest in invitations {
                guard let device = guest.asking, askingGuests.insert(guest.id).inserted else { continue }
                Task {
                    let person = await self.remoteMeeting?.guest(guest.id)
                    let allow = await self.confirmGuest(device: device, person: person)
                    // Until it is answered: an event meanwhile must not ask again.
                    defer { self.askingGuests.remove(guest.id) }
                    do { try await service.answer(invitation: guest.id, asker: guest.asker ?? "", allow: allow) } catch {
                        RemoteBonjour.log.error("invitation not answered: \(error.localizedDescription, privacy: .public)")
                        guard allow else { return }
                        let failed = NSAlert()
                        failed.messageText = String(localized: "“\(device)” couldn’t be allowed")
                        failed.informativeText = error.localizedDescription
                        _ = await self.show(failed)
                        // Another device with the same invitation may have asked meanwhile: a question of its own.
                        self.askAboutGuests()
                    }
                }
            }
        }
    }

    private func confirmGuest(device: String, person: String?) async -> Bool {
        let alert = NSAlert()
        alert.messageText = person.map { String(localized: "Allow “\(device)” (\($0)) to connect to this Mac?") }
            ?? String(localized: "Allow “\(device)” to connect to this Mac?")
        alert.informativeText = String(localized: "It opened your invitation. It will be able to use your tasks, terminals and projects as you can, from any network, until you remove it in Settings → Remote.")
        // Refusing is what Return does.
        alert.addButton(withTitle: String(localized: "Don’t Allow"))
        alert.addButton(withTitle: String(localized: "Allow"))
        return await show(alert) == .alertSecondButtonReturn
    }

    /// Over the main window, brought back if it was closed, and after any sheet it has. Never `runModal`:
    /// nobody may be at the Mac, and nothing else of the app's would run until it is answered.
    private func show(_ alert: NSAlert) async -> NSApplication.ModalResponse {
        NSApp.requestUserAttention(.criticalRequest)
        let main = { NSApp.windows.first { $0.windowController is MainWindowController } }
        if main()?.isVisible != true { showMainWindow?() }
        guard let window = main() else { return .abort }
        return await alert.beginSheetModal(for: window)
    }

    /// Tells the backend whether devices may connect from other networks: off lets go of those connected.
    /// One at a time, each telling the setting as it then is, so the last one told is the setting.
    func allowTunnels() {
        guard remoteMeeting != nil, let service = remotePeers.service else { return }
        allowingTunnels = Task { [weak self, before = allowingTunnels] in
            await before?.value
            do { try await service.allowTunnels(RemoteCloud.enabled) } catch {
                RemoteBonjour.log.error("connect from anywhere not told: \(error.localizedDescription, privacy: .public)")
                self?.settings?.remote.report(error)
            }
        }
    }

    /// Paired devices on other networks find this Mac through iCloud for as long as other devices may
    /// connect and Connect from anywhere is on.
    func meetDevices() {
        guard let remoteMeeting else { return }
        guard RemoteCloud.enabled, let status = hostStatus, status.enabled, let host = status.fingerprint,
              let service = remotePeers.service else { remoteMeeting.stop(); return }
        remoteMeeting.start(host: host, service: service)
        NSApp?.registerForRemoteNotifications()
    }

    /// This Mac is on Bonjour for as long as other Macs may connect: a Mac paired with it finds it
    /// again there when its address or port changed, and a new one lists it to pair with. It is kept
    /// awake for as long too, if the person asked for that.
    func advertiseHost(_ status: RemoteStatus?) {
        remoteKeepAwake.follow(status)
        hostStatus = status
        meetDevices()
        guard let status, status.enabled, let port = status.port, let fingerprint = status.fingerprint else {
            hostAdvertiser?.advertiser.stop(); hostAdvertiser = nil
            return
        }
        let name = RemoteBonjour.computerName() ?? "Mac"
        let key = "\(name) \(port) \(fingerprint)"
        guard hostAdvertiser?.key != key else { return }
        hostAdvertiser?.advertiser.stop()
        hostAdvertiser = RemoteAdvertiser(name: name, port: port, fingerprint: fingerprint).map { (key, $0) }
    }

    /// Each paired Mac's section, in the order they were paired.
    func remoteSections() -> [SidebarRemoteSection] {
        remotePeers.peers.map { peer in
            SidebarRemoteSection(peer: peer, sessions: remotePeers.sessions[peer.id] ?? [],
                                 projects: remotePeers.projects[peer.id] ?? [], made: remotePeers.made[peer.id] ?? [],
                                 states: remotePeers.states[peer.id],
                                 chats: remotePeers.visibleChats(peer.id))
        }
    }

    func remoteTitles() -> [SidebarDestination: String] {
        var titles: [SidebarDestination: String] = [:]
        for (peer, chats) in remotePeers.chats {
            for (id, chat) in chats { titles[.remoteChat(peer: peer, thread: id)] = chat.label }
        }
        for (peer, sessions) in remotePeers.sessions {
            for session in sessions { titles[.remoteSession(peer: peer, session: session.id)] = session.label }
        }
        return titles
    }

    private func remoteTerminalKey(peer: String, session: String) -> String { "\(peer)/\(session)" }

    /// The screen for a paired Mac's session: its terminal there, attached through this Mac's
    /// backend (`RemoteServing.openTerminal`). Made the first time it is shown, and kept.
    func remoteTerminal(peer: String, session id: String) -> RemoteTerminalModel? {
        guard let service = remotePeers.service, let mac = remotePeers.peer(peer),
              let session = remotePeers.sessions[peer]?.first(where: { $0.id == id }) else { return nil }
        let key = remoteTerminalKey(peer: peer, session: id)
        // Kept even once over: the screen is rebuilt on every read of the Mac, and attaching afresh
        // each time would open a connection there on every read. Reconnect attaches again.
        if let model = remoteTerminals[key] {
            model.update(session: session, macName: mac.name)
            return model
        }
        // Keyed and paired as the other Mac's app made it, so its daemon's list finds it.
        let terminal = platformFactory.terminal(.init(key: session.id, directory: session.worktree, paired: true))
        terminal.remote = RemoteTerminalSource(name: mac.name, socket: { try await service.openTerminal(peer: peer) })
        terminal.presentation.style = shell.terminalStyle
        // Only a web link is followed: a file it names is on the other Mac.
        terminal.openLink = { [weak self] raw, _, _ in
            guard let url = URL(string: raw), ["http", "https"].contains(url.scheme?.lowercased()) else { return }
            self?.desktop.openBrowser(url)
        }
        let model = RemoteTerminalModel(peer: peer, session: session, macName: mac.name, terminal: terminal)
        model.browserRead = { try await service.browserFrame(peer: peer, $0) }
        model.simulator = { task, _ in service.simulator(peer: peer, session: task) }
        model.agentState = { [weak self] in self?.remotePeers.states[peer]?[id] }
        model.tabCommand = { [weak self] op, args in
            guard let self else { throw CancellationError() }
            return try await remotePeers.perform(peer: peer, RemoteCommand(op: op, task: id, args: args), wait: .seconds(20))
        }
        model.askFit = { [weak self] grid in
            _ = try await self?.remotePeers.perform(peer: peer, RemoteCommand(op: "fit-terminal", task: id, args: ["cols": .number(Double(grid.cols)), "rows": .number(Double(grid.rows))]), wait: .seconds(10))
        }
        model.onTabError = { [weak self] in self?.remoteFailed($0) }
        model.attemptedRun = model.availableRun
        if let cli = session.cli, !cli.isEmpty {
            model.makeChat = { [weak self, weak model] in
                Self.remoteChat(peer: peer, session: session, cli: cli, service: service,
                                away: { [weak self] in [.offline, .connecting].contains(self?.remotePeers.peer(peer)?.reach) },
                                terminal: terminal,
                                showTerminal: { model?.setChatShown(false) },
                                openLink: { url in self?.desktop.openBrowser(url); return true })
            }
        }
        model.onStart = { [weak self] in try await self?.startRemoteSession(peer: peer, session: id) }
        model.onReconnect = { [weak self, weak model] startError in
            guard let self, let model, remoteTerminals[key] === model else { return }
            remoteTerminals[key] = nil
            // Said by the screen that follows, the one on screen now; one left is not kept for later.
            if let startError, selection == .remoteSession(peer: peer, session: id) { remoteStartErrors[key] = startError }
            // Before it is retired, which shuts its pane.
            let next = remoteTerminal(peer: peer, session: id)
            if let chat = model.chat, chat.hasUnsent { next?.takeUnsent(from: chat) }
            next?.takePane(from: model)
            model.retire()
            coordinator.refreshRoot()
        }
        model.startError = remoteStartErrors.removeValue(forKey: key)
        remoteTerminals[key] = model
        if model.chosenChat { model.setChatShown(true) }
        return model
    }

    /// A paired Mac's session's Chat mode: its conversation as that Mac's transcript has it, and a
    /// message given to that Mac, which types it into the CLI. What its agent asks is answered here too, and the draft is
    /// the one in that Mac's own box. Files on this Mac do not go with a message, nor is the session forked here.
    static func remoteChat(peer: String, session: WorkspaceSession, cli: String, service: any RemoteServing,
                                   away: @escaping @MainActor () -> Bool = { false },
                                   terminal: TerminalSession, showTerminal: @escaping () -> Void,
                                   openLink: @escaping (URL) -> Bool) -> TranscriptChatModel {
        let threadID = "transcript-\(session.id)", id = session.id
        let asks = RemoteAsks(peer: peer, session: id, service: service)
        let draft = RemoteDraft(input: terminal.chatInput, key: "workspace.chatSynced.\(threadID)", target: { [weak terminal] in
            terminal?.termID.map { InputTarget(task: id, run: $0, mode: .chat) }
        }, exchange: { try await service.sessionInput(peer: peer, $0) })
        // That Mac's Cascade is from before a session's chat was kept the same on every screen.
        var before = false
        // The last read told of an edit in that Mac's box.
        var wrote = false
        let read = { @MainActor (since: String?, part: ChatPart, wait: Int) async throws -> JSONValue in
            if !before {
                do {
                    let reply = try await service.sessionChat(peer: peer, session: id, since: since, older: part.older, wait: wait)
                    asks.told(reply["asks"], revision: Double(reply["revision"]?.string ?? "") ?? 0)
                    // Saved, it says nothing of the draft.
                    if reply["partial"] != .bool(true) { wrote = draft.hear(reply["draft"]) }
                    return reply
                } catch BackendError.operation("Not found") { before = true; asks.askApart(); _ = draft.hear(nil) }
            }
            return try await service.sessionTranscriptThread(peer: peer, session: id, threadID: threadID, since: since, part: part)
        }
        return TranscriptChatModel(
            agentName: SessionAgent(rawValue: cli)?.label ?? cli.capitalized,
            load: { since in try await service.sessionTranscript(peer: peer, session: session.id, since: since, wait: nil) },
            loadNext: { since in try await service.sessionTranscript(peer: peer, session: session.id, since: since, wait: 10) },
            deliver: TranscriptChatModel.typing(into: { terminal }),
            hand: { text in
                guard !before else { return false }
                do {
                    try await draft.send(text) { try await service.sendChat(peer: peer, .init(target: $0, text: text, files: nil, id: UUID(), was: $1)) }
                    return true
                } catch BackendError.operation("Not found") { return false }
            },
            interrupt: TranscriptChatModel.interrupting { terminal },
            key: TranscriptChatModel.keying { terminal },
            commands: {
                struct Commands: Decodable { let commands: [AgentCommand] }
                return (try? await service.completions(peer: peer, session: id, files: nil).decode(Commands.self).commands) ?? []
            },
            menus: AgentMenuModel(cli: cli, terminal: { terminal }),
            screen: { await terminal.liveGridText()?.components(separatedBy: "\n") },
            remoteDriver: AgentDrivers.of(cli),
            promptLine: { AgentDrivers.of(cli)?.promptLine($0) },
            permissions: .init(
                // By the session: the Mac there knows which terminal it runs in, a restarted one too.
                runID: { id }, watch: { _, watcher in asks.watch(watcher) }, unwatch: { _ in asks.stop() },
                answer: { try await asks.answer($0, $1) }, reply: { try await asks.reply($0, $1) }),
            thread: .init(
                context: ChatPageContext(threadId: threadID, projectId: session.projectId, cwd: session.worktree,
                                         projectName: "", readOnly: true),
                read: { try await read($0, $1, 0) },
                // Held there until there is something newer; an older Cascade's is not, but what `loadNext` reads after it.
                next: { since, part in
                    var reply: JSONValue
                    // Letters come one after another, with nothing of them to draw here.
                    repeat {
                        wrote = false
                        reply = try await read(since, part, 10)
                    } while wrote && reply["snapshot"] == nil && !Task.isCancelled
                    return reply
                }, away: away,
                step: { try await service.sessionStep(peer: peer, session: id, step: $0) },
                files: { _, params in try await service.completions(peer: peer, session: id, files: params["query"]?.string ?? "") }),
            showTerminal: showTerminal,
            // Only a web link is followed: a file it names is on the other Mac.
            openLink: { url in ["http", "https"].contains(url.scheme?.lowercased()) ? openLink(url) : true },
            takesFiles: false,
            placeholder: session.agent.chatPlaceholder,
            shared: terminal.chatInput, share: { await draft.follow(page: $0) },
            interval: .milliseconds(500))
    }

    /// A handoff keeps the session ID but replaces the terminal and chat driver.
    func pruneRemoteTerminals() {
        for (key, model) in remoteTerminals {
            let record = remotePeers.sessions[model.peer]?.first { $0.id == model.sessionID }
            let paired = remotePeers.peer(model.peer) != nil
            if paired, record?.agent == model.agent { continue }
            remoteTerminals[key] = nil
            let unsent = model.chat.flatMap { $0.hasUnsent ? $0 : nil }
            if paired, record != nil, unsent != nil || model.showsPane,
               let replacement = remoteTerminal(peer: model.peer, session: model.sessionID) {
                if let unsent { replacement.takeUnsent(from: unsent) }
                replacement.takePane(from: model)
            }
            model.retire()
        }
    }

    /// The terminal font and theme changed: the paired Macs' terminals here follow it too.
    func restyleRemoteTerminals() {
        for model in remoteTerminals.values { model.setStyle(shell.terminalStyle) }
    }

    func receiveRemote(_ event: ServerEvent) {
        settings?.remote.receive(event)
        switch event.type {
        case "remote-invitations", "remote-clients":
            remoteMeeting?.changed()
            if event.type == "remote-invitations" { askAboutGuests() }
            return
        case "remote-listening":
            remoteMeeting?.near(event.listening == true)
            return
        case "remote-news":
            guard let task = event.task, let places = event.places, let remoteMeeting else { return }
            Task { await remoteMeeting.tell(task: task, asks: event.asks == true, clients: places) }
            return
        default: break
        }
        if event.type == "remote-host", let service = remotePeers.service {
            Task { [weak self] in
                guard let status = try? await service.status(), let self, remotePeers.service != nil else { return }
                advertiseHost(status)
            }
            return
        }
        guard remotePeers.receive(event), let peer = event.peer else { return }
        // The Mac's events were missed (its stream was down, or lagged there): the open chats of it
        // read their threads again, as this Mac's does after a `reload`.
        if (event.type == "remote-peer" && event.reach == "online") || (event.type == "remote" && event.relayed?["type"]?.string == "reload"),
           case let chats = coordinator.openChats.filter({ if case .remoteChat(peer, _) = $0.destination { true } else { false } }) {
            for chat in chats { chat.model.live.changed() }
        }
        guard event.type == "remote", let relayed = event.relayed,
              let thread = relayed["threadId"]?.string ?? relayed["shell"]?["id"]?.string
        else { return }
        let destination = SidebarDestination.remoteChat(peer: peer, thread: thread)
        switch relayed["type"]?.string {
        case "chat-thread":
            guard let events = relayed["events"]?.array, !events.isEmpty,
                  let chat = coordinator.openChat(destination) else { return }
            chat.model.receive(events: events)
        case "chat-shell":
            if selection == destination, coordinator.chatCoordinator?.destination != destination { coordinator.refreshRoot() }
            guard let chat = coordinator.openChat(destination) else { return }
            chat.model.update(shell: remotePeers.chat(peer: peer, thread: thread), projectName: remotePeers.peer(peer)?.name ?? "")
        case "chat-removed":
            coordinator.remoteChatRemoved(peer: peer, thread: thread)
        default: break
        }
    }

    /// A chat selected before its Mac's chats were read gets its screen; one whose Mac was
    /// forgotten leaves.
    private func remoteRead() {
        pruneRemoteTerminals()
        pruneRemoteChoices()
        // A session made from here is waited for while it is on screen, unlisted, for a minute at
        // most: listed, left, or never listed, it is not waited for any more.
        let shown: String? = if case .remoteSession(let peer, let session) = selection { "\(peer)/\(session)" } else { nil }
        awaitingListing = awaitingListing.filter { key, since in
            let parts = key.split(separator: "/", maxSplits: 1).map(String.init)
            let listed = parts.count == 2 && remotePeers.sessions[parts[0]]?.contains { $0.id == parts[1] } == true
            return key == shown && !listed && Date().timeIntervalSince(since) < 60
        }
        if case .remoteSession(let peer, let session) = selection {
            if remotePeers.peer(peer) == nil { select(.overview); return }
            guard let listed = remotePeers.sessions[peer] else { return }
            // Selected before its Mac listed it, its screen comes now; removed there, it leaves. One
            // made from here waits for a list that has it.
            if listed.contains(where: { $0.id == session }) {
                coordinator.refreshRoot()
            } else if awaitingListing["\(peer)/\(session)"] == nil, coordinator.removal?.phase != .removing {
                // One being removed from here is left to its removal, which goes to the one next to it.
                select(.overview)
            }
            return
        }
        guard case .remoteChat(let peer, let thread) = selection else { return }
        if remotePeers.peer(peer) == nil { coordinator.remoteChatRemoved(peer: peer, thread: nil); return }
        if coordinator.chatCoordinator?.destination != selection, remotePeers.chat(peer: peer, thread: thread) != nil {
            coordinator.refreshRoot()
        }
    }

    func makeRemoteChatModel(peer: String, threadID: String) -> ChatViewModel? {
        guard let service = remotePeers.service, let mac = remotePeers.peer(peer),
              let shell = remotePeers.chat(peer: peer, thread: threadID) else { return nil }
        // The other Mac's folders and home are not this Mac's: it is named by the Mac instead.
        let context = ChatPageContext(threadId: threadID, projectId: shell.projectId, cwd: shell.cwd,
                                      projectName: mac.name, readOnly: true, remote: true)
        let chat = RemoteChatAnswers(chat: service.chat(peer: peer), peer: peer, service: service)
        return chatFactory.chat(threadID: threadID, shell: shell, context: context,
                                backend: ChatServiceBackend(service: { chat }))
    }

    /// Only a link is followed: a file or a diff the page names is on the other Mac.
    func performRemoteChatAction(_ action: ChatViewModel.Action, peer: String) {
        if case .openLink(let url) = action, ["http", "https"].contains(url.scheme?.lowercased()) { desktop.openBrowser(url) }
    }
}

extension SidebarEntry {
    /// Use the unfolded tree so a collapsed heading on the Mac stays accessible on mobile.
    /// Remote destinations have no local session, project or chat ID.
    var remoteGroup: RemoteSessionReport.Group? {
        if let projectID {
            return .init(folder: projectID, items: children.compactMap(\.sessionID))
        }
        if id == Self.chatsID {
            return .init(folder: id, items: children.compactMap { $0.chatID.map { "chat:\($0)" } })
        }
        if let sessionID { return .init(folder: nil, items: [sessionID]) }
        if let chatID { return .init(folder: nil, items: ["chat:\(chatID)"]) }
        return nil
    }
}
