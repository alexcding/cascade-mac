//! `POST /api/session-sync`: a session as every screen that shows it has it (docs/CHAT-SYNC.md), its agent, what it asks and
//! the latest page of its conversation. The screens of this Mac and of a paired device ask the same way, and are answered
//! from one `cascade_sync::Owner` for the session: however many look, its files are looked at once.
//!
//! It is kept in a file for each session, `<data>/chats/<session>.loro`, so a screen that has all of it is sent nothing when the app
//! starts again. What a person opened in a step (`session_step`) is in neither.
//!
//! The draft is not in it yet: the app has that (`dictation`).
use std::{
    collections::HashMap,
    path::{Path, PathBuf},
    sync::Arc,
    time::{Duration, Instant},
};

use axum::{
    body::Bytes,
    extract::{Query, State},
    http::StatusCode,
    response::{IntoResponse, Response},
    Json,
};
use base64::{engine::general_purpose::STANDARD, Engine};
use cascade_sync::Owner;
use serde_json::{json, Map, Value};

use super::listener::{self, SessionTranscript, GLANCE, HOLD};
use crate::{error::ApiError, AppState};

/// The latest page (docs/CHAT-SYNC.md, "Pages"): no more items than this, and no longer than this but for one alone.
const ITEMS: usize = 50;
const SIZE: usize = 1024 * 1024;
/// How long a session nobody asks for is kept, for one who is back soon.
const KEPT: Duration = Duration::from_secs(60);

/// The sessions somebody looks at. A short lock: each is read under its own.
#[derive(Default)]
pub(super) struct Sessions(std::sync::Mutex<HashMap<String, Session>>);

struct Session {
    asked: Instant,
    kept: Arc<tokio::sync::Mutex<Kept>>,
}

impl Sessions {
    fn of(&self, data: &Path, task: &str) -> Arc<tokio::sync::Mutex<Kept>> {
        let mut sessions = self.0.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        sessions.retain(|_, session| Arc::strong_count(&session.kept) > 1 || session.asked.elapsed() < KEPT);
        let session = sessions.entry(task.to_owned()).or_insert_with(|| Session { asked: Instant::now(), kept: Arc::new(tokio::sync::Mutex::new(Kept::new(file(data, task)))) });
        session.asked = Instant::now();
        session.kept.clone()
    }

    fn drop(&self, task: &str) {
        self.0.lock().unwrap_or_else(|poisoned| poisoned.into_inner()).remove(task);
    }

    /// Of a session that was removed, once whoever is at it is done.
    pub(super) async fn forget(&self, data: &Path, task: &str) {
        let kept = self.of(data, task);
        let mut kept = kept.lock().await;
        if let Some(file) = kept.file.take() {
            let _ = tokio::task::spawn_blocking(move || std::fs::remove_file(file)).await;
        }
        self.drop(task);
    }
}

/// Where a session is kept. An id that is no plain name has no file.
fn file(data: &Path, task: &str) -> Option<PathBuf> {
    let plain = !task.is_empty() && task.len() <= 100 && task.bytes().all(|byte| byte.is_ascii_alphanumeric() || byte == b'-' || byte == b'_');
    plain.then(|| data.join("chats").join(format!("{task}.loro")))
}

pub(super) struct Kept {
    owner: Owner,
    file: Option<PathBuf>,
    /// The file was looked for: that is done with the first look, not under the short lock.
    opened: bool,
    /// Of the conversation as it was read last.
    revision: String,
    looked: Option<Instant>,
    thread: Value,
    asks: Value,
}

impl Kept {
    pub(super) fn new(file: Option<PathBuf>) -> Self {
        Self { owner: Owner::new(""), opened: file.is_none(), file, revision: String::new(), looked: None, thread: Value::Null, asks: json!([]) }
    }

    #[cfg(test)]
    pub(super) fn owner(&mut self) -> &mut Owner {
        &mut self.owner
    }

    /// Goes on from its file, if there is one that can be read.
    pub(super) async fn open(&mut self) {
        if std::mem::replace(&mut self.opened, true) {
            return;
        }
        let file = self.file.clone();
        if let Ok(Some(owner)) = tokio::task::spawn_blocking(move || Owner::open(&std::fs::read(file?).ok()?)).await {
            self.owner = owner;
        }
    }

    pub(super) async fn save(&self) {
        let Some(file) = self.file.clone() else { return };
        let saved = self.owner.save();
        // Without its file a session is only sent whole again.
        if let Ok(Err(error)) = tokio::task::spawn_blocking(move || cascade_sync::file::write(&file, &saved)).await {
            tracing::warn!(%error, "chat: a session was not kept");
        }
    }

    pub(super) fn revision(&self) -> Option<String> {
        Some(self.revision.clone()).filter(|revision| !revision.is_empty())
    }

    /// What a read of the conversation gave (`listener::transcript`), and what the app says of its agent.
    /// Whether that changed anything.
    pub(super) fn show(&mut self, mut read: Value, agent: Value) -> bool {
        let mut changed = false;
        // Without one it is as it was, or there is no conversation yet.
        if let Some(snapshot) = read.get_mut("snapshot") {
            let mut thread = snapshot["thread"].take();
            let mut page = items(&mut thread);
            let all = page.len();
            let mut size = 0;
            let kept = page.iter().rev().take(ITEMS).enumerate().take_while(|(at, item)| {
                size += item.to_string().len();
                *at == 0 || size <= SIZE
            });
            page.drain(..all - kept.count());
            if thread.is_object() {
                thread["earlier"] = json!(read["earlier"] == true || read["partial"] == true || page.len() < all);
            }
            self.thread = thread;
            changed |= self.owner.set_log(page);
        }
        if let Some(asks) = read.get_mut("asks") {
            self.asks = asks.take();
        }
        self.revision = read["revision"].as_str().unwrap_or_default().to_owned();
        let mut state = Map::new();
        state.insert("agent".into(), agent);
        state.insert("asks".into(), self.asks.clone());
        state.insert("thread".into(), self.thread.clone());
        self.owner.set_state(state) | changed
    }
}

