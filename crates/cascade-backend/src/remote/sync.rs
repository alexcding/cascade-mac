//! `POST /api/session-sync`: a session as every screen that shows it has it (docs/CHAT-SYNC.md), its agent, what it asks and
//! the latest page of its conversation. The screens of this Mac and of a paired device ask the same way, and are answered
//! from one `cascade_sync::Owner` for the session: however many look, its files are looked at once.
//!
//! It is kept in a file for each session, `<data>/chats/<session>.loro`, so a screen that has all of it is sent nothing when the app
//! starts again. What a person opened in a step (`session_step`) is in neither.
//!
//! What is written and not sent is in it as this Mac's app tells it (`set_draft`), which takes what a device writes (`dictation`).
use std::{
    collections::{HashMap, HashSet},
    path::{Path, PathBuf},
    sync::Arc,
    time::{Duration, Instant},
};

use axum::{
    body::Bytes,
    extract::{Path as UrlPath, Query, State},
    http::{HeaderMap, Method, StatusCode},
    response::{IntoResponse, Response},
    Json,
};
use base64::{engine::general_purpose::STANDARD, Engine};
use cascade_sync::{Owner, Screen};
use serde_json::{json, Map, Value};

use super::{
    listener::{self, SessionTranscript, GLANCE, HOLD},
    screen::{self, Screens},
};
use crate::{error::ApiError, AppState};

/// The latest page (docs/CHAT-SYNC.md, "Pages"): no more items than this, and no longer than this but for one alone.
const ITEMS: usize = 50;
const SIZE: usize = 1024 * 1024;
/// How long a session nobody asks for is kept, for one who is back soon.
const KEPT: Duration = Duration::from_secs(60);

/// How many of this app's own screens are kept: the chats it keeps (`ChatRowsBridge.kept`), so one gone back to is as it was left.
const SCREENS: usize = 24;

/// The sessions somebody looks at, each read under a lock of its own, and this app's own screens: of its sessions by their ID, and of a
/// paired Mac's by `there`.
pub(super) struct Sessions(std::sync::Mutex<HashMap<String, Session>>, Screens);

impl Default for Sessions {
    fn default() -> Self {
        Self(Default::default(), Screens::new(SCREENS))
    }
}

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
        self.1.forget(|name| name == task);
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
    /// The steps that were under way as they slid out of the latest page, as they are now: a screen that was there has them still.
    late: Map<String, Value>,
    asks: Value,
    /// Of the agent, as its transcript tells: whether it is back at its prompt or asks there, and what its CLI can do.
    cli: Value,
}

impl Kept {
    pub(super) fn new(file: Option<PathBuf>) -> Self {
        Self { owner: Owner::default(), opened: file.is_none(), file, revision: String::new(), looked: None, thread: Value::Null, late: Map::new(), asks: json!([]), cli: Value::Null }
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
            let kept = kept.count();
            let open: HashSet<&str> = self.owner.log().iter().filter(|item| under_way(item)).chain(self.late.values()).filter_map(|item| item["id"].as_str()).collect();
            let late = page.drain(..all - kept).filter(|item| item["id"].as_str().is_some_and(|id| open.contains(id)));
            self.late = late.map(|item| (item["id"].as_str().unwrap_or_default().to_owned(), item)).collect();
            if thread.is_object() {
                thread["earlier"] = json!(read["earlier"] == true || read["partial"] == true || page.len() < all);
            }
            self.thread = thread;
            changed |= self.owner.set_log(page);
            self.cli = read["agent"].take();
        }
        if let Some(asks) = read.get_mut("asks") {
            self.asks = asks.take();
        }
        self.revision = read["revision"].as_str().unwrap_or_default().to_owned();
        let mut state = Map::new();
        state.insert("agent".into(), agent);
        state.insert("cli".into(), self.cli.clone());
        state.insert("asks".into(), self.asks.clone());
        state.insert("thread".into(), self.thread.clone());
        state.insert("late".into(), self.late.clone().into());
        state.insert("draft".into(), self.owner.state().get("draft").cloned().unwrap_or_default());
        self.owner.set_state(state) | changed
    }

    pub(super) fn write(&mut self, draft: Value) {
        let mut state = self.owner.state().clone();
        state.insert("draft".into(), draft);
        self.owner.set_state(state);
    }
}

/// What this Mac's app says is in a session's message box: `{run, text, n}`, whose `n` grows with each edit, or null.
#[derive(serde::Deserialize)]
pub struct Written {
    task: String,
    draft: Value,
}

