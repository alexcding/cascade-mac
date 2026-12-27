import SwiftUI

@main
struct CascadeApp: App {
    @UIApplicationDelegateAdaptor private var push: PushNotifications
    private let container = Self.container

    private static var container: AppContainer {
        #if DEBUG
        if let file = ChatDemo.file { ChatPages.scrollIfAsked(); return ChatDemo.container(file) }
        #endif
        return .live()
    }

    var body: some Scene {
        WindowGroup {
            RootView(container: container, push: push)
        }
    }
}

private struct RootView: View {
    let container: AppContainer
    let push: PushNotifications
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("lastMacID") private var lastMacID = ""
    @AppStorage("notifications") private var notifications = false
    @State private var coordinator = AppCoordinator()
    @State private var connections: ConnectionsViewModel
    private let inbox = InvitationInbox.shared

    init(container: AppContainer, push: PushNotifications) {
        self.container = container
        self.push = push
        _connections = State(initialValue: container.connections())
    }

    var body: some View {
        Group {
            if let id = coordinator.macID, connections.mac(id) != nil {
                // Over the tasks, not in a sheet: pairing is a sheet of this view's, and opens from Settings.
                ZStack {
                    SessionsView(connections: connections, app: coordinator, container: container)
                        .accessibilityHidden(coordinator.settings)
                    if coordinator.settings {
                        SettingsView(connections: connections, coordinator: coordinator, push: push)
                            .transition(reduceMotion ? .opacity : .move(edge: .bottom)).zIndex(1)
                    }
                }
                .animation(.snappy(duration: 0.3), value: coordinator.settings)
                .onChange(of: coordinator.settings) {
                    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                }
            } else if coordinator.restored || connections.error != nil {
                devices
            } else {
                ProgressView()
            }
        }
        .sheet(isPresented: $coordinator.pairing, onDismiss: coordinator.pairingClosed) {
            PairingView(model: connections, coordinator: coordinator)
        }
        .sheet(item: $coordinator.request) { request in
            InvitationView(model: container.invitation(request, connections: connections)) { mac in
                coordinator.request = nil
                coordinator.paired(mac)
            }
            .id(request.id)
        }
        .onChange(of: inbox.link, initial: true) { _, link in
            guard let link else { return }
            inbox.link = nil
            coordinator.open(.invitation(link))
        }
        .onOpenURL { url in
            if let link = PairingLink(url.absoluteString) { coordinator.open(.code(link)) }
        }
        .task { await container.roads.watch() }
        // Never awaited by anything on screen: a Mac forgotten may still be away.
        .task(id: "\(phase == .active) \(connections.loading)") {
            if phase == .active, !connections.loading { await container.roads.silenceForgotten() }
        }
        // Once the Macs are known: each is told whether this device wants them.
        .task(id: "\(notifications) \(connections.loading)") {
            if !connections.loading { await container.roads.notifications(notifications, for: connections.macs) }
        }
        .task(id: "\(push.tapped?.id.uuidString ?? "") \(connections.loading)") {
            guard !connections.loading, let tapped = push.tapped else { return }
            let opened = await container.roads.latest(of: connections.macs, zone: tapped.zone)
            guard push.tapped == tapped else { return }
            push.tapped = nil
            if let opened { coordinator.wanted = opened }
        }
        .task { if connections.loading { await connections.load() } }
        .onChange(of: connections.loading) { _, loading in
            if !loading { coordinator.restore(connections, lastMacID: lastMacID) }
        }
        .onChange(of: coordinator.macID) { _, id in lastMacID = id ?? "" }
        .onChange(of: connections.saving) { _, saving in
            if !saving { coordinator.reconcile(connections) }
        }
    }

    private var devices: some View {
        NavigationStack { ConnectionsView(model: connections, coordinator: coordinator) }
    }
}
