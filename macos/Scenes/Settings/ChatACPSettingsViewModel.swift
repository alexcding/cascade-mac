import Foundation
import Observation

/// Settings → Integrations' "Claude chats" and "Codex chats": whether an agent's chats are driven over
/// ACP. Saved as it is switched, and read by the backend as each chat's agent starts.
@MainActor @Observable final class ChatACPSettingsViewModel {
    enum Agent: Sendable { case claude, codex }
    let agent: Agent
    /// The backend's name for the setting (`chat.rs` `OVER_ACP`).
    var key: String { agent == .claude ? "chat_acp_claude" : "chat_acp_codex" }
    /// The program the chats go through while it is on.
    var program: ManagedCLI { agent == .claude ? .claudeAcp : .codexAcp }
    /// Nil until it has been read.
    private(set) var usesACP: Bool?
    private(set) var saving = false
    private(set) var error: String?
    private(set) var retired = false
    @ObservationIgnored private var service: (any SettingsService)?
    @ObservationIgnored private var generation = UUID()

    init(_ agent: Agent) { self.agent = agent }

    func connect(_ service: any SettingsService) {
        guard !retired else { return }
        disconnect(); self.service = service; error = nil
    }

    func refresh() {
        guard !retired, !saving, let service else { return }
        let token = generation
        Task { [weak self] in
            do {
                let values = try await service.config()
                // A switch made while this was read is the newer of the two.
                guard let self, !self.retired, self.generation == token else { return }
                self.usesACP = values[self.key] == "true"; self.error = nil
            } catch {
                guard let self, !self.retired, self.generation == token else { return }
                self.error = error.localizedDescription
            }
        }
    }

    func setUsesACP(_ value: Bool) async {
        guard !retired, !saving, let service else { return }
        generation = UUID()
        let token = generation
        saving = true; error = nil
        defer { if generation == token { saving = false } }
        do {
            try await service.save([key: value ? "true" : "false"])
            if !retired, generation == token { usesACP = value }
        } catch {
            if !retired, generation == token { self.error = error.localizedDescription }
        }
    }

    func disconnect() { generation = UUID(); service = nil; saving = false }
    func retire() { retired = true; disconnect() }
}
