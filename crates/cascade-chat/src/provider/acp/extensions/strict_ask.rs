//! Remove once Codex ACP offers the same approval policy at thread AND turn start.
//! The native app-server manager applies the policy, before a tool starts.
use super::{AcpAgent, RuntimeMode};

pub(super) fn mode(agent: AcpAgent, mode: RuntimeMode) -> Option<&'static str> {
    (agent == AcpAgent::Codex && mode == RuntimeMode::ApprovalRequired).then_some("com.alexcding.cascade/strictAsk")
}
