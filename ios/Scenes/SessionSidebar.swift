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
    /// The working ring, larger than the Mac's: it stands beside the phone's larger text. The dots keep the Mac's size.
    private static let ring: CGFloat = 16, line: CGFloat = 2, slot: CGFloat = 18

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
                Circle().strokeBorder(lineWidth: Self.line).opacity(Style.trackOpacity)
                    .overlay {
                        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion)) { tick in
                            let phase = tick.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: Style.revolution)
                            Circle().inset(by: Self.line / 2).trim(from: 0, to: 0.25)
                                .stroke(style: StrokeStyle(lineWidth: Self.line, lineCap: .round))
                                .rotationEffect(.degrees(reduceMotion ? -90 : 360 * phase / Style.revolution - 90))
                        }
                    }
                    .frame(width: Self.ring, height: Self.ring)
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
        .frame(width: Self.slot, height: Self.slot)
    }
}

/// Where the sidebar's text begins, and what a pressed or chosen row's plate reaches past it.
private enum SidebarMetrics {
    static let edge: CGFloat = 28, plate: CGFloat = 12, row: CGFloat = 50
    /// A session's name as the Mac sidebar's vibrant material softens it (`CocoaSidebar` `blendsTitle`).
    static func titleOpacity(_ scheme: ColorScheme) -> Double { scheme == .dark ? 0.92 : 0.75 }
}

/// A row with no plate until it is pressed or is the one shown.
private struct SidebarRow: ButtonStyle {
    var chosen = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, SidebarMetrics.plate)
            .background(Color.primary.opacity(configuration.isPressed ? 0.1 : chosen ? 0.06 : 0), in: .rect(cornerRadius: 14))
            .padding(.horizontal, SidebarMetrics.edge - SidebarMetrics.plate)
            .contentShape(Rectangle())
    }
}

/// The tasks and chats of every Mac: a column on an iPad, the first screen on an iPhone. It paints nothing behind its rows,
/// as the column's own material shows there.
struct SessionSidebar: View {
    static let swipeEdge: CGFloat = 44
    let directory: SessionDirectory

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if directory.connected.allSatisfy({ $0.model.error != nil }) { nobody.padding(.top, 20) }
                ForEach(directory.connected) { host in
                    // Scope lazy row identity to the Mac, even for identical task and chat IDs.
                    LazyVStack(alignment: .leading, spacing: 0) {
                        HostSection(directory: directory, host: host)
                    }.padding(.top, 20)
                }
            }
        }
        .scrollIndicators(.hidden)
        .scrollEdgeEffectStyle(.soft, for: .all)
        .scrollDismissesKeyboard(.immediately)
        .refreshable { await directory.refreshAll() }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .contentShape(.rect)
        .onTapGesture { leave() }
        .safeAreaBar(edge: .top, spacing: 0) { Color.clear.frame(height: 1) }
        .safeAreaBar(edge: .bottom, spacing: 0) { SidebarBar(directory: directory) }
        .buttonStyle(.plain)
        .accessibilityAction(.escape) { leave() }
        // The bar stays on an iPhone too: one hidden for the list is not back over the chat after a swipe let go of.
        .navigationTitle("Projects")
        .navigationBarTitleDisplayMode(.inline)
    }

    /// Uncovers the chat it is over. Where it is a screen of its own there is none under it.
    private func leave() { if !directory.stacked { directory.dismissOverlay() } }

    /// No Mac is connected.
    private var nobody: some View {
        HStack {
            if directory.hosts.contains(where: { $0.model.error == nil }) {
                StatusDot(indicator: .working(nil)).accessibilityHidden(true)
                Text("Connecting…")
            } else {
                Text("Can’t connect to your Mac")
                Spacer(minLength: 0)
                Button("Try Again") { Task { await directory.refreshAll() } }.foregroundStyle(.primary)
            }
        }
        .font(.subheadline).foregroundStyle(.secondary)
        .padding(.horizontal, SidebarMetrics.edge).frame(minHeight: SidebarMetrics.row)
    }
}

