//! claude-agent-acp `src/claude-code-commands.ts`: which of Claude Code's slash commands an
//! ACP client is offered. The list and the dispatch apply the same rule.

/// Claude Code's own commands (rows marked `builtin`) that the list leaves out. A command of
/// the same name from the user, a project, a plugin or an MCP server is still listed.
pub(crate) const HIDDEN_BUILT_IN_COMMANDS: &[&str] = &[
    // Starts a new Claude Code session, so the ACP session no longer names the conversation.
    // A client opens a new session instead; a typed `/clear` is refused.
    "clear",
    // Hidden from Claude Code's own menu, but listed by it.
    "agents",
    "__remote-workflow",
    "workflow-launch-exec",
    "heapdump",
    "extra-usage",
    "design-consent",
    "design-revoke",
    // A host app's setup wizard.
    "auto-mode-setup",
    // "Fast mode is not available in the Agent SDK": the session's `fast` option turns it on.
    "fast",
    // The commands Claude Code names in `terminal_slash_commands`.
    "color",
    "doctor",
    "focus",
    "reload-plugins",
];

/// Whether the client is offered Claude Code's command `name`: not one of
/// [`HIDDEN_BUILT_IN_COMMANDS`], and not one `system`/init tagged terminal-bound.
pub(crate) fn offered_to_client(name: &str, builtin: bool, terminal_commands: &[String]) -> bool {
    !terminal_commands.iter().any(|terminal| terminal == name) && !(builtin && HIDDEN_BUILT_IN_COMMANDS.contains(&name))
}
