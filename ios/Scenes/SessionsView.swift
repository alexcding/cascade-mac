import SwiftUI

@Observable @MainActor
final class SessionsViewModel {
    let mac: PairedMac
    private let remote: any RemoteServing
    private(set) var snapshot: SessionSnapshot?
    private(set) var error: String?
    private(set) var discoveryAttempt: Int?
    private(set) var chats = [Session]()
    private(set) var chatError: String?
    private var loadedChats = false

    // Tasks arrive first. Defer automatic selection only if the Mac put
    // a chat ahead of them. A manual selection always wins.
    var waitingForFirstChat: Bool {
        !loadedChats && snapshot?.sidebar?.lazy.compactMap { $0.items.first }.first?.hasPrefix("chat:") == true
    }
    private(set) var revision = 0
    private var request = 0
    private(set) var chatStates = [String: SessionState]()
    private(set) var receipts: ChatReadState

    func state(for session: Session) -> SessionState? {
        session.chatID == nil ? snapshot?.states[session.id] : chatStates[session.id]
    }

    func indicator(for session: Session) -> SessionIndicator? {
        .status(state(for: session), fallbackCLI: session.cli, unread: receipts.unread(session.id) != nil)
    }

    // Reading a turn here leaves other devices' unread state alone.
    func markSeen(_ session: Session?) {
        if let session { receipts.markSeen(session.id) }
    }

    private let roads: MacRoads?
    private let tunnel: (any Tunnelling)?
    /// None of the Mac's addresses answers; it is met through iCloud, and why the last try of that failed.
    private(set) var unreachable = false
    private(set) var reaching = false
    private var reachError: String?
    private var pause: Task<Void, Never>?
    private var meeting: Task<Void, any Error>?
    /// How often the addresses are asked while iCloud is waited for.
    private let knocking: Duration

    init(mac: PairedMac, remote: any RemoteServing, roads: MacRoads? = nil, defaults: UserDefaults? = nil, tunnel: (any Tunnelling)? = nil, knocking: Duration = .seconds(5)) {
        self.mac = mac
        self.remote = remote
        self.roads = roads
        self.tunnel = tunnel
        self.knocking = knocking
        receipts = ChatReadState(mac: mac.id, defaults: defaults)
    }

    struct Group: Identifiable {
        let id: String
        let name: String?
        let sessions: [Session]
    }

