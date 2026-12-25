import SwiftUI

extension SessionState {
    var preview: String? {
        guard let said else { return nil }
        if !said.isEmpty { return said }
        if needsInput { return String(localized: "Waiting for your answer") }
        return busy ? String(localized: "Thinking") : String(localized: "No messages yet")
    }

    func age(now: Date) -> String {
        guard let active, active > 0 else { return "" }
        let seconds = now.timeIntervalSince1970 - active
        guard seconds >= 60 else { return String(localized: "now") }
        return Duration.seconds(seconds).formatted(.units(allowed: [.weeks, .days, .hours, .minutes],
            width: .narrow, maximumUnitCount: 1, fractionalPart: .hide(rounded: .down)))
    }
}

struct StatusDot: View {
    let state: SessionState?

    var body: some View {
        Group {
            if state?.busy == true && state?.needsInput != true {
                ProgressView().controlSize(.mini).tint(.accentColor)
            } else {
                Circle().fill(state?.needsInput == true ? Color.orange : .secondary)
                    .frame(width: 8, height: 8)
            }
        }
        .frame(width: 16, height: 16)
        .accessibilityLabel(state?.status ?? "Stopped")
    }
}

struct SessionSidebar: View {
    @Bindable var directory: SessionDirectory

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Text("Sessions").font(.title2.bold())
                Spacer()
                Button { directory.sidebar = false } label: {
                    Image(systemName: "xmark").frame(width: 44, height: 44)
                }.accessibilityLabel("Close sidebar")
            }.padding(.leading, 8)
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search sessions", text: $directory.search).autocorrectionDisabled()
                if !directory.search.isEmpty {
                    Button { directory.search = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .accessibilityLabel("Clear search")
                }
            }.padding(12).background(.quaternary, in: .capsule)
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(directory.hosts) { host in
                        // Scope lazy row identity to the Mac, even for identical task and chat IDs.
                        LazyVStack(alignment: .leading, spacing: 4) {
                            HostSection(directory: directory, host: host)
                        }
                    }
                }
            }
            .scrollDismissesKeyboard(.immediately)
            .refreshable { await directory.refreshAll() }
        }
        .padding(.horizontal, 12).padding(.top, 8)
        .background(Color(uiColor: .secondarySystemBackground).ignoresSafeArea())
        .buttonStyle(.plain)
        .accessibilityAction(.escape) { directory.sidebar = false }
    }
}

private struct HostSection: View {
    let directory: SessionDirectory
    let host: SessionHost
    @AppStorage("sidebar.previews") private var previews = true
    @AppStorage("sidebar.sort") private var sort = "recent"
    @State private var collapsed = Set<String>()
    @State private var folded = false
    private var model: SessionsViewModel { host.model }

