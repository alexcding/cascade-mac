import AppKit

@MainActor protocol PageActionServing {
    func openPage(_ request: OpenPageRequest) async throws
    /// The session the page already has, so a row can mark it and its menu say Go to Session.
    func pageSession(_ request: OpenPageRequest) -> PageSessionMark?
}

extension PageActionServing {
    func pageSession(_ request: OpenPageRequest) -> PageSessionMark? { nil }
}

/// What a list row shows of the session its page has: the agent running it.
struct PageSessionMark: Equatable, Sendable {
    /// The agent CLI's id, or empty for a plain shell.
    let cli: String
    init(cli: String?) { self.cli = cli ?? "" }
    init(_ session: WorkspaceSession) { self.init(cli: session.cli) }
    private var agent: (any AgentDriver)? { AgentDrivers.of(cli) }
    /// The agent's glyph, as the sidebar draws it.
    var glyph: String { agent?.restingGlyph ?? "❯" }
    /// The agent's mark in the asset catalogue; a shell has none.
    var asset: String? { agent?.asset }
    var agentName: String { agent?.name ?? String(localized: "Shell") }
    /// The one-word form for tight columns: the agent's, or "Shell".
    var shortName: String { agent?.shortName ?? String(localized: "Shell") }
    /// The face its glyph is set in.
    var glyphFont: NSFont { agent?.markGlyphFont ?? .systemFont(ofSize: 14) }
    var label: String { asset == nil ? String(localized: "Has a shell session") : String(localized: "Has a \(agentName) session") }
}

@MainActor struct NativePageActionService: PageActionServing {
    let open: (OpenPageRequest) async throws -> Void
    var session: (OpenPageRequest) -> PageSessionMark? = { _ in nil }

    func openPage(_ request: OpenPageRequest) async throws { try await open(request) }
    func pageSession(_ request: OpenPageRequest) -> PageSessionMark? { session(request) }
}
