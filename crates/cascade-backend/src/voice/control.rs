//! Lets a local program work the app's interface: `cascade-control`, an agent's way to do what a
//! person does with the mouse and keys (`macos/Resources/AppControl/cascade-control`). The backend
//! cannot see the screen, so each request is told to the app as a `control` event with a key, the
//! app does it (`AppViewModel+Control.swift`) and answers through `POST /api/control/result`, and
//! the request is answered with that. One the app never answers fails after a while.
//!
//! What can be asked: `look` (what is on screen: sessions, tabs, tools, commands, and every
//! element to click or type into) and `do` (actions, as voice control's: session, tab, tool,
//! command, press, type).
//!
//! A request carries this launch's key (`X-Cascade-Control`), made at start and written to
//! `.control-token` in the data folder, readable by its owner only, beside `.server-port`. A
//! program of the person's reads it, as `cascade-control` does; a web page, on localhost or not,
//! cannot.

use std::collections::HashMap;
use std::sync::Mutex;
use std::time::Duration;

use axum::extract::State;
use axum::http::HeaderMap;
use axum::Json;
use serde::Deserialize;
use serde_json::{json, Value};
use tokio::sync::oneshot;

use crate::error::ApiError;
use crate::AppState;

type ApiResult<T> = Result<Json<T>, ApiError>;

/// Past this an answer is not waited for: the app is not running, or is stuck.
const ANSWER_TIMEOUT: Duration = Duration::from_secs(20);
/// A `do` is waited for longer: the app first waits up to 12 s for the person to leave mouse and keys
/// alone (`AppViewModel.programWait`), then acts, each action with its pointer's glide and a pause,
/// a menu's pick a second or more.
const PAUSE_WAIT: Duration = Duration::from_secs(12);
const PER_ACTION: Duration = Duration::from_secs(4);
/// `cascade-control` waits this long itself (its curl's `-m`), so it is the most asked of the app.
const LONGEST: Duration = Duration::from_secs(110);

/// How long the app is given to answer: a request that acts is answered only when it has acted.
fn answer_timeout(request: &Request) -> Duration {
    if request.op != "do" {
        return ANSWER_TIMEOUT;
    }
    let actions = request.actions.as_array().map_or(1, Vec::len) as u32;
    (ANSWER_TIMEOUT + PAUSE_WAIT + PER_ACTION * actions).min(LONGEST)
}

/// The header a request carries its key in.
const KEY_HEADER: &str = "x-cascade-control";
/// The file the key is written to, in the data folder.
pub const KEY_FILE: &str = ".control-token";

/// The requests the app has not answered yet, by key, and this launch's key.
pub struct Control {
    waiting: Mutex<HashMap<String, oneshot::Sender<Value>>>,
    token: String,
}

impl Control {
    /// Makes this launch's key and writes it where `cascade-control` reads it. Unwritten, requests
    /// are refused, as a key nobody holds is never sent.
    pub fn new(data_dir: &std::path::Path) -> Self {
        let token = uuid::Uuid::new_v4().simple().to_string();
        if let Err(error) = write_key(&data_dir.join(KEY_FILE), &token) {
            tracing::warn!("cascade-control: could not write its key: {error}");
        }
        Self { waiting: Mutex::default(), token }
    }

    fn admits(&self, headers: &HeaderMap) -> bool {
        headers.get(KEY_HEADER).and_then(|value| value.to_str().ok()).is_some_and(|key| key == self.token)
    }
}

/// Written whole, readable and writable by its owner only, from the moment it exists.
fn write_key(path: &std::path::Path, token: &str) -> std::io::Result<()> {
    use std::io::Write;
    use std::os::unix::fs::OpenOptionsExt;
    let _ = std::fs::remove_file(path);
    let mut file = std::fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(path)?;
    file.write_all(token.as_bytes())
}

#[derive(Deserialize)]
pub struct Request {
    /// `look`, `do`, or `tree` (every node of the accessibility tree, for finding what is missing).
    op: String,
    /// For `do`: the actions, in order.
    #[serde(default)]
    actions: Value,
}

#[derive(Deserialize)]
pub struct Answer {
    key: String,
    /// What the app answered: `{ok, …}`.
    result: Value,
}

