//! claude-agent-acp/src/session-mode.ts — Claude's mode names are the SDK's.
use crate::{contracts::orchestration::RuntimeMode, provider::claude::adapter::claude_permission_mode};

pub fn mode(mode: RuntimeMode) -> Option<&'static str> {
    claude_permission_mode(mode, None)
}
