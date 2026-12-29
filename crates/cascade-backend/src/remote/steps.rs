//! What a screen is told of an agent's steps: a row for each tool call, and what is in it only when a person opens it
//! (docs/CHAT-SYNC.md, "Steps"). Most of a conversation is what tools were given and gave back, and hardly any of it is looked at.
use std::collections::HashMap;

use axum::extract::{Query, State};
use axum::Json;
use serde_json::{json, Map, Value};

use super::listener::{self, SessionTranscript};
use crate::{error::ApiError, AppState};

/// The longest text in a row, which shows one line of it.
const LINE: usize = 200;
/// How much is told at once of why a step failed.
const ERROR: usize = 400;

fn is_step(activity: &Value) -> bool {
    matches!(activity["kind"].as_str(), Some("tool.started" | "tool.updated" | "tool.completed"))
}

fn call(activity: &Value) -> Option<&str> {
    activity["payload"]["data"]["toolCallId"].as_str().filter(|_| is_step(activity))
}

/// A thread's activities with one short row for each tool call, where it began: `tool:{call}`, which changes as it ends.
pub(super) fn rows(activities: Vec<Value>) -> Vec<Value> {
    let mut rows: Vec<Value> = Vec::with_capacity(activities.len());
    let mut calls: HashMap<String, usize> = HashMap::new();
    for activity in activities {
        let Some(call) = call(&activity).map(str::to_owned) else {
            rows.push(activity);
            continue;
        };
        let mut row = row(&call, activity);
        match calls.get(&call) {
            Some(&at) => {
                row["createdAt"] = rows[at]["createdAt"].take();
                rows[at] = row;
            }
            None => {
                calls.insert(call, rows.len());
                rows.push(row);
            }
        }
    }
    rows
}

fn row(call: &str, mut activity: Value) -> Value {
    let mut payload = activity["payload"].take();
    let data = payload["data"].take();
    let mut short = Map::new();
    short.insert("toolCallId".into(), json!(call));
    short.insert("toolName".into(), data["toolName"].clone());
    short.insert("input".into(), about(&data["input"]));
    // There is more to it, by `step`.
    short.insert("more".into(), json!(true));
    if let Some(child) = data.get("receiverThreadId") {
        short.insert("receiverThreadId".into(), child.clone());
    }
    let edits = edits(&data["input"]);
    if !edits.is_empty() {
        short.insert("edits".into(), json!(edits));
    }
    if data["result"]["is_error"] == true || payload["status"] == "failed" {
        short.insert("result".into(), json!({ "is_error": true, "content": clip(&words(&data["result"]["content"]), ERROR) }));
    }
    activity["id"] = json!(format!("tool:{call}"));
    activity["payload"] = json!({ "itemType": payload["itemType"], "status": payload["status"], "data": short });
    if let Some(fields) = activity.as_object_mut() {
        fields.remove("summary");
    }
    activity
}

/// Of what a tool was given, what its row says (`Tool::about` and `Tool::path` of the chat view).
fn about(input: &Value) -> Value {
    let text = |key: &str| input[key].as_str().filter(|text| !text.trim().is_empty());
    let mut short = Map::new();
    for key in ["file_path", "path", "notebook_path", "TargetFile"] {
        if let Some(path) = text(key) {
            short.insert(key.into(), json!(path));
        }
    }
    if let Some(key) = ["description", "command", "cmd", "pattern", "query", "url", "prompt", "subject", "skill"].into_iter().find(|key| !input[*key].is_null()) {
        let said = match &input[key] {
            Value::Array(words) => words.iter().filter_map(Value::as_str).collect::<Vec<_>>().join(" "),
            said => said.as_str().unwrap_or_default().to_owned(),
        };
        short.insert(key.into(), json!(clip(&said, LINE)));
    }
    short.into()
}

/// How many lines each edit added and took out, by file, counted as the chat view counts them (`output::diff`).
fn edits(input: &Value) -> Vec<Value> {
    let path = input["file_path"].as_str().unwrap_or_default();
    let edit = |of: &Value, old: &str, new: &str| {
        let (old, new) = (of[old].as_str().unwrap_or_default(), of[new].as_str().unwrap_or_default());
        let (old, new): (Vec<_>, Vec<_>) = (old.lines().collect(), new.lines().collect());
        let head = old.iter().zip(&new).take_while(|(old, new)| old == new).count();
        let tail = old[head..].iter().rev().zip(new[head..].iter().rev()).take_while(|(old, new)| old == new).count();
        json!({ "path": of["file_path"].as_str().unwrap_or(path), "added": new.len() - head - tail, "removed": old.len() - head - tail })
    };
    match input["edits"].as_array() {
        Some(all) => all.iter().map(|one| edit(one, "old_string", "new_string")).collect(),
        None if input["new_string"].is_string() => vec![edit(input, "old_string", "new_string")],
        None if input["content"].is_string() && !path.is_empty() => vec![edit(input, "", "content")],
        None => Vec::new(),
    }
}

