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

enum SessionIndicator: Equatable {
    case working(SessionAgent?), needsInput, done

    static func status(_ state: SessionState?, fallbackCLI: String, unread: Bool = false) -> Self? {
        if state?.needsInput == true { return .needsInput }
        if state?.busy == true { return .working(SessionAgent(rawValue: state?.cli ?? fallbackCLI)) }
        return unread ? .done : nil
    }
}

private extension Color {
    init(sidebarRGB value: UInt32) {
        self.init(.sRGB, red: Double(value >> 16 & 255) / 255, green: Double(value >> 8 & 255) / 255,
                  blue: Double(value & 255) / 255)
    }

    static func sidebar(_ pair: (light: UInt32, dark: UInt32), _ scheme: ColorScheme) -> Color {
        Color(sidebarRGB: scheme == .dark ? pair.dark : pair.light)
    }
}

struct StatusDot: View {
    let indicator: SessionIndicator
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    private typealias Style = SidebarStatusStyle

    private func tint(_ agent: SessionAgent?) -> Color {
        switch agent {
        case .claude: Color(sidebarRGB: Style.claude)
        case .codex: Color(sidebarRGB: Style.codex)
        case .shell, nil: .sidebar(Style.neutral, scheme)
        }
    }

    var body: some View {
        Group {
            switch indicator {
            case .working(let agent):
                Circle().strokeBorder(lineWidth: Style.line).opacity(Style.trackOpacity)
                    .overlay {
                        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion)) { tick in
                            let phase = tick.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: Style.revolution)
                            Circle().inset(by: Style.line / 2).trim(from: 0, to: 0.25)
                                .stroke(style: StrokeStyle(lineWidth: Style.line, lineCap: .round))
                                .rotationEffect(.degrees(reduceMotion ? -90 : 360 * phase / Style.revolution - 90))
                        }
                    }
                    .frame(width: Style.ring, height: Style.ring)
                    .foregroundStyle(tint(agent))
                    .accessibilityLabel("Working")
            case .needsInput:
                Circle().fill(Color.sidebar(Style.waiting, scheme))
                    .frame(width: Style.dot, height: Style.dot).accessibilityLabel("Needs input")
            case .done:
                Circle().fill(Color.sidebar(Style.done, scheme))
                    .frame(width: Style.dot, height: Style.dot).accessibilityLabel("Done")
            }
        }
        .frame(width: Style.slot, height: Style.slot)
    }
}

struct SessionSidebar: View {
    @Bindable var directory: SessionDirectory

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Text("Tasks").font(.title2.bold())
                Spacer()
                Button(action: directory.openSettings) {
                    Image(systemName: "gearshape").frame(width: 44, height: 44)
                }.accessibilityLabel("Settings")
            }.padding(.leading, 8)
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search tasks", text: $directory.search).autocorrectionDisabled()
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
    @AppStorage("sidebar.previews") private var previews = false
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
                StatusDot(indicator: .working(nil)).frame(width: 44, height: 44).accessibilityLabel("Connecting")
            } else {
                Menu { NewSessionMenu(select: present) } label: {
                    Image(systemName: "plus").frame(width: 44, height: 44)
                }.accessibilityLabel("New task or project on \(model.mac.name)")
            }
        }.padding(.leading, 6).padding(.top, 8)
        if open {
            if model.error != nil {
                message("Can’t connect to this Mac")
            } else if model.snapshot != nil {
                let groups = model.groups(search: search)
                ForEach(groups) { group in
                    if let name = group.name { section(name, id: group.id, items: group.sessions) }
                    else { rows(group.sessions) }
                }
                if model.chatError != nil { message("Chats unavailable") }
                if groups.isEmpty && model.chatError == nil {
                    message(search.isEmpty ? "No tasks yet" : "No matching tasks")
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
                Button("New Task", systemImage: "plus") { present(.create(id)) }
            }
        }
        if open { rows(items) }
    }

    private func rows(_ items: [Session]) -> some View {
        ForEach(items) { session in
            let state = model.state(for: session)
            let selected = directory.active === host && host.workspace.selected?.id == session.id
            Button { directory.select(session, on: host) } label: {
                SessionRow(session: session, state: state, previews: previews,
                           indicator: model.indicator(for: session))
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

/// A session's name and, at its end, its status or how long ago it was active. With previews on in Settings,
/// a second line says what it is at and has the status, and the time is always there.
private struct SessionRow: View {
    let session: Session
    let state: SessionState?
    let previews: Bool
    let indicator: SessionIndicator?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let preview = previews ? state?.preview : nil
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                if session.chatID != nil { Image(systemName: "bubble.left").font(.caption) }
                Text(session.label).font(.body.weight(.medium)).lineLimit(1)
                Spacer(minLength: 0)
                if preview == nil, let indicator { StatusDot(indicator: indicator) } else if let state, state.active != nil {
                    TimelineView(.periodic(from: .now, by: 60)) { tick in
                        Text(state.age(now: tick.date)).font(.caption).foregroundStyle(.secondary)
                    }.fixedSize()
                }
            }
            if let preview {
                HStack {
                    Text(preview).font(.subheadline).lineLimit(1)
                        .foregroundStyle(indicator == .needsInput ? Color.sidebar(SidebarStatusStyle.waiting, scheme) : .secondary)
                    Spacer(minLength: 0)
                    if let indicator { StatusDot(indicator: indicator) }
                }
            }
        }
    }
}
