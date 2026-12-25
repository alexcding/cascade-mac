import Foundation
import Network

struct NearbyMac: Identifiable, Sendable {
    let id: String
    let name: String
    let address: String

    init?(_ record: [String: String]) {
        guard let id = record["id"], !id.isEmpty,
              let host = record["host"], !host.isEmpty,
              let port = UInt16(record["port"] ?? ""), port > 0 else { return nil }
        self.id = id
        name = record["name"] ?? host
        address = "\(host):\(port)"
    }
}

protocol Discovering: Sendable {
    func browse() -> AsyncStream<[NearbyMac]>
}

struct BonjourDiscovery: Discovering {
    func browse() -> AsyncStream<[NearbyMac]> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let browser = NWBrowser(for: .bonjourWithTXTRecord(type: "_cascade._tcp", domain: nil), using: .tcp)
            browser.browseResultsChangedHandler = { results, _ in
                var unique = [String: NearbyMac]()
                for result in results {
                    guard case .bonjour(let txt) = result.metadata,
                          let mac = NearbyMac(txt.dictionary) else { continue }
                    unique[mac.id] = mac
                }
                continuation.yield(unique.values.sorted { $0.name < $1.name })
            }
            continuation.onTermination = { _ in browser.cancel() }
            browser.start(queue: .main)
        }
    }
}
