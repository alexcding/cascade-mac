import Foundation
import Observation

@Observable @MainActor
final class ConnectionsViewModel {
    private let remote: any RemoteServing
    private let store: any MacStoring
    private let discovery: any Discovering
    private(set) var macs: [PairedMac] = []
    private(set) var nearby: [NearbyMac] = []
    private(set) var loading = true
    private(set) var saving = false
    var address = ""
    var code = ""
    var error: String?
    var pairingError: String?

    init(remote: any RemoteServing, store: any MacStoring, discovery: any Discovering) {
        self.remote = remote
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

    func load() async {
        loading = true
        defer { loading = false }
        do {
            macs = try await store.load()
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    func browse() async {
        for await results in discovery.browse() { nearby = results }
    }

    // Browse only while a monitored Mac is unreachable. The advertised ID
    // is a hint. A pinned, authenticated read must succeed before saving it.
    func rediscover(_ original: PairedMac) async {
        for await results in discovery.browse() {
            guard !Task.isCancelled, mac(original.id) == original else { return }
            guard let match = results.first(where: { $0.id == original.id }),
                  match.address != original.address else { continue }
            let moved = PairedMac(id: original.id, name: original.name, address: match.address, token: original.token)
            do {
                _ = try await remote.states(on: moved)
                // Pairing and forgetting write the same Keychain item.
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
            let held = Dictionary(uniqueKeysWithValues: macs.map { ($0.id, $0.token) })
            let mac = try await remote.pair(address: endpoint, code: code, label: label, held: held)
            let updated = [mac] + macs.filter { $0.id != mac.id }
            try await store.save(updated)
            macs = updated
            return mac
        } catch {
            pairingError = error.localizedDescription
            return nil
        }
    }

    func forget(_ id: String) async {
        guard !saving else { return }
        saving = true
        defer { saving = false }
        do {
            let updated = macs.filter { $0.id != id }
            try await store.save(updated)
            macs = updated
        } catch { self.error = error.localizedDescription }
    }
}
