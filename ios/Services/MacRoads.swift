import Foundation
import Network
import Security

/// A connection to a Mac that was lost, or could not be made.
struct ConnectionDrop: Codable, Equatable, Identifiable, Sendable {
    var id = UUID()
    let mac: String
    var at: Date
    /// The way it went; nil when none was found.
    var road: String?
    /// How long it was up.
    var seconds = 0
    let why: String
    /// Why iCloud's introduction led nowhere either, when it was tried.
    var unmet: String?
    /// The same failure again and again is one line.
    var times = 1
    /// The Mac was told, for its own log.
    var told = false
}

/// A Mac forgotten while it could not be told that this device wants no more of its news: what telling it takes.
struct Unsilenced: Codable, Equatable, Sendable {
    let mac: PairedMac
    let reach: MacReach
    let since: Date
}

protocol ReachStoring: Sendable {
    func load() async throws -> [String: MacReach]
    func save(_ reach: [String: MacReach]) async throws
    func unsilenced() async throws -> [Unsilenced]
    func save(unsilenced: [Unsilenced]) async throws
}

/// In the Keychain beside the Macs.
actor KeychainReachStore: ReachStoring {
    private let item = KeychainItem(account: "mac-reach")
    private let silences = KeychainItem(account: "mac-silences")
    func load() throws -> [String: MacReach] { try item.load() ?? [:] }
    func save(_ reach: [String: MacReach]) throws { try item.save(reach) }
    func unsilenced() throws -> [Unsilenced] { try silences.load() ?? [] }
    func save(unsilenced: [Unsilenced]) throws { try silences.save(unsilenced) }
}

/// How a Mac listened to stands, for the Devices list.
enum MacLink: Equatable, Sendable {
    case connecting
    /// The way it goes; nil from an older Mac, which is asked again and again rather than listened to.
    case connected(String?)
    case away(String?)
}

/// What this device knows of the ways to its Macs (`ios/Transport`, `roads`, which picks one): kept
/// across launches, asked of each Mac again when it answers, and looked for anew when the network
/// changes. It also keeps why connections were lost, and which Macs tell this device of their agents.
@Observable @MainActor
final class MacRoads {
    private let remote: any RemoteServing
    private let store: any ReachStoring
    /// Nil in a build with no iCloud, which has no notifications.
    private let news: (any NewsCarrying)?
    private let defaults: UserDefaults?
    private let kept: KeptAnswers?
    /// Away from any local network, where a Mac's own addresses rarely lead to it.
    private(set) var cellular = false
    private(set) var reach = [String: MacReach]()
    /// The way each Mac answers by now.
    private(set) var current = [String: String]()
    /// Each Mac listened to since the app opened, as it was when last listened to.
    private(set) var links = [String: MacLink]()
    private(set) var drops: [ConnectionDrop]
    /// Counts the times the network changed.
    private(set) var moves = 0
    /// Why iCloud cannot tell this device of a Mac's agents, as far as the last try knows.
    private(set) var newsError: String?
    @ObservationIgnored private var wanted: Bool
    /// What each pairing's Mac was last told, by its token: a Mac paired again knows nothing of the last time.
    @ObservationIgnored private var notified = [String: Bool]()
    /// Macs forgotten that still tell this device of their agents, told to stop once they can be reached.
    @ObservationIgnored private var unsilenced = [Unsilenced]()
    @ObservationIgnored private var silencing = false

    init(remote: any RemoteServing, store: any ReachStoring, news: (any NewsCarrying)? = nil, defaults: UserDefaults?, kept: KeptAnswers? = nil) {
        self.remote = remote
        self.store = store
        self.news = news
        wanted = defaults?.bool(forKey: "notifications") ?? false
        self.defaults = defaults
        self.kept = kept
        drops = defaults?.data(forKey: "remote.drops").flatMap { try? JSONDecoder().decode([ConnectionDrop].self, from: $0) } ?? []
    }

    /// Before the first request: the transport is told what was kept.
    func load() async {
        reach = (try? await store.load()) ?? [:]
        for kept in (try? await store.unsilenced()) ?? [] where !unsilenced.contains(kept) { unsilenced.append(kept) }
        await know()
    }

    private func know() async {
        // One forgotten is known of for as long as it has to be told so.
        let known = unsilenced.reduce(into: reach) { known, gone in if known[gone.mac.id] == nil { known[gone.mac.id] = gone.reach } }
        try? await remote.know(known)
    }

    /// Follows the network for as long as the app runs.
    func watch() async {
        var last: String?
        var offline = false
        for await path in NWPathMonitor() {
            guard path.status == .satisfied else { offline = last != nil; continue }
            cellular = path.usesInterfaceType(.cellular)
            let network = path.availableInterfaces.map(\.name).joined(separator: ",") + path.gateways.map { "\($0)" }.joined(separator: ",")
            defer { last = network }
            defer { offline = false }
            guard let last, last != network else {
                // The same network again: what is open may still be good, and what waits to try again need not.
                if offline { moves += 1 }
                continue
            }
            await moved()
            // Beside it: one still away takes a while to give up on.
            Task { await silenceForgotten() }
        }
    }

    func moved() async {
        current = [:]
        links = links.mapValues { _ in .connecting }
        await remote.moved()
        moves += 1
    }

    func keep(_ known: MacReach?, for id: String) async {
        if known == nil { await remote.leave(id); kept?.forget(id) }
        guard reach[id] != known else { return }
        reach[id] = known
        if known == nil { current[id] = nil; links[id] = nil; drops.removeAll { $0.mac == id }; keepDrops() }
        try? await store.save(reach)
        await know()
    }