/// A thread's messages and activities, taken out of it, in the order they came, each with `of`, which of the two it is.
/// An activity's number is left out: it is its place in what was read, which begins elsewhere with each message of the person's.
fn items(thread: &mut Value) -> Vec<Value> {
    let mut take = |key: &str| match thread.get_mut(key).map(Value::take) {
        Some(Value::Array(items)) => items,
        _ => Vec::new(),
    };
    let (messages, activities) = (take("messages"), crate::chat::steps::rows(take("activities")));
    let mut items = Vec::with_capacity(messages.len() + activities.len());
    let (mut messages, mut activities) = (messages.into_iter().rev().peekable(), activities.into_iter().rev().peekable());
    loop {
        let message = match (messages.peek(), activities.peek()) {
            (Some(message), Some(activity)) => message["createdAt"].as_str() > activity["createdAt"].as_str(),
            (message, _) => message.is_some(),
        };
        let Some(mut item) = (if message { messages.next() } else { activities.next() }) else { break };
        item["of"] = json!(if message { "message" } else { "activity" });
        if let Some(fields) = item.as_object_mut() {
            fields.remove("sequence");
        }
        items.push(item);
    }
    items.reverse();
    items
}

#[derive(serde::Deserialize)]
pub struct Older {
    task: String,
    /// The cursor of the page before, as the one after it told, or nothing at first (`cascade_sync::Client::older`).
    #[serde(default)]
    before: String,
}

/// `GET /api/session-page`: one older page, for the one screen that reads there (`cascade_sync::Client::take_page`). It is read from the
/// CLI's file, and nothing keeps it.
pub async fn session_page(State(state): State<AppState>, Query(Older { task, before }): Query<Older>) -> Result<Json<Value>, ApiError> {
    let mut query = SessionTranscript::latest(&task, None);
    query.before = Some(before);
    listener::transcript(&state, &query).await.map(|read| Json(older(read)))
}

pub(super) fn older(mut read: Value) -> Value {
    if read["before"].as_str().is_none() {
        return json!({ "gone": true });
    }
    let items = items(&mut read["snapshot"]["thread"]);
    json!({ "items": items, "before": read["before"], "earlier": read["earlier"] })
}

#[derive(serde::Deserialize)]
pub struct Asked {
    task: String,
    /// Seconds to wait for something new.
    #[serde(default)]
    wait: Option<u64>,
}

#[derive(serde::Deserialize)]
pub struct Have {
    /// `cascade_sync::Client::have`, as base64: nothing at first.
    #[serde(default)]
    have: String,
}

/// What the screen lacks, for its `cascade_sync::Client::take`, once there is something; or no content after `wait`.
pub async fn session_sync(State(state): State<AppState>, Query(asked): Query<Asked>, Json(Have { have }): Json<Have>) -> Result<Response, ApiError> {
    let have = STANDARD.decode(have).map_err(|_| ApiError::bad_request("have is not base64"))?;
    let until = tokio::time::Instant::now() + Duration::from_secs(asked.wait.unwrap_or(0).min(HOLD));
    let kept = state.remote.sessions.of(&state.db.data_dir, &asked.task);
    loop {
        {
            let mut kept = kept.lock().await;
            // Others may have looked just now.
            if kept.looked.is_none_or(|looked| looked.elapsed() >= GLANCE) {
                if let Err(gone) = look(&state, &asked.task, &mut kept).await {
                    state.remote.sessions.drop(&asked.task);
                    return Err(gone);
                }
            }
            if let Some(answer) = kept.owner.answer(&have) {
                return Ok(Bytes::from(answer).into_response());
            }
        }
        if tokio::time::Instant::now() + GLANCE > until {
            return Ok(StatusCode::NO_CONTENT.into_response());
        }
        tokio::time::sleep(GLANCE).await;
    }
}

async fn look(state: &AppState, task: &str, kept: &mut Kept) -> Result<(), ApiError> {
    kept.open().await;
    let read = listener::transcript(state, &SessionTranscript::latest(task, kept.revision())).await?;
    let told = state.remote.statuses.lock().unwrap_or_else(|poisoned| poisoned.into_inner()).sessions.get(task).cloned().unwrap_or_default();
    let agent = ["live", "busy", "needsInput"].into_iter().map(|key| (key.to_owned(), json!(told[key] == true))).collect::<Map<_, _>>();
    let changed = kept.show(read, agent.into());
    kept.looked = Some(Instant::now());
    // Before it is told, so what a screen has is in the file.
    if changed {
        kept.save().await;
    }
    Ok(())
}

#[derive(serde::Deserialize)]
pub struct AskedStep {
    task: String,
    /// The tool call's id, as its row has it.
    step: String,
}

/// `GET /api/session-step`: what is in a step, `{status, data}`, for the one screen that opened it. It is read from the CLI's file, and
/// nothing keeps it.
pub async fn session_step(State(state): State<AppState>, Query(asked): Query<AskedStep>) -> Result<Json<Value>, ApiError> {
    let mut query = SessionTranscript::latest(&asked.task, None);
    query.step = Some(asked.step);
    let step = listener::transcript(&state, &query).await?;
    if step["data"].is_object() { Ok(Json(step)) } else { Err(ApiError::not_found("No such step")) }
}
