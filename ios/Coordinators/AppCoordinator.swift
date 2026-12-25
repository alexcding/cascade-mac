import Observation

@Observable @MainActor
final class AppCoordinator {
    enum Tab { case sessions, settings }

    var tab: Tab = .sessions
    private(set) var macID: String?
    private(set) var restored = false
    var pairing = false

    func restore(_ connections: ConnectionsViewModel, lastMacID: String) {
        guard !restored, !connections.loading, connections.error == nil else { return }
        restored = true
        macID = (connections.mac(lastMacID) ?? connections.macs.first)?.id
    }

    func reconcile(_ connections: ConnectionsViewModel) {
        guard restored, !connections.saving, let macID, connections.mac(macID) == nil else { return }
        self.macID = connections.macs.first?.id
        if self.macID == nil { tab = .sessions }
    }

    func paired(_ mac: PairedMac) {
        pairing = false
        focus(mac)
    }

    func focus(_ mac: PairedMac) {
        macID = mac.id
        tab = .sessions
    }
}
