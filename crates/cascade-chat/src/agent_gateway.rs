//! The MCP server the backend gives a chat's CLI, and the shapes each CLI takes it in: Synara's
//! `agentGateway/mcpInjection.ts` (`buildClaudeMcpServers`, `buildCodexMcpThreadConfig`). The
//! backend serves the server (`cascade-backend/src/gateway`); this crate only passes it on.

use serde_json::{json, Value};

use crate::contracts::{base::ThreadId, orchestration::ProviderKind};

/// Synara `AgentGatewayMcpConnection`: where a thread's CLI reaches the gateway, and its token.
#[derive(Clone, PartialEq, Eq)]
pub struct GatewayConnection {
    /// The MCP server's name in the CLI's configuration.
    pub name: String,
    pub url: String,
    pub bearer_token: String,
}

impl std::fmt::Debug for GatewayConnection {
    // The token stays out of logs.
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("GatewayConnection").field("name", &self.name).field("url", &self.url).finish_non_exhaustive()
    }
}

/// What issues a thread's connection: the backend's gateway.
pub trait AgentGateway: Send + Sync {
    /// The connection a thread's CLI is started with; `None` when the gateway is not serving.
    /// `provider` is the CLI's: a tool only one provider's adapter consumes is offered to its
    /// threads alone (Synara `agentGatewayProviderCapabilitiesFor`, e94b5c4cb).
    fn connection(&self, thread_id: &ThreadId, provider: ProviderKind) -> Option<GatewayConnection>;
    /// The thread is gone: its token stops working.
    fn release(&self, thread_id: &ThreadId);
}

/// Where Claude finds the token its `--mcp-config` names. The CLI expands `${VAR}` in a server's
/// headers, so the token goes in the child's environment, which only its own user can read, and
/// not in its arguments, which every user's `ps` shows (Synara puts it in the JSON itself).
pub const CLAUDE_TOKEN_VARIABLE: &str = "CASCADE_GATEWAY_TOKEN";

/// Synara `buildClaudeMcpServers`, as the `--mcp-config` JSON the CLI reads; the token is the
/// child's `CLAUDE_TOKEN_VARIABLE`.
pub fn claude_mcp_config(connection: &GatewayConnection) -> String {
    json!({
        "mcpServers": {
            connection.name.as_str(): {
                "type": "http",
                "url": connection.url,
                "headers": { "Authorization": format!("Bearer ${{{CLAUDE_TOKEN_VARIABLE}}}") },
            }
        }
    })
    .to_string()
}

/// Synara `buildCodexMcpThreadConfig`: sent only over the app-server pipe, never written to the
/// shared Codex home.
pub fn codex_thread_config(connection: &GatewayConnection) -> Value {
    json!({
        "mcp_servers": {
            connection.name.as_str(): {
                "url": connection.url,
                "http_headers": { "Authorization": format!("Bearer {}", connection.bearer_token) },
            }
        }
    })
}

/// The gateway's MCP server name: Claude calls its tools `mcp__cascade__<tool>`.
pub const SERVER_NAME: &str = "cascade";

/// Synara `SYNARA_UPDATE_PLAN_TOOL_NAME` (turnPlanTools.ts, e94b5c4cb): the tool a Claude chat
/// reports its turn's plan with, since Claude Code offers current models no task-list tool.
pub const UPDATE_PLAN_TOOL_NAME: &str = "synara_update_plan";
/// The name Claude gives it: `mcp__<server>__<tool>`.
pub const CLAUDE_UPDATE_PLAN_TOOL_NAME: &str = "mcp__cascade__synara_update_plan";
/// Synara `TURN_PLAN_MAX_STEPS`.
pub const TURN_PLAN_MAX_STEPS: usize = 12;

/// Synara `parseTurnPlanSteps`: the one reading of an update-plan call, shared by the gateway
/// (which refuses what it cannot show) and the Claude adapter (which shows it), so the two never
/// disagree about what the person sees.
pub fn parse_turn_plan_steps(input: &Value) -> Result<Vec<crate::contracts::provider_runtime::RuntimeTaskListItem>, String> {
    use crate::contracts::provider_runtime::{RuntimeTaskListItem, RuntimeTaskStatus};
    let items = input.get("items").and_then(Value::as_array).filter(|items| !items.is_empty());
    let Some(items) = items else {
        return Err("items needs at least one step: [{content, status}].".into());
    };
    if items.len() > TURN_PLAN_MAX_STEPS {
        return Err(format!("items has {} steps; keep the plan to {TURN_PLAN_MAX_STEPS}.", items.len()));
    }
    items
        .iter()
        .enumerate()
        .map(|(index, item)| {
            let content = item.get("content").and_then(Value::as_str).map(str::trim).unwrap_or_default();
            if content.is_empty() {
                return Err(format!("items[{index}].content must be a non-empty string."));
            }
            let status = match item.get("status").and_then(Value::as_str) {
                Some("pending") => RuntimeTaskStatus::Pending,
                Some("in_progress") => RuntimeTaskStatus::InProgress,
                Some("completed") => RuntimeTaskStatus::Completed,
                _ => return Err(format!("items[{index}].status must be one of pending, in_progress, completed.")),
            };
            Ok(RuntimeTaskListItem { task: content.to_owned(), status })
        })
        .collect()
}

#[cfg(test)]
mod turn_plan_tests {
    use super::*;
    use crate::contracts::provider_runtime::RuntimeTaskStatus;

    #[test]
    fn the_claude_name_is_the_servers_and_the_tools() {
        assert_eq!(CLAUDE_UPDATE_PLAN_TOOL_NAME, format!("mcp__{SERVER_NAME}__{UPDATE_PLAN_TOOL_NAME}"));
    }

    /// Synara turnPlanTools.test.ts: a plan is read whole or refused with the reason.
    #[test]
    fn a_plan_is_read_whole_or_refused_with_its_reason() {
        let steps = parse_turn_plan_steps(&json!({ "items": [
            { "content": "  Read the code ", "status": "completed" },
            { "content": "Fix it", "status": "in_progress" },
            { "content": "Test", "status": "pending" },
        ]}))
        .unwrap();
        let read: Vec<(&str, RuntimeTaskStatus)> = steps.iter().map(|step| (step.task.as_str(), step.status)).collect();
        assert_eq!(read, [("Read the code", RuntimeTaskStatus::Completed), ("Fix it", RuntimeTaskStatus::InProgress), ("Test", RuntimeTaskStatus::Pending)]);

        assert_eq!(parse_turn_plan_steps(&json!({})).unwrap_err(), "items needs at least one step: [{content, status}].");
        assert_eq!(parse_turn_plan_steps(&json!({ "items": [] })).unwrap_err(), "items needs at least one step: [{content, status}].");
        let thirteen: Vec<Value> = (0..13).map(|n| json!({ "content": format!("{n}"), "status": "pending" })).collect();
        assert_eq!(parse_turn_plan_steps(&json!({ "items": thirteen })).unwrap_err(), "items has 13 steps; keep the plan to 12.");
        assert_eq!(
            parse_turn_plan_steps(&json!({ "items": [{ "content": " ", "status": "pending" }] })).unwrap_err(),
            "items[0].content must be a non-empty string."
        );
        assert_eq!(
            parse_turn_plan_steps(&json!({ "items": [{ "content": "a", "status": "pending" }, { "content": "b", "status": "done" }] })).unwrap_err(),
            "items[1].status must be one of pending, in_progress, completed."
        );
    }
}