/// `POST /api/remote/session-draft`
pub async fn set_draft(State(state): State<AppState>, headers: HeaderMap, Json(Written { task, draft }): Json<Written>) -> Result<Json<Value>, ApiError> {
    super::routes::local_only(&headers)?;
    let mut drafts = state.remote.drafts.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
    if draft.is_null() { drafts.remove(&task) } else { drafts.insert(task, draft) };
    Ok(Json(json!({})))
}

/// A step whose tool has not answered.
fn under_way(item: &Value) -> bool {
    matches!(item["kind"].as_str(), Some("tool.started" | "tool.updated"))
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
        // A prompt waits for as long as a paired device shows it.
        if let Some(run) = listener::reported(&state, &asked.task, "runId") {
            state.permissions.look(&run);
        }
        {
            let mut kept = kept.lock().await;
            // Others may have looked just now, which will do for one that looks again in a moment.
            if asked.wait.is_none_or(|wait| wait == 0) || kept.looked.is_none_or(|looked| looked.elapsed() >= GLANCE) {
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

#[derive(serde::Deserialize)]
pub struct Shown {
    task: String,
    /// The revision the reader has.
    #[serde(default)]
    since: Option<String>,
    /// It wants what is before the first message it has, too.
    #[serde(default)]
    older: bool,
    /// Seconds a paired Mac may wait for something new, for a reader that has what is shown.
    #[serde(default)]
    wait: u64,
}

/// `GET /api/session-chat`: a session of this Mac's as this app's own chat shows it, `Screen::read`. The app is a screen like any other:
/// it has a copy (`Screen`), which its owner here answers as it answers a phone's.
pub async fn session_chat(State(state): State<AppState>, Query(asked): Query<Shown>) -> Result<Json<Value>, ApiError> {
    let screen = state.remote.sessions.1.of(&asked.task, Screen::default);
    let here = Here { state: &state, task: &asked.task, kept: state.remote.sessions.of(&state.db.data_dir, &asked.task) };
    screen::show(&screen, &here, asked.since.as_deref(), None, asked.older, 0).await.map(Json)
}

struct Here<'a> {
    state: &'a AppState,
    task: &'a str,
    kept: Arc<tokio::sync::Mutex<Kept>>,
}

impl screen::Owner for Here<'_> {
    type Error = ApiError;

    async fn sync(&self, have: Vec<u8>, _: u64) -> Result<Option<Vec<u8>>, ApiError> {
        let mut kept = self.kept.lock().await;
        // The app asks because something changed: another's look a moment ago may not have seen it.
        look(self.state, self.task, &mut kept).await?;
        Ok(kept.owner.answer(&have))
    }

    async fn page(&self, before: &str) -> Result<Value, ApiError> {
        let mut query = SessionTranscript::latest(self.task, None);
        query.before = Some(before.to_owned());
        listener::transcript(self.state, &query).await.map(older)
    }
}

/// `GET /api/remote/peers/:id/session-chat`: as `session_chat`, of a paired Mac's session. What was shown of it is in a file here, so it is
/// on screen at once (`partial`), and with nothing new only what changed since is sent.
pub async fn peer_session_chat(State(state): State<AppState>, headers: HeaderMap, UrlPath(peer): UrlPath<String>, Query(asked): Query<Shown>) -> Result<Json<Value>, ApiError> {
    super::routes::local_only(&headers)?;
    let (name, file) = (there(&peer, &asked.task), peer_file(&state.db.data_dir, &peer, &asked.task));
    // Read off the runtime, and before the list of screens is held.
    let saved = match file.clone().filter(|_| !state.remote.sessions.1.has(&name)) {
        Some(file) => tokio::task::spawn_blocking(move || std::fs::read(file).ok().map(|saved| Screen::open(&saved))).await.ok().flatten(),
        None => None,
    };
    let screen = state.remote.sessions.1.of(&name, || saved.unwrap_or_default());
    let before = {
        let screen = screen::lock(&screen);
        if asked.since.is_none() && !asked.older && screen.shows() {
            let mut read = screen.read(None);
            // It is read on at once.
            read["partial"] = json!(true);
            // What it asked when it was left may be answered long since.
            (read["asks"], read["agent"]) = (Value::Null, Value::Null);
            return Ok(Json(read));
        }
        screen.revision()
    };
    let owner = There { state: &state, peer: &peer, task: &asked.task };
    let read = screen::show(&screen, &owner, asked.since.as_deref(), None, asked.older, asked.wait.min(HOLD)).await.inspect_err(|error| {
        // The session is gone there, and what was shown of it here with it.
        if error.to_string() == NO_SESSION {
            state.remote.sessions.1.forget(|of| of == name);
            let _ = file.as_ref().map(std::fs::remove_file);
        }
    })?;
    let saved = {
        let screen = screen::lock(&screen);
        (screen.revision() != before).then(|| screen.save())
    };
    if let (Some(saved), Some(file)) = (saved, file) {
        // Without its file it is only sent whole again.
        if let Ok(Err(error)) = tokio::task::spawn_blocking(move || cascade_sync::file::write(&file, &saved)).await {
            tracing::warn!(%error, "chat: a paired Mac's session was not kept");
        }
    }
    Ok(Json(read))
}

pub(super) const NO_SESSION: &str = "No such session";

fn there(peer: &str, task: &str) -> String {
    format!("{peer}/{task}")
}

/// Where what is shown of a paired Mac's sessions is kept. An ID that is no plain name has no folder.
fn peer_folder(data: &Path, peer: &str) -> Option<PathBuf> {
    let plain = !peer.is_empty() && peer.len() <= 200 && peer.bytes().all(|byte| byte.is_ascii_alphanumeric() || byte == b'-' || byte == b'_');
    plain.then(|| data.join("chats").join("peers").join(peer))
}

fn peer_file(data: &Path, peer: &str, task: &str) -> Option<PathBuf> {
    Some(peer_folder(data, peer)?.join(file(data, task)?.file_name()?))
}

/// Of a paired Mac: lets go of what is kept of the sessions that are not among `left`, or of all of them when it was unpaired.
pub(super) fn forget_peer(state: &AppState, peer: &str, left: Option<&[&str]>) {
    let gone = |task: &str| left.is_none_or(|left| !left.contains(&task));
    state.remote.sessions.1.forget(|name| name.strip_prefix(peer).and_then(|rest| rest.strip_prefix('/')).is_some_and(gone));
    let Some(folder) = peer_folder(&state.db.data_dir, peer) else { return };
    for kept in std::fs::read_dir(&folder).into_iter().flatten().flatten().map(|entry| entry.path()) {
        if kept.extension().is_some_and(|kind| kind == "loro") && kept.file_stem().and_then(|name| name.to_str()).is_some_and(gone) {
            let _ = std::fs::remove_file(kept);
        }
    }
    if left.is_none() {
        let _ = std::fs::remove_dir(folder);
    }
}

/// As if the app had started again.
#[cfg(test)]
pub(super) fn forget_screens(state: &AppState) {
    state.remote.sessions.1.forget(|_| true);
}

struct There<'a> {
    state: &'a AppState,
    peer: &'a str,
    task: &'a str,
}