    var body: some View {
        let query = directory.search.trimmingCharacters(in: .whitespacesAndNewlines)
        let search = model.mac.name.localizedCaseInsensitiveContains(query) ? "" : query
        let open = !folded || !query.isEmpty
        HStack(spacing: 0) {
            Button { folded.toggle() } label: {
                HStack(spacing: 8) {
                    Image(systemName: open ? "chevron.down" : "chevron.right").font(.caption2)
                    Image(systemName: "desktopcomputer")
                    VStack(alignment: .leading) {
                        Text(model.mac.name).font(.headline).lineLimit(1)
                        if directory.hosts.contains(where: { $0 !== host && $0.model.mac.name == model.mac.name }) {
                            Text(model.mac.address).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    Spacer()
                }.frame(minHeight: 44).contentShape(Rectangle())
            }
            if model.error != nil {
                Button("Retry", systemImage: "arrow.clockwise") { Task { await model.refresh() } }
                    .font(.footnote).foregroundStyle(.secondary)
            } else if model.snapshot == nil {
                ProgressView().controlSize(.small).padding(.trailing, 12)
            } else {
                Menu { NewSessionMenu(select: present) } label: {
                    Image(systemName: "plus").frame(width: 44, height: 44)
                }.accessibilityLabel("New session or project on \(model.mac.name)")
            }
        }.padding(.leading, 6).padding(.top, 8)
        if open {
            if model.error != nil {
                message("Can’t connect to this Mac")
            } else if model.snapshot != nil {
                let groups = model.groups(sortedBy: sort, search: search)
                let chats = model.chats.filter { search.isEmpty || $0.label.localizedCaseInsensitiveContains(search) }
                ForEach(groups) { group in
                    if group.id.isEmpty { rows(group.sessions) }
                    else { section(group.name, id: group.id, items: group.sessions) }
                }
                if model.chatError != nil { message("Chats unavailable") }
                else if !chats.isEmpty { section("Chats", id: "chats", items: chats) }
                if groups.isEmpty && chats.isEmpty && model.chatError == nil {
                    message(search.isEmpty ? "No sessions yet" : "No matching sessions")
                }
            }
        }
    }

    private func present(_ action: SessionAction) {
        directory.form = .init(host: host, action: action)
    }

    private func message(_ text: LocalizedStringKey) -> some View {
        Text(text).font(.subheadline).foregroundStyle(.secondary).padding(.leading, 24)
    }

    @ViewBuilder private func section(_ title: String, id: String, items: [Session]) -> some View {
        let open = !collapsed.contains(id) || !directory.search.isEmpty
        Button {
            if items.isEmpty { present(.create(id)) }
            else if open { collapsed.insert(id) } else { collapsed.remove(id) }
        } label: {
            HStack {
                Image(systemName: id == "chats" ? "bubble.left.and.bubble.right" : "folder")
                Text(title).lineLimit(1)
                Spacer()
                if items.isEmpty { Image(systemName: "plus") }
                else {
                    Text("\(items.count)").font(.caption.monospacedDigit())
                    Image(systemName: open ? "chevron.down" : "chevron.right").font(.caption2)
                }
            }.font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                .padding(.leading, 22).padding(.trailing, 14).frame(minHeight: 44).contentShape(Rectangle())
        }
        .contextMenu {
            if id != "chats" {
                Button("New Session", systemImage: "plus") { present(.create(id)) }
            }
        }
        if open { rows(items) }
    }

    private func rows(_ items: [Session]) -> some View {
        ForEach(items) { session in
            let state = session.chatID == nil ? model.snapshot?.states[session.id] : model.chatStates[session.id]
            let selected = directory.active === host && host.workspace.selected?.id == session.id
            Button { directory.select(session, on: host) } label: {
                SessionRow(session: session, state: state, previews: previews)
                    .padding(.leading, 32).padding(.trailing, 14).padding(.vertical, 8)
                    .frame(minHeight: 44).contentShape(Rectangle())
                    .background(selected ? Color.primary.opacity(0.08) : .clear, in: .rect(cornerRadius: 14))
            }
            .accessibilityAddTraits(selected ? .isSelected : [])
            .contextMenu {
                if session.chatID == nil { SessionMenu(session: session, state: state, select: present) }
            }
        }
    }
}

private struct SessionRow: View {
    let session: Session
    let state: SessionState?
    let previews: Bool

    var body: some View {
        let preview = previews ? state?.preview : nil
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                if session.chatID != nil { Image(systemName: "bubble.left").font(.caption) }
                Text(session.label).font(.body.weight(.medium)).lineLimit(1)
                Spacer(minLength: 0)
                if preview != nil, let state, state.active != nil {
                    TimelineView(.periodic(from: .now, by: 60)) { tick in
                        Text(state.age(now: tick.date)).font(.caption).foregroundStyle(.secondary)
                    }.fixedSize()
                } else if preview == nil { StatusDot(state: state) }
            }
            if let preview {
                HStack {
                    Text(preview).font(.subheadline).lineLimit(1)
                        .foregroundStyle(state?.needsInput == true ? Color.orange : .secondary)
                    Spacer(minLength: 0)
                    StatusDot(state: state)
                }
            }
        }
    }
}