    // The Mac resolves sorting, grouping and filters. Search only removes rows.
    func groups(search: String = "") -> [Group] {
        guard let snapshot else { return [] }
        let projects = Dictionary(snapshot.projects.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
        let availableChats = chatError == nil ? chats : []
        let sessions = Dictionary((snapshot.tasks + availableChats).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let layout: [SidebarGroup]
        if let sidebar = snapshot.sidebar {
            layout = sidebar
        } else {
            // Older Macs send lists only. Preserve their order within each folder.
            let tasks = Dictionary(grouping: snapshot.tasks, by: \.projectId)
            var folders = snapshot.projects.map { project in
                SidebarGroup(folder: project.id, items: tasks[project.id]?.map(\.id) ?? [])
            }
            let loose = snapshot.tasks.filter { projects[$0.projectId] == nil }.map(\.id)
            if !loose.isEmpty { folders.append(.init(folder: nil, items: loose)) }
            if !availableChats.isEmpty { folders.append(.init(folder: "chats", items: availableChats.map(\.id))) }
            layout = folders
        }
        return layout.compactMap { group in
            let name = group.folder.flatMap { $0 == "chats" ? String(localized: "Chats") : projects[$0] }
            let matches = search.isEmpty || name?.localizedCaseInsensitiveContains(search) == true
            let items = group.items.compactMap { sessions[$0] }.filter { row in
                matches || [row.label, row.cli, row.branch, projects[row.projectId] ?? ""].contains {
                    $0.localizedCaseInsensitiveContains(search)
                }
            }
            if let id = group.folder, let name {
                guard !items.isEmpty || (id != "chats" && group.items.isEmpty && matches) else { return nil }
                return Group(id: id, name: name, sessions: items)
            }
            guard let first = items.first else { return nil }
            return Group(id: "loose:\(first.id)", name: nil, sessions: items)
        }
    }

    private(set) var eventsLive = false

    func monitor(notify: (RemoteChanges) -> Void) async {
        // Of the time before this one, which ended with the app in the background or another tab shown.
        eventsLive = false
        while !Task.isCancelled {
            var lost: RemoteError?
            do {
                let feed = try remote.changes(on: mac)
                defer { feed.close() }
                try await withTaskCancellationHandler {
                    for try await changes in feed.values {
                        guard !Task.isCancelled else { return }
                        roads?.answers(mac, by: changes.road)
                        // Behind the first look at the tasks, which is what the person waits for.
                        if !eventsLive, let roads { Task { [mac] in await roads.connected(mac) } }
                        eventsLive = true
                        await refresh(changes)
                        guard !Task.isCancelled else { return }
                        notify(changes)
                        if error != nil { break }
                    }
                } onCancel: {
                    Task { @MainActor in feed.close() }
                }
            } catch {
                // Older hosts and interrupted streams still work by snapshot.
                lost = error as? RemoteError
            }
            guard !Task.isCancelled else { return }
            if let lost { roads?.lost(mac, lost) }
            let failedRead = eventsLive && error != nil
            eventsLive = false
            if let lost, lost.unreachable, lost.dropped == nil, tunnel != nil {
                // Asked at every address just now: asking them all again only holds up the other way.
                request += 1
                failed(lost)
            } else if !failedRead { await refresh() }
            guard !Task.isCancelled else { return }
            notify(RemoteChanges(full: true))
            // It answers again already, by another way: its changes are listened to at once.
            if error == nil, let up = lost?.dropped?.seconds, up >= 5 { continue }
            if await meet() { continue }
            guard !Task.isCancelled else { return }
            let seconds = error == nil ? 10 : 20
            let pause = Task { _ = try? await Task.sleep(for: .seconds(seconds)) }
            self.pause = pause
            await withTaskCancellationHandler { await pause.value } onCancel: { pause.cancel() }
        }
    }

    /// Connects to a Mac that none of its addresses reaches, introduced by iCloud. Answers whether to try it
    /// again at once.
    private func meet() async -> Bool {
        guard let tunnel, unreachable else { return false }
        reaching = true
        defer { reaching = false; meeting = nil }
        let meeting = Task { [mac] in try await tunnel.open(to: mac) }
        self.meeting = meeting
        let knock = Task { await self.knock(until: meeting) }
        defer { knock.cancel() }
        do {
            try await withTaskCancellationHandler { try await meeting.value } onCancel: { meeting.cancel() }
            reachError = nil
        } catch {
            guard !Task.isCancelled else { return false }
            // Given up for a new network, or for an address that answers again, not failed.
            if meeting.isCancelled { return true }
            reachError = error.localizedDescription
            return false
        }
        return true
    }

    /// Asks the Mac's addresses while iCloud is waited for: a Mac that was away only a moment answers there
    /// long before.
    private func knock(until meeting: Task<Void, any Error>) async {
        while (try? await Task.sleep(for: knocking)) != nil {
            do { _ = try await remote.states(on: mac) } catch {
                guard !Task.isCancelled else { return }
                // Any other error is the Mac's own answer.
                if (error as? RemoteError)?.unreachable != false { continue }
            }
            meeting.cancel()
            return
        }
    }

    private func failed(_ error: any Error) {
        self.error = error.localizedDescription
        unreachable = (error as? RemoteError)?.unreachable == true
        discoveryAttempt = request
    }

    /// What to say while the Mac does not answer.
    var problem: String? {
        guard let error, unreachable else { return error }
        return reaching ? String(localized: "Connecting to your Mac from this network…") : reachError ?? error
    }

    /// The network changed: tried again now, not when the pause after the last failure ends.
    func retry() {
        pause?.cancel()
        meeting?.cancel()
    }

    private var loadingFull = false

    func refresh(_ changes: RemoteChanges = RemoteChanges(full: true)) async {
        guard changes.full || changes.status || changes.chats else { return }
        // An overlapping partial refresh must not supersede a full load.
        let full = changes.full || snapshot == nil || loadingFull || error != nil
        request += 1
        let current = request
        loadingFull = full
        defer { if current == request { loadingFull = false } }
        if full || changes.status {
            do {
                let next: SessionSnapshot
                if !full, let snapshot {
                    let report = try await remote.states(on: mac)
                    next = SessionSnapshot(projects: snapshot.projects, tasks: snapshot.tasks, states: report.states, sidebar: report.sidebar)
                } else {
                    next = try await remote.sessions(on: mac)
                }
                guard !Task.isCancelled, current == request else { return }
                if snapshot != next {
                    receipts.update(tasks: next.tasks, states: next.states)
                    snapshot = next
                    revision += 1
                }
                error = nil
                unreachable = false
                reachError = nil
                discoveryAttempt = nil
            } catch {
                if !Task.isCancelled, current == request { failed(error) }
                return
            }
        }
        guard full || changes.chats else { return }
        do {
            let threads = try await remote.chats(on: mac)
            guard !Task.isCancelled, current == request else { return }
            let usingMacSidebar = snapshot?.sidebar != nil
            let listed = threads.compactMap { $0.listedSession(usingMacSidebar: usingMacSidebar) }
            receipts.update(chats: threads)
            if !loadedChats || chatError != nil || chats != listed {
                chats = listed
                revision += 1
            }
            let states = Dictionary(threads.map { ("chat:\($0.id)", $0.state) }, uniquingKeysWith: { first, _ in first })
            if chatStates != states { chatStates = states }
            loadedChats = true
            chatError = nil
        } catch {
            guard !Task.isCancelled, current == request else { return }
            if !loadedChats || chatError == nil { revision += 1 }
            loadedChats = true
            chatError = error.localizedDescription
        }
    }

    var browserRead: RemoteBrowserRead {
        { [remote, mac] request in try await remote.browserFrame(on: mac, request) }
    }

    func perform(_ command: SessionCommand) async throws -> CommandReply {
        try await remote.command(on: mac, command)
    }
}

struct SessionsView: View {
    let connections: ConnectionsViewModel
    let app: AppCoordinator
    @State private var directory: SessionDirectory
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(connections: ConnectionsViewModel, app: AppCoordinator, container: AppContainer) {
        self.connections = connections
        self.app = app
        _directory = State(initialValue: SessionDirectory(macs: connections.macs, app: app, container: container))
    }

    var body: some View {
        @Bindable var directory = directory
        GeometryReader { frame in
            let width = min(frame.size.width * 0.86, 364)
            ZStack(alignment: .leading) {
                if directory.sidebar {
                    SessionSidebar(directory: directory)
                        .frame(width: width)
                        .transition(.move(edge: .leading))
                }
                if let host = directory.active {
                    SessionDetail(host: host, directory: directory)
                        .id(host.id)
                        .transition(.identity)
                        .background(Color(uiColor: .systemBackground))
                        .disabled(directory.sidebar)
                        .accessibilityHidden(directory.sidebar)
                        .overlay {
                            if directory.sidebar {
                                Color.black.opacity(0.18).ignoresSafeArea()
                                    .onTapGesture { directory.sidebar = false }
                            }
                        }
                        .offset(x: directory.sidebar ? width : 0)
                }
            }
            .simultaneousGesture(DragGesture(minimumDistance: 22).onEnded { drag in
                let dx = drag.translation.width
                guard abs(dx) > abs(drag.translation.height) * 1.5 else { return }
                if directory.sidebar && dx < -52 { directory.sidebar = false }
                else if drag.startLocation.x < 28 && dx > 52 { directory.sidebar = true }
            })
            .animation(reduceMotion ? nil : .snappy(duration: 0.3), value: directory.sidebar)
        }
        .onChange(of: connections.macs, initial: true) { _, macs in directory.sync(macs) }
        .onChange(of: app.macID) {
            directory.sidebar = false
            directory.reconcile()
        }
        .onChange(of: app.wanted, initial: true) { directory.showWanted() }
        .onChange(of: directory.active.map { "\($0.id) \($0.model.revision)" }) { directory.showWanted() }
        .onChange(of: directory.sidebar) { _, visible in
            if visible { UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil) }
        }
        // By what is on screen, not by a view's own task: a tab turned to as its Mac was paired had that
        // task ended as it came up, and never started again.
        .onChange(of: phase == .active ? directory.monitored.map(\.id) : [], initial: true) { listen() }
        .onAppear { listen() }
        .onDisappear { listen() }
        .onChange(of: connections.roads.moves) { directory.monitored.forEach { $0.model.retry() } }
        .sheet(item: $directory.form) { target in
            NavigationStack {
                SessionActionView(action: target.action, model: target.host.model) {
                    directory.completed($0, on: target.host)
                }
            }
        }
        .alert("Task", isPresented: Binding(get: { directory.notice != nil },
                                              set: { if !$0 { directory.notice = nil } })) {
            Button("OK") { directory.notice = nil }
        } message: { Text(directory.notice ?? "") }
    }

    private func listen() { directory.listen(phase == .active, connections: connections) }
}

private struct SessionDetail: View {
    let host: SessionHost
    let directory: SessionDirectory
    private var model: SessionsViewModel { host.model }
    private var workspace: SessionCoordinator { host.workspace }

