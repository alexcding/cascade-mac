import SwiftUI

/// Session IDs and drafts are local to a Mac. Only the focused Mac owns a detail.
@MainActor
final class SessionHost: Identifiable {
    let model: SessionsViewModel
    let workspace: SessionCoordinator

    init(_ mac: PairedMac, container: AppContainer) {
        model = container.sessions(mac)
        workspace = SessionCoordinator(container: container, mac: mac)
    }
}

@Observable @MainActor
final class SessionDirectory {
    struct Form: Identifiable {
        let id = UUID()
        let host: SessionHost
        let action: SessionAction
    }

    private let container: AppContainer
    private let app: AppCoordinator
    private(set) var hosts = [SessionHost]()
    var sidebar = false
    var search = ""
    var form: Form?
    var notice: String?

    init(macs: [PairedMac], app: AppCoordinator, container: AppContainer) {
        self.app = app
        self.container = container
        sync(macs)
    }

    var active: SessionHost? { hosts.first { $0.model.mac.id == app.macID } }

    /// The Macs the sidebar lists: those connected, and the one in use while it is waited for with what was kept from before.
    /// The others are in Settings → Devices.
    var connected: [SessionHost] {
        hosts.filter { $0.model.error == nil && ($0.model.answered || $0 === active && $0.model.snapshot != nil) }
    }

    func openSettings() { app.settings = true }

    func showsDetail(of host: SessionHost) -> Bool {
        !app.settings && active === host && !sidebar && form == nil && !host.workspace.showingActions && !host.workspace.showingTabs
    }

    var monitored: [SessionHost] {
        guard app.macID != nil else { return [] }
        guard !app.settings else { return app.showingDevices ? hosts : [] }
        return sidebar ? hosts : [active].compactMap { $0 }
    }

    /// What listens to each Mac on screen.
    @ObservationIgnored private var listeners = [ObjectIdentifier: Task<Void, Never>]()

    /// Listens to the Macs on screen, while the app is in front, and to no other. Asked as often as anything
    /// changes: one already listened to goes on.
    func listen(_ inFront: Bool, connections: ConnectionsViewModel) {
        let wanted = inFront ? monitored : []
        for (id, listener) in listeners where !wanted.contains(where: { $0.id == id }) {
            listener.cancel()
            listeners[id] = nil
        }
        for host in wanted where listeners[host.id] == nil {
            listeners[host.id] = Task {
                let seeking = Task { await connections.seek(host.model) }
                await withTaskCancellationHandler {
                    await host.model.monitor { host.workspace.conversation?.changed($0, sessions: host.model) }
                } onCancel: { seeking.cancel() }
            }
        }
    }

    isolated deinit { listeners.values.forEach { $0.cancel() } }

    func sync(_ macs: [PairedMac]) {
        let previous = hosts
        hosts = macs.map { mac in
            if let match = previous.first(where: { $0.model.mac == mac }) { return match }
            let host = SessionHost(mac, container: container)
            if let old = previous.first(where: { $0.model.mac.id == mac.id }) {
                host.workspace.restoreAfterMove(from: old.workspace)
            }
            return host
        }
        for host in previous where !hosts.contains(where: { $0 === host }) {
            host.workspace.select(nil, run: nil)
            if form?.host === host { form = nil }
        }
    }

    func reconcile() {
        let current = active
        for host in hosts where host !== current && host.workspace.selected != nil {
            host.workspace.select(nil, run: nil)
        }
        if let current { current.workspace.reconcile(current.model) }
    }

    func select(_ session: Session, on host: SessionHost) {
        app.wanted = nil
        if active !== host { active?.workspace.select(nil, run: nil) }
        app.focus(host.model.mac)
        host.workspace.select(session, run: host.model.snapshot?.states[session.id]?.terminal)
        sidebar = false
        search = ""
    }

    /// Shows the task a tapped notification is about, once its Mac lists it. One that is gone, or of a Mac
    /// forgotten, is given up.
    func showWanted() {
        guard let wanted = app.wanted else { return }
        guard let host = hosts.first(where: { $0.model.mac.id == wanted.mac }) else { app.wanted = nil; return }
        if active !== host { app.focus(host.model.mac) }
        guard active === host, let snapshot = host.model.snapshot else { return }
        app.settings = false
        if let session = snapshot.tasks.first(where: { $0.id == wanted.task }) {
            select(session, on: host)
            return
        }
        // Newer than the list kept from before: looked for once more, in what the Mac says now.
        Task {
            await host.model.reload()
            guard app.wanted == wanted, host.model.error == nil else { return }
            app.wanted = nil
            if let session = host.model.snapshot?.tasks.first(where: { $0.id == wanted.task }) { select(session, on: host) }
        }
    }

    func completed(_ reply: CommandReply, on host: SessionHost) {
        guard hosts.contains(where: { $0 === host }) else { return }
        if form?.host === host, case .start(let session) = form?.action {
            select(session, on: host)
        }
        form = nil
        host.workspace.showingActions = false
        notice = reply.warning
        let original = active
        let selected = original?.workspace.selected?.id
        Task {
            await host.model.reload()
            guard !app.settings, active === original, original?.workspace.selected?.id == selected,
                  hosts.contains(where: { $0 === host }) else { return }
            if let id = reply.task, let session = host.model.snapshot?.tasks.first(where: { $0.id == id }) {
                select(session, on: host)
            } else if active === host {
                reconcile()
            }
        }
    }

    func refreshAll() async {
        await withTaskGroup(of: Void.self) { group in
            for host in hosts {
                group.addTask { await host.model.refresh() }
            }
        }
    }
}
