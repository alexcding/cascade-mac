//! `session/update`, as the runtime events the engine reads. A tool's row carries the data today's
//! driver of the same agent gives it (Codex's `data.item`, in its own names; Claude's tool, input and
//! result), so nothing past here knows which driver ran the chat.

use std::collections::{HashMap, HashSet};

use serde_json::{json, Map, Value};

use super::{claude, AcpAgent};
use crate::{
    agent_gateway::{parse_turn_plan_steps, CLAUDE_UPDATE_PLAN_TOOL_NAME},
    contracts::provider_runtime::*,
    provider::claude::adapter::{
        classify_tool_item_type, extract_proposed_plan_markdown, extract_text_content, is_client_surfaced_claude_tool, subagent_receiver_data,
        summarize_tool_request, title_for_tool, tool_result_stream_kind,
    },
};

/// How much of a command's output is kept for its row, which shows far less.
const OUTPUT_KEPT: usize = 256 * 1024;
/// Codex's automatic reviews of its own calls, which `codex-acp` reports as calls.
const REVIEW: &str = "guardian_assessment:";
/// Its question whether to build the plan it made, which the driver answers.
const PLAN_REVIEW: &str = "plan-review:";

/// An event, and the item it is about.
pub type Told = (Option<String>, ProviderRuntimeEventBody);

pub struct AcpEvents {
    agent: AcpAgent,
    /// The message or thought being said.
    said: Option<Said>,
    calls: HashMap<String, Call>,
    /// The ids messages have had, which a later one may not take again.
    used: HashSet<String>,
    /// The last model call's tokens (`token_usage`), for the context's size that follows it.
    tokens: Value,
    /// The plan written in plan mode, as last told.
    plan: Option<String>,
    /// Whether the turn at work only plans, and may then give its plan in a message's tags (Claude's).
    pub planning: bool,
    /// Claude was told to wake by itself later, which its own process counts down to.
    pub wakes: bool,
}

struct Said {
    id: String,
    /// The agent's own id, which says where one message ends and the next begins.
    message: Option<String>,
    thought: bool,
    text: String,
}

struct Call {
    item: CanonicalItemType,
    title: String,
    detail: Option<String>,
    data: Value,
    output: String,
}

impl Said {
    fn item(&self) -> CanonicalItemType {
        if self.thought { CanonicalItemType::Reasoning } else { CanonicalItemType::AssistantMessage }
    }

    fn payload(&self, status: RuntimeItemStatus, detail: Option<String>) -> ItemLifecyclePayload {
        ItemLifecyclePayload {
            async_questions: None,
            item_type: self.item(),
            status: Some(status),
            title: Some(if self.thought { "Reasoning" } else { "Assistant message" }.into()),
            detail,
            data: None,
        }
    }
}

impl Call {
    fn payload(&self, status: RuntimeItemStatus) -> ItemLifecyclePayload {
        ItemLifecyclePayload {
            async_questions: None,
            item_type: self.item,
            status: Some(status),
            title: Some(self.title.clone()),
            detail: self.detail.clone(),
            data: Some(self.data.clone()),
        }
    }
}

fn text(value: &Value) -> Option<&str> {
    value.as_str().filter(|text| !text.is_empty())
}

/// A call of Claude's, as today's driver tells it.
fn read_claude_call(id: &str, tool: &str, call: &Value) -> Call {
    if tool == claude::COMPACT {
        return Call {
            item: CanonicalItemType::ContextCompaction,
            title: "Context compaction".into(),
            detail: Some("Compacting context".into()),
            data: json!({ "toolCallId": id }),
            output: String::new(),
        };
    }
    let input = call["rawInput"].as_object().cloned().unwrap_or_default();
    let item = classify_tool_item_type(tool);
    let detail = Some(summarize_tool_request(tool, &input, None));
    let mut data = Map::new();
    if item == CanonicalItemType::CollabAgentToolCall {
        data = subagent_receiver_data(id, &input);
    }
    for (name, value) in [("toolCallId", json!(id)), ("callId", json!(id)), ("toolName", json!(tool)), ("input", Value::Object(input))] {
        data.insert(name.into(), value);
    }
    Call { item, title: title_for_tool(item).into(), detail, data: Value::Object(data), output: String::new() }
}

/// The row of a subagent of Claude's, under the call that started it. One that needed no leave is not
/// told as a call.
pub fn claude_subagent(id: &str, input: Map<String, Value>) -> ItemLifecyclePayload {
    read_claude_call(id, "Agent", &json!({ "rawInput": input })).payload(RuntimeItemStatus::Completed)
}

