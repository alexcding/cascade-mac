import Foundation

@MainActor
struct AppContainer {
    let remote: any RemoteServing
    let store: any MacStoring
    let discovery: any Discovering
    let makeDictation: () -> DictationCapture
    var defaults: UserDefaults?
    let roads: MacRoads
    /// Nil in a build with no iCloud, as `cloud` is.
    let tunnel: (any Tunnelling)?
    private var cloud: CloudRendezvous?
    private let kept: KeptAnswers?

    init(remote: any RemoteServing, store: any MacStoring, discovery: any Discovering, reach: any ReachStoring,
         makeDictation: @escaping () -> DictationCapture = { DictationCapture() }, defaults: UserDefaults? = nil,
         tunnel: (any Tunnelling)? = nil, news: (any NewsCarrying)? = nil, kept: KeptAnswers? = nil) {
        self.remote = remote
        self.store = store
        self.discovery = discovery
        self.makeDictation = makeDictation
        self.defaults = defaults
        self.tunnel = tunnel
        self.kept = kept
        roads = MacRoads(remote: remote, store: reach, news: news, defaults: defaults, kept: kept)
    }

    static func live() -> Self {
        let remote = RemoteService()
        let cloud = TunnelService.container.map { CloudRendezvous(container: $0) }
        var container = Self(remote: remote, store: KeychainMacStore(), discovery: BonjourDiscovery(), reach: KeychainReachStore(),
                             defaults: .standard,
                             tunnel: cloud.map { TunnelService(remote: remote, place: $0) }, news: cloud, kept: .live)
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
        SessionsViewModel(mac: mac, remote: remote, roads: roads, defaults: defaults, tunnel: tunnel, kept: kept)
    }

    func conversation(_ mac: PairedMac, session: Session) -> ConversationViewModel {
        ConversationViewModel(mac: mac, session: session, remote: remote, kept: kept)
    }

    /// The message box of one run of a conversation's task.
    func composer(_ conversation: ConversationViewModel, run: String) -> ComposerViewModel {
        let mac = conversation.mac, task = conversation.session.id
        return ComposerViewModel(mac: mac, target: .init(task: task, run: run, mode: .chat), remote: remote,
                                 suggestions: ComposerSuggestions(mac: mac, task: task, remote: remote),
                                 conversation: conversation, voice: makeDictation())
    }
}
