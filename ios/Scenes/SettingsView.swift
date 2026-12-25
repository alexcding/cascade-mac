import SwiftUI

struct SettingsView: View {
    let connections: ConnectionsViewModel
    let coordinator: AppCoordinator
    @AppStorage("chat.fontSize") private var fontSize = 18
    @AppStorage("terminal.wrapLines") private var wrap = true
    @AppStorage("sidebar.previews") private var previews = true
    @AppStorage("sidebar.sort") private var sort = "recent"

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    NavigationLink {
                        ConnectionsView(model: connections, coordinator: coordinator)
                    } label: {
                        LabeledContent {
                            Text(connections.macs.first { $0.id == coordinator.macID }?.name ?? "")
                                .lineLimit(1)
                        } label: { Label("Devices", systemImage: "desktopcomputer") }
                    }
                }
                Section("Chat") {
                    Stepper("Text size  \(fontSize)", value: $fontSize, in: 14...24)
                    Text("Follow conversations on your Mac.")
                        .font(.system(size: CGFloat(fontSize))).foregroundStyle(.secondary)
                }
                Section("Terminal") {
                    Toggle("Wrap lines", isOn: $wrap)
                }
                Section("Sidebar") {
                    Toggle("Show message previews", isOn: $previews)
                    Picker("Sort sessions", selection: $sort) {
                        Text("Recent activity").tag("recent")
                        Text("Needs input first").tag("status")
                        Text("Name").tag("name")
                    }
                }
                Section {
                    Link("Get Cascade for Mac", destination: URL(string: "https://github.com/alexcding/cascade-mac/releases/latest")!)
                    let info = Bundle.main.infoDictionary
                    LabeledContent("Version", value: "\(info?["CFBundleShortVersionString"] as? String ?? "") (\(info?["CFBundleVersion"] as? String ?? ""))")
                }
            }
            .navigationTitle("Settings")
        }
    }
}
