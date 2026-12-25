import SwiftUI

@Observable @MainActor
final class SessionsViewModel {
    let mac: PairedMac
    private let remote: any RemoteServing
    private(set) var snapshot: SessionSnapshot?
    private(set) var error: String?
    private(set) var chats = [Session]()
    private(set) var chatError: String?
    private(set) var revision = 0
    private var request = 0
    var search = ""

    init(mac: PairedMac, remote: any RemoteServing) {
        self.mac = mac
        self.remote = remote
    }

    struct Group: Identifiable {
        let id: String
        let name: String
        let sessions: [Session]
    }

    var groups: [Group] { groups(sortedBy: "recent") }

    func groups(sortedBy sort: String) -> [Group] {
        guard let snapshot else { return [] }
        let projects = Dictionary(snapshot.projects.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
        let sessions = snapshot.tasks.filter {
            search.isEmpty || [$0.label, $0.cli, $0.branch, projects[$0.projectId] ?? ""].contains {
                $0.localizedCaseInsensitiveContains(search)
            }
        }
        return Dictionary(grouping: sessions, by: \.projectId).map { id, items in
            Group(id: id, name: projects[id] ?? "Other", sessions: items.sorted {
                let left = snapshot.states[$0.id], right = snapshot.states[$1.id]
                if sort == "status", (left?.needsInput == true) != (right?.needsInput == true) {
                    return left?.needsInput == true
                }
                if sort != "name", (left?.active ?? 0) != (right?.active ?? 0) {
                    return (left?.active ?? 0) > (right?.active ?? 0)
                }
                return $0.label.localizedStandardCompare($1.label) == .orderedAscending
            })
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func refresh() async {
        request += 1
        let current = request
        do {
            let next = try await remote.sessions(on: mac)
            guard !Task.isCancelled, current == request else { return }
            snapshot = next
            error = nil
            revision += 1
        } catch {
            if !Task.isCancelled, current == request { self.error = error.localizedDescription }
            return
        }
        do {
            let threads = try await remote.chats(on: mac)
            guard !Task.isCancelled, current == request else { return }
            chats = threads.sorted { ($0.updatedAt ?? "") > ($1.updatedAt ?? "") }.compactMap(\.session)
            chatError = nil
            revision += 1
        } catch {
            if !Task.isCancelled, current == request { chatError = error.localizedDescription }
        }
    }

    func perform(_ command: SessionCommand) async throws -> CommandReply {
        try await remote.command(on: mac, command)
    }
}

struct SessionsView: View {
    @State private var model: SessionsViewModel
    @State private var workspace: SessionCoordinator
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("terminal.wrapLines") private var wrap = true

    init(model: SessionsViewModel, container: AppContainer) {
        _model = State(initialValue: model)
        _workspace = State(initialValue: SessionCoordinator(container: container, mac: model.mac))
    }

    var body: some View {
        GeometryReader { frame in
            let width = min(frame.size.width * 0.86, 364)
            ZStack(alignment: .leading) {
                if workspace.sidebar {
                    SessionSidebar(model: model, workspace: workspace)
                        .frame(width: width)
                        .transition(.move(edge: .leading))
                }
                VStack(spacing: 0) {
                    header
                    if let error = model.error {
                        HStack {
                            Text(error).font(.footnote).lineLimit(3)
                            Button("Try Again") { Task { await model.refresh() } }
                        }.padding(.horizontal)
                    }
                    detail.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .background(Color(uiColor: .systemBackground))
                .disabled(workspace.sidebar)
                .accessibilityHidden(workspace.sidebar)
                .overlay {
                    if workspace.sidebar {
                        Color.black.opacity(0.18).ignoresSafeArea()
                            .onTapGesture { workspace.sidebar = false }
                    }
                }
                .offset(x: workspace.sidebar ? width : 0)
            }
            .simultaneousGesture(DragGesture(minimumDistance: 22).onEnded { drag in
                let dx = drag.translation.width
                guard abs(dx) > abs(drag.translation.height) * 1.5 else { return }
                if workspace.sidebar && dx < -52 { workspace.sidebar = false }
                else if drag.startLocation.x < 28 && dx > 52 { workspace.sidebar = true }
            })
            .animation(reduceMotion ? nil : .snappy(duration: 0.3), value: workspace.sidebar)
        }
        .onChange(of: workspace.sidebar) { _, visible in
            if visible { UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil) }
        }
        .task(id: phase) {
            guard phase == .active else { return }
            while !Task.isCancelled {
                await model.refresh()
                try? await Task.sleep(for: .seconds(model.error == nil ? 10 : 20))
            }
        }
        .onChange(of: model.revision) { workspace.reconcile(model) }
        .sheet(item: $workspace.action) { action in
            SessionActionView(action: action, model: model) { reply in
                workspace.action = nil
                workspace.sidebar = false
                workspace.notice = reply.warning
                Task {
                    await model.refresh()
                    workspace.reconcile(model, preferred: reply.task)
                }
            }
        }
        .alert("Session", isPresented: Binding(get: { workspace.notice != nil },
                                              set: { if !$0 { workspace.notice = nil } })) {
            Button("OK") { workspace.notice = nil }
        } message: { Text(workspace.notice ?? "") }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Button { workspace.sidebar.toggle() } label: {
                VStack(alignment: .leading, spacing: 5) {
                    Capsule().fill(Color.primary).frame(width: 20, height: 2)
                    Capsule().fill(Color.primary).frame(width: 13, height: 2)
                }.frame(width: 44, height: 44).glassEffect(.regular.interactive(), in: .circle)
            }.accessibilityLabel("Show sessions")
            VStack(spacing: 2) {
                Text(workspace.selected?.label ?? "Sessions").font(.headline).lineLimit(1)
                let state = workspace.selected.flatMap { model.snapshot?.states[$0.id] }
                HStack(spacing: 5) {
                    if let state { StatusDot(state: state) }
                    Text(workspace.showingTerminal ? "Terminal" : model.mac.name)
                    if let state { Text("· \(state.status)") }
                    else if workspace.selected?.chatID != nil { Text("· Read only") }
                }.font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }.frame(maxWidth: .infinity)
            Menu {
                if let session = workspace.selected, session.chatID == nil {
                    if workspace.terminal != nil && !session.cli.isEmpty {
                        Button(workspace.showingTerminal ? "Chat" : "Terminal",
                               systemImage: workspace.showingTerminal ? "bubble.left" : "terminal") {
                            workspace.showingTerminal.toggle()
                        }
                    }
                    if workspace.showingTerminal {
                        Toggle("Wrap lines", systemImage: "text.alignleft", isOn: $wrap)
                    }
                    SessionMenu(session: session, model: model, workspace: workspace)
                }
                NewSessionMenu(workspace: workspace)
            } label: {
                Image(systemName: "ellipsis").font(.title3.weight(.semibold))
                    .frame(width: 44, height: 44).glassEffect(.regular.interactive(), in: .circle)
            }.accessibilityLabel("Session options")
        }.buttonStyle(.plain).padding(.horizontal, 14).padding(.vertical, 6)
    }

    @ViewBuilder private var detail: some View {
        if let chat = workspace.conversation {
            let session = chat.session
            if let terminal = workspace.terminal, workspace.showingTerminal {
                TerminalView(model: terminal, suggestions: session.cli.isEmpty ? nil : chat.suggestions)
                    .id(terminal.run)
            } else {
                if session.chatID == nil {
                    if workspace.terminal == nil {
                        Button("Start Session", systemImage: "play") { workspace.action = .start(session) }
                            .buttonStyle(.glass)
                    } else if model.snapshot?.states[session.id]?.needsInput == true {
                        Button("Respond in Terminal", systemImage: "terminal") { workspace.showingTerminal = true }
                            .buttonStyle(.glass)
                    }
                }
                if !session.cli.isEmpty || session.chatID != nil {
                    ConversationView(model: chat, terminal: workspace.terminal).id(session.id)
                } else { ContentUnavailableView("Shell stopped", systemImage: "terminal") }
            }
        } else if model.snapshot == nil && model.error == nil {
            ProgressView("Connecting…")
        } else if model.snapshot != nil {
            ContentUnavailableView {
                Label("No sessions", systemImage: "bubble.left.and.bubble.right")
            } actions: {
                if model.snapshot?.projects.isEmpty == true {
                    Button("Add Project") { workspace.action = .project }
                } else { Button("New Session") { workspace.action = .create(nil) } }
            }
        } else { Spacer() }
    }
}
