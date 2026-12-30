//! codex-acp/src/permissions/options.ts, commandDecisionOptions.
//! Preserve the CLI's order. Durable policy amendments have no chat button.
use super::option_ids::*;
use agent_client_protocol::v1::schema::{PermissionOption, PermissionOptionKind as Kind};
use serde_json::Value;

pub fn command_decision_options(decisions: &[Value]) -> Vec<PermissionOption> {
    decisions
        .iter()
        .filter_map(|decision| {
            Some(match decision.as_str()? {
                "accept" => PermissionOption::new(ONCE, "Yes, proceed", Kind::AllowOnce),
                "acceptForSession" => PermissionOption::new(SESSION, "Allow for this session", Kind::AllowAlways),
                "decline" => PermissionOption::new(DECLINE, "Continue without running it", Kind::RejectOnce),
                "cancel" => PermissionOption::new(CANCEL, "Cancel", Kind::RejectOnce),
                _ => return None,
            })
        })
        .collect()
}
