//! The update-plan tool: a Claude chat reports its step-by-step plan for the running turn. Claude
//! Code no longer offers its own task-list tools to current models, so this is how the turn plan
//! reaches the chat. A port of Synara's `agentGateway/turnPlanTools.ts` (e94b5c4cb): the gateway
//! validates and acknowledges; the Claude adapter reads the same input from the call and shows it
//! as the turn's tasks, so nothing here touches the thread.

use std::sync::LazyLock;

use cascade_chat::{
    agent_gateway::{parse_turn_plan_steps, TURN_PLAN_MAX_STEPS, UPDATE_PLAN_TOOL_NAME},
    contracts::{base::ThreadId, provider_runtime::RuntimeTaskStatus},
};
use serde_json::{json, Value};

use super::{Caller, Tool, ToolDefinition, ToolFuture, ToolResult};
use crate::AppState;

/// What a call made without a running turn is told (Synara `assertCallerTurnActive`).
const TURN_INACTIVE: &str =
    "This write was rejected because this chat had no active turn when the MCP request arrived.";

// The model weighs every extra round trip, so the description carries the whole contract: when a
// turn gets a plan, and that each call rides along with real work instead of costing a message.
fn description() -> String {
    [
        "Keep the checklist the chat pins under your latest message while you work.".to_owned(),
        "Any request that edits files or takes more than one command gets one: implement and test, investigate then fix, a list the user gave. Only a single-command answer or plain conversation goes without.".to_owned(),
        "Never send this call on its own: put it in the same message as another tool call, in parallel, so it adds no round trip.".to_owned(),
        "- Start: alongside the very first tool call of the turn, even one that only reads: the whole plan in order, short imperative phrases without numbering, the step you are starting in_progress and the rest pending. If you must look around first, make that the first step and replace the list once you know more.".to_owned(),
        "- Progress: alongside the call that begins the next step, send the whole list again with finished steps completed and exactly one in_progress.".to_owned(),
        "- Changed plan, or a new instruction mid-task: send the new whole list so the pinned plan never shows abandoned steps.".to_owned(),
        "- Finish: leave the last step in_progress; the chat checks it off when your turn ends normally.".to_owned(),
        format!("Write steps in the user's language; at most {TURN_PLAN_MAX_STEPS}. Do not also write the plan as a list in your reply: the checklist is the plan."),
    ]
    .join("\n")
}

static DEFINITION: LazyLock<ToolDefinition> = LazyLock::new(|| ToolDefinition {
    name: UPDATE_PLAN_TOOL_NAME,
    description: description(),
    input_schema: json!({
        "type": "object",
        "properties": {
            "items": {
                "type": "array",
                "description": "The whole plan, in order.",
                "maxItems": TURN_PLAN_MAX_STEPS,
                "items": {
                    "type": "object",
                    "properties": {
                        "content": { "type": "string", "description": "The step, as a short imperative phrase." },
                        "status": { "type": "string", "enum": ["pending", "in_progress", "completed"] },
                    },
                    "required": ["content", "status"],
                    "additionalProperties": false,
                },
            },
        },
        "required": ["items"],
        "additionalProperties": false,
    }),
    // Synara `WRITE_TOOL_ANNOTATIONS`, not destructive.
    annotations: json!({
        "title": "Update the turn plan",
        "readOnlyHint": false,
        "destructiveHint": false,
        "idempotentHint": false,
        "openWorldHint": false,
    }),
});

/// Synara `acknowledge`: the step count, with a nudge when the in-progress step is off.
fn acknowledge(steps: &[cascade_chat::contracts::provider_runtime::RuntimeTaskListItem]) -> ToolResult {
    let in_progress = steps.iter().filter(|step| step.status == RuntimeTaskStatus::InProgress).count();
    let remaining = steps.iter().filter(|step| step.status != RuntimeTaskStatus::Completed).count();
    let mut text = format!("Plan shown ({} {}, {remaining} open).", steps.len(), if steps.len() == 1 { "step" } else { "steps" });
    if in_progress > 1 {
        text.push_str(" Keep only one step in_progress.");
    }
    if in_progress == 0 && remaining > 0 {
        text.push_str(" No step is in_progress; mark the one you are on.");
    }
    ToolResult::text(text)
}

/// Synara `mcpToolResultError`: the reason as plain text, flagged as an error.
fn refused(text: String) -> ToolResult {
    ToolResult { is_error: true, ..ToolResult::text(text) }
}

/// The tool, as the gateway serves it.
pub struct UpdatePlan;

impl Tool for UpdatePlan {
    fn definition(&self) -> &ToolDefinition {
        &DEFINITION
    }

    // A deferred tool is one the model never reaches for: keep the schema in the prompt so the
    // plan shows without a tool-search round trip first.
    fn meta(&self) -> Option<Value> {
        Some(json!({ "anthropic/alwaysLoad": true }))
    }

