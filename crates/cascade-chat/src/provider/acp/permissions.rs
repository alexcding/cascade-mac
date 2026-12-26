//! `session/request_permission`: what an approval shows, and which of the agent's options answers it.

use agent_client_protocol::{v1::Responder, RequestCancellation};
use serde_json::{json, Map, Value};

use crate::contracts::{
    base::ApprovalRequestId,
    orchestration::ProviderApprovalDecision,
    provider_runtime::{CanonicalRequestType, RequestOpenedPayload},
};

pub struct Approval {
    pub id: ApprovalRequestId,
    /// The subagent that asks, by its session.
    pub who: Option<String>,
    pub kind: CanonicalRequestType,
    /// Told when the agent no longer waits for an answer.
    pub withdrawn: RequestCancellation,
    /// What "Always allow" holds for, when it is less than everything (Claude's).
    pub lasting: Option<String>,
    options: Vec<Value>,
    responder: Responder<Value>,
}

/// The options that allow for the chat alone. An adapter's other `allow_always` ones write a rule to
/// the agent's own settings (`accept_execpolicy_amendment`), for every conversation there will be:
/// those are never picked.
const FOR_SESSION: [&str; 3] = ["allow_for_session", "allow_session", "allow_permissions_session"];

fn option<'a>(options: &'a [Value], fits: impl Fn(&str, &str) -> bool) -> Option<&'a str> {
    options.iter().find_map(|option| {
        let id = option["optionId"].as_str()?;
        fits(id, option["kind"].as_str().unwrap_or_default()).then_some(id)
    })
}

/// The option that says `decision`; `None` when none does.
pub fn choose(decision: ProviderApprovalDecision, options: &[Value]) -> Option<&str> {
    let once = || option(options, |_, kind| kind == "allow_once");
    let cancel = || option(options, |id, _| id == "cancel");
    match decision {
        ProviderApprovalDecision::Accept => once(),
        ProviderApprovalDecision::AcceptForSession => option(options, |id, _| FOR_SESSION.contains(&id)).or_else(once),
        // Codex offers no "decline" for most commands: its "cancel" says no and ends the turn.
        ProviderApprovalDecision::Decline => option(options, |id, kind| kind == "reject_once" && id != "cancel").or_else(cancel),
        ProviderApprovalDecision::Cancel => cancel(),
    }
}

impl Approval {
    pub fn new(kind: CanonicalRequestType, options: Vec<Value>, responder: Responder<Value>, who: Option<String>, lasting: Option<String>) -> Self {
        let id = ApprovalRequestId::new(uuid::Uuid::new_v4().to_string());
        Self { id, who, kind, withdrawn: responder.cancellation(), lasting, options, responder }
    }

    /// The approval `params` asks for, and what it shows. `known` is the call's row so far (its
    /// `data`): a tool's approval names only the call.
    pub fn read(params: &Value, responder: Responder<Value>, who: Option<String>, known: Option<&Value>) -> (Self, RequestOpenedPayload) {
        let options = params["options"].as_array().cloned().unwrap_or_default();
        let (kind, payload) = opened(params, &options, known);
        (Self::new(kind, options, responder, who, None), payload)
    }

    /// Whether allowing it for the chat lifts every later question, as it does with today's driver
    /// (`approval_session_grant_widens_session_policy`).
    pub fn widens(&self) -> bool {
        matches!(
            self.kind,
            CanonicalRequestType::CommandExecutionApproval | CanonicalRequestType::FileReadApproval | CanonicalRequestType::FileChangeApproval
        )
    }

    /// Whether the agent offers to have it allowed once.
    pub fn can_allow(&self) -> bool {
        choose(ProviderApprovalDecision::Accept, &self.options).is_some()
    }

