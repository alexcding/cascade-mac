//! One demand-driven HEVC frame per round trip. The paired client can name only
//! a session and one of its tabs. Frame bytes never enter the shared event feed.
//! A phone's own line (`live`) is pushed them instead (`push`).
use std::{collections::{HashMap, VecDeque}, sync::Mutex, time::{Duration, Instant}};

use super::{listener::Client, store};
use crate::{error::ApiError, AppState, Event};
use axum::{extract::State, http::StatusCode, Extension, Json};
use futures_util::{Sink, SinkExt, Stream, StreamExt};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use tokio::sync::{oneshot, Notify};

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Request {
    task: String,
    tab: Option<String>,
    width: u16,
    height: u16,
    cursor: Option<String>,
    input: Option<Input>,
    // Presence also opts in to receiving metadata-only replies on static pages.
    #[serde(rename = "lowData", skip_serializing_if = "Option::is_none")]
    low_data: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    stream: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    close: Option<bool>,
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Input {
    x: f64,
    y: f64,
    scroll: Option<f64>,
}

type Answer = Result<Value, ApiError>;

#[derive(Default)]
pub(super) struct Pending(Mutex<HashMap<String, (String, oneshot::Sender<Answer>)>>);

impl Pending {
    pub(super) fn answer(&self, key: &str, ok: bool, data: Value, error: Option<String>) {
        let Some((_, tx)) = self.0.lock().unwrap_or_else(|p| p.into_inner()).remove(key) else {
            return;
        };
        let _ = tx.send(if ok {
            Ok(data)
        } else {
            Err(ApiError::conflict(
                error.unwrap_or_else(|| "Browser unavailable".into()),
            ))
        });
    }

    fn begin(&self, client: &str, key: &str) -> Result<oneshot::Receiver<Answer>, ApiError> {
        let mut pending = self.0.lock().unwrap_or_else(|p| p.into_inner());
        pending.retain(|_, (_, tx)| !tx.is_closed());
        if pending.len() >= 4 || pending.values().any(|(id, _)| id == client) {
            return Err(ApiError::status(
                StatusCode::TOO_MANY_REQUESTS,
                "A browser frame is already in progress.",
            ));
        }
        let (tx, rx) = oneshot::channel();
        pending.insert(key.to_owned(), (client.to_owned(), tx));
        Ok(rx)
    }
}

impl Request {
    fn valid(&self) -> bool {
        (64..=2048).contains(&self.width)
            && (64..=2048).contains(&self.height)
            && self.task.len() <= 256
            && self.stream.as_ref().is_none_or(|id| uuid::Uuid::parse_str(id).is_ok())
            && (self.close != Some(true) || (self.stream.is_some() && self.input.is_none() && self.cursor.is_none()))
            && self.tab.as_ref().is_none_or(|id| id.len() <= 256)
            && self.cursor.as_ref().is_none_or(|id| id.len() <= 64)
            && self.input.as_ref().is_none_or(|input| self.cursor.is_some() && self.tab.is_some() && input.valid())
    }

    /// Hands it to the app under `key`. `live`: the picture a tap was on, from a phone that is pushed its pictures.
    fn publish(self, state: &AppState, client: &str, key: String, live: Option<Option<&str>>) {
        let mut args = json!(self);
        args["viewer"] = json!(client);
        if let Some(seen) = live {
            args["live"] = json!(true);
            args["seen"] = json!(seen);
        }
        state.publish(Event::RemoteCommand { key, op: "browser-frame".into(), task: Some(self.task), project: None, args });
    }
}

impl Input {
    fn valid(&self) -> bool {
        (0.0..1.0).contains(&self.x) && (0.0..1.0).contains(&self.y) && self.scroll.is_none_or(|by| by.abs() <= 2.0)
    }
}

/// One picture of the app's, asked for `client`.
async fn ask(state: &AppState, client: &str, request: Request, live: Option<Option<&str>>) -> Answer {
    let key = format!("browser-{}", uuid::Uuid::new_v4());
    let reply = state.remote.browser.begin(client, &key)?;
    request.publish(state, client, key, live);
    tokio::time::timeout(Duration::from_secs(6), reply)
        .await
        .ok()
        .and_then(Result::ok)
        .ok_or_else(|| ApiError::status(StatusCode::GATEWAY_TIMEOUT, "The Mac did not return a browser frame."))?
}

pub(super) async fn frame(
    State(state): State<AppState>,
    Extension(Client(client)): Extension<Client>,
    Json(request): Json<Request>,
) -> Result<Json<Value>, ApiError> {
    if !request.valid() {
        return Err(ApiError::bad_request("Invalid browser viewport or input."));
    }
    if state.db.task(&request.task).await?.is_none() {
        return Err(ApiError::not_found("No such session"));
    }
    let response = ask(&state, &client, request, None).await?;
    if !store::client_exists(&state.db, &client).await? {
        return Err(ApiError::status(
            StatusCode::UNAUTHORIZED,
            "Access revoked.",
        ));
    }
    Ok(Json(response))
}

/// What the phone looks at. `number` tells the pictures of one from those of the one before.
#[derive(Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
struct View {
    number: u32,
    tab: Option<String>,
    width: u16,
    height: u16,
    #[serde(default)]
    low_data: bool,
}

/// What the phone says on its line: each part by itself.
#[derive(Deserialize)]
struct Word {
    view: Option<View>,
    input: Option<Input>,
    /// The picture the finger of `input` went down on.
    seen: Option<String>,
    /// A picture that was drawn.
    shown: Option<String>,
    /// A finger is down and may be about to tap: the picture under it stays.
    hold: Option<bool>,
}

/// Pictures begin this far apart, and further while nothing changes; the second is to save data.
const PACE: Duration = Duration::from_micros(16_600);
const SLOW_PACE: Duration = Duration::from_millis(165);
const STILL_PACE: Duration = Duration::from_millis(250);
/// How much longer than the quickest a picture may be on its way before the next waits for it: a slow
/// network then shows fewer pictures, not late ones.
const QUEUE: Duration = Duration::from_millis(40);
pub(super) const AWAY: usize = 12;
/// A phone that draws nothing for so long is gone.
const GONE: Duration = Duration::from_secs(15);

#[derive(Default)]
struct Wanted {
    view: Option<View>,
    tap: Option<(Input, Option<String>)>,
    scroll: Option<Input>,
    hold: bool,
    /// Pictures sent and not drawn yet, the oldest first.
    away: VecDeque<(String, Instant)>,
    quickest: Option<Duration>,
}

impl Wanted {
    fn hear(&mut self, word: Word) {
        if let Some(view) = word.view {
            (self.tap, self.scroll, self.hold) = (None, None, false);
            self.away.clear();
            self.view = Some(view);
        }
        if let Some(input) = word.input.filter(Input::valid) {
            match (input.scroll, self.scroll.as_mut()) {
                (None, _) => self.tap = Some((input, word.seen.filter(|id| id.len() <= 64))),
                (Some(by), Some(scroll)) => {
                    (scroll.x, scroll.y) = (input.x, input.y);
                    scroll.scroll = scroll.scroll.map(|before| before + by);
                }
                (Some(_), None) => self.scroll = Some(input),
            }
        }
        if let Some(at) = word.shown.and_then(|shown| self.away.iter().position(|(cursor, _)| *cursor == shown)) {
            let took = self.away[at].1.elapsed();
            self.quickest = Some(self.quickest.map_or(took, |quickest| quickest.min(took)));
            self.away.drain(..=at);
        }
        if let Some(hold) = word.hold {
            self.hold = hold;
        }
    }

    /// Whether the network keeps up with another picture.
    fn keeps_up(&self) -> bool {
        self.away.len() < AWAY
            && self.away.front().is_none_or(|(_, sent)| self.quickest.is_some_and(|quickest| sent.elapsed() < quickest + QUEUE))
    }

    /// The most a picture takes; what is over goes with the next.
    fn input(&mut self) -> Option<(Input, Option<String>)> {
        if let Some(tap) = self.tap.take() {
            return Some(tap);
        }
        let mut scroll = self.scroll.take()?;
        let by = scroll.scroll.unwrap_or_default();
        let step = by.clamp(-2.0, 2.0);
        if step != by {
            self.scroll = Some(Input { scroll: Some(by - step), ..scroll });
        }
        scroll.scroll = Some(step);
        Some((scroll, None))
    }
}

/// Pushes a session's tab to a phone as fast as it draws, up to 60 pictures a second: the next is made while
/// the last is on its way, and none is asked for over the network.
pub(super) async fn push(
    state: &AppState,
    client: &str,
    task: &str,
    mut out: impl Sink<Value> + Unpin,
    mut heard: impl Stream<Item = Value> + Unpin,
) {
    let stream = uuid::Uuid::new_v4().to_string();
    let wanted = Mutex::new(Wanted::default());
    let told = Notify::new();
    let hear = async {
        while let Some(word) = heard.next().await {
            let Ok(word) = serde_json::from_value(word) else { continue };
            wanted.lock().unwrap_or_else(|p| p.into_inner()).hear(word);
            told.notify_one();
        }
    };
    let show = async {
        let (mut number, mut cursor, mut tab, mut document) = (None, None::<String>, None::<String>, Value::Null);
        let (mut interactive, mut still, mut failures) = (false, 0u32, 0u32);
        let mut began = Instant::now();
        loop {
            // The next picture, once it may be made; else what to wait for besides a word.
            let next = {
                let mut wanted = wanted.lock().unwrap_or_else(|p| p.into_inner());
                match wanted.view.clone() {
                    None => Err(None),
                    Some(view) if number != Some(view.number) => Ok((view, None)),
                    Some(_) if wanted.away.front().is_some_and(|(_, sent)| sent.elapsed() > GONE) => return,
                    Some(_) if !wanted.keeps_up() => Err(Some(GONE)),
                    Some(view) => {
                        if !interactive {
                            (wanted.tap, wanted.scroll) = (None, None);
                        }
                        let asked = cursor.is_some() && (wanted.tap.is_some() || wanted.scroll.is_some());
                        let pace = if view.low_data { SLOW_PACE } else { PACE };
                        let pace = if asked { PACE } else { (pace * (1 << still)).min(STILL_PACE) };
                        let left = pace.saturating_sub(began.elapsed());
                        if wanted.hold && !asked && cursor.is_some() {
                            Err(None)
                        } else if !left.is_zero() {
                            Err(Some(left))
                        } else {
                            let input = if asked { wanted.input() } else { None };
                            Ok((view, input))
                        }
                    }
                }
            };
            let (view, input) = match next {
                Ok(next) => next,
                Err(None) => { told.notified().await; continue }
                Err(Some(wait)) => {
                    let _ = tokio::time::timeout(wait, told.notified()).await;
                    continue;
                }
            };
            if number != Some(view.number) {
                (number, cursor, tab, document) = (Some(view.number), None, view.tab.clone(), Value::Null);
                (interactive, still, failures) = (false, 0, 0);
            }
            began = Instant::now();
            let (input, seen) = input.unzip();
            let request = Request {
                task: task.to_owned(), tab: tab.clone(), width: view.width, height: view.height,
                cursor: cursor.clone(), input, low_data: Some(view.low_data), stream: Some(stream.clone()), close: None,
            };
            let answer = if request.valid() {
                ask(state, client, request, Some(seen.flatten().as_deref())).await
            } else {
                Err(ApiError::bad_request("Invalid browser viewport or input."))
            };
            match answer {
                Ok(picture) if picture["unchanged"] == true => (still, failures) = ((still + 1).min(4), 0),
                Ok(picture) => {
                    (still, failures) = (0, 0);
                    cursor = picture["cursor"].as_str().map(str::to_owned);
                    tab = picture["tab"].as_str().map(str::to_owned);
                    interactive = picture["acceptsInput"] == true;
                    {
                        let mut wanted = wanted.lock().unwrap_or_else(|p| p.into_inner());
                        if wanted.view.as_ref().map(|view| view.number) != number {
                            continue;
                        }
                        if document != picture["document"] {
                            wanted.scroll = None;
                        }
                        if let Some(cursor) = &cursor {
                            wanted.away.push_back((cursor.clone(), Instant::now()));
                        }
                    }
                    document = picture["document"].clone();
                    if out.send(json!({ "view": number, "picture": picture })).await.is_err() {
                        return;
                    }
                }
                // The page was on its way to another, or the panel is still another visit's: it begins afresh.
                Err(_) if failures < 6 => {
                    cursor = None;
                    tokio::time::sleep(Duration::from_millis(50 << failures)).await;
                    failures += 1;
                }
                Err(error) => {
                    let _ = out.send(json!({ "view": number, "error": error.to_string() })).await;
                    return;
                }
            }
        }
    };
    tokio::select! { () = hear => {} () = show => {} }
    // The panel goes back to the Mac at once.
    let close = Request { task: task.to_owned(), tab: None, width: 64, height: 64, cursor: None, input: None, low_data: None, stream: Some(stream), close: Some(true) };
    close.publish(state, client, format!("browser-{}", uuid::Uuid::new_v4()), None);
}