impl There<'_> {
    async fn ask(&self, method: Method, path: &str, body: Option<&Value>) -> Result<Value, ApiError> {
        match super::links::forward(self.state, self.peer, method, path, body).await {
            Ok(Some((status, answer))) if status.is_success() => Ok(answer),
            Ok(Some((status, answer))) => Err(ApiError::status(status, answer["error"].as_str().unwrap_or("The other Mac could not read this session"))),
            Ok(None) => Err(ApiError::not_found("No such Mac")),
            Err(error) => Err(ApiError::status(StatusCode::BAD_GATEWAY, format!("{error:#}"))),
        }
    }
}

impl screen::Owner for There<'_> {
    type Error = ApiError;

    async fn sync(&self, have: Vec<u8>, wait: u64) -> Result<Option<Vec<u8>>, ApiError> {
        let answer = self.ask(Method::POST, &screen::sync_path(self.task, wait), Some(&json!({ "have": STANDARD.encode(have) }))).await?;
        screen::answer(&answer).map_err(ApiError::internal)
    }

    async fn page(&self, before: &str) -> Result<Value, ApiError> {
        self.ask(Method::GET, &screen::page_path(self.task, before), None).await
    }
}

async fn look(state: &AppState, task: &str, kept: &mut Kept) -> Result<(), ApiError> {
    kept.open().await;
    let read = listener::transcript(state, &SessionTranscript::latest(task, kept.revision())).await?;
    let told = state.remote.statuses.lock().unwrap_or_else(|poisoned| poisoned.into_inner()).sessions.get(task).cloned().unwrap_or_default();
    let agent = ["live", "busy", "needsInput"].into_iter().map(|key| (key.to_owned(), json!(told[key] == true))).collect::<Map<_, _>>();
    let changed = kept.show(read, agent.into());
    kept.write(state.remote.drafts.lock().unwrap_or_else(|poisoned| poisoned.into_inner()).get(task).cloned().unwrap_or_default());
    kept.looked = Some(Instant::now());
    // Before it is told, so what a screen has is in the file. Not for each letter written: a screen ahead of the file is sent it whole.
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
