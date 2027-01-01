//! One demand-driven HEVC frame per round trip. The paired client can name only
//! a session and one of its tabs. Frame bytes never enter the shared event feed.
//! A phone's own line (`live`) is pushed them instead (`push`).
use std::{collections::HashMap, sync::Mutex, time::{Duration, Instant}};

use super::{listener::Client, store};
use crate::{error::ApiError, flow::{Flow, GONE}, AppState, Event};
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
    /// To the right, in widths of the view.
    #[serde(rename = "scrollX", skip_serializing_if = "Option::is_none")]
    scroll_x: Option<f64>,
    /// How many times larger, about `x` and `y`.
    #[serde(skip_serializing_if = "Option::is_none")]
    zoom: Option<f64>,
    /// What was typed since the last picture, in order. Nothing else goes with it.
    #[serde(skip_serializing_if = "Option::is_none")]
    typed: Option<Vec<Stroke>>,
    /// A tap's clicks, two for a double click: only to a Mac's screen (Remote Access), which knows it.
    #[serde(skip_serializing_if = "Option::is_none")]
    clicks: Option<u8>,
}

/// One thing typed: words, or a key by its name with what was held down.
#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Stroke {
    #[serde(skip_serializing_if = "Option::is_none")]
    text: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    key: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    held: Vec<Held>,
}

#[derive(Clone, Copy, PartialEq, Deserialize, Serialize)]
#[serde(rename_all = "lowercase")]
enum Held {
    Shift,
    Control,
    Option,
    Command,
}

/// The most one picture zooms.
const ZOOM: std::ops::RangeInclusive<f64> = 0.1..=10.0;
/// The keys a viewer may name (`RemoteStroke.Key`); a letter too, with Control or Command.
const KEYS: &[&str] = &[
    "return", "tab", "escape", "delete", "forwardDelete", "left", "right", "up", "down", "home", "end", "pageUp", "pageDown",
];
/// The most one picture takes of what was typed: strokes, and bytes of words.
const STROKES: usize = 64;
const WORDS: usize = 16 * 1024;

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
        (0.0..1.0).contains(&self.x)
            && (0.0..1.0).contains(&self.y)
            && [self.scroll, self.scroll_x].iter().flatten().all(|by| by.abs() <= 2.0)
            && self.zoom.is_none_or(|by| ZOOM.contains(&by))
            && self.typed.as_ref().is_none_or(|typed| {
                self.is_still()
                    && (1..=STROKES).contains(&typed.len())
                    && typed.iter().all(Stroke::valid)
                    && typed.iter().filter_map(|stroke| stroke.text.as_ref()).map(String::len).sum::<usize>() <= WORDS
            })
    }

    fn is_still(&self) -> bool {
        self.scroll.is_none() && self.scroll_x.is_none() && self.zoom.is_none()
    }

    /// Nothing but a place. Whatever else a finger does is no click.
    fn is_tap(&self) -> bool {
        self.is_still() && self.typed.is_none()
    }

    /// `next` on top of what was not sent yet.
    fn add(&mut self, next: Input) {
        fn sum(a: Option<f64>, b: Option<f64>) -> Option<f64> {
            a.map_or(b, |a| Some(a + b.unwrap_or_default()))
        }
        (self.x, self.y) = (next.x, next.y);
        self.scroll = sum(self.scroll, next.scroll);
        self.scroll_x = sum(self.scroll_x, next.scroll_x);
        if let Some(by) = next.zoom {
            self.zoom = Some((self.zoom.unwrap_or(1.0) * by).clamp(*ZOOM.start(), *ZOOM.end()));
        }
    }
}