    /// Answers it. An answer the agent has no option for takes the request back, which allows nothing.
    pub fn answer(self, decision: ProviderApprovalDecision) -> Result<(), String> {
        let chosen = choose(decision, &self.options);
        let outcome = match chosen {
            Some(id) => json!({ "outcome": "selected", "optionId": id }),
            None => json!({ "outcome": "cancelled" }),
        };
        let refused = chosen.is_none() && matches!(decision, ProviderApprovalDecision::Accept | ProviderApprovalDecision::AcceptForSession);
        self.responder.respond(json!({ "outcome": outcome })).map_err(|error| error.message)?;
        if refused { Err("The agent offered no way to allow this once.".into()) } else { Ok(()) }
    }
}

fn opened(params: &Value, options: &[Value], known: Option<&Value>) -> (CanonicalRequestType, RequestOpenedPayload) {
    let call = &params["toolCall"];
    let input = &call["rawInput"];
    let item = known.map(|data| &data["item"]).unwrap_or(&Value::Null);
    let offers = |id: &str| option(options, |found, _| found == id).is_some();
    let paths = || {
        let all: Vec<&str> = call["locations"].as_array().into_iter().flatten().filter_map(|at| at["path"].as_str()).collect();
        (!all.is_empty()).then(|| all.join("\n"))
    };
    let tool = params["_meta"]["is_mcp_tool_approval"] == true || item["type"] == "mcpToolCall";
    let command = input["command"].as_str().or_else(|| item["command"].as_str());
    let kind = match call["kind"].as_str() {
        _ if tool => CanonicalRequestType::ToolApproval,
        _ if offers("allow_permissions_turn") => CanonicalRequestType::PermissionsApproval,
        _ if command.is_some() => CanonicalRequestType::CommandExecutionApproval,
        Some("edit" | "delete" | "move") => CanonicalRequestType::FileChangeApproval,
        Some("read") => CanonicalRequestType::FileReadApproval,
        Some("execute") => CanonicalRequestType::CommandExecutionApproval,
        _ => CanonicalRequestType::ToolApproval,
    };
    let mut args = Map::new();
    let mut lines: Vec<String> = Vec::new();
    if tool {
        if let (Some(server), Some(name)) = (item["server"].as_str(), item["tool"].as_str()) {
            lines.push(format!("{server}: {name}"));
            args.insert("toolName".into(), json!(name));
            args.insert("input".into(), item["arguments"].clone());
            // Whole here: the card's own rows of them are cut, and do not say so.
            if item["arguments"].as_object().is_some_and(|arguments| !arguments.is_empty()) {
                lines.push(item["arguments"].to_string());
            }
        }
    }
    if let Some(command) = command {
        // The whole of it: `title` is shortened.
        lines.push(command.to_owned());
        args.insert("command".into(), json!(command));
        args.insert("cwd".into(), input["cwd"].clone());
    }
    if lines.is_empty() {
        lines.extend(paths().or_else(|| call["title"].as_str().map(str::to_owned)));
    }
    // What else is asked beside the command: a host to reach, permissions to add.
    lines.extend(call["content"].as_array().into_iter().flatten().filter_map(|part| part["content"]["text"].as_str()).map(str::to_owned));
    // A command's are named apart from those asked for by themselves.
    let permissions = input.get("additionalPermissions").or_else(|| input.get("permissions"));
    if let Some(permissions) = permissions.filter(|value| value.is_object()) {
        args.insert("permissions".into(), permissions.clone());
    }
    let lasting = matches!(kind, CanonicalRequestType::ToolApproval | CanonicalRequestType::PermissionsApproval);
    if lasting && !FOR_SESSION.iter().any(|id| offers(id)) {
        args.insert("sessionApprovalAvailable".into(), json!(false));
    }
    let detail = (!lines.is_empty()).then(|| lines.join("\n"));
    (kind, RequestOpenedPayload { request_type: kind, detail, args: Some(Value::Object(args)) })
}

#[cfg(test)]
mod tests {
    use super::*;
    use ProviderApprovalDecision::*;