/// What Claude Code says beside its own words, as today's driver tells it.
fn notice(update: &Value) -> Option<ProviderRuntimeEventBody> {
    let title = text(&update["title"])?;
    if update["severity"] == "info" || title.to_lowercase().starts_with("stop says:") {
        return None;
    }
    let message = text(&update["description"]).map_or_else(|| title.to_owned(), |more| format!("{title}: {more}"));
    Some(ProviderRuntimeEventBody::RuntimeWarning(RuntimeWarningPayload { message, detail: None }))
}

/// A call's row from what the agent says of it (`tool_call`, or all its updates put together).
fn read_call(id: &str, call: &Value) -> Call {
    let input = &call["rawInput"];
    let title = text(&call["title"]).unwrap_or("Tool call");
    let paths: Vec<&str> = call["locations"].as_array().into_iter().flatten().filter_map(|at| at["path"].as_str()).collect();
    let row = |item, title: &str, detail: Option<&str>, data: Value| Call {
        item,
        title: title.into(),
        detail: detail.map(str::to_owned),
        data,
        output: String::new(),
    };
    if let Some(command) = text(&input["command"]) {
        let item = json!({ "type": "commandExecution", "id": id, "command": command, "cwd": input["cwd"], "status": "inProgress" });
        return row(CanonicalItemType::CommandExecution, "Ran command", Some(command), json!({ "toolCallId": id, "item": item }));
    }
    if let (Some(server), Some(tool)) = (text(&input["server"]), text(&input["tool"])) {
        let item = json!({ "type": "mcpToolCall", "id": id, "server": server, "tool": tool, "arguments": input["arguments"], "status": "inProgress" });
        let data = json!({ "toolCallId": id, "toolName": format!("mcp__{server}__{tool}"), "input": input["arguments"], "item": item });
        return row(CanonicalItemType::McpToolCall, tool, None, data);
    }
    if input["type"] == "webSearch" {
        let item = json!({ "type": "webSearch", "id": id, "query": input["query"], "action": input["action"] });
        return row(CanonicalItemType::WebSearch, "Web search", Some(title), json!({ "toolCallId": id, "input": { "query": input["query"] }, "item": item }));
    }
    if input["receiverThreadIds"].is_array() {
        // What Codex does with its subagents, one named only when it is about that one.
        let mut data = json!({ "toolCallId": id, "toolName": title, "input": {} });
        if let Some(prompt) = text(&input["prompt"]) {
            data["input"] = json!({ "prompt": prompt });
        }
        if input["receiverThreadIds"][0].is_string() {
            data["item"] = json!({ "type": "collabAgentToolCall", "id": id, "receiverThreadIds": input["receiverThreadIds"], "prompt": input["prompt"] });
        }
        return row(CanonicalItemType::CollabAgentToolCall, title, None, data);
    }
    match call["kind"].as_str() {
        Some("think") if title == "Compact conversation" => {
            row(CanonicalItemType::ContextCompaction, "Context compaction", Some("Compacting context"), json!({ "toolCallId": id }))
        }
        Some("edit" | "delete" | "move") => {
            let diffs = || call["content"].as_array().into_iter().flatten().filter(|part| part["type"] == "diff");
            let changes: Vec<Value> = paths.iter().map(|path| {
                let kind = diffs().find(|diff| diff["path"] == *path).and_then(|diff| text(&diff["_meta"]["kind"])).unwrap_or("update");
                json!({ "path": path, "kind": { "type": kind } })
            }).collect();
            let edits: Vec<Value> = diffs()
                .map(|diff| json!({ "file_path": diff["path"], "old_string": diff["oldText"].as_str().unwrap_or_default(), "new_string": diff["newText"] }))
                .collect();
            let item = json!({ "type": "fileChange", "id": id, "changes": changes, "status": "inProgress" });
            let mut data = json!({ "toolCallId": id, "item": item });
            if !edits.is_empty() {
                data["input"] = json!({ "file_path": paths.first(), "edits": edits });
            }
            let all = paths.join("\n");
            row(CanonicalItemType::FileChange, "File change", Some(all.as_str()).filter(|all| !all.is_empty()), data)
        }
        // A command Codex knows to only read: the adapter says what it reads, not the command.
        Some(kind @ ("read" | "search")) => {
            let (tool, input) = match (kind, paths.first()) {
                ("search", _) => ("search", json!({ "query": title.strip_prefix("Search for ").unwrap_or(title) })),
                (_, Some(path)) => ("read_file", json!({ "path": path })),
                _ => ("list_dir", json!({ "path": title.split('\'').nth(1).unwrap_or_default() })),
            };
            row(CanonicalItemType::DynamicToolCall, title, Some(title), json!({ "toolCallId": id, "toolName": tool, "input": input }))
        }
        _ => row(CanonicalItemType::DynamicToolCall, title, None, json!({ "toolCallId": id, "toolName": title, "input": input })),
    }
}