impl Stroke {
    fn valid(&self) -> bool {
        match (&self.text, &self.key) {
            // Words are only that: a control character would be a key nobody named.
            (Some(text), None) => {
                self.held.is_empty() && !text.is_empty() && text.chars().all(|c| !c.is_control() || matches!(c, '\n' | '\t'))
            }
            (None, Some(key)) => {
                let letter = matches!(key.as_bytes(), [b'a'..=b'z']);
                self.held.len() <= 4
                    && (KEYS.contains(&key.as_str())
                        || letter && (self.held.contains(&Held::Control) || self.held.contains(&Held::Command)))
            }
            _ => false,
        }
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

#[derive(Default)]
struct Wanted {
    view: Option<View>,
    tap: Option<(Input, Option<String>)>,
    /// Scrolling and zooming, all of it since the last picture.
    moved: Option<Input>,
    hold: bool,
    /// The pictures sent, by their cursors.
    flow: Flow<String>,
}

impl Wanted {
    fn hear(&mut self, word: Word) {
        if let Some(view) = word.view {
            (self.tap, self.moved, self.hold) = (None, None, false);
            self.flow.clear();
            self.view = Some(view);
        }
        // Its line takes no typing: strokes would have to be kept in order between the pictures.
        if let Some(input) = word.input.filter(|input| input.valid() && input.typed.is_none()) {
            match self.moved.as_mut() {
                _ if input.is_tap() => self.tap = Some((input, word.seen.filter(|id| id.len() <= 64))),
                Some(moved) => moved.add(input),
                None => self.moved = Some(input),
            }
        }
        if let Some(shown) = word.shown {
            self.flow.shown(&shown);
        }
        if let Some(hold) = word.hold {
            self.hold = hold;
        }
    }

    /// The most a picture takes; what is over goes with the next.
    fn input(&mut self) -> Option<(Input, Option<String>)> {
        if let Some(tap) = self.tap.take() {
            return Some(tap);
        }
        let mut moved = self.moved.take()?;
        let step = |by: Option<f64>| by.map(|by| by.clamp(-2.0, 2.0));
        let (down, right) = (step(moved.scroll), step(moved.scroll_x));
        if (down, right) != (moved.scroll, moved.scroll_x) {
            let left = |by: Option<f64>, step: Option<f64>| by.zip(step).map(|(by, step)| by - step);
            self.moved = Some(Input { scroll: left(moved.scroll, down), scroll_x: left(moved.scroll_x, right), zoom: None, typed: None, ..moved });
        }
        (moved.scroll, moved.scroll_x) = (down, right);
        Some((moved, None))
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
        // The tabs, and whether the page takes input, as the phone was last told.
        let mut facts = (Value::Null, false);
        let mut began = Instant::now();
        loop {
            // The next picture, once it may be made; else what to wait for besides a word.
            let next = {
                let mut wanted = wanted.lock().unwrap_or_else(|p| p.into_inner());
                match wanted.view.clone() {
                    None => Err(None),
                    Some(view) if number != Some(view.number) => Ok((view, None)),
                    Some(_) if wanted.flow.gone() => return,
                    Some(_) if !wanted.flow.keeps_up() => Err(Some(GONE)),
                    Some(view) => {
                        if !interactive {
                            (wanted.tap, wanted.moved) = (None, None);
                        }
                        let asked = cursor.is_some() && (wanted.tap.is_some() || wanted.moved.is_some());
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
                Ok(picture) if picture["unchanged"] == true => {
                    (still, failures) = ((still + 1).min(4), 0);
                    interactive = picture["acceptsInput"] == true;
                    // The page looks the same, yet a dialog went or a tab was opened.
                    let now = (picture["tabs"].clone(), interactive);
                    if (now != facts || picture["missedTap"] == true) && out.send(json!({ "view": number, "picture": picture })).await.is_err() {
                        return;
                    }
                    facts = now;
                }
                Ok(picture) => {
                    (still, failures) = (0, 0);
                    cursor = picture["cursor"].as_str().map(str::to_owned);
                    tab = picture["tab"].as_str().map(str::to_owned);
                    interactive = picture["acceptsInput"] == true;
                    facts = (picture["tabs"].clone(), interactive);
                    {
                        let mut wanted = wanted.lock().unwrap_or_else(|p| p.into_inner());
                        if wanted.view.as_ref().map(|view| view.number) != number {
                            continue;
                        }
                        if document != picture["document"] {
                            wanted.moved = None;
                        }
                        if let Some(cursor) = &cursor {
                            wanted.flow.sent(cursor.clone());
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
