//! `session/update`, as the runtime events the engine reads. A tool's row carries the data today's
//! Codex driver gives it (`data.item`, in Codex's own names), so nothing past here knows which
//! driver ran the chat.

use std::collections::{HashMap, HashSet};

use serde_json::{json, Value};

use crate::contracts::provider_runtime::*;

/// How much of a command's output is kept for its row, which shows far less.
const OUTPUT_KEPT: usize = 256 * 1024;
/// Codex's automatic reviews of its own calls, which `codex-acp` reports as calls.
const REVIEW: &str = "guardian_assessment:";
/// Its question whether to build the plan it made, which the driver answers.
const PLAN_REVIEW: &str = "plan-review:";

/// An event, and the item it is about.
pub type Told = (Option<String>, ProviderRuntimeEventBody);

#[derive(Default)]
pub struct AcpEvents {
    /// The message or thought being said.
    said: Option<Said>,
    calls: HashMap<String, Call>,
    /// The ids messages have had, which a later one may not take again.
    used: HashSet<String>,
    /// The last model call's tokens (`token_usage`), for the context's size that follows it.
    tokens: Value,
    /// The plan written in plan mode, as last told.
    plan: Option<String>,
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
    /// What a call's row holds so far, for the approval that names it.
    pub fn call(&self, id: &str) -> Option<&Value> {
        self.calls.get(id).map(|call| &call.data)
    }

    pub fn read(&mut self, update: &Value) -> Vec<Told> {
        let mut told = Vec::new();
        match update["sessionUpdate"].as_str().unwrap_or_default() {
            kind @ ("agent_message_chunk" | "agent_thought_chunk") => {
                if let Some(delta) = text(&update["content"]["text"]) {
                    self.say(kind == "agent_thought_chunk", update["messageId"].as_str(), delta, &mut told);
                }
            }
            "tool_call" => self.start_call(update, &mut told),
            "tool_call_update" => self.update_call(update, &mut told),
            "plan_update" if update["plan"]["type"] == "markdown" => self.plan = text(&update["plan"]["content"]).map(str::to_owned),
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
            let payload = said.payload(RuntimeItemStatus::Completed, Some(said.text.clone()));
            told.push((Some(said.id), ProviderRuntimeEventBody::ItemCompleted(payload)));
        }
    }

    /// The plan its turn ended with.
    pub fn take_plan(&mut self) -> Option<Told> {
        let plan_markdown = self.plan.take()?;
        Some((None, ProviderRuntimeEventBody::TurnProposedCompleted(TurnProposedCompletedPayload { plan_markdown })))
    }

    /// The calls a turn cut short left open.
    pub fn end_calls(&mut self, told: &mut Vec<Told>) {
        for (id, mut call) in self.calls.drain() {
            if let Some(item) = call.data.get_mut("item").and_then(Value::as_object_mut) {
                item.insert("status".into(), json!("failed"));
            }
            told.push((Some(id), ProviderRuntimeEventBody::ItemCompleted(call.payload(RuntimeItemStatus::Failed))));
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
