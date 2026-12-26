import CloudKit
import SwiftUI

/// What a person opened to pair with a Mac: its QR code, or an invitation's iCloud link.
enum PairingRequest: Identifiable, Equatable {
    case code(PairingLink)
    case invitation(CKShare.Metadata)

    var id: String {
        switch self {
        case .code(let link): link.token
        case .invitation(let share): share.share.recordID.zoneID.zoneName
        }
    }
}

/// Pairs by a `PairingRequest`: reads whose Mac it is, asks it to let this device in, and keeps it once it did.
@Observable @MainActor
final class InvitationViewModel {
    enum Step: Equatable { case opening, ready, asking, failed }

    /// A Mac that may be asked, and how: with this device's name and the token held for that Mac before.
    struct Host: Sendable {
        let id: String
        let name: String
        let reach: MacReach
        let pair: @Sendable (_ label: String, _ replaces: String?) async throws -> PairedMac
    }

    private(set) var step: Step = .opening
    private(set) var host: Host?
    private(set) var error: String?

    private let connections: ConnectionsViewModel
    private let open: @Sendable () async throws -> Host

    init(connections: ConnectionsViewModel, open: @escaping @Sendable () async throws -> Host) {
        self.connections = connections
        self.open = open
    }

    var name: String { host?.name ?? String(localized: "this Mac") }

    func load() async {
        guard host == nil else { return }
        step = .opening
        error = nil
        do {
            host = try await open()
            step = .ready
        } catch { fail(error) }
    }

    /// Answers the paired Mac once it let this device in.
    func connect(label: String) async -> PairedMac? {
        guard step != .asking else { return nil }
        guard let host else { await load(); return nil }
        step = .asking
        error = nil
        do {
            let mac = try await host.pair(label, connections.mac(host.id)?.token)
            // Apart: closed just as the Mac said yes, the pairing is still kept.
            try await Task { [connections] in try await connections.add(mac, reach: host.reach) }.value
            return mac
        } catch {
            fail(error)
            return nil
        }
    }

    private func fail(_ error: any Error) {
        // Closed by the person, not failed.
        guard !Task.isCancelled else { return }
        self.error = error.localizedDescription
        step = .failed
    }
}

extension InvitationViewModel.Host {
    init(_ link: PairingLink, remote: any RemoteServing) {
        self.init(id: link.id, name: link.name, reach: link.reach) { label, replaces in
            guard link.until > .now else { throw RemoteError(message: String(localized: "This code has ended. Show a new one on the Mac.")) }
            return link.mac(token: try await remote.accept(link, label: label, replaces: replaces))
        }
    }

    init(_ invite: RemoteInvite, tunnel: any Tunnelling) {
        let sent = invite.invitation
        self.init(id: sent.host, name: sent.name, reach: MacReach(addresses: [sent.address])) { label, replaces in
            try await tunnel.redeem(invite, label: label, replaces: replaces)
        }
    }
}

struct InvitationView: View {
    /// Made once: the view above is drawn again as the pairing is saved.
    @State private var model: InvitationViewModel
    let paired: (PairedMac) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var asking: Task<Void, Never>?

    init(model: InvitationViewModel, paired: @escaping (PairedMac) -> Void) {
        _model = State(initialValue: model)
        self.paired = paired
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                Image(systemName: "desktopcomputer").font(.system(size: 54)).foregroundStyle(.tint).accessibilityHidden(true)
                Text("Connect to \(model.name)?").font(.title2.bold()).multilineTextAlignment(.center)
                switch model.step {
                case .opening:
                    ProgressView()
                case .ready:
                    Text("This device can then follow and control the tasks on that Mac. If it is someone else’s, they are asked to allow it.")
                        .foregroundStyle(.secondary).multilineTextAlignment(.center)
                case .asking:
                    ProgressView()
                    Text("If the Mac asks, allow this device there…").foregroundStyle(.secondary).multilineTextAlignment(.center)
                case .failed:
                    Text(model.error ?? "").foregroundStyle(.red).multilineTextAlignment(.center)
                }
                Spacer()
                Button {
                    asking = Task { if let mac = await model.connect(label: UIDevice.current.model), !Task.isCancelled { paired(mac) } }
                } label: {
                    Text(model.step == .failed ? "Try Again" : "Connect").font(.headline).foregroundStyle(Color.onComposerButton).frame(maxWidth: 380).frame(height: 36)
                }
                .buttonStyle(.glassProminent).tint(.composerButton).controlSize(.large)
                .disabled(model.step == .asking || model.step == .opening)
            }
            .padding(28)
            .navigationTitle("Pair a Mac").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
        .task { await model.load() }
        .onDisappear { asking?.cancel() }
    }
}