impl AcpEvents {
    pub fn new(agent: AcpAgent) -> Self {
        Self { agent, said: None, calls: HashMap::new(), used: HashSet::new(), tokens: Value::Null, plan: None, planning: false, wakes: false }
    }

    /// What a call's row holds so far, for the approval that names it.
    pub fn call(&self, id: &str) -> Option<&Value> {
        self.calls.get(id).map(|call| &call.data)
    }

    pub fn read(&mut self, update: &Value) -> Vec<Told> {
        let mut told = Vec::new();
        match update["sessionUpdate"].as_str().unwrap_or_default() {
            "notice" => told.extend(notice(update).map(|notice| (None, notice))),
            kind @ ("agent_message_chunk" | "agent_thought_chunk") => {
                if let Some(delta) = text(&update["content"]["text"]) {
                    self.say(kind == "agent_thought_chunk", update["messageId"].as_str(), delta, &mut told);
                }
            }
            "tool_call" if self.agent == AcpAgent::Claude => self.start_claude_call(update, &mut told),
            "tool_call_update" if self.agent == AcpAgent::Claude => self.update_claude_call(update, &mut told),
            "tool_call" => self.start_call(update, &mut told),
            "tool_call_update" => self.update_call(update, &mut told),
            // Claude's is taken from its request to have it approved.
            "plan_update" if update["plan"]["type"] == "markdown" && self.agent == AcpAgent::Codex => self.plan = text(&update["plan"]["content"]).map(str::to_owned),
            "plan_update" if update["plan"]["type"] == "items" => {
                let tasks = update["plan"]["entries"].as_array().into_iter().flatten().filter_map(|entry| {
                    let status = match entry["status"].as_str() {
                        Some("completed") => RuntimeTaskStatus::Completed,
                        Some("in_progress") => RuntimeTaskStatus::InProgress,
                        _ => RuntimeTaskStatus::Pending,
                    };
                    let task = entry["content"].as_str()?.trim();
                    (!task.is_empty()).then(|| RuntimeTaskListItem { task: task.to_owned(), status })
                });
                told.push((None, ProviderRuntimeEventBody::TurnTasksUpdated(TurnTasksUpdatedPayload { explanation: None, tasks: tasks.collect() })));
            }
            "token_usage" => self.tokens = update["usage"].clone(),
            "usage_update" => told.extend(self.context(update)),
            _ => {}
        }
        told
    }

    fn say(&mut self, thought: bool, message: Option<&str>, delta: &str, told: &mut Vec<Told>) {
        if self.said.as_ref().is_some_and(|said| said.thought != thought || said.message.as_deref() != message) {
            self.end_said(told);
        }
        let used = &mut self.used;
        let said = self.said.get_or_insert_with(|| {
            let id = message.filter(|id| !used.contains(*id)).map(str::to_owned).unwrap_or_else(|| uuid::Uuid::new_v4().to_string());
            used.insert(id.clone());
            let said = Said { id, message: message.map(str::to_owned), thought, text: String::new() };
            told.push((Some(said.id.clone()), ProviderRuntimeEventBody::ItemStarted(said.payload(RuntimeItemStatus::InProgress, None))));
            said
        });
        said.text.push_str(delta);
        let stream_kind = if thought { RuntimeContentStreamKind::ReasoningSummaryText } else { RuntimeContentStreamKind::AssistantText };
        let delta = ContentDeltaPayload { stream_kind, delta: delta.to_owned(), content_index: None, summary_index: None };
        told.push((Some(said.id.clone()), ProviderRuntimeEventBody::ContentDelta(delta)));
    }

    /// ACP does not say when a message ends: the next thing said or done does.
    pub fn end_said(&mut self, told: &mut Vec<Told>) {
        if let Some(said) = self.said.take() {
            if let Some(plan) = extract_proposed_plan_markdown(&said.text).filter(|_| self.planning && !said.thought) {
                self.plan = Some(plan);
            }
            let payload = said.payload(RuntimeItemStatus::Completed, Some(said.text.clone()));
            told.push((Some(said.id), ProviderRuntimeEventBody::ItemCompleted(payload)));
        }
    }

    pub fn set_plan(&mut self, plan: &str) {
        self.plan = Some(plan.to_owned());
    }

    pub fn has_plan(&self) -> bool {
        self.plan.is_some()
    }

