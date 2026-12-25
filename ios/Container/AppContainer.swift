import Foundation

@MainActor
struct AppContainer {
    let remote: any RemoteServing
    let store: any MacStoring
    let discovery: any Discovering
    let makeTerminal: () -> any TerminalServing
    var defaults: UserDefaults?

    static func live() -> Self {
        Self(remote: RemoteService(), store: KeychainMacStore(),
             discovery: BonjourDiscovery(), makeTerminal: { TerminalService() }, defaults: .standard)
    }

    func connections() -> ConnectionsViewModel {
        ConnectionsViewModel(remote: remote, store: store, discovery: discovery, defaults: defaults)
    }

    func sessions(_ mac: PairedMac) -> SessionsViewModel {
        SessionsViewModel(mac: mac, remote: remote, defaults: defaults)
    }

    func conversation(_ mac: PairedMac, session: Session) -> ConversationViewModel {
        ConversationViewModel(mac: mac, session: session, remote: remote)
    }

    func terminal(_ mac: PairedMac, session: Session, run: String) -> TerminalViewModel {
        TerminalViewModel(mac: mac, session: session, run: run, service: makeTerminal(), remote: remote)
    }
}
