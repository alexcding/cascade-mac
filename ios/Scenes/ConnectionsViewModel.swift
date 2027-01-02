import SwiftUI

@Observable @MainActor
final class ConnectionsViewModel {
    private let remote: any RemoteServing
    private let store: any MacStoring
    private let discovery: any Discovering
    private let defaults: UserDefaults?
    let roads: MacRoads
    private(set) var macs: [PairedMac] = []
    private(set) var nearby: [NearbyMac] = []
    private(set) var loading = true
    private(set) var saving = false
    /// `macs` is what is stored: nothing is saved over a list that could not be read.
    @ObservationIgnored private var loaded = false
    var address = ""
    var code = ""
    var error: String?
    var pairingError: String?

    init(remote: any RemoteServing, store: any MacStoring, discovery: any Discovering, roads: MacRoads, defaults: UserDefaults? = nil) {
        self.remote = remote
        self.roads = roads
        self.defaults = defaults
        self.store = store
        self.discovery = discovery
    }

    var endpoint: String { address.trimmingCharacters(in: .whitespacesAndNewlines) }

    var canPair: Bool {
        guard !saving, !loading, code.utf8.count == 6, code.allSatisfy({ $0.isASCII && $0.isNumber }),
              !endpoint.contains(where: { $0.isWhitespace || "/?#@".contains($0) }),
              let colon = endpoint.lastIndex(of: ":"), colon != endpoint.startIndex,
              let port = UInt16(endpoint[endpoint.index(after: colon)...]), port > 0 else { return false }
        let host = endpoint[..<colon]
        return !host.contains(":") || (host.hasPrefix("[") && host.hasSuffix("]"))
    }

    func mac(_ id: String) -> PairedMac? { macs.first { $0.id == id } }

    /// What each agent's plan has used on `mac`, for Settings.
    func usage(on mac: PairedMac) async throws -> MacUsage { try await remote.usage(on: mac) }

    func load() async {
        loading = true
        defer { loading = false }
        do {
            await roads.load()
            try await read()
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    private func read() async throws {
        macs = try await store.load()
        loaded = true
    }

    func browse() async {
        for await results in discovery.browse() { nearby = results }
    }

    /// Looks for the Mac on this network after each failure to reach it, until it answers.
    func seek(_ model: SessionsViewModel) async {
        var looking: Task<Void, Never>?
        for await attempt in Observations({ model.discoveryAttempt }) {
            looking?.cancel()
            looking = attempt == nil ? nil : Task { await rediscover(model.mac) }
        }
        looking?.cancel()
    }

    // Browse only while a monitored Mac is unreachable. The advertised ID
    // is a hint. A pinned, authenticated read must succeed before saving it.
    func rediscover(_ original: PairedMac) async {
        for await results in discovery.browse() {
            guard !Task.isCancelled, mac(original.id) == original else { return }
            guard let match = results.first(where: { $0.id == original.id }),
                  match.address != original.address else { continue }
            let moved = PairedMac(id: original.id, name: original.name, address: match.address, token: original.token, place: original.place)
            do {
                // At the address itself: another way to the Mac says nothing of it.
                try await remote.check(moved)
                // Pairing, reordering and forgetting write the same Keychain item.
                while saving { try await Task.sleep(for: .milliseconds(50)) }
                guard !Task.isCancelled, let index = macs.firstIndex(of: original) else { return }
                saving = true
                defer { saving = false }
                var updated = macs
                updated[index] = moved
                try await store.save(updated)
                macs = updated
                return
            } catch {
                if Task.isCancelled { return }
            }
        }
    }

    func pair(label: String) async -> PairedMac? {
        guard canPair else { return nil }
        saving = true
        pairingError = nil
        defer { saving = false }
        do {
            if !loaded { try await read() }
            let held = Dictionary(uniqueKeysWithValues: macs.map { ($0.id, $0.token) })
            var mac = try await remote.pair(address: endpoint, code: code, label: label, held: held)
            // A code says nothing of iCloud: its owner's invitation still tells where to meet it.
            mac.place = self.mac(mac.id)?.place
            var updated = macs
            if let index = updated.firstIndex(where: { $0.id == mac.id }) {
                updated[index] = mac
            } else {
                updated.insert(mac, at: 0)
            }
            try await store.save(updated)
            if let old = held[mac.id], old != mac.token { ChatReadState.forget(mac.id, defaults: defaults) }
            macs = updated
            error = nil
            return mac
        } catch {
            pairingError = error.localizedDescription
            return nil
        }
    }

    /// Keeps a Mac paired by its QR code or an invitation, in place of an earlier pairing with it.
    func add(_ mac: PairedMac, reach: MacReach) async throws {
        while saving || loading { try await Task.sleep(for: .milliseconds(50)) }
        saving = true
        defer { saving = false }
        if !loaded { try await read() }
        var mac = mac
        // As `pair` does.
        if mac.place == nil { mac.place = self.mac(mac.id)?.place }
        var updated = macs.filter { $0.id != mac.id }
        updated.insert(mac, at: 0)
        try await store.save(updated)
        // Before it is listed: its first request may need another way than its address.
        await roads.keep(reach, for: mac.id)
        ChatReadState.forget(mac.id, defaults: defaults)
        SessionCoordinator.forget(mac.id, defaults: defaults)
        macs = updated
        error = nil
    }

    func move(from offsets: IndexSet, to destination: Int) async {
        guard !saving, offsets.allSatisfy(macs.indices.contains), (0...macs.count).contains(destination) else { return }
        var updated = macs
        updated.move(fromOffsets: offsets, toOffset: destination)
        await save(updated)
    }

    func forget(_ id: String) async {
        let gone = mac(id)
        await save(macs.filter { $0.id != id })
        guard mac(id) == nil else { return }
        if let gone { await roads.silence(gone) }
        // Paired again meanwhile: the ways to it are the new pairing's.
        guard mac(id) == nil else { return }
        await roads.keep(nil, for: id)
        ChatReadState.forget(id, defaults: defaults)
        SessionCoordinator.forget(id, defaults: defaults)
    }

    private func save(_ updated: [PairedMac]) async {
        guard !saving, updated != macs else { return }
        saving = true
        defer { saving = false }
        do {
            try await store.save(updated)
            macs = updated
            error = nil
        } catch { self.error = error.localizedDescription }
    }
}
