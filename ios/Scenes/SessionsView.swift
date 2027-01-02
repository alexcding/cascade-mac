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
    /// How long the ways known are tried alone, before iCloud is asked for one beside them.
    private let headStart: Duration?
    private let kept: KeptAnswers?
    private let pairing: Int
    private var keptList: KeptAnswers.List?
    /// Whether the Mac has answered since the app opened: what is shown until then was kept from before,
    /// and says nothing of what runs now.
    private(set) var answered = false
    private var feed: RemoteFeed<RemoteChanges>?
    /// What was being tried is of no more use: tried again at once.
    private var again = false

    init(mac: PairedMac, remote: any RemoteServing, roads: MacRoads? = nil, defaults: UserDefaults? = nil, tunnel: (any Tunnelling)? = nil,
         knocking: Duration = .seconds(5), headStart: Duration? = nil, kept: KeptAnswers? = nil) {
        self.mac = mac
        self.remote = remote
        self.roads = roads
        self.tunnel = tunnel
        self.knocking = knocking
        self.headStart = headStart
        self.kept = kept
        pairing = kept?.pairing(mac.id) ?? 0
        receipts = ChatReadState(mac: mac.id, defaults: defaults)
        if let list = kept?.list(mac.id) {
            keptList = list
            snapshot = SessionSnapshot(projects: list.projects, tasks: list.tasks, states: [:], sidebar: list.sidebar)
            chats = list.chats
            loadedChats = !list.chats.isEmpty
            revision = 1
        }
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
        // Of the time before this one, which ended with the app in the background or Settings shown.
        eventsLive = false
        roads?.link(mac, .connecting)
        defer { meeting?.cancel(); meeting = nil; feed = nil; keep() }
        var failures = 0
        while !Task.isCancelled {
            var lost: RemoteError?
            again = false
            if error != nil { roads?.link(mac, .connecting) }
            do {
                let feed = try remote.changes(on: mac)
                self.feed = feed
                let beside = Task { await self.lookBeside(feed) }
                defer { beside.cancel(); feed.close(); self.feed = nil }
                try await withTaskCancellationHandler {
                    for try await changes in feed.values {
                        guard !Task.isCancelled else { return }
                        roads?.answers(mac, by: changes.road)
                        // Behind the first look at the tasks, which is what the person waits for.
                        if !eventsLive, let roads { Task { [mac] in await roads.connected(mac) } }
                        eventsLive = true
                        beside.cancel()
                        meeting?.cancel(); meeting = nil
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
            if again { continue }
            if let lost {
                roads?.lost(mac, lost)
                if lost.dropped != nil { roads?.link(mac, .connecting) }
            }
            let failedRead = eventsLive && error != nil
            eventsLive = false
            // It had held for a while: looked for at once by every way, rather than asked at its addresses first.
            if let up = lost?.dropped?.seconds, up >= 5, tunnel != nil { continue }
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
            roads?.link(mac, error == nil ? .connected(roads?.current[mac.id]) : .away(problem))
            failures = error == nil ? 0 : failures + 1
            // A Mac that restarts, or a network that blinks, is back within seconds.
            let seconds = switch failures { case 0: 10; case 1: 3; case 2: 8; default: 20 }
            let pause = Task { _ = try? await Task.sleep(for: .seconds(seconds)) }
            self.pause = pause
            await withTaskCancellationHandler { await pause.value } onCancel: { pause.cancel() }
        }
    }

    /// Asks iCloud for a way while the known ones are still tried: from another network a Mac's own address
    /// gives no answer at all, and is waited for in vain.
    private func lookBeside(_ feed: RemoteFeed<RemoteChanges>) async {
        guard let tunnel, (try? await Task.sleep(for: headStart ?? (roads?.cellular == true ? .milliseconds(300) : .seconds(1)))) != nil,
              !eventsLive else { return }
        let meeting = meeting(by: tunnel)
        guard (try? await meeting.value) != nil, !Task.isCancelled, !eventsLive else { return }
        self.meeting = nil
        again = true
        feed.close()
    }

    /// The one under way, or a new one.
    private func meeting(by tunnel: any Tunnelling) -> Task<Void, any Error> {
        if let meeting, !meeting.isCancelled { return meeting }
        let meeting = Task { [mac] in try await tunnel.open(to: mac) }
        self.meeting = meeting
        return meeting
    }

    /// Connects to a Mac that none of its addresses reaches, introduced by iCloud. Answers whether to try it
    /// again at once.
    private func meet() async -> Bool {
        guard let tunnel, unreachable else { return false }
        reaching = true
        let meeting = meeting(by: tunnel)
        defer { reaching = false; self.meeting = nil }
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
            roads?.unmet(mac, error.localizedDescription)
            return false
        }
        return true
    }

    private func keep() {
        guard answered, let kept, let snapshot else { return }
        let list = KeptAnswers.List(projects: snapshot.projects, tasks: snapshot.tasks, sidebar: snapshot.sidebar, chats: chats)
        guard list != keptList else { return }
        keptList = list
        Task.detached { [mac, pairing] in kept.keep(list, for: mac.id, pairing: pairing) }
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
        if let feed, !eventsLive {
            again = true
            feed.close()
        }
    }

    private var loadingFull = false

    /// Reads it all until an answer is in, or it fails: one read that another overtakes has shown nothing.
    func reload() async {
        while !(await refresh()), error == nil, !Task.isCancelled {}
    }

    /// Whether what the Mac said was taken.
    @discardableResult
    func refresh(_ changes: RemoteChanges = RemoteChanges(full: true)) async -> Bool {
        guard changes.full || changes.status || changes.chats else { return false }
        // An overlapping partial refresh must not supersede a full load.
        let full = changes.full || !answered || loadingFull || error != nil
        request += 1
        let current = request
        loadingFull = full
        defer { if current == request { loadingFull = false } }
        // Both at once: one after the other would take twice the way there and back.
        async let listing = full || changes.chats ? remote.chats(on: mac) : []
        if full || changes.status {
            do {
                let next: SessionSnapshot
                if !full, let snapshot {
                    let report = try await remote.states(on: mac)
                    next = SessionSnapshot(projects: snapshot.projects, tasks: snapshot.tasks, states: report.states, sidebar: report.sidebar)
                } else {
                    next = try await remote.sessions(on: mac)
                }
                guard !Task.isCancelled, current == request else { return false }
                if snapshot != next {
                    receipts.update(tasks: next.tasks, states: next.states)
                    snapshot = next
                    revision += 1
                }
                answered = true
                error = nil
                unreachable = false
                reachError = nil
                discoveryAttempt = nil
            } catch {
                if !Task.isCancelled, current == request { failed(error) }
                return false
            }
        }
        guard full || changes.chats else { return true }
        do {
            let threads = try await listing
            guard !Task.isCancelled, current == request else { return false }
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
            guard !Task.isCancelled, current == request else { return false }
            if !loadedChats || chatError == nil { revision += 1 }
            loadedChats = true
            chatError = error.localizedDescription
        }
        return true
    }

    var browserRead: RemoteBrowserRead {
        { [remote, mac] request in try await remote.browserFrame(on: mac, request) }
    }
    var line: RemoteLine.Open {
        { [remote, mac] task, show in try remote.line(on: mac, task: task, show: show) }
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
    @Environment(\.horizontalSizeClass) private var width

    init(connections: ConnectionsViewModel, app: AppCoordinator, container: AppContainer) {
        self.connections = connections
        self.app = app
        _directory = State(initialValue: SessionDirectory(macs: connections.macs, app: app, container: container))
    }

    var body: some View {
        let regular = width == .regular
        columns
        .background {
            // Measure the window, so bringing up the keyboard never switches layouts.
            Color.clear
                .onGeometryChange(for: Bool.self) { space in
                    regular && space.size.width > space.size.height
                } action: { directory.split = $0 }
                .ignoresSafeArea()
        }
        .onChange(of: regular, initial: true) { directory.stacked = !regular }
        .onChange(of: connections.macs, initial: true) { _, macs in directory.sync(macs) }
        .onChange(of: app.macID) {
            if directory.arriving == nil { directory.dismissOverlay() }
            directory.reconcile()
        }
        .onChange(of: app.wanted, initial: true) { directory.showWanted() }
        // Here rather than in the chat, which is on no screen while an iPhone shows the list.
        .onChange(of: directory.active.map { "\($0.id) \($0.model.revision)" }, initial: true) {
            directory.reconcile()
            directory.showWanted()
        }
        // By what is on screen, not by a view's own task: a screen that came up as its Mac was paired had that
        // task ended at once, and never started again.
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

    private var columns: some View {
        SessionColumns(directory: directory) {
            SessionSidebar(directory: directory)
        } detail: {
            shown
                // The transcript also tracks horizontal drags on code blocks and tables.
                .simultaneousGesture(DragGesture().onEnded { drag in
                    guard drag.startLocation.x < SessionSidebar.swipeEdge,
                          drag.translation.width > max(SessionSidebar.swipeEdge, abs(drag.translation.height) * 1.5) else { return }
                    directory.sidebar = true
                }, isEnabled: !directory.sidebar && !directory.stacked)
        }.ignoresSafeArea()
    }

    private var shown: some View {
        ZStack {
            if let host = directory.active {
                SessionDetail(host: host, directory: directory).id(host.id).transition(.identity)
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        // Under Settings it reads and sends nothing, as when the app is away.
        .environment(\.scenePhase, app.settings ? .background : phase)
    }

    private func listen() { directory.listen(phase == .active, connections: connections) }
}

/// Changing SwiftUI split view styles replaces the chat and ends dictation. Update
/// the same two columns in place as the window changes shape. In a compact window the
/// system stacks them: the list, and the chat pushed over it.
struct SessionColumns<Sidebar: View, Detail: View>: UIViewControllerRepresentable {
    let directory: SessionDirectory
    @ViewBuilder let sidebar: Sidebar
    @ViewBuilder let detail: Detail

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> UISplitViewController {
        let columns = UISplitViewController(style: .doubleColumn)
        columns.delegate = context.coordinator
        context.coordinator.primary.delegate = context.coordinator
        columns.setViewController(context.coordinator.primary, for: .primary)
        columns.setViewController(context.coordinator.secondary, for: .secondary)
        return columns
    }

    func updateUIViewController(_ columns: UISplitViewController, context: Context) {
        let coordinator = context.coordinator
        coordinator.sidebar.rootView = sidebar
        coordinator.detail.rootView = detail
        coordinator.apply(to: columns)
    }

    final class Coordinator: NSObject, UISplitViewControllerDelegate, UINavigationControllerDelegate {
        let sidebar: UIHostingController<Sidebar>
        let detail: UIHostingController<Detail>
        let primary: UINavigationController, secondary: UINavigationController
        let directory: SessionDirectory
        /// Whether the columns show the list, as last told to them or by them.
        private var visible: Bool
        /// Stacked, or on the way to it or from it: what it says of its columns then is not the person's doing.
        private var stacked = true
        /// Unstacking takes the chat off the list, which is not going back to it.
        private var expanding = false

        init(_ view: SessionColumns) {
            sidebar = UIHostingController(rootView: view.sidebar)
            detail = UIHostingController(rootView: view.detail)
            // The column's own material shows behind the list.
            sidebar.view.backgroundColor = .clear
            primary = UINavigationController(rootViewController: sidebar)
            secondary = UINavigationController(rootViewController: detail)
            directory = view.directory
            visible = directory.sidebar
        }

        private var mode: UISplitViewController.DisplayMode {
            directory.sidebar ? (directory.split ? .oneBesideSecondary : .oneOverSecondary) : .secondaryOnly
        }

        func apply(to columns: UISplitViewController) {
            let open = directory.sidebar
            secondary.view.accessibilityElementsHidden = directory.overlayVisible && !directory.stacked
            // A finger that goes sideways over a tab is for its page or its simulator. The way back is at the edge there.
            primary.interactiveContentPopGestureRecognizer?.isEnabled = directory.active?.workspace.showingTabs != true
            let behavior: UISplitViewController.SplitBehavior = directory.split ? .tile : .overlay
            if columns.isCollapsed {
                columns.preferredSplitBehavior = behavior
                columns.preferredDisplayMode = mode
                if visible != open {
                    // The search's keyboard goes first: a chat that opens as it leaves is laid out for less room than it has.
                    if !open { UIView.performWithoutAnimation { _ = primary.view.endEditing(true) } }
                    columns.show(open ? .primary : .secondary)
                }
            } else if columns.preferredSplitBehavior != behavior {
                stacked = false
                columns.preferredSplitBehavior = behavior
                columns.preferredDisplayMode = mode
            } else if visible != open {
                if open { columns.show(.primary) } else { columns.hide(.primary) }
            }
            visible = open
        }

        private func shown(_ list: Bool) {
            visible = list
            if directory.sidebar != list { directory.sidebar = list }
        }

        func splitViewController(_ svc: UISplitViewController, willChangeTo displayMode: UISplitViewController.DisplayMode) {
            guard !stacked, svc.traitCollection.horizontalSizeClass != .compact else { return }
            shown(displayMode != .secondaryOnly)
        }

        /// Made compact, the window keeps to the chat, unless the list was over it.
        func splitViewController(_ svc: UISplitViewController, topColumnForCollapsingToProposedTopColumn proposed: UISplitViewController.Column) -> UISplitViewController.Column {
            stacked = true
            return directory.overlayVisible ? .primary : .secondary
        }

        func splitViewControllerDidExpand(_ svc: UISplitViewController) {
            stacked = false
            expanding = false
            svc.preferredDisplayMode = mode
            visible = directory.sidebar
        }

        func splitViewController(_ svc: UISplitViewController, displayModeForExpandingToProposedDisplayMode proposed: UISplitViewController.DisplayMode) -> UISplitViewController.DisplayMode {
            expanding = true
            return mode
        }

        /// Gone back to the list, or on to the chat. It is told as soon as that is settled, so a row tapped while the list
        /// still comes in is answered: a swipe back is settled once the finger lets go of it, and may be let go of for the chat.
        func navigationController(_ navigation: UINavigationController, willShow controller: UIViewController, animated: Bool) {
            guard !expanding, navigation.splitViewController?.isCollapsed == true else { return }
            let list = controller === sidebar
            guard let way = navigation.transitionCoordinator, way.isInteractive else { return shown(list) }
            way.notifyWhenInteractionChanges { [weak self] in if !$0.isCancelled { self?.shown(list) } }
        }

        /// A screen on its way may be caught and sent back: what is there in the end is what counts.
        func navigationController(_ navigation: UINavigationController, didShow controller: UIViewController, animated: Bool) {
            guard !expanding, navigation.splitViewController?.isCollapsed == true else { return }
            shown(navigation.topViewController === sidebar)
        }
    }
}

/// Shown once it has stood a moment: the task's state and its conversation come from the Mac one after the other.
private struct Late<Content: View>: View {
    @ViewBuilder let content: Content
    @State private var due = false
    var body: some View {
        ZStack { if due { content } }
            .task {
                guard (try? await Task.sleep(for: .seconds(2))) != nil else { return }
                due = true
            }
    }
}

/// The task's name over its chat, on glass of its own (the bar draws none under what is in its middle), with how full its agent's
/// conversation is after it. With an agent it is a button, and tapped it tells what the agent runs on, its context and what is used of
/// its plan (`AgentInfo`); without one (a chat, a stopped task) it is only the name, never a disabled button's dimmed one.
private struct SessionTitle: View {
    let title: String
    let agent: AgentControls?
    @State private var showing = false

    var body: some View {
        if let agent {
            Button { showing = true } label: { label(agent) }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .capsule)
                .accessibilityAddTraits(.isHeader)
                .accessibilityHint("Shows the agent’s model, context and usage")
                .popover(isPresented: $showing) { AgentInfo(agent: agent).presentationCompactAdaptation(.popover) }
        } else {
            label(nil)
                .glassEffect(.regular, in: .capsule)
                .accessibilityAddTraits(.isHeader)
        }
    }

    private func label(_ agent: AgentControls?) -> some View {
        HStack(spacing: 8) {
            Text(title).font(.subheadline).lineLimit(1).truncationMode(.tail)
            if let percent = agent?.readout?.status?.percent { ContextRing(percent: percent).frame(width: 14, height: 14) }
        }
        .padding(.horizontal, 16).frame(height: 44).contentShape(.capsule)
    }
}

private struct SessionDetail: View {
    let host: SessionHost
    let directory: SessionDirectory
    private var model: SessionsViewModel { host.model }
    private var workspace: SessionCoordinator { host.workspace }

    var body: some View {
        @Bindable var workspace = workspace
        Group {
            if workspace.conversation != nil {
                // A chat runs under its header, blurred as it passes.
                detail.frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityHidden(workspace.showingTabs)
                    .overlay { tab }
                    .safeAreaBar(edge: .top, spacing: 0) { VStack(spacing: 6) { top; prompt } }
            } else {
                VStack(spacing: 0) { top; detail.frame(maxWidth: .infinity, maxHeight: .infinity) }
            }
        }
        .toolbar {
            if let session = workspace.selected {
                ToolbarItem(placement: .principal) {
                    SessionTitle(title: session.label, agent: workspace.composer?.agent)
                }
            }
            ToolbarItemGroup(placement: .topBarTrailing) { actions }
        }
        .sheet(isPresented: $workspace.showingActions, onDismiss: workspace.finishActions) {
            SessionActionsSheet(model: model, workspace: workspace) { directory.completed($0, on: host) }
        }
    }

    private func present(_ action: SessionAction) {
        directory.form = .init(host: host, action: action)
    }

    @ViewBuilder private var top: some View {
        if let error = model.problem {
            HStack {
                Text(error).font(.footnote).lineLimit(3)
                Button("Try Again") { Task { await model.refresh() } }
            }.padding(.horizontal)
        }
    }

    /// Said over the chat of a task that is stopped, or waits on an answer: both are for the Mac.
    @ViewBuilder private var prompt: some View {
        if let session = workspace.conversation?.session, session.chatID == nil {
            if workspace.run == nil {
                if model.answered { note("This task is stopped. Start it on your Mac.", systemImage: "stop.circle") }
            } else if model.snapshot?.states[session.id]?.needsInput == true, workspace.conversation?.ask == nil {
                // One only its terminal shows: a list a command opened, or a prompt the Mac no longer holds.
                Late { note("The agent is asking something. Answer it on your Mac.", systemImage: "questionmark.bubble") }.id(session.id)
            }
        }
    }

    private func note(_ text: LocalizedStringKey, systemImage: String) -> some View {
        Label(text, systemImage: systemImage)
            .font(.footnote).padding(.horizontal, 14).padding(.vertical, 8).glassEffect(.regular, in: .capsule)
    }

    @ViewBuilder private var actions: some View {
        if let tabs {
            Menu {
                Toggle("Chat", systemImage: "bubble.left.and.bubble.right", isOn: Binding { !workspace.showingTabs } set: { _ in workspace.showChat() })
                Divider()
                ForEach(tabs) { tab in
                    Toggle(oneLine(tab.title), systemImage: tab.symbol, isOn: Binding { workspace.browser?.tab == tab.id } set: { _ in show(tab.id) })
                        .accessibilityLabel(tab.title)
                }
                if tabs.isEmpty, !workspace.showingTabs { Button("Tabs", systemImage: "square.on.square") { show(nil) } }
            } label: {
                Image(systemName: "square.on.square").font(.body.weight(.semibold))
            }.menuOrder(.fixed).accessibilityLabel("Tabs")
        }
        Button { workspace.showingActions = true } label: {
            Image(systemName: "ellipsis").font(.title3.weight(.semibold))
        }.accessibilityLabel("Task options")
    }

    private var tabs: [RemoteBrowserFrame.Tab]? {
        workspace.listed(workspace.selected.flatMap { $0.chatID == nil ? model.state(for: $0) : nil })
    }

    /// A menu breaks a long title over two lines, whatever it is told: it is given what fits one.
    private func oneLine(_ title: String) -> String {
        let font = UIFont.preferredFont(forTextStyle: .body), room: CGFloat = 168
        func fits(_ text: String) -> Bool { (text as NSString).size(withAttributes: [.font: font]).width <= room }
        let line = title.replacing(/\s+/, with: " ")
        guard !fits(line) else { return line }
        return (line.indices.reversed().lazy.map { line[..<$0].trimmingCharacters(in: .whitespaces) + "…" }.first(where: fits)) ?? line
    }

    private func show(_ tab: String?) {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        workspace.show(tab: tab, of: tabs ?? [])
    }

    /// Over the chat, which stays as it was under it.
    @ViewBuilder private var tab: some View {
        if let browser = workspace.browser, let session = workspace.selected {
            let page = RemoteBrowserView(task: session.id, model: browser, line: model.line, read: model.browserRead)
            Group {
                if tabs?.first(where: { $0.id == browser.tab })?.symbol == "iphone" {
                    SimulatorScreen(task: session.id, line: model.line) { page }
                } else { page }
            }
                .id(ObjectIdentifier(browser))
                .background(Color(uiColor: .systemBackground).ignoresSafeArea())
        }
    }

    @ViewBuilder private var detail: some View {
        if let chat = workspace.conversation {
            let session = chat.session
            if !session.cli.isEmpty || session.chatID != nil {
                ConversationView(model: chat, composer: workspace.composer, sessions: model,
                                 visible: directory.showsDetail(of: host), covered: directory.arriving != nil,
                                 listed: directory.stacked && directory.sidebar) { directory.arrived(session.id) }
            } else {
                ContentUnavailableView("Shell task", systemImage: "terminal",
                                       description: Text("It has no agent to talk to. Use its shell on your Mac."))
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
