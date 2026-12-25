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

    func showsDetail(of host: SessionHost) -> Bool {
        app.tab == .sessions && active === host && !sidebar && form == nil && !host.workspace.showingActions
    }

    var monitored: [SessionHost] {
        guard app.tab == .sessions else { return [] }
        return sidebar ? hosts : [active].compactMap { $0 }
    }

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
        if active !== host { active?.workspace.select(nil, run: nil) }
        app.focus(host.model.mac)
        host.workspace.select(session, run: host.model.snapshot?.states[session.id]?.terminal)
        sidebar = false
        search = ""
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
            await host.model.refresh()
            guard app.tab == .sessions, active === original, original?.workspace.selected?.id == selected,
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
