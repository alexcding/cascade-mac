import SwiftUI

@main
struct CascadeApp: App {
    private let container = AppContainer.live()

    var body: some Scene {
        WindowGroup {
            RootView(container: container)
        }
    }
}

private struct RootView: View {
    let container: AppContainer
    @AppStorage("lastMacID") private var lastMacID = ""
    @State private var coordinator = AppCoordinator()
    @State private var connections: ConnectionsViewModel

    init(container: AppContainer) {
        self.container = container
        _connections = State(initialValue: container.connections())
    }

    var body: some View {
        Group {
            if let id = coordinator.macID, connections.mac(id) != nil {
                TabView(selection: $coordinator.tab) {
                    Tab("Sessions", systemImage: "bubble.left.and.bubble.right", value: AppCoordinator.Tab.sessions) {
                        SessionsView(connections: connections, app: coordinator, container: container)
                    }
                    Tab("Settings", systemImage: "gearshape", value: AppCoordinator.Tab.settings) {
                        SettingsView(connections: connections, coordinator: coordinator)
                    }
                }
                .tabViewStyle(.tabBarOnly)
            } else if coordinator.restored || connections.error != nil {
                devices
            } else {
                ProgressView()
            }
        }
        .sheet(isPresented: $coordinator.pairing) {
            PairingView(model: connections, coordinator: coordinator)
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