    /// The plan its turn ended with.
    pub fn take_plan(&mut self) -> Option<Told> {
        let plan_markdown = self.plan.take()?;
        Some((None, ProviderRuntimeEventBody::TurnProposedCompleted(TurnProposedCompletedPayload { plan_markdown })))
    }

    /// The calls a turn cut short left open.
    /// Whether something it was told to do still runs.
    pub fn has_calls(&self) -> bool {
        !self.calls.is_empty()
    }

    pub fn end_calls(&mut self, told: &mut Vec<Told>) {
        for (id, mut call) in self.calls.drain() {
            if let Some(item) = call.data.get_mut("item").and_then(Value::as_object_mut) {
                item.insert("status".into(), json!("failed"));
            }
            told.push((Some(id), ProviderRuntimeEventBody::ItemCompleted(call.payload(RuntimeItemStatus::Failed))));
        }
    }

    fn start_claude_call(&mut self, update: &Value, told: &mut Vec<Told>) {
        let (Some(id), Some(tool)) = (text(&update["toolCallId"]), claude::tool(update)) else { return };
        // Asked of the person in ways of their own.
        if is_client_surfaced_claude_tool(tool) {
            return;
        }
        self.end_said(told);
        let call = read_claude_call(id, tool, update);
        told.push((Some(id.to_owned()), ProviderRuntimeEventBody::ItemStarted(call.payload(RuntimeItemStatus::InProgress))));
        self.calls.insert(id.to_owned(), call);
        if matches!(update["status"].as_str(), Some("completed" | "failed")) {
            self.update_claude_call(update, told);
        }
    }

    /// What Claude asks of a tool is told once it has written it. More may be said of a call that is
    /// over, which is passed by.
    fn update_claude_call(&mut self, update: &Value, told: &mut Vec<Told>) {
        let Some(id) = text(&update["toolCallId"]) else { return };
        let Some(call) = self.calls.get_mut(id) else { return };
        let item = || Some(id.to_owned());
        let tool = call.data["toolName"].as_str().map(str::to_owned);
        if let (Some(tool), Some(input)) = (&tool, update["rawInput"].as_object()) {
            if call.data["input"] != update["rawInput"] && !input.is_empty() {
                *call = read_claude_call(id, tool, update);
                told.push((item(), ProviderRuntimeEventBody::ItemUpdated(call.payload(RuntimeItemStatus::InProgress))));
            }
        }
        let status = match update["status"].as_str() {
            Some("completed") => RuntimeItemStatus::Completed,
            Some("failed") => RuntimeItemStatus::Failed,
            _ => return,
        };
        let mut call = self.calls.remove(id).expect("just found");
        let failed = status == RuntimeItemStatus::Failed;
        let result = if update["rawOutput"].is_null() { &update["content"] } else { &update["rawOutput"] };
        let Some(tool) = tool else {
            call.detail = None;
            return told.push((item(), ProviderRuntimeEventBody::ItemCompleted(call.payload(status))));
        };
        self.wakes |= !failed && matches!(tool.as_str(), "ScheduleWakeup" | "CronCreate");
        call.data["result"] = json!({ "type": "tool_result", "tool_use_id": id, "content": result, "is_error": failed });
        let output = extract_text_content(result);
        if let Some(stream_kind) = tool_result_stream_kind(call.item).filter(|_| !output.is_empty()) {
            let delta = ContentDeltaPayload { stream_kind, delta: output, content_index: None, summary_index: None };
            told.push((item(), ProviderRuntimeEventBody::ContentDelta(delta)));
        }
        told.push((item(), ProviderRuntimeEventBody::ItemCompleted(call.payload(status))));
        // Shown once it was taken, so one refused never is.
        if tool == CLAUDE_UPDATE_PLAN_TOOL_NAME && !failed {
            if let Some(tasks) = parse_turn_plan_steps(&call.data["input"]).ok().filter(|tasks| !tasks.is_empty()) {
                told.push((None, ProviderRuntimeEventBody::TurnTasksUpdated(TurnTasksUpdatedPayload { explanation: None, tasks })));
            }
        }
    }

    fn start_call(&mut self, update: &Value, told: &mut Vec<Told>) {
        let Some(id) = text(&update["toolCallId"]).filter(|id| !id.starts_with(REVIEW)) else { return };
        self.end_said(told);
        let call = read_call(id, update);
        told.push((Some(id.to_owned()), ProviderRuntimeEventBody::ItemStarted(call.payload(RuntimeItemStatus::InProgress))));
        self.calls.insert(id.to_owned(), call);
        // One told whole, already over.
        if matches!(update["status"].as_str(), Some("completed" | "failed")) {
            self.update_call(update, told);
        }
    }

