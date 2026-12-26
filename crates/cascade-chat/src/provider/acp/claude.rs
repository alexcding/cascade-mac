//! What is Claude's own in driving it over ACP, through `claude-agent-acp`. What a chat is told and
//! shown is made with today's driver's own functions (`claude/adapter.rs`), so neither the engine nor
//! the views know which of the two ran it.

use std::{collections::HashSet, path::Path};

use agent_client_protocol::{v1::Responder, Error};
use anyhow::{anyhow, Result};
use serde_json::{json, Map, Value};

use super::{connection, permissions::Approval};
use crate::{
    agent_gateway::CLAUDE_UPDATE_PLAN_TOOL_NAME,
    contracts::{
        model::ClaudeCodeEffort,
        orchestration::{ClaudeModelSelection, RuntimeMode},
        provider::{ProviderSendTurnInput, ProviderSessionStartInput},
        provider_runtime::*,
    },
    provider::claude::adapter::{
        approval_detail, auto_compact_window_tokens, build_user_message, claude_permission_mode, claude_selection, classify_request_type,
        get_effective_claude_code_effort, read_claude_resume_state, redact_sensitive_json_fields, resolve_api_model_id,
        EMBEDDED_CLAUDE_SYSTEM_PROMPT_APPEND,
    },
};

/// Asks as Claude Code does by itself. What takes the place of a mode it would not take.
pub const ASKS: &str = "default";
pub const PLAN: &str = "plan";
pub const COMPACT: &str = "compact";
const EXIT_PLAN: &str = "ExitPlanMode";
const PREFIX: &str = "Internal error: ";

/// What a session of Claude's keeps beside every agent's.
pub struct Claude {
    pub runtime_mode: RuntimeMode,
    /// "Always allow" on a command or a file: nothing more is asked, as with today's driver.
    pub allows_all: bool,
    /// The other tools allowed for this chat ([`Approval::lasting`]).
    pub allowed: HashSet<String>,
    /// The commands it takes, once it has said so.
    pub commands: Option<HashSet<String>>,
    pub turns: u64,
    /// What the chat last asked for. The agent answers with names of its own for a model, and what the
    /// chat never asked for is the person's own Claude settings' to say.
    pub model: Option<String>,
    pub effort: Option<&'static str>,
    pub fast: bool,
    pub ultracode: bool,
}

/// The settings a message asks for.
pub struct Wanted {
    pub model: String,
    pub effort: Option<&'static str>,
    pub fast: bool,
    pub ultracode: bool,
}

pub fn wanted(selection: &ClaudeModelSelection) -> Wanted {
    let options = selection.options.as_ref();
    let effort = options.and_then(|options| options.effort);
    Wanted {
        model: resolve_api_model_id(selection),
        effort: get_effective_claude_code_effort(effort),
        fast: options.and_then(|options| options.fast_mode) == Some(true),
        ultracode: effort == Some(ClaudeCodeEffort::Ultracode),
    }
}

impl Claude {
    pub fn new(input: &ProviderSessionStartInput) -> Self {
        let cursor = input.resume_cursor.as_ref().or(input.fork_source_resume_cursor.as_ref());
        let wanted = claude_selection(input.model_selection.as_ref()).map(wanted);
        Self {
            runtime_mode: input.runtime_mode,
            allows_all: false,
            allowed: HashSet::new(),
            commands: None,
            turns: read_claude_resume_state(cursor).and_then(|state| state.turn_count).unwrap_or(0),
            effort: wanted.as_ref().and_then(|wanted| wanted.effort),
            fast: wanted.as_ref().is_some_and(|wanted| wanted.fast),
            ultracode: wanted.as_ref().is_some_and(|wanted| wanted.ultracode),
            model: wanted.map(|wanted| wanted.model),
        }
    }

    pub fn takes(&mut self, update: &Value) {
        let commands = update["availableCommands"].as_array().into_iter().flatten();
        self.commands = Some(commands.filter_map(|command| command["name"].as_str()).map(str::to_owned).collect());
    }

