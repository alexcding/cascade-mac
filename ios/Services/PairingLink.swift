import Foundation

/// How a Mac may be reached besides the address it was paired at, as it says itself.
struct MacReach: Codable, Hashable, Sendable {
    var addresses: [String] = []
    /// What the Mac is, as macOS names it: "Mac Studio (2025)". Nil from one that does not say.
    var model: String?

    /// Its own SF Symbol. One that does not say what it is goes by its name, which macOS makes of it: "Chen's Mac Studio".
    static func symbol(_ model: String?, name: String = "") -> String {
        let symbols = [("MacBook", "macbook"), ("Mac Studio", "macstudio"), ("Mac mini", "macmini"), ("Mac Pro", "macpro.gen3")]
        return symbols.first { (model ?? name).localizedCaseInsensitiveContains($0.0) }?.1 ?? "desktopcomputer"
    }
}

/// What a Mac's QR code says (the backend's `invitations::link`): who the Mac is, by its
/// certificate, where it is met, and a token that asks it to let this device in.
struct PairingLink: Hashable, Identifiable, Sendable {
    static let scheme = "cascade-pair"

    let id: String
    let name: String
    let token: String
    let until: Date
    let reach: MacReach

    /// Nil for anything else a camera may read.
    init?(_ text: String) {
        guard let link = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              link.scheme?.lowercased() == Self.scheme, let items = link.queryItems else { return nil }
        func all(_ name: String) -> [String] { items.filter { $0.name == name }.compactMap(\.value) }
        func isHex(_ text: String) -> Bool { text.utf8.count == 64 && text.allSatisfy(\.isHexDigit) }
        guard let id = all("id").first, let token = all("token").first, isHex(id), isHex(token),
              let until = all("until").first.flatMap(TimeInterval.init) else { return nil }
        self.id = id
        self.token = token
        self.until = Date(timeIntervalSince1970: until)
        name = all("name").first.flatMap { $0.isEmpty ? nil : String($0.prefix(64)) } ?? "Mac"
        reach = MacReach(addresses: Array(all("at").prefix(8)))
        guard !reach.addresses.isEmpty else { return nil }
    }

    /// The Mac as it is once it let this device in and gave it `token`.
    func mac(token: String) -> PairedMac {
        PairedMac(id: id, name: name, address: reach.addresses.first ?? "", token: token)
    }
}
