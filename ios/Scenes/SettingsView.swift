import SwiftUI

struct SettingsView: View {
    let connections: ConnectionsViewModel
    let coordinator: AppCoordinator
    let push: PushNotifications
    @AppStorage("notifications") private var notifications = false
    @AppStorage("chat.fontSize") private var fontSize = 20
    @AppStorage("browser.lowData") private var lowData = false
    @AppStorage("terminal.wrapLines") private var wrap = true
    @AppStorage("sidebar.previews") private var previews = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    NavigationLink {
                        ConnectionsView(model: connections, coordinator: coordinator)
                    } label: {
                        Label("Devices", systemImage: "desktopcomputer")
                    }
                }
                if PushNotifications.available {
                    Section {
                        Toggle("Notifications", isOn: Binding(get: { notifications }, set: { on in
                            notifications = on
                            Task { if await push.turn(on: on) != on { notifications = false } }
                        }))
                        if let error = push.error ?? connections.roads.newsError { Text(error).font(.footnote).foregroundStyle(.red) }
                    } footer: {
                        Text("When an agent finishes or needs your answer while Cascade isn’t open. They come through iCloud, without the task’s name.")
                    }
                }
                Section("Chat") {
                    Stepper("Text size  \(fontSize)", value: $fontSize, in: ChatTextSize.range)
                    Text("Follow conversations on your Mac.")
                        .font(.system(size: CGFloat(fontSize))).foregroundStyle(.secondary)
                }
                Section {
                    Toggle("Always reduce streaming data", isOn: $lowData)
                } header: { Text("Remote Tabs") } footer: {
                    Text("Cascade reduces video resolution and frame rate automatically on cellular and in Low Data Mode.")
                }
                Section("Terminal") {
                    Toggle("Wrap lines", isOn: $wrap)
                }
                Section("Sidebar") {
                    Toggle("Show message previews", isOn: $previews)
                }
                Section {
                    Link("Get Cascade for Mac", destination: URL(string: "https://github.com/alexcding/cascade-mac/releases/latest")!)
                    let info = Bundle.main.infoDictionary
                    LabeledContent("Version", value: "\(info?["CFBundleShortVersionString"] as? String ?? "") (\(info?["CFBundleVersion"] as? String ?? ""))")
                }
            }
            .navigationTitle("Settings")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done", systemImage: "checkmark") { coordinator.settings = false } } }
        }
    }
}