    fn options(all: &[(&str, &str)]) -> Vec<Value> {
        all.iter().map(|(id, kind)| json!({ "optionId": id, "kind": kind, "name": id })).collect()
    }

    /// What Codex 0.180 offers for a command: its only lasting answer is a rule for every conversation.
    #[test]
    fn a_rule_for_every_conversation_is_never_picked() {
        let command = options(&[("allow_once", "allow_once"), ("accept_execpolicy_amendment", "allow_always"), ("cancel", "reject_once")]);
        assert_eq!(choose(Accept, &command), Some("allow_once"));
        assert_eq!(choose(AcceptForSession, &command), Some("allow_once"));
        assert_eq!(choose(Decline, &command), Some("cancel"));
        let tool = options(&[("allow_once", "allow_once"), ("allow_always", "allow_always"), ("allow_session", "allow_always"), ("cancel", "reject_once")]);
        assert_eq!(choose(AcceptForSession, &tool), Some("allow_session"));
    }

    /// By what an option is, never by where it stands; and no option is never an allowed one.
    #[test]
    fn an_answer_is_picked_by_kind() {
        let turned = options(&[("cancel", "reject_once"), ("decline", "reject_once"), ("allow_for_session", "allow_always"), ("allow_once", "allow_once")]);
        assert_eq!(choose(Accept, &turned), Some("allow_once"));
        assert_eq!(choose(AcceptForSession, &turned), Some("allow_for_session"));
        assert_eq!(choose(Decline, &turned), Some("decline"));
        assert_eq!(choose(Cancel, &turned), Some("cancel"));
        assert_eq!(choose(Accept, &options(&[("cancel", "reject_once"), ("forever", "allow_always")])), None);
    }

    #[test]
    fn an_approval_shows_the_whole_command_and_what_is_asked_beside_it() {
        let long = format!("echo {}", "x".repeat(5_000));
        let ask = json!({ "toolCall": { "kind": "execute", "title": "echo x…", "rawInput": { "command": long, "cwd": "/w" },
            "content": [{ "type": "content", "content": { "type": "text", "text": "https access to example.com" } }] } });
        let (kind, payload) = opened(&ask, &[], None);
        assert_eq!(kind, CanonicalRequestType::CommandExecutionApproval);
        assert_eq!(payload.detail.unwrap(), format!("{long}\nhttps access to example.com"));
    }

    /// To read a folder and to write to it are not the same thing to allow.
    #[test]
    fn permissions_asked_for_say_what_they_allow() {
        let wanted = json!({ "fileSystem": { "write": ["/etc"] } });
        let ask = json!({ "toolCall": { "kind": "other", "title": "Additional sandbox permissions", "locations": [{ "path": "/etc" }],
            "rawInput": { "permissions": wanted, "cwd": "/w" } } });
        let (kind, payload) = opened(&ask, &options(&[("allow_permissions_turn", "allow_once")]), None);
        assert_eq!(kind, CanonicalRequestType::PermissionsApproval);
        assert_eq!(payload.args.unwrap()["permissions"], wanted);
    }

    #[test]
    fn a_tools_approval_is_told_by_its_call() {
        let ask = json!({ "toolCall": { "toolCallId": "c", "kind": "execute" }, "_meta": { "is_mcp_tool_approval": true } });
        let known = json!({ "item": { "type": "mcpToolCall", "server": "cascade", "tool": "device_tap", "arguments": { "x": 1 } } });
        let (kind, payload) = opened(&ask, &options(&[("allow_once", "allow_once")]), Some(&known));
        assert_eq!(kind, CanonicalRequestType::ToolApproval);
        assert_eq!(payload.detail.as_deref(), Some("cascade: device_tap\n{\"x\":1}"));
        assert_eq!(payload.args.unwrap(), json!({ "toolName": "device_tap", "input": { "x": 1 }, "sessionApprovalAvailable": false }));
    }
}