    var body: some View {
        @Bindable var workspace = workspace
        Group {
            if workspace.conversation != nil, !workspace.showingTerminal {
                // A chat runs under its header, blurred as it passes.
                detail.frame(maxWidth: .infinity, maxHeight: .infinity)
                    .safeAreaBar(edge: .top, spacing: 0) { VStack(spacing: 6) { top; prompt } }
            } else {
                VStack(spacing: 0) { top; detail.frame(maxWidth: .infinity, maxHeight: .infinity) }
            }
        }
        .onChange(of: model.revision, initial: true) {
            if directory.active === host { workspace.reconcile(model) }
        }
        .sheet(isPresented: $workspace.showingActions, onDismiss: workspace.finishActions) {
            SessionActionsSheet(model: model, workspace: workspace) { directory.completed($0, on: host) }
        }
    }

    private func present(_ action: SessionAction) {
        directory.form = .init(host: host, action: action)
    }

    private var top: some View {
        VStack(spacing: 0) {
            header
            if let error = model.problem {
                HStack {
                    Text(error).font(.footnote).lineLimit(3)
                    Button("Try Again") { Task { await model.refresh() } }
                }.padding(.horizontal)
            }
        }
    }

    /// What a stopped task, or one that waits on an answer, is asked for over its chat.
    @ViewBuilder private var prompt: some View {
        if let session = workspace.conversation?.session, session.chatID == nil {
            if workspace.terminal == nil {
                Button("Start Task", systemImage: "play") { present(.start(session)) }.buttonStyle(.glass)
            } else if model.snapshot?.states[session.id]?.needsInput == true {
                Button("Respond in Terminal", systemImage: "terminal") { workspace.showingTerminal = true }.buttonStyle(.glass)
            }
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Button { directory.sidebar.toggle() } label: {
                VStack(alignment: .leading, spacing: 5) {
                    Capsule().fill(Color.primary).frame(width: 20, height: 2)
                    Capsule().fill(Color.primary).frame(width: 13, height: 2)
                }.frame(width: 44, height: 44).glassEffect(.regular.interactive(), in: .circle)
            }.accessibilityLabel("Show tasks")
            VStack(spacing: 2) {
                Text(workspace.selected?.label ?? "Tasks").font(.headline).lineLimit(1)
                let state = workspace.selected.flatMap(model.state)
                HStack(spacing: 5) {
                    if let selected = workspace.selected, let indicator = model.indicator(for: selected) {
                        StatusDot(indicator: indicator)
                    }
                    Text(model.mac.name)
                    if workspace.showingTerminal { Text("· Terminal") }
                    if workspace.selected?.chatID != nil { Text("· Read only") }
                    else if let state { Text("· \(state.status)") }
                }.font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            .padding(.horizontal, 18).frame(minHeight: 44).glassEffect(.regular, in: .capsule)
            .frame(maxWidth: .infinity)
            Button {
                workspace.showingActions = true
            } label: {
                Image(systemName: "ellipsis").font(.title3.weight(.semibold))
                    .frame(width: 44, height: 44).glassEffect(.regular.interactive(), in: .circle)
            }.accessibilityLabel("Task options")
        }.buttonStyle(.plain).padding(.horizontal, 14).padding(.vertical, 6)
    }

    @ViewBuilder private var detail: some View {
        if let chat = workspace.conversation {
            let session = chat.session
            if let terminal = workspace.terminal, workspace.showingTerminal {
                TerminalView(model: terminal, dictate: chat.dictate, input: chat.input, task: session.id, suggestions: session.cli.isEmpty ? nil : chat.suggestions)
                    .id(terminal.run)
            } else {
                if !session.cli.isEmpty || session.chatID != nil {
                    ConversationView(model: chat, terminal: workspace.terminal, sessions: model,
                                     visible: directory.showsDetail(of: host)) {
                        workspace.showingTerminal = true
                    }.id(ObjectIdentifier(chat))
                } else { ContentUnavailableView("Shell stopped", systemImage: "terminal") }
            }
        } else if model.waitingForFirstChat && model.error == nil {
            ProgressView("Loading chats…")
        } else if model.snapshot == nil && model.error == nil {
            ProgressView("Connecting…")
        } else if model.snapshot != nil {
            ContentUnavailableView {
                Label("No tasks", systemImage: "bubble.left.and.bubble.right")
            } actions: {
                if model.snapshot?.projects.isEmpty == true {
                    Button("Add Project") { present(.project) }
                } else { Button("New Task") { present(.create(nil)) } }
            }
        } else { Spacer() }
    }
}
