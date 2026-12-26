import Observation

@Observable @MainActor
final class AppCoordinator {
    /// Settings is over the tasks, opened from the top of the sidebar.
    var settings = false
    /// The list of paired Macs is on screen, which says how each stands.
    var showingDevices = false
    private(set) var macID: String?
    private(set) var restored = false
    var pairing = false
    /// A Mac's QR code just scanned, or an invitation just opened.
    var request: PairingRequest?
    /// The one to show once the pairing sheet has gone: two sheets are not shown at once.
    private var next: PairingRequest?
    /// The task a tapped notification is about, until its Mac lists it.
    var wanted: PushNotifications.Opened?

    func open(_ request: PairingRequest) {
        guard pairing else { self.request = request; return }
        next = request
        pairing = false
    }

    func pairingClosed() {
        if let next { request = next }
        next = nil
    }

    func restore(_ connections: ConnectionsViewModel, lastMacID: String) {
        guard !restored, !connections.loading, connections.error == nil else { return }
        restored = true
        macID = (connections.mac(lastMacID) ?? connections.macs.first)?.id
    }

    func reconcile(_ connections: ConnectionsViewModel) {
        guard restored, !connections.saving, let macID, connections.mac(macID) == nil else { return }
        self.macID = connections.macs.first?.id
        if self.macID == nil { settings = false }
    }

    func paired(_ mac: PairedMac) {
        pairing = false
        focus(mac)
    }

    func focus(_ mac: PairedMac) {
        // Another Mac than a tapped notification's, which may not have answered yet: that one is given up.
        if let wanted, wanted.mac != mac.id { self.wanted = nil }
        macID = mac.id
        settings = false
    }
}
