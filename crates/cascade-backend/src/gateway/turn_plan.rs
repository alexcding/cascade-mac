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
