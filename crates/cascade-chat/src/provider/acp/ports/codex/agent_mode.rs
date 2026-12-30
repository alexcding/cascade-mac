//! codex-acp/src/AgentMode.ts — only modes whose approval and sandbox policies match.
use crate::contracts::orchestration::RuntimeMode;

pub fn mode(mode: RuntimeMode) -> Option<&'static str> {
    match mode {
        RuntimeMode::ApprovalRequired => None,
        RuntimeMode::Auto => Some("agent"),
        RuntimeMode::FullAccess => Some(FULL_ACCESS),
    }
}
pub const FULL_ACCESS: &str = "agent-full-access";
