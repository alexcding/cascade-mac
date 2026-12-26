import Foundation
import Testing

/// A request no view shows goes back to its terminal only when the terminal would otherwise show
/// nothing: one whose CLI asks in its terminal beside the hook (Claude) waits for the next view.
@Test func onlyARequestTheTerminalDoesNotShowGoesBackToIt() {
    let claude = AgentPermissionPrompt(id: "c", details: .init(tool: "AskUserQuestion", detail: "", reason: "", terminalAsks: true))
    let codex = AgentPermissionPrompt(id: "x", details: .init(tool: "Bash", detail: "ls", reason: ""))
    let (kept, passed) = AppViewModel.unshown([claude, codex])
    #expect(kept.map(\.id) == ["c"] && passed.map(\.id) == ["x"])
}