/// A tool's result as text: it is one, or blocks some of which have one.
fn words(content: &Value) -> String {
    match content {
        Value::String(text) => text.clone(),
        Value::Array(blocks) => blocks.iter().filter_map(|block| block["text"].as_str()).collect::<Vec<_>>().join("\n"),
        _ => String::new(),
    }
}

fn clip(text: &str, most: usize) -> String {
    text.trim().chars().take(most).collect()
}

#[derive(serde::Deserialize)]
pub struct Asked {
    task: String,
    /// The tool call's id, as its row has it.
    step: String,
}

/// `GET /api/session-step`: what is in a step, for the one screen that opened it. It is read from the CLI's file, and nothing keeps it.
pub async fn session_step(State(state): State<AppState>, Query(asked): Query<Asked>) -> Result<Json<Value>, ApiError> {
    let mut query = SessionTranscript::latest(&asked.task, None);
    query.step = Some(asked.step.clone());
    let read = listener::transcript(&state, &query).await?;
    step(read, &asked.step).map(Json).ok_or_else(|| ApiError::not_found("No such step"))
}

/// `{status, data}` of a call in what was read, as a thread has them.
pub(super) fn step(mut read: Value, step: &str) -> Option<Value> {
    // The last of a call has what those before it had.
    let found = read["snapshot"]["thread"]["activities"].as_array_mut()?.iter_mut().rev().find(|activity| call(activity) == Some(step))?;
    let payload = &mut found["payload"];
    Some(json!({ "status": payload["status"].take(), "data": payload["data"].take() }))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn activity(call: &str, kind: &str, at: &str, status: &str, data: Value) -> Value {
        let mut data = data;
        data["toolCallId"] = json!(call);
        json!({ "id": format!("tool:{call}:{kind}"), "kind": format!("tool.{kind}"), "createdAt": at, "summary": "Run", "payload": { "itemType": "x", "status": status, "title": "Run", "detail": "long", "data": data } })
    }

    #[test]
    fn a_call_is_one_short_row_that_changes_as_it_ends() {
        let bash = |more: Value| { let mut data = json!({ "toolName": "Bash", "input": { "command": "x".repeat(5000) } }); if !more.is_null() { data["result"] = more } data };
        let begun = activity("a", "started", "1", "inProgress", bash(Value::Null));
        let thought = json!({ "id": "t", "kind": "task.progress", "payload": { "detail": "hm" } });
        let done = activity("a", "completed", "3", "completed", bash(json!({ "content": "y".repeat(5000), "is_error": false })));
        let failed = activity("a", "completed", "3", "failed", bash(json!({ "content": [{ "type": "text", "text": "z".repeat(5000) }], "is_error": true })));

        let runs = rows(vec![begun.clone(), thought.clone()]);
        assert_eq!((&runs[0]["id"], &runs[0]["payload"]["status"], &runs[1]), (&json!("tool:a"), &json!("inProgress"), &thought));
        let over = rows(vec![begun.clone(), thought.clone(), done]);
        assert_eq!(over.len(), 2);
        assert_eq!((&over[0]["id"], &over[0]["createdAt"], &over[0]["kind"], &over[0]["payload"]["status"]), (&json!("tool:a"), &json!("1"), &json!("tool.completed"), &json!("completed")));
        assert!(over[0]["payload"]["data"].get("result").is_none() && over[0].to_string().len() < 600);
        let over = rows(vec![begun, failed]);
        assert_eq!(over[0]["payload"]["data"]["result"]["content"].as_str().unwrap().len(), ERROR);
    }

    #[test]
    fn a_row_says_what_it_is_about_and_what_it_changed() {
        let of = |input: Value| rows(vec![activity("a", "started", "1", "inProgress", json!({ "toolName": "T", "input": input }))]).remove(0)["payload"]["data"].take();
        assert_eq!(of(json!({ "command": "ls", "description": "List" }))["input"], json!({ "description": "List" }));
        assert_eq!(of(json!({ "cmd": ["git", "push"] }))["input"], json!({ "cmd": "git push" }));
        let edit = of(json!({ "file_path": "/a", "old_string": "one\ntwo\nthree", "new_string": "one\n2\n2b\nthree" }));
        assert_eq!((&edit["input"], &edit["edits"]), (&json!({ "file_path": "/a" }), &json!([{ "path": "/a", "added": 2, "removed": 1 }])));
        assert_eq!(of(json!({ "file_path": "/a", "content": "x\ny" }))["edits"], json!([{ "path": "/a", "added": 2, "removed": 0 }]));
        let many = of(json!({ "file_path": "/a", "edits": [{ "old_string": "x", "new_string": "" }, { "file_path": "/b", "old_string": "", "new_string": "y" }] }));
        assert_eq!(many["edits"], json!([{ "path": "/a", "added": 0, "removed": 1 }, { "path": "/b", "added": 1, "removed": 0 }]));
        assert!(of(json!({ "odd": 1 })).get("edits").is_none());
    }
}