    /// Whether what `approval` asks is allowed already.
    pub fn allows(&self, tool: &str, approval: &Approval) -> bool {
        // The plan only draws the turn's checklist, as with today's driver.
        tool == CLAUDE_UPDATE_PLAN_TOOL_NAME
            || self.runtime_mode == RuntimeMode::FullAccess
            || self.allows_all
            || approval.lasting.as_ref().is_some_and(|lasting| self.allowed.contains(lasting))
    }

    /// Remembers an approval for the rest of the chat. Never by the agent's own options for it, which
    /// write a rule to the person's settings.
    pub fn allow_always(&mut self, approval: &Approval) {
        match &approval.lasting {
            Some(lasting) => _ = self.allowed.insert(lasting.clone()),
            None => self.allows_all |= approval.widens() && self.runtime_mode != RuntimeMode::Auto,
        }
    }
}

pub fn permission_mode(input: &ProviderSessionStartInput) -> &'static str {
    let options = input.provider_options.as_ref().and_then(|options| options.claude_agent.as_ref());
    let configured = options.and_then(|options| options.permission_mode.as_deref());
    claude_permission_mode(input.runtime_mode, configured).unwrap_or(ASKS)
}

/// The conversation `cursor` names.
pub fn conversation(cursor: Option<&Value>) -> Option<String> {
    read_claude_resume_state(cursor)?.resume
}

/// How Claude Code is started: what has no option in ACP can only be said here.
pub fn meta(input: &ProviderSessionStartInput) -> Value {
    let selection = claude_selection(input.model_selection.as_ref());
    let mut options = Map::new();
    let mut settings = Map::new();
    if let Some(window) = auto_compact_window_tokens(selection) {
        settings.insert("autoCompactWindow".into(), json!(window));
        // Or the same variable in the `env` of the person's own settings wins over the chat's.
        settings.insert("env".into(), json!({ "CLAUDE_CODE_AUTO_COMPACT_WINDOW": window.to_string() }));
    }
    if let Some(thinking) = selection.and_then(|selection| selection.options.as_ref()?.thinking) {
        settings.insert("alwaysThinkingEnabled".into(), json!(thinking));
    }
    if let Some(wanted) = selection.map(wanted) {
        match wanted.effort {
            // Not one a setting takes.
            Some("max") => _ = options.insert("effort".into(), json!("max")),
            Some(effort) => _ = settings.insert("effortLevel".into(), json!(effort)),
            None => {}
        }
        if wanted.fast {
            settings.insert("fastMode".into(), json!(true));
        }
        if wanted.ultracode {
            settings.insert("ultracode".into(), json!(true));
        }
        options.insert("model".into(), json!(wanted.model));
    }
    let provider = input.provider_options.as_ref().and_then(|options| options.claude_agent.as_ref());
    if let Some(tokens) = provider.and_then(|options| options.max_thinking_tokens) {
        options.insert("maxThinkingTokens".into(), json!(tokens));
    }
    options.insert("settings".into(), Value::Object(settings));
    json!({ "systemPrompt": { "append": EMBEDDED_CLAUDE_SYSTEM_PROMPT_APPEND }, "claudeCode": { "options": options } })
}

pub fn prompt(input: &ProviderSendTurnInput, attachments_dir: &Path, commands: Option<&HashSet<String>>) -> Result<Vec<Value>> {
    let message = build_user_message(input, attachments_dir, commands)?;
    let blocks = message["message"]["content"].as_array().cloned().unwrap_or_default();
    if blocks.is_empty() {
        return Err(anyhow!("Turn input must include text or attachments."));
    }
    let content = blocks.into_iter().map(|block| match block["type"].as_str() {
        Some("image") => json!({ "type": "image", "mimeType": block["source"]["media_type"], "data": block["source"]["data"] }),
        _ => block,
    });
    Ok(content.collect())
}

/// The tool a call is of, by Claude's own name for it.
pub fn tool(call: &Value) -> Option<&str> {
    [&call["_meta"]["claudeCode"]["toolName"], &call["name"]].into_iter().find_map(Value::as_str).filter(|name| !name.is_empty())
}