    /// Synara's `turn:plan` capability: offered to a chat whose provider's adapter turns the calls
    /// into the turn's tasks, as it declares. A terminal agent has no chat to show them in.
    fn offered_to(&self, state: &AppState, caller: &Caller) -> bool {
        let Caller::Chat { thread_id } = caller else { return false };
        let (Some(engine), Some(provider)) = (state.chat.engine(), state.gateway.chat_provider(thread_id)) else { return false };
        engine.capabilities(provider).is_some_and(|capabilities| capabilities.supports_turn_plan)
    }

    fn call(&self, state: AppState, caller: Caller, arguments: Value) -> ToolFuture {
        Box::pin(async move {
            let Caller::Chat { thread_id } = caller else {
                return ToolResult::error("caller_not_chat", "The plan is shown in a chat.");
            };
            let Some(engine) = state.chat.engine().cloned() else {
                return ToolResult::error("unavailable", "Chats are not available.");
            };
            // Synara `requiresActiveTurn`.
            if !matches!(engine.running_turn(ThreadId::new(thread_id)).await, Ok(Some(_))) {
                return ToolResult::error("caller_turn_inactive", TURN_INACTIVE);
            }
            match parse_turn_plan_steps(&arguments) {
                Ok(steps) => acknowledge(&steps),
                Err(reason) => refused(reason),
            }
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use cascade_chat::contracts::provider_runtime::RuntimeTaskListItem;

    fn step(task: &str, status: RuntimeTaskStatus) -> RuntimeTaskListItem {
        RuntimeTaskListItem { task: task.into(), status }
    }

    /// Synara turnPlanTools.test.ts: the acknowledgement counts the open steps and nudges.
    #[test]
    fn the_acknowledgement_counts_open_steps_and_nudges() {
        let text = |result: ToolResult| result.content[0]["text"].as_str().unwrap().to_owned();
        assert_eq!(
            text(acknowledge(&[step("a", RuntimeTaskStatus::Completed), step("b", RuntimeTaskStatus::InProgress)])),
            "Plan shown (2 steps, 1 open)."
        );
        assert_eq!(
            text(acknowledge(&[step("a", RuntimeTaskStatus::InProgress), step("b", RuntimeTaskStatus::InProgress)])),
            "Plan shown (2 steps, 2 open). Keep only one step in_progress."
        );
        assert_eq!(text(acknowledge(&[step("a", RuntimeTaskStatus::Pending)])), "Plan shown (1 step, 1 open). No step is in_progress; mark the one you are on.");
        assert_eq!(text(acknowledge(&[step("a", RuntimeTaskStatus::Completed)])), "Plan shown (1 step, 0 open).");
        let refusal = refused("items needs at least one step: [{content, status}].".into());
        assert!(refusal.is_error);
        assert_eq!(text(refusal), "items needs at least one step: [{content, status}].");
    }

    #[test]
    fn the_definition_is_always_loaded() {
        assert_eq!(UpdatePlan.meta(), Some(json!({ "anthropic/alwaysLoad": true })));
        assert_eq!(UpdatePlan.definition().name, "synara_update_plan");
    }
}

/// The tool through the gateway: a Claude chat's alone, refused without a running turn, shown on one.
#[cfg(test)]
mod end_to_end {
    use std::{sync::Arc, time::Duration};

    use axum::{
        body::{to_bytes, Body},
        http::{Request, StatusCode},
        Router,
    };
    use cascade_chat::{provider::process::ScriptedSpawner, AgentGateway, ChatEngineConfig};
    use tokio::{
        io::{AsyncBufReadExt, BufReader},
        time::timeout,
    };
    use tower::ServiceExt;

    use super::*;

    const WAIT: Duration = Duration::from_secs(10);
    const T0: &str = "2026-10-05T10:00:00.000Z";

    async fn post(router: &Router, path: &str, token: Option<&str>, body: Value) -> (StatusCode, Value) {
        let mut request = Request::post(path).header("content-type", "application/json");
        if let Some(token) = token {
            request = request.header("authorization", format!("Bearer {token}"));
        }
        let response = router.clone().oneshot(request.body(Body::from(body.to_string())).unwrap()).await.unwrap();
        let status = response.status();
        let bytes = to_bytes(response.into_body(), usize::MAX).await.unwrap();
        (status, serde_json::from_slice(&bytes).unwrap_or(Value::Null))
    }

    async fn rpc(router: &Router, method: &str, params: Value) -> (StatusCode, Value) {
        post(router, "/api/chat/rpc", None, json!({ "method": method, "params": params })).await
    }

    async fn thread(router: &Router, id: &str) -> Value {
        rpc(router, "orchestration.getThreadDetailSnapshot", json!({ "threadId": id })).await.1["result"]["thread"].clone()
    }

    #[tokio::test]
    async fn a_claude_chat_shows_its_plan_on_its_running_turn() {
        let dir = tempfile::tempdir().unwrap();
        let work = tempfile::tempdir().unwrap();
        let spawner = ScriptedSpawner::new();
        let state = AppState::new(crate::Database::open(dir.path()).unwrap(), None);
        state.gateway.configure(4321, dir.path()).unwrap();
        state.gateway.register_all();
        let config = ChatEngineConfig {
            data_dir: dir.path().join("chat"),
            spawner: Arc::new(spawner.clone()),
            adapters: None,
            codex_over_acp: Default::default(),
            publish: crate::chat::publisher(state.events.clone()),
            git: None,
            text_generation: None,
            agent_gateway: Some(state.gateway.clone()),
        };
        crate::chat::start_with(&state, config).await.unwrap();
        let router = crate::build_app(state.clone());

        let create = json!({ "command": {
            "type": "thread.create", "commandId": "create-p", "threadId": "chat-p",
            "projectId": cascade_chat::STANDALONE_PROJECT_ID, "title": "New chat",
            "modelSelection": { "provider": "claudeAgent", "model": "claude-opus-4-6" },
            "runtimeMode": "approval-required", "branch": null, "worktreePath": null,
            "workingDirectory": work.path().to_string_lossy(), "createdAt": T0,
        }});
        assert_eq!(rpc(&router, "orchestration.dispatchCommand", create).await.0, StatusCode::OK);
        let token = state.gateway.connection(&cascade_chat::contracts::base::ThreadId::new("chat-p"), cascade_chat::contracts::orchestration::ProviderKind::ClaudeAgent).unwrap().bearer_token;

        let (_, listed) = post(&router, crate::gateway::MCP_PATH, Some(&token), json!({ "jsonrpc": "2.0", "id": 1, "method": "tools/list" })).await;

        // e94b5c4cb: the plan tool is a Claude chat's alone, always loaded. A Codex chat's token
        // and a terminal's are not offered it.
        let plan_tool = |listed: &Value| {
            listed["result"]["tools"].as_array().unwrap().iter().find(|tool| tool["name"] == "synara_update_plan").cloned()
        };
        assert_eq!(plan_tool(&listed).expect("a Claude chat is offered the plan")["_meta"], json!({ "anthropic/alwaysLoad": true }));
        let codex = state
            .gateway
            .connection(&cascade_chat::contracts::base::ThreadId::new("chat-codex"), cascade_chat::contracts::orchestration::ProviderKind::Codex)
            .unwrap()
            .bearer_token;
        let (_, codex_listed) = post(&router, crate::gateway::MCP_PATH, Some(&codex), json!({ "jsonrpc": "2.0", "id": 3, "method": "tools/list" })).await;
        assert!(plan_tool(&codex_listed).is_none(), "Codex keeps its own plan");
        let plan_call = json!({ "jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {
            "name": "synara_update_plan", "arguments": { "items": [{ "content": "Plan it", "status": "in_progress" }] },
        }});
        let (_, refused_plan) = post(&router, crate::gateway::MCP_PATH, Some(&token), plan_call.clone()).await;
        assert_eq!(refused_plan["result"]["isError"], true, "no turn runs: {refused_plan}");
        let (_, codex_call) = post(&router, crate::gateway::MCP_PATH, Some(&codex), plan_call.clone()).await;
        assert!(codex_call["error"]["message"].as_str().unwrap().contains("Unknown tool"), "{codex_call}");

        let turn = json!({ "command": {
            "type": "thread.turn.start", "commandId": "turn-p", "threadId": "chat-p",
            "message": { "messageId": "message-p", "role": "user", "text": "plan it", "attachments": [] },
            "assistantDeliveryMode": "streaming", "dispatchMode": "queue",
            "runtimeMode": "approval-required", "interactionMode": "default", "createdAt": T0,
        }});
        assert_eq!(rpc(&router, "orchestration.dispatchCommand", turn).await.0, StatusCode::OK);
        let child = timeout(WAIT, spawner.next()).await.expect("the engine started the CLI");
        let mut stdin = BufReader::new(child.stdin).lines();
        timeout(WAIT, async {
            while let Some(line) = stdin.next_line().await.unwrap() {
                if serde_json::from_str::<Value>(&line).is_ok_and(|v| v["type"] == "user") {
                    return;
                }
            }
        })
        .await
        .expect("the turn's message reached the CLI");
        timeout(WAIT, async {
            loop {
                let latest = thread(&router, "chat-p").await["latestTurn"].clone();
                if latest["state"] == "running" {
                    return;
                }
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
        })
        .await
        .expect("the turn runs");

        let (_, plan_shown) = post(&router, crate::gateway::MCP_PATH, Some(&token), plan_call).await;
        assert_eq!(plan_shown["result"]["content"][0]["text"], "Plan shown (1 step, 1 open).", "{plan_shown}");
        drop(child.stdout);
        state.chat.shutdown().await;
    }
}
