//! Cascade's own commands beside the ports' (`ports::claude::slash_commands`,
//! `ports::codex::codex_commands`). Drop one once upstream has it.
use crate::provider::acp::commands::AvailableCommand;

/// Codex's `/init`, which its terminal runs and app-server does not: its prompt, taken from
/// Codex 0.180, is sent as the message.
pub(crate) const CODEX_INIT_PROMPT: &str = include_str!("codex_init_prompt.md");

pub(crate) fn codex_commands() -> Vec<AvailableCommand> {
    vec![AvailableCommand {
        name: "init".into(),
        description: "Create an AGENTS.md file with instructions for Codex".into(),
        hint: None,
        personal: false,
    }]
}

/// Claude Code's builtins that answer "isn't available in this environment" when run headless
/// (measured with 2.1.278): a client is not offered them. `permissions` and `status` have the
/// chat's own in their place.
pub(crate) const CLAUDE_UNAVAILABLE_HEADLESS: &[&str] = &["help", "permissions", "status"];