/// New, search and Settings at the sidebar's foot.
struct SidebarBar: View {
    @Bindable var directory: SessionDirectory
    @State private var searching = false
    @FocusState private var typing: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 12) {
            if searching { search } else {
                if let host = directory.active, host.model.snapshot != nil {
                    Button { directory.form = .init(host: host, action: .create(nil)) } label: {
                        Label("New", systemImage: "square.and.pencil").font(.body.weight(.semibold)).foregroundStyle(Color.onComposerButton)
                            .padding(.horizontal, 20).frame(height: 49)
                    }
                    .glassEffect(.regular.tint(.composerButton).interactive(), in: .capsule)
                    .accessibilityLabel("New task")
                }
                Spacer(minLength: 0)
                HStack(spacing: 0) {
                    Button { searching = true; typing = true } label: {
                        Image(systemName: "magnifyingglass").frame(width: 54, height: 49).contentShape(Rectangle())
                    }.accessibilityLabel("Search tasks")
                    Button(action: directory.openSettings) {
                        Image(systemName: "gearshape").frame(width: 54, height: 49).contentShape(Rectangle())
                    }.accessibilityLabel("Settings")
                }.font(.title3.weight(.medium)).glassEffect(.regular.interactive(), in: .capsule)
            }
        }
        .padding(.horizontal, searching ? 16 : 36).padding(.top, 8).padding(.bottom, typing ? 10 : 3)
        .animation(reduceMotion ? nil : .snappy(duration: 0.25), value: searching)
        .buttonStyle(.plain)
        .onAppear { searching = !directory.search.isEmpty }
    }

    private var search: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Search tasks", text: $directory.search).autocorrectionDisabled().focused($typing).submitLabel(.search)
            Button { directory.search = ""; typing = false; searching = false } label: {
                Image(systemName: "xmark").font(.body.weight(.medium)).frame(width: 44, height: 49).contentShape(Rectangle())
            }.accessibilityLabel("Close search")
        }.padding(.leading, 18).frame(height: 49).glassEffect(.regular.interactive(), in: .capsule)
    }
}

private struct HostSection: View {
    let directory: SessionDirectory
    let host: SessionHost
    @AppStorage("sidebar.previews") private var previews = false
    private var model: SessionsViewModel { host.model }

    var body: some View {
        let query = directory.search.trimmingCharacters(in: .whitespacesAndNewlines)
        let search = model.mac.name.localizedCaseInsensitiveContains(query) ? "" : query
        let open = !host.folded || !query.isEmpty
        HStack(spacing: 0) {
            Button { host.folded.toggle() } label: {
                HStack(spacing: 8) {
                    // A paired Mac is the cloud it is reached through, in outline. Its name is not faded: only a session's is (`SessionRow`).
                    Image(systemName: "cloud").frame(width: 26)
                    VStack(alignment: .leading) {
                        Text(model.mac.name).lineLimit(1)
                        if directory.connected.contains(where: { $0 !== host && $0.model.mac.name == model.mac.name }) {
                            Text(model.mac.address).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    if !open { Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.secondary) }
                }.font(.body.weight(.semibold)).frame(minHeight: SidebarMetrics.row)
            }.buttonStyle(SidebarRow()).accessibilityValue(open ? "Expanded" : "Collapsed")
            Spacer(minLength: 0)
            Menu { NewSessionMenu(select: present) } label: {
                Image(systemName: "plus").font(.body.weight(.medium)).frame(width: 44, height: 44).contentShape(Rectangle())
            }.accessibilityLabel("New task or project on \(model.mac.name)").padding(.trailing, SidebarMetrics.edge - 14)
        }
        if open {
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

    private func present(_ action: SessionAction) {
        directory.form = .init(host: host, action: action)
    }

    private func message(_ text: LocalizedStringKey) -> some View {
        Text(text).font(.subheadline).foregroundStyle(.secondary)
            .padding(.horizontal, SidebarMetrics.edge).frame(minHeight: SidebarMetrics.row)
    }

    @ViewBuilder private func section(_ title: String, id: String, items: [Session]) -> some View {
        let open = !host.collapsedGroups.contains(id) || !directory.search.isEmpty
        Button {
            if items.isEmpty { present(.create(id)) }
            else if open { host.collapsedGroups.insert(id) } else { host.collapsedGroups.remove(id) }
        } label: {
            HStack(spacing: 8) {
                Text(title).lineLimit(1)
                if items.isEmpty { Image(systemName: "plus").foregroundStyle(.secondary) }
                else if !open { Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.secondary) }
            }.font(.body.weight(.semibold)).frame(minHeight: SidebarMetrics.row)
        }
        .buttonStyle(SidebarRow()).padding(.top, 10)
        .accessibilityValue(items.isEmpty ? "" : open ? "Expanded" : "Collapsed")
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
                    .padding(.vertical, 8).frame(minHeight: SidebarMetrics.row)
            }
            .buttonStyle(SidebarRow(chosen: selected))
            .accessibilityAddTraits(selected ? .isSelected : [])
            .contextMenu {
                if session.chatID == nil { SessionMenu(session: session, select: present) }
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
                Group {
                    if session.chatID != nil { Image(systemName: "bubble.left").font(.caption) }
                    Text(session.label).font(.body).lineLimit(1)
                }.opacity(SidebarMetrics.titleOpacity(scheme))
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
