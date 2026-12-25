import SwiftUI

struct StatusDot: View {
    let state: SessionState

    var body: some View {
        Circle().fill(state.needsInput ? Color.orange : state.busy ? .blue : state.live ? .green : .secondary)
            .frame(width: 8, height: 8)
            .accessibilityLabel(state.status)
    }
}

struct NewSessionMenu: View {
    let workspace: SessionCoordinator
    var body: some View {
        Section {
            Button("New Session", systemImage: "square.and.pencil") { workspace.action = .create(nil) }
            Button("Add Project", systemImage: "folder.badge.plus") { workspace.action = .project }
        }
    }
}

struct SessionMenu: View {
    let session: Session
    let model: SessionsViewModel
    let workspace: SessionCoordinator

    var body: some View {
        Section {
            if model.snapshot?.states[session.id]?.terminal == nil {
                Button("Start", systemImage: "play") { workspace.action = .start(session) }
            }
            Button("Rename", systemImage: "pencil") { workspace.action = .rename(session) }
            if !session.cli.isEmpty {
                Button("Fork", systemImage: "arrow.triangle.branch") { workspace.action = .fork(session) }
            }
            if !session.branch.isEmpty {
                Button("Copy Branch", systemImage: "doc.on.doc") { UIPasteboard.general.string = session.branch }
            }
            if !session.worktree.isEmpty {
                Button("Copy Path", systemImage: "folder") { UIPasteboard.general.string = session.worktree }
            }
            Button("Remove", systemImage: "trash", role: .destructive) { workspace.action = .remove(session) }
        }
    }
}

struct SessionSidebar: View {
    @Bindable var model: SessionsViewModel
    let workspace: SessionCoordinator
    @AppStorage("sidebar.previews") private var previews = true
    @AppStorage("sidebar.sort") private var sort = "recent"
    @State private var collapsed = Set<String>()

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Image(systemName: "desktopcomputer").foregroundStyle(.secondary)
                Text(model.mac.name).font(.headline).lineLimit(1)
                Spacer()
                Menu { NewSessionMenu(workspace: workspace) } label: {
                    Image(systemName: "plus").frame(width: 40, height: 40)
                }.accessibilityLabel("New session or project")
                Button { workspace.sidebar = false } label: {
                    Image(systemName: "xmark").frame(width: 40, height: 40)
                }.accessibilityLabel("Close sidebar")
            }.padding(.leading, 8)
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search sessions", text: $model.search).autocorrectionDisabled()
                if !model.search.isEmpty {
                    Button { model.search = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .accessibilityLabel("Clear search")
                }
            }.padding(12).background(.quaternary, in: .capsule)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    if model.error != nil {
                        Button("Reconnect", systemImage: "arrow.clockwise") { Task { await model.refresh() } }
                    }
                    let groups = model.groups(sortedBy: sort)
                    let chats = model.chats.filter { model.search.isEmpty || $0.label.localizedCaseInsensitiveContains(model.search) }
                    if !groups.isEmpty {
                        Text("Tasks").font(.title3.bold()).padding(.leading, 8).padding(.top, 14)
                        ForEach(groups) { group in
                            section(group.name, id: group.id, icon: "folder", items: group.sessions)
                        }
                    }
                    if !chats.isEmpty {
                        section("Chats", id: "chats", icon: "bubble.left.and.bubble.right", items: chats)
                    } else if model.chatError != nil {
                        Text("Chats unavailable").font(.footnote).foregroundStyle(.secondary).padding()
                    }
                    if groups.isEmpty && chats.isEmpty && !model.search.isEmpty {
                        ContentUnavailableView.search(text: model.search)
                    }
                }
            }
            .scrollDismissesKeyboard(.immediately)
            .refreshable { await model.refresh() }
        }
        .padding(.horizontal, 12).padding(.top, 8)
        .background(Color(uiColor: .secondarySystemBackground).ignoresSafeArea())
        .buttonStyle(.plain)
        .accessibilityAction(.escape) { workspace.sidebar = false }
    }

    @ViewBuilder private func section(_ title: String, id: String, icon: String, items: [Session]) -> some View {
        let open = !collapsed.contains(id) || !model.search.isEmpty
        Button {
            if open { collapsed.insert(id) } else { collapsed.remove(id) }
        } label: {
            HStack {
                Image(systemName: icon)
                Text(title).lineLimit(1)
                Spacer()
                Text("\(items.count)").font(.caption.monospacedDigit())
                Image(systemName: open ? "chevron.down" : "chevron.right").font(.caption2)
            }.font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                .padding(.horizontal, 8).frame(minHeight: 44).contentShape(Rectangle())
        }
        .contextMenu {
            if id != "chats" {
                Button("New Session", systemImage: "plus") { workspace.action = .create(id) }
            }
        }
        if open {
            ForEach(items) { session in
                let state = model.snapshot?.states[session.id]
                Button {
                    workspace.select(session, run: state?.terminal)
                    workspace.sidebar = false
                } label: {
                    HStack(spacing: 10) {
                        if let state { StatusDot(state: state) }
                        else { Image(systemName: session.chatID == nil ? "terminal" : "bubble.left").font(.caption) }
                        VStack(alignment: .leading, spacing: 3) {
                            Text(session.label).font(.body.weight(.medium)).lineLimit(1)
                            if previews, let said = state?.said, !said.isEmpty {
                                Text(said).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                            }
                            if session.chatID == nil {
                                Text("\(session.cli.isEmpty ? "Shell" : session.cli.capitalized) · \(state?.status ?? "Stopped")")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(10).frame(minHeight: 44).contentShape(Rectangle())
                    .background(workspace.selected?.id == session.id ? Color.primary.opacity(0.08) : .clear,
                                in: .rect(cornerRadius: 14))
                }
                .contextMenu {
                    if session.chatID == nil { SessionMenu(session: session, model: model, workspace: workspace) }
                }
            }
        }
    }
}
