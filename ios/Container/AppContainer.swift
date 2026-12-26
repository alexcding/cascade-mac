import Foundation

@MainActor
struct AppContainer {
    let remote: any RemoteServing
    let store: any MacStoring
    let discovery: any Discovering
    let makeTerminal: () -> any TerminalServing
    var defaults: UserDefaults?
    let roads: MacRoads
    /// Nil in a build with no iCloud, as `cloud` is.
    let tunnel: (any Tunnelling)?
    private var cloud: CloudRendezvous?

    init(remote: any RemoteServing, store: any MacStoring, discovery: any Discovering, reach: any ReachStoring,
         makeTerminal: @escaping () -> any TerminalServing, defaults: UserDefaults? = nil,
         tunnel: (any Tunnelling)? = nil, news: (any NewsCarrying)? = nil) {
        self.remote = remote
        self.store = store
        self.discovery = discovery
        self.makeTerminal = makeTerminal
        self.defaults = defaults
        self.tunnel = tunnel
        roads = MacRoads(remote: remote, store: reach, news: news, defaults: defaults)
    }

    static func live() -> Self {
        let remote = RemoteService()
        let cloud = TunnelService.container.map { CloudRendezvous(container: $0) }
        var container = Self(remote: remote, store: KeychainMacStore(), discovery: BonjourDiscovery(), reach: KeychainReachStore(),
                             makeTerminal: { TerminalService() }, defaults: .standard,
                             tunnel: cloud.map { TunnelService(remote: remote, place: $0) }, news: cloud)
        container.cloud = cloud
        return container
    }

    func connections() -> ConnectionsViewModel {
        ConnectionsViewModel(remote: remote, store: store, discovery: discovery, roads: roads, defaults: defaults)
    }

    func invitation(_ request: PairingRequest, connections: ConnectionsViewModel) -> InvitationViewModel {
        InvitationViewModel(connections: connections) { [remote, tunnel, cloud] in
            switch request {
            case .code(let link): return .init(link, remote: remote)
            case .invitation(let share):
                guard let tunnel, let cloud else { throw RemoteError(message: String(localized: "This build of Cascade can’t use iCloud.")) }
                return .init(try await cloud.accept(share), tunnel: tunnel)
            }
        }
    }

    func sessions(_ mac: PairedMac) -> SessionsViewModel {
        SessionsViewModel(mac: mac, remote: remote, roads: roads, defaults: defaults, tunnel: tunnel)
    }

    func conversation(_ mac: PairedMac, session: Session) -> ConversationViewModel {
        ConversationViewModel(mac: mac, session: session, remote: remote)
    }

    func terminal(_ mac: PairedMac, session: Session, run: String) -> TerminalViewModel {
        TerminalViewModel(mac: mac, session: session, run: run, service: makeTerminal(), remote: remote)
    }
}