/// Whether an update with no turn at work is Claude beginning one by itself, as it does when what it
/// left running comes back.
pub fn begins(update: &Value) -> bool {
    match update["sessionUpdate"].as_str() {
        Some("agent_message_chunk" | "agent_thought_chunk") => update["content"]["text"].as_str().is_some_and(|text| !text.is_empty()),
        Some("tool_call") => tool(update) != Some(COMPACT),
        _ => false,
    }
}

/// Whether Claude's work on something is over: only then is its cost told. One begun by itself has no
/// other end.
pub fn ends(update: &Value) -> bool {
    update["sessionUpdate"] == "usage_update" && update["cost"].is_object()
}

/// The plan a request asks to have approved: `Some(None)` for one without a plan.
pub fn plan(call: &Value) -> Option<Option<&str>> {
    (tool(call) == Some(EXIT_PLAN)).then(|| call["rawInput"]["plan"].as_str().map(str::trim).filter(|plan| !plan.is_empty()))
}

/// The approval a request asks for; `None` in the payload's detail for one that names no tool.
pub fn approval(params: &Value, responder: Responder<Value>, who: Option<String>, mode: RuntimeMode) -> (Approval, RequestOpenedPayload) {
    let call = &params["toolCall"];
    let name = tool(call);
    let (kind, lasting, payload) = opened(name, call, mode);
    let options = params["options"].as_array().cloned().unwrap_or_default();
    (Approval::new(kind, options, responder, who, lasting), payload)
}

/// What an "Always allow" on a tool holds for: an MCP server's tool, or a site to read from. `None` for
/// what can only be allowed each time.
fn lasting(name: &str, input: &Map<String, Value>) -> Option<String> {
    if name.starts_with("mcp__") {
        return Some(name.to_owned());
    }
    let url = input.get("url").and_then(Value::as_str).filter(|_| name == "WebFetch")?;
    let host = url.split_once("://")?.1.split(['/', '?', '#']).next()?;
    // Not one that is written to look like another.
    (!host.is_empty() && !host.contains(['@', '\\'])).then(|| format!("{name} {}", host.to_lowercase()))
}

fn opened(name: Option<&str>, call: &Value, mode: RuntimeMode) -> (CanonicalRequestType, Option<String>, RequestOpenedPayload) {
    let input = call["rawInput"].as_object().cloned().unwrap_or_default();
    let request_type = name.map_or(CanonicalRequestType::ToolApproval, classify_request_type);
    let lasting = name.filter(|_| request_type == CanonicalRequestType::ToolApproval).and_then(|name| lasting(name, &input));
    let always = lasting.is_some() || request_type != CanonicalRequestType::ToolApproval && mode != RuntimeMode::Auto;
    let input = Value::Object(input);
    let detail = name.map(|name| approval_detail(name, input.as_object().expect("made one"), &redact_sensitive_json_fields(&input)));
    let args = json!({ "toolName": name, "input": input, "sessionApprovalAvailable": always, "toolUseId": call["toolCallId"] });
    (request_type, lasting, RequestOpenedPayload { request_type, detail, args: Some(args) })
}