pub async fn request(State(app): State<AppState>, headers: HeaderMap, Json(request): Json<Request>) -> ApiResult<Value> {
    // A web page may not work the app; a program of the person's, holding the key, may.
    if super::from_a_page(&headers) || !app.voice.control.admits(&headers) {
        return Err(ApiError::forbidden("forbidden"));
    }
    if !matches!(request.op.as_str(), "look" | "do" | "tree" | "log") {
        return Err(ApiError::bad_request("op is look, do, tree or log"));
    }
    let timeout = answer_timeout(&request);
    let key = uuid::Uuid::new_v4().simple().to_string();
    let (sender, receiver) = oneshot::channel();
    app.voice.control.waiting.lock().unwrap_or_else(|poisoned| poisoned.into_inner()).insert(key.clone(), sender);
    app.publish(crate::Event::Control { key: key.clone(), op: request.op, args: request.actions });
    let answer = tokio::time::timeout(timeout, receiver).await;
    app.voice.control.waiting.lock().unwrap_or_else(|poisoned| poisoned.into_inner()).remove(&key);
    match answer {
        Ok(Ok(result)) => Ok(Json(result)),
        _ => Err(ApiError::status(axum::http::StatusCode::SERVICE_UNAVAILABLE, "Cascade did not answer: is it running?")),
    }
}

/// The app's answer to a request it was told of.
pub async fn result(State(app): State<AppState>, headers: HeaderMap, Json(answer): Json<Answer>) -> ApiResult<Value> {
    if super::from_a_page(&headers) {
        return Err(ApiError::forbidden("forbidden"));
    }
    if let Some(sender) = app.voice.control.waiting.lock().unwrap_or_else(|poisoned| poisoned.into_inner()).remove(&answer.key) {
        let _ = sender.send(answer.result);
    }
    Ok(Json(json!({})))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_do_is_waited_for_as_long_as_its_pause_and_actions_take() {
        let ask = |op: &str, actions: Value| Request { op: op.into(), actions };
        assert_eq!(answer_timeout(&ask("look", Value::Null)), ANSWER_TIMEOUT);
        assert_eq!(answer_timeout(&ask("do", json!([{}, {}]))), Duration::from_secs(20 + 12 + 8));
        assert!(answer_timeout(&ask("do", Value::Array(vec![json!({}); 8]))) > Duration::from_secs(20 + 12 + 8 * 2));
        assert_eq!(answer_timeout(&ask("do", Value::Array(vec![json!({}); 100]))), LONGEST);
    }

    #[test]
    fn no_page_reaches_voice_or_control_not_even_one_on_localhost() {
        let mut headers = HeaderMap::new();
        assert!(!crate::voice::from_a_page(&headers));
        headers.insert("origin", "http://localhost:3000".parse().unwrap());
        assert!(crate::voice::from_a_page(&headers));
        let mut fetched = HeaderMap::new();
        fetched.insert("sec-fetch-site", "same-origin".parse().unwrap());
        assert!(crate::voice::from_a_page(&fetched));
    }

    #[tokio::test]
    async fn a_request_is_answered_with_what_the_app_says() {
        let dir = tempfile::tempdir().unwrap();
        let app = AppState::new(crate::Database::open(dir.path()).unwrap(), None);
        let mut events = app.events.subscribe();
        let key = std::fs::read_to_string(dir.path().join(KEY_FILE)).unwrap();
        let mut headers = HeaderMap::new();
        headers.insert(KEY_HEADER, key.parse().unwrap());
        let asking = tokio::spawn(request(
            State(app.clone()),
            headers,
            Json(Request { op: "look".into(), actions: Value::Null }),
        ));
        let told = loop {
            let event = events.recv().await.unwrap();
            if event["type"] == "control" {
                break event;
            }
        };
        assert_eq!(told["op"], "look");
        let key = told["key"].as_str().unwrap().to_owned();
        let _ = result(State(app.clone()), HeaderMap::new(), Json(Answer { key, result: json!({ "ok": true, "elements": [] }) }))
            .await
            .unwrap();
        let Json(answer) = asking.await.unwrap().unwrap();
        assert_eq!(answer["ok"], true);
    }

    #[tokio::test]
    async fn a_request_without_this_launchs_key_is_refused() {
        let dir = tempfile::tempdir().unwrap();
        let app = AppState::new(crate::Database::open(dir.path()).unwrap(), None);
        let ask = |key: Option<&str>| {
            let mut headers = HeaderMap::new();
            if let Some(key) = key {
                headers.insert(KEY_HEADER, key.parse().unwrap());
            }
            request(State(app.clone()), headers, Json(Request { op: "look".into(), actions: Value::Null }))
        };
        assert!(ask(None).await.is_err());
        assert!(ask(Some("not-the-key")).await.is_err());
        // Readable by its owner alone.
        use std::os::unix::fs::PermissionsExt;
        let mode = std::fs::metadata(dir.path().join(KEY_FILE)).unwrap().permissions().mode();
        assert_eq!(mode & 0o777, 0o600);
    }

    #[tokio::test]
    async fn a_web_page_may_not_ask() {
        let dir = tempfile::tempdir().unwrap();
        let app = AppState::new(crate::Database::open(dir.path()).unwrap(), None);
        let mut headers = HeaderMap::new();
        headers.insert("origin", "https://example.com".parse().unwrap());
        let refused = request(State(app), headers, Json(Request { op: "look".into(), actions: Value::Null })).await;
        assert!(refused.is_err());
    }
}