    func symbol(_ mac: PairedMac) -> String { MacReach.symbol(reach[mac.id]?.model, name: mac.name) }

    func answers(_ mac: PairedMac, by road: String?) {
        if current[mac.id] != road { current[mac.id] = road }
        link(mac, .connected(road))
    }

    func link(_ mac: PairedMac, _ link: MacLink) {
        if links[mac.id] != link { links[mac.id] = link }
    }

    /// `mac` answers again: asks how else it is reached, and tells it what this device has for it. An
    /// older Mac knows none of this, and goes on as it did.
    func connected(_ mac: PairedMac) async {
        if let known = try? await remote.reach(mac), !Task.isCancelled { await keep(known, for: mac.id) }
        let untold = drops.filter { $0.mac == mac.id && !$0.told }
        if !untold.isEmpty, (try? await remote.report(untold, to: mac)) != nil {
            let ids = Set(untold.map(\.id))
            for index in drops.indices where ids.contains(drops[index].id) { drops[index].told = true }
            keepDrops()
        }
        await tellWanted(mac)
    }

    private func tellWanted(_ mac: PairedMac) async {
        let wanted = wanted
        // Never wanted here: there is nothing to turn off either.
        guard let news, notified[mac.token] != wanted, wanted || defaults?.bool(forKey: "remote.notified.\(mac.id)") == true else { return }
        if wanted {
            do { try await news.subscribe(to: mac.met) } catch {
                newsError = error.localizedDescription
                return
            }
            newsError = nil
        }
        guard (try? await remote.notify(mac, wanted: wanted)) != nil else { return }
        notified[mac.token] = wanted
        defaults?.set(wanted, forKey: "remote.notified.\(mac.id)")
    }

    /// `mac` is being forgotten: it tells this device nothing more, now or once it can be told so.
    func silence(_ mac: PairedMac) async {
        guard defaults?.bool(forKey: "remote.notified.\(mac.id)") == true else { return }
        defaults?.set(false, forKey: "remote.notified.\(mac.id)")
        unsilenced.append(Unsilenced(mac: mac, reach: reach[mac.id] ?? MacReach(), since: .now))
        try? await store.save(unsilenced: unsilenced)
        await silenceForgotten()
    }

    /// Tells the Macs forgotten while away. Asked when the app comes to the front and when the network
    /// changes. One that answers, whatever it says, is done with, and one away for a month is given up.
    func silenceForgotten(now: Date = .now) async {
        guard !silencing, !unsilenced.isEmpty else { return }
        silencing = true
        defer { silencing = false }
        var tried = Set<String>()
        // Looked at anew each time: one may be forgotten while another is told.
        while let gone = unsilenced.first(where: { !tried.contains($0.mac.token) }) {
            tried.insert(gone.mac.token)
            if now.timeIntervalSince(gone.since) < 30 * 24 * 3600 {
                do { try await remote.notify(gone.mac, wanted: false) } catch {
                    if Task.isCancelled || (error as? RemoteError)?.unreachable != false { continue }
                }
            }
            unsilenced.removeAll { $0.mac.token == gone.mac.token }
            try? await store.save(unsilenced: unsilenced)
            await know()
        }
    }

    /// The person turned notifications on or off.
    func notifications(_ wanted: Bool, for macs: [PairedMac]) async {
        self.wanted = wanted
        if !wanted { newsError = nil }
        for mac in macs { await tellWanted(mac) }
    }

    /// The task the latest notification was about, of the Macs met at `zone`, or of those of other Apple
    /// Accounts with none.
    func latest(of macs: [PairedMac], zone: String?) async -> PushNotifications.Opened? {
        guard let news else { return nil }
        var found: (mac: String, news: RemoteNews)?
        for mac in macs where zone.map({ mac.met.zone == $0 }) ?? (mac.place != nil) {
            if let latest = await news.latest(at: mac.met), found.map({ $0.news.at < latest.at }) ?? true { found = (mac.id, latest) }
        }
        return found.map { .init(mac: $0.mac, task: $0.news.task) }
    }

    func lost(_ mac: PairedMac, _ error: RemoteError, now: Date = .now) {
        current[mac.id] = nil
        let why = error.why ?? error.message
        // Tried again every few seconds while the Mac is away.
        if error.dropped == nil, let index = drops.firstIndex(where: { $0.mac == mac.id }), drops[index].road == nil, drops[index].why == why {
            drops[index].at = now
            drops[index].times += 1
        } else {
            drops.insert(ConnectionDrop(mac: mac.id, at: now, road: error.dropped?.road, seconds: error.dropped?.seconds ?? 0, why: why), at: 0)
            drops = Array(drops.prefix(50))
        }
        keepDrops()
    }

    /// iCloud was tried after `lost`, and why that failed too.
    func unmet(_ mac: PairedMac, _ why: String) {
        guard let index = drops.firstIndex(where: { $0.mac == mac.id }), drops[index].unmet != why else { return }
        drops[index].unmet = why
        keepDrops()
    }

    func clearDrops() {
        drops = []
        keepDrops()
    }

    private func keepDrops() {
        defaults?.set(try? JSONEncoder().encode(drops), forKey: "remote.drops")
    }

    static func name(of road: String?) -> String {
        switch road {
        case "local": String(localized: "Local network")
        case "direct": String(localized: "Direct")
        default: String(localized: "Not connected")
        }
    }
}
