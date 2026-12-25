import SwiftUI

/// Settings → Remote (`RemoteSettingsViewModel`). Two halves: this Mac as a host other Macs pair
/// with and read, then the Macs this one paired with, and the ones nearby it could.
struct RemoteSettingsView: View {
    @Bindable var model: RemoteSettingsViewModel
    /// The nearby Mac a code is being typed for, by id, or `manual` for an address typed.
    @State private var pairingWith: String?
    @State private var address = ""
    @State private var code = ""

    private static let manual = "manual"

    var body: some View {
        Group {
            Section {
                SettingsRow(title: String(localized: "Allow other Macs to connect"),
                            caption: String(localized: "Paired devices can work in sessions, view task tabs and interact with signed-in web pages, read chats, browse folders and create projects.")) {
                    Toggle("Allow other Macs to connect", isOn: Binding(get: { model.enabled }, set: { value in Task { await model.setEnabled(value) } }))
                        .labelsHidden().toggleStyle(.switch).disabled(model.saving || model.status == nil)
                        .accessibilityIdentifier("settings-remote-enabled")
                }
                if model.enabled {
                    SettingsRow(title: String(localized: "Prevent this Mac from sleeping"),
                                caption: String(localized: "Keeps it reachable while you are away, on battery too. The display still turns off, and closing the lid still puts it to sleep.")) {
                        Toggle("Prevent this Mac from sleeping", isOn: Binding(get: { model.keepsAwake }, set: { model.setKeepsAwake($0) }))
                            .labelsHidden().toggleStyle(.switch)
                            .accessibilityIdentifier("settings-remote-keep-awake")
                    }
                    pairingRow
                }
                MobileAppLink()
            } header: { Text("This Mac") }
            if !model.clients.isEmpty {
                Section("Macs that can see this Mac") {
                    ForEach(model.clients) { client in
                        SettingsRow(title: client.label, caption: lastSeen(client)) {
                            Button("Remove", role: .destructive) { Task { await model.revoke(client) } }
                        }
                    }
                }
            }
            Section {
                ForEach(model.peers) { peer in
                    SettingsRow(title: peer.name, caption: reach(peer)) {
                        Button("Forget", role: .destructive) { Task { await model.forget(peer) } }
                    }
                }
                ForEach(model.nearby, id: \.id) { sighting in
                    SettingsRow(title: sighting.name, caption: String(localized: "Nearby, not paired")) {
                        pairToggle(sighting.id)
                    }
                    if pairingWith == sighting.id { entryRow(address: sighting.address) }
                }
                SettingsRow(title: String(localized: "Pair by address"),
                            caption: String(localized: "For a Mac this one cannot find: its name or IP address and the port it shows.")) {
                    pairToggle(Self.manual)
                }
                if pairingWith == Self.manual { entryRow(address: address, typed: true) }
                if let error = model.pairError {
                    Text(error).foregroundStyle(Theme.danger).textSelection(.enabled)
                }
            } header: {
                Text("Macs this Mac shows")
            } footer: {
                Text("Their sessions show in the sidebar, each Mac in a section of its own. A Mac that is not answering is looked for while this page is open.")
                    .font(.caption).foregroundStyle(Theme.textSecondary)
            }
            if let error = model.error {
                Section { Text(error).foregroundStyle(Theme.danger).textSelection(.enabled) }
            }
        }
    }

    @ViewBuilder private var pairingRow: some View {
        if let code = model.pairingCode, let closes = model.pairingCloses {
            SettingsRow(title: String(localized: "Pairing code"),
                        caption: [String(localized: "Type it on the other Mac, in Settings → Remote. Tries left: \(model.attemptsLeft)."),
                                  model.address.map { String(localized: "Address: \($0)") }].compactMap(\.self).joined(separator: "\n")) {
                HStack {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        let left = max(0, Int(closes.timeIntervalSince(context.date)))
                        HStack {
                            Text(code.prefix(3) + " " + code.suffix(3))
                                .font(.system(.title2, design: .monospaced)).textSelection(.enabled)
                                .accessibilityIdentifier("settings-remote-code")
                            Text(String(format: "%d:%02d", left / 60, left % 60)).foregroundStyle(Theme.textSecondary).monospacedDigit()
                        }
                        .onChange(of: left == 0) { _, expired in if expired { model.pairingExpired() } }
                    }
                    Button("Done") { Task { await model.closePairing() } }
                }
            }
        } else {
            SettingsRow(title: String(localized: "Pair a Mac"),
                        caption: String(localized: "Shows a code for five minutes, to type on the other Mac.")) {
                Button("Show Code") { Task { await model.openPairing() } }
                    .accessibilityIdentifier("settings-remote-open-pairing")
            }
        }
    }

    /// The row's control: Pair… opens the entry under it, Cancel closes it.
    @ViewBuilder private func pairToggle(_ id: String) -> some View {
        if pairingWith == id {
            Button("Cancel") { pairingWith = nil }.disabled(model.pairing)
        } else {
            Button("Pair…") { pairingWith = id; code = "" }.disabled(model.pairing)
        }
    }

    /// The code (and for a typed Mac its address) on a line of its own under its row: in the row's
    /// control column the fields and buttons do not fit the window and are cut off.
    private func entryRow(address: String, typed: Bool = false) -> some View {
        HStack {
            if typed {
                TextField("Address", text: $address, prompt: Text("mac-mini.local:52000"))
                    .labelsHidden().accessibilityIdentifier("settings-remote-address")
            }
            TextField("Code", text: $code, prompt: Text("123456"))
                .labelsHidden().frame(width: 90).monospacedDigit()
                .accessibilityIdentifier("settings-remote-code-entry")
                .onSubmit { submit(address: address) }
            if !typed { Spacer() }
            if model.pairing { ProgressView().controlSize(.small) } else {
                Button("Pair") { submit(address: address) }
                    .disabled(code.filter(\.isNumber).count != 6 || address.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
    }

    private func submit(address: String) {
        Task {
            if await model.pair(address: address, code: code) { pairingWith = nil; code = ""; self.address = "" }
        }
    }

    private func reach(_ peer: RemotePeer) -> String {
        switch peer.reach {
        case .online: String(localized: "Connected")
        case .connecting: String(localized: "Connecting…")
        case .offline: String(localized: "Not answering")
        case .revoked: String(localized: "This Mac was removed there. Forget it and pair again.")
        case .changed: String(localized: "Its identity changed. Forget it and pair again.")
        }
    }

    private func lastSeen(_ client: RemoteClient) -> String {
        guard let seen = client.lastSeenAt.flatMap({ try? Date($0, strategy: .iso8601.year().month().day().time(includingFractionalSeconds: true)) }) else {
            return String(localized: "Paired, not connected since")
        }
        return String(localized: "Last connected \(seen.formatted(.relative(presentation: .named)))")
    }
}