/// An error as a person can read it: the adapter puts the cause behind a heading of ACP's.
pub fn describe(error: &Error) -> String {
    // The adapter's own cause for this one is an option the CLI does not know.
    if error.message.contains("CLAUDE_CODE_EXECUTABLE") && error.message.contains("is too old") {
        let needs = error.message.split("Update it to ").nth(1).and_then(|rest| rest.split(' ').next()).unwrap_or("the latest version");
        return format!("Your Claude Code is too old for chats over ACP, which need {needs} or newer. Run `claude update` in a terminal, then send the message again.");
    }
    match error.message.strip_prefix(PREFIX) {
        Some(why) => why.to_owned(),
        None => connection::describe(error),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn call(name: &str, input: Value) -> Value {
        json!({ "toolCallId": "t", "name": name, "rawInput": input })
    }

    /// As `claude-agent-acp` 0.119.2 says it (`outdatedCliError`).
    #[test]
    fn a_claude_too_old_is_told_to_update() {
        let heading = "The Claude Code that CLAUDE_CODE_EXECUTABLE names (claude) is too old: it cannot take a session's MCP servers and settings over stdin. Update it to 2.1.327 or newer, or unset CLAUDE_CODE_EXECUTABLE to use the Claude Code that comes with the adapter.";
        let mut error = Error::internal_error().data(json!({ "details": "error: unknown option '--initialize-fields=settings'" }));
        error.message = format!("{PREFIX}{heading}");
        for error in [error.clone(), { error.message = heading.into(); error }] {
            assert!(describe(&error).starts_with("Your Claude Code is too old for chats over ACP, which need 2.1.327 or newer."), "{}", describe(&error));
        }
    }

    /// The person's own Claude settings may hold the same variable, which would win over the setting.
    #[test]
    fn a_window_the_chat_asks_for_holds() {
        let input = |options: Value| ProviderSessionStartInput {
            model_selection: Some(serde_json::from_value(json!({ "provider": "claudeAgent", "model": "claude-opus-5-6", "options": options })).unwrap()),
            ..serde_json::from_value(json!({ "threadId": "t", "runtimeMode": "full-access" })).unwrap()
        };
        let settings = |options: Value| meta(&input(options))["claudeCode"]["options"]["settings"].clone();
        let asked = settings(json!({ "autoCompactWindow": "200k" }));
        assert_eq!(asked["env"]["CLAUDE_CODE_AUTO_COMPACT_WINDOW"], asked["autoCompactWindow"].to_string());
        assert!(settings(json!({}))["env"].is_null(), "the person's own stands");
    }

    #[test]
    fn an_approval_is_told_as_todays_driver_tells_it() {
        let (kind, lasting, payload) = opened(Some("Bash"), &call("Bash", json!({ "command": "ls", "description": "list" })), RuntimeMode::ApprovalRequired);
        assert_eq!((kind, lasting, payload.detail.as_deref()), (CanonicalRequestType::CommandExecutionApproval, None, Some("Bash: ls")));
        let args = payload.args.unwrap();
        assert_eq!((&args["toolName"], &args["toolUseId"], &args["sessionApprovalAvailable"]), (&json!("Bash"), &json!("t"), &json!(true)));
        // The classifier's own questions are not to be answered once and for all.
        let (_, _, payload) = opened(Some("Bash"), &call("Bash", json!({ "command": "ls" })), RuntimeMode::Auto);
        assert_eq!(payload.args.unwrap()["sessionApprovalAvailable"], false);
    }

    /// Allowed for the chat is one tool, or one site, and what is neither is asked each time.
    #[test]
    fn a_tool_is_allowed_for_the_chat_by_itself() {
        let of = |name: &str, input: Value| opened(Some(name), &call(name, input), RuntimeMode::Auto).1;
        assert_eq!(of("mcp__cascade__device_tap", json!({})).as_deref(), Some("mcp__cascade__device_tap"));
        assert_eq!(of("WebFetch", json!({ "url": "https://Example.com/a?b" })).as_deref(), Some("WebFetch example.com"));
        assert_eq!(of("WebFetch", json!({ "url": "https://example.com@evil.test/" })), None);
        assert_eq!(of("Skill", json!({ "skill": "x" })), None);
    }

    #[test]
    fn work_begun_by_itself_ends_with_its_cost() {
        let chunk = |text: &str| json!({ "sessionUpdate": "agent_message_chunk", "content": { "type": "text", "text": text } });
        assert!(begins(&chunk("Back")) && !begins(&chunk("")));
        assert!(!begins(&json!({ "sessionUpdate": "tool_call", "_meta": { "claudeCode": { "toolName": "compact" } } })));
        assert!(ends(&json!({ "sessionUpdate": "usage_update", "used": 1, "cost": { "amount": 0.1 } })));
        assert!(!ends(&json!({ "sessionUpdate": "usage_update", "used": 1 })));
    }
}
