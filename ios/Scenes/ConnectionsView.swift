import SwiftUI

struct ConnectionsView: View {
    @Bindable var model: ConnectionsViewModel
    @Bindable var coordinator: AppCoordinator
    @State private var removing: PairedMac?

    var body: some View {
        Group {
            if model.loading {
                ProgressView()
            } else if let error = model.error, model.macs.isEmpty {
                ContentUnavailableView {
                    Label("Couldn’t load Macs", systemImage: "key")
                } description: { Text(error) } actions: {
                    Button("Try Again") { Task { await model.load() } }
                }
            } else if model.macs.isEmpty {
                WelcomeView { coordinator.pairing = true }
            } else {
                List {
                    Section {
                        ForEach(model.macs) { mac in
                            let link = model.roads.links[mac.id]
                            Label {
                                HStack {
                                    VStack(alignment: .leading) {
                                        Text(mac.name).font(.headline)
                                        if case .away(let why?) = link {
                                            Text(why).font(.caption).foregroundStyle(.secondary)
                                        } else {
                                            Text(mac.address).font(.subheadline).foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer(minLength: 8)
                                    if let link { MacLinkTag(link: link) }
                                }
                            } icon: { Image(systemName: model.roads.symbol(mac)) }
                            .swipeActions {
                                Button("Forget", role: .destructive) { removing = mac }
                            }
                        }
                        .onMove { offsets, destination in
                            Task { await model.move(from: offsets, to: destination) }
                        }
                    } header: {
                        Text("Paired Macs")
                    } footer: {
                        if model.macs.count > 1 {
                            Text("Drag Macs to change their order in the Projects sidebar.")
                        }
                    }
                    if let error = model.error { Text(error).foregroundStyle(.red) }
                    Button("Pair a Mac", systemImage: "plus") { coordinator.pairing = true }
                    Section {
                        NavigationLink("Connection History") {
                            ConnectionHistoryView(roads: model.roads, macs: model.macs)
                        }
                    } footer: {
                        Text("Cascade uses your local network when it reaches your Mac. From anywhere else iCloud introduces the two, and they connect directly.")
                    }
                }
                .disabled(model.saving)
                .navigationTitle("Devices")
                .onAppear { coordinator.showingDevices = true }
                .onDisappear { coordinator.showingDevices = false }
                .toolbar {
                    if model.macs.count > 1 { EditButton().disabled(model.saving) }
                }
                .confirmationDialog("Forget this Mac?", isPresented: Binding(
                    get: { removing != nil }, set: { if !$0 { removing = nil } }
                ), presenting: removing) { mac in
                    Button("Forget \(mac.name)", role: .destructive) { Task { await model.forget(mac.id) } }
                } message: { _ in
                    Text("This removes the key from this device. To revoke access, remove this device in Cascade on your Mac.")
                }
            }
        }
    }
}

/// Whether a paired Mac answers now, and by which way.
private struct MacLinkTag: View {
    let link: MacLink

    private var look: (text: String, color: Color) {
        switch link {
        case .connecting: (String(localized: "Connecting…"), .orange)
        case .connected(let road?): (MacRoads.name(of: road), road == "direct" ? .blue : .green)
        case .connected(nil): (String(localized: "Connected"), .green)
        case .away: (String(localized: "Not connected"), .red)
        }
    }

    var body: some View {
        Text(look.text)
            .font(.caption.weight(.medium)).lineLimit(1).fixedSize()
            .foregroundStyle(look.color)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(look.color.opacity(0.15), in: .capsule)
    }
}

private struct WelcomeView: View {
    let pair: () -> Void

    var body: some View {
        ScrollView {
            VStack(spacing: 36) {
                VStack(spacing: 14) {
                    ZStack {
                        ForEach([180, 138, 98], id: \.self) { size in
                            Circle().fill(.tint.opacity(0.065)).frame(width: CGFloat(size))
                        }
                        Image(systemName: "macbook.and.iphone")
                            .font(.system(size: 54, weight: .medium))
                            .foregroundStyle(.tint)
                    }
                    .accessibilityHidden(true)
                    Text("Cascade").font(.largeTitle.bold())
                    Text("Follow tasks and message their agents from this device.")
                        .font(.title3).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                VStack(alignment: .leading, spacing: 24) {
                    step("wifi", "Join the same network", "Keep Cascade running on your Mac.")
                    step("switch.2", "Enable Remote", "In Cascade, open Settings → Remote and allow other Macs to connect.")
                    step("qrcode", "Scan the QR code", "Click Show Code on your Mac and point this device’s camera at it.")
                }
                Link(destination: URL(string: "https://github.com/alexcding/cascade-mac/releases/latest")!) {
                    HStack(spacing: 5) {
                        Text("Get Cascade for Mac")
                        Image(systemName: "arrow.up.right").font(.caption.bold())
                    }
                    .font(.subheadline.weight(.medium))
                    .frame(minHeight: 44)
                }
                .accessibilityHint("Opens the latest Mac release on GitHub.")
            }
            .frame(maxWidth: 420)
            .padding(.horizontal, 28).padding(.vertical, 24)
            .frame(maxWidth: .infinity)
        }
        .safeAreaInset(edge: .bottom) {
            Button(action: pair) {
                Text("Pair a Mac").font(.headline).foregroundStyle(Color.onComposerButton).frame(maxWidth: 380).frame(height: 36)
            }
            .buttonStyle(.glassProminent).tint(.composerButton).controlSize(.large)
            .padding(.horizontal, 24).padding(.vertical, 12)
        }
    }

    private func step(_ symbol: String, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 16) {
            Image(systemName: symbol).font(.title3.weight(.semibold))
                .foregroundStyle(.tint).frame(width: 32, height: 28)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                Text(detail).font(.subheadline).foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct PairingView: View {
    @Bindable var model: ConnectionsViewModel
    @Bindable var coordinator: AppCoordinator
    @Environment(\.scenePhase) private var phase
    @State private var scanning = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if ScannerView.supported {
                        Button("Scan QR Code", systemImage: "qrcode.viewfinder") { scanning = true }
                    }
                } header: { Text("QR code") } footer: {
                    Text("In Cascade on your Mac, open Settings → Remote → Show Code. If someone sent you an invitation, open its link on this device.")
                }
                Section {
                    if model.nearby.isEmpty {
                        Label("Looking for nearby Macs…", systemImage: "wifi").foregroundStyle(.secondary)
                    }
                    ForEach(model.nearby) { mac in
                        Button {
                            model.address = mac.address
                        } label: {
                            HStack {
                                Label(mac.name, systemImage: "desktopcomputer")
                                Spacer()
                                if model.endpoint == mac.address { Image(systemName: "checkmark") }
                            }
                        }
                    }
                } header: { Text("Nearby") } footer: {
                    Text("If your Mac doesn’t appear, enter the address shown in its Remote settings.")
                }
                Section {
                    TextField("studio.local:12345", text: $model.address)
                        .autocorrectionDisabled().textInputAutocapitalization(.never).keyboardType(.URL)
                } header: { Text("Mac address") } footer: {
                    Text("The code works on the same network as your Mac, or over your private VPN.")
                }
                Section {
                    TextField("Six-digit code", text: $model.code)
                        .keyboardType(.numberPad).textContentType(.oneTimeCode).font(.title3.monospacedDigit())
                } header: { Text("Pairing code") } footer: {
                    Text("In Cascade on your Mac, open Settings → Remote → Show Code.")
                }
                if let error = model.pairingError { Text(error).foregroundStyle(.red) }
                Button {
                    Task {
                        if let mac = await model.pair(label: UIDevice.current.model) { coordinator.paired(mac) }
                    }
                } label: {
                    HStack {
                        Spacer()
                        if model.saving { ProgressView() } else { Text("Pair").bold() }
                        Spacer()
                    }
                }
                .disabled(!model.canPair)
            }
            .scrollDismissesKeyboard(.interactively)
            .disabled(model.saving)
            .navigationTitle("Pair a Mac").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { coordinator.pairing = false }.disabled(model.saving)
                }
            }
        }
        .interactiveDismissDisabled(model.saving)
        .fullScreenCover(isPresented: $scanning) { ScannerView { coordinator.open(.code($0)) } }
        .task(id: phase) { if phase == .active { await model.browse() } }
        .onDisappear {
            model.address = ""
            model.code = ""
            model.pairingError = nil
        }
    }
}