    fn update_call(&mut self, update: &Value, told: &mut Vec<Told>) {
        let Some(id) = text(&update["toolCallId"]) else { return };
        if id.starts_with(REVIEW) {
            // As today's driver: only a review that stopped a call is told of.
            let review = &update["rawOutput"]["review"];
            if matches!(review["status"].as_str(), Some("denied" | "aborted")) {
                let message = text(&review["rationale"]).unwrap_or("Codex's automatic review stopped a call.").to_owned();
                told.push((None, ProviderRuntimeEventBody::RuntimeWarning(RuntimeWarningPayload { message, detail: None })));
            }
            return;
        }
        if id.starts_with(PLAN_REVIEW) {
            return;
        }
        if !self.calls.contains_key(id) {
            // Never told to start (a conversation taken up in the middle of it).
            self.calls.insert(id.to_owned(), read_call(id, update));
        }
        let Some(call) = self.calls.get_mut(id) else { return };
        let ended = match update["status"].as_str() {
            Some("completed") => Some(RuntimeItemStatus::Completed),
            Some("failed") => Some(RuntimeItemStatus::Failed),
            _ => None,
        };
        if let Some(delta) = text(&update["_meta"]["terminal_output_delta"]["data"]) {
            if call.output.len() < OUTPUT_KEPT {
                call.output.push_str(delta);
            }
            if ended.is_none() && call.item == CanonicalItemType::CommandExecution {
                let delta = ContentDeltaPayload {
                    stream_kind: RuntimeContentStreamKind::CommandOutput,
                    delta: delta.to_owned(),
                    content_index: None,
                    summary_index: None,
                };
                told.push((Some(id.to_owned()), ProviderRuntimeEventBody::ContentDelta(delta)));
            }
        }
        let Some(status) = ended else { return };
        let mut call = self.calls.remove(id).expect("just found");
        // The end brings the output whole when some of it was never streamed.
        let whole: Vec<&str> = update["content"].as_array().into_iter().flatten().filter_map(|part| part["content"]["text"].as_str()).collect();
        let output = if whole.is_empty() { std::mem::take(&mut call.output) } else { whole.join("\n") };
        let item = &mut call.data["item"];
        if item.is_object() {
            item["status"] = json!(if status == RuntimeItemStatus::Failed { "failed" } else { "completed" });
        }
        if call.item == CanonicalItemType::ContextCompaction {
            call.detail = None;
        }
        match call.item {
            CanonicalItemType::CommandExecution => {
                item["exitCode"] = update["_meta"]["terminal_exit"]["exit_code"].clone();
                item["aggregatedOutput"] = json!(output);
            }
            CanonicalItemType::McpToolCall => {
                let result = &update["rawOutput"];
                item["result"] = result["result"].clone();
                item["error"] = result["error"].clone();
                call.data["result"] = if result["error"].is_null() { result["result"].clone() } else { result["error"]["message"].clone() };
            }
            CanonicalItemType::DynamicToolCall => {
                call.data["result"] = match (output.is_empty(), &update["rawOutput"]) {
                    (false, _) => json!(output),
                    (true, raw) => raw.clone(),
                };
            }
            _ => {}
        }
        told.push((Some(id.to_owned()), ProviderRuntimeEventBody::ItemCompleted(call.payload(status))));
    }

    /// How full the context is. No totals for the conversation: the agent counts from when it was
    /// started, and today's driver from the conversation's beginning.
    fn context(&self, update: &Value) -> Option<Told> {
        let used_tokens = update["used"].as_u64().filter(|used| *used > 0)?;
        let of = |key: &str| self.tokens[key].as_u64();
        let usage = ThreadTokenUsageSnapshot {
            cumulative_usage: None,
            used_tokens,
            used_percent: None,
            total_processed_tokens: None,
            token_accounting_version: None,
            max_tokens: update["size"].as_u64(),
            input_tokens: of("inputTokens"),
            cached_input_tokens: of("cachedReadTokens"),
            output_tokens: of("outputTokens"),
            reasoning_output_tokens: of("thoughtTokens"),
            last_used_tokens: Some(used_tokens),
            last_input_tokens: of("inputTokens"),
            last_cached_input_tokens: of("cachedReadTokens"),
            last_output_tokens: of("outputTokens"),
            last_reasoning_output_tokens: of("thoughtTokens"),
            tool_uses: None,
            duration_ms: None,
            compacts_automatically: Some(true),
        };
        Some((None, ProviderRuntimeEventBody::ThreadTokenUsageUpdated(ThreadTokenUsageUpdatedPayload { usage })))
    }
}
