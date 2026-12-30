//! What a terminal's agent asks, answered from the app. Claude Code and Codex both run a
//! `PermissionRequest` hook before they show their own prompt; a hook that answers nothing leaves
//! the prompt to the terminal, as without Cascade.
//!
//! This is the bridge: the hook posts here and waits. The CLI's adapter reads what it asks into a
//! `prompt::Prompt` (`AgentProbe::prompt`), offered to the app as an `agent-permission` event; the
//! app answers it in the chat view, or passes when no chat is on screen (over the terminal the
//! CLI's own prompt is shown), and the adapter writes the answer in the CLI's schema (`AgentProbe::hook_reply`).
//! Nothing listening, a pass, an answer the adapter cannot give, or no answer in time all fall
//! back to the terminal. A prompt the terminal has moved past (`Permissions::withdraw`) is no
//! longer offered. However the request ends, an `agent-permission-done` event says how, so no panel
//! outlives it.

use std::{collections::HashMap, time::Duration};

use axum::{
    extract::{Query, State},
    http::{header, HeaderMap, StatusCode},
    response::{IntoResponse, Response},
    Json,
};
use serde::Deserialize;
use serde_json::{json, Value};
use tokio::sync::{broadcast, mpsc, oneshot};
use uuid::Uuid;

use super::{
    prompt::{self, Reply},
    Agent,
};
use crate::{error::ApiError, AppState};

/// The `timeout` written into the hook entry, in seconds; both CLIs read it. One whose terminal asks
/// beside the hook loses nothing by a long wait, and its prompt can still be answered from a phone
/// long after it came; one whose terminal waits on the hook is given back to it soon.
pub(crate) fn hook_timeout(agent: Option<Agent>) -> u64 {
    if agent.is_some_and(Agent::asks_beside_hook) { 4 * 3600 } else { 300 }
}
/// Under the hook's own timeout, so the answer — or the pass — gets back to it.
fn wait(agent: Option<Agent>) -> Duration {
    Duration::from_secs(hook_timeout(agent) - 20)
}
/// How long after its last read a phone still counts as showing a terminal's prompts: it reads
/// again within a second, and each read is held ten at most.
const LOOK: Duration = Duration::from_secs(15);
/// What one card carries. Past it the card says so and offers the terminal instead of Allow: a
/// person must never approve what they were not shown.
const MAX_DETAIL: usize = 20_000;

#[derive(Clone, PartialEq, Debug)]
enum Answer {
    Reply(Reply),
    /// The person hands it to the terminal.
    Pass,
    /// The terminal moved past it: answered there, or its turn is over.
    Withdraw,
}

/// The offers waiting for an answer, owned by one task; `AppState.permissions` is its handle. An
/// offer is entered when the hook asks, taken when the app answers, and forgotten however the
/// hook's request ends. Made inside a Tokio runtime.
#[derive(Clone)]
pub struct Permissions {
    tx: mpsc::UnboundedSender<PermissionMsg>,
}

/// A request waiting on the app, as a thread shows it (`chat::transcript`).
#[derive(Clone, Debug)]
pub struct Waiting {
    /// The offer's id: what `POST /api/agent/permission` answers.
    pub id: String,
    pub cli: String,
    /// The tool's name and input as the CLI's hook sent them.
    pub tool: String,
    pub input: Value,
    /// What the app's card shows (`describe`).
    pub request: Value,
    /// When it was offered.
    pub at: chrono::DateTime<chrono::Utc>,
}

struct Pending {
    sender: oneshot::Sender<Answer>,
    run_id: String,
    waiting: Waiting,
    /// Nothing on this Mac shows it: it waits only while a phone does.
    unshown: bool,
}

enum PermissionMsg {
    Offer(String, Pending),
    /// The requests a terminal waits on, oldest first, and when the offers last changed.
    Waiting(String, oneshot::Sender<(Vec<Waiting>, chrono::DateTime<chrono::Utc>)>),
    /// Hands an answer to an offer; replies whether one was waiting and took it.
    Answer(String, Answer, oneshot::Sender<bool>),
    /// Withdraws terminal `run_id`'s offers, or only those for one tool call (its tool and input).
    Withdraw(String, Option<(String, Value)>),
    /// A phone shows what terminal `run_id` asks.
    Look(String),
    /// Nothing on this Mac shows the offer; replies whether one was waiting.
    Unshown(String, oneshot::Sender<bool>),
    /// A view on this Mac shows it after all.
    Shown(String, oneshot::Sender<bool>),
    Forget(String),
}

impl Default for Permissions {
    fn default() -> Self {
        Self::new()
    }
}

impl Permissions {
    pub fn new() -> Self {
        let (tx, mut rx) = mpsc::unbounded_channel();
        tokio::spawn(async move {
            let mut pending: HashMap<String, Pending> = HashMap::new();
            let mut changed = chrono::Utc::now();
            let mut looks: HashMap<String, tokio::time::Instant> = HashMap::new();
            let mut glance = tokio::time::interval(Duration::from_secs(1));
            glance.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
            loop {
                let message = tokio::select! {
                    message = rx.recv() => match message { Some(message) => message, None => break },
                    // The phone that showed one has left: its terminal asks.
                    _ = glance.tick(), if pending.values().any(|offer| offer.unshown) => {
                        looks.retain(|_, at| at.elapsed() < LOOK);
                        let left: Vec<String> = pending.iter()
                            .filter(|(_, offer)| offer.unshown && !looks.contains_key(&offer.run_id))
                            .map(|(id, _)| id.clone()).collect();
                        for id in left {
                            if let Some(offer) = pending.remove(&id) {
                                let _ = offer.sender.send(Answer::Pass);
                                changed = chrono::Utc::now();
                            }
                        }
                        continue;
                    }
                };
                match message {
                    PermissionMsg::Look(run_id) => {
                        looks.retain(|_, at| at.elapsed() < LOOK);
                        looks.insert(run_id, tokio::time::Instant::now());
                    }
                    PermissionMsg::Unshown(id, reply) => {
                        let shown = pending.get(&id).is_some_and(|offer| looks.get(&offer.run_id).is_some_and(|at| at.elapsed() < LOOK));
                        let taken = if shown {
                            pending.get_mut(&id).is_some_and(|offer| {
                                offer.unshown = true;
                                !offer.sender.is_closed()
                            })
                        } else {
                            changed = chrono::Utc::now();
                            pending.remove(&id).is_some_and(|offer| offer.sender.send(Answer::Pass).is_ok())
                        };
                        let _ = reply.send(taken);
                    }
                    PermissionMsg::Shown(id, reply) => {
                        let waits = pending.get_mut(&id).is_some_and(|offer| {
                            offer.unshown = false;
                            !offer.sender.is_closed()
                        });
                        let _ = reply.send(waits);
                    }
                    PermissionMsg::Offer(id, offer) => {
                        pending.insert(id, offer);
                        changed = chrono::Utc::now();
                    }
                    PermissionMsg::Waiting(run_id, reply) => {
                        let mut waiting: Vec<Waiting> = pending
                            .values()
                            .filter(|offer| offer.run_id == run_id)
                            .map(|offer| offer.waiting.clone())
                            .collect();
                        waiting.sort_by_key(|offer| offer.at);
                        let _ = reply.send((waiting, changed));
                    }
                    PermissionMsg::Answer(id, answer, reply) => {
                        let taken = pending
                            .remove(&id)
                            .is_some_and(|offer| offer.sender.send(answer).is_ok());
                        changed = chrono::Utc::now();
                        let _ = reply.send(taken);
                    }
                    PermissionMsg::Withdraw(run_id, call) => {
                        let mut matching: Vec<(&String, &Pending)> = pending
                            .iter()
                            .filter(|(_, offer)| offer.run_id == run_id)
                            .filter(|(_, offer)| {
                                call.as_ref().is_none_or(|(tool, input)| {
                                    offer.waiting.tool == *tool && offer.waiting.input == *input
                                })
                            })
                            .collect();
                        // One call that ran answers one prompt: the oldest asking about it. Another
                        // just like it (a retry, a second subagent) still waits.
                        matching.sort_by_key(|(_, offer)| offer.waiting.at);
                        let take = if call.is_some() { 1 } else { matching.len() };
                        let ids: Vec<String> = matching.into_iter().take(take).map(|(id, _)| id.clone()).collect();
                        for id in ids {
                            if let Some(offer) = pending.remove(&id) {
                                let _ = offer.sender.send(Answer::Withdraw);
                                changed = chrono::Utc::now();
                            }
                        }
                    }
                    PermissionMsg::Forget(id) => {
                        if pending.remove(&id).is_some() {
                            changed = chrono::Utc::now();
                        }
                    }
                }
            }
        });
        Self { tx }
    }

    fn offer(&self, id: &str, run_id: &str, waiting: Waiting, sender: oneshot::Sender<Answer>) {
        let offer = Pending { sender, run_id: run_id.to_owned(), waiting, unshown: false };
        let _ = self.tx.send(PermissionMsg::Offer(id.to_owned(), offer));
    }

    /// The requests terminal `run_id` waits on, oldest first, and when any offer last came or
    /// went (a thread's snapshot moves on with it).
    pub async fn waiting(&self, run_id: &str) -> (Vec<Waiting>, chrono::DateTime<chrono::Utc>) {
        let (reply, answer) = oneshot::channel();
        if self.tx.send(PermissionMsg::Waiting(run_id.to_owned(), reply)).is_err() {
            return (Vec::new(), chrono::Utc::now());
        }
        answer.await.unwrap_or_else(|_| (Vec::new(), chrono::Utc::now()))
    }

    /// `true` when an offer was waiting for the answer and took it; `false` when none was, or
    /// the hook had stopped waiting.
    async fn answer(&self, id: &str, answer: Answer) -> bool {
        let (reply, taken) = oneshot::channel();
        let message = PermissionMsg::Answer(id.to_owned(), answer, reply);
        if self.tx.send(message).is_err() {
            return false;
        }
        taken.await.unwrap_or(false)
    }

    /// A phone reads what terminal `run_id` asks, to be answered there: a prompt nothing on this Mac
    /// shows then waits for it, for as long as it goes on reading.
    pub fn look(&self, run_id: &str) {
        let _ = self.tx.send(PermissionMsg::Look(run_id.to_owned()));
    }

    /// Nothing on this Mac shows the offer: it goes to its terminal, unless a phone shows it.
    async fn unshown(&self, id: &str) -> bool {
        let (reply, taken) = oneshot::channel();
        if self.tx.send(PermissionMsg::Unshown(id.to_owned(), reply)).is_err() {
            return false;
        }
        taken.await.unwrap_or(false)
    }

    /// Whether a prompt nothing on this Mac shows would wait in `run_id`, for a paired device that looks.
    #[cfg(test)]
    pub(crate) async fn looked(&self, run_id: &str) -> bool {
        let (sender, mut answer) = oneshot::channel();
        self.offer("looked", run_id, Waiting { id: "looked".into(), cli: String::new(), tool: String::new(), input: Value::Null, request: Value::Null, at: chrono::Utc::now() }, sender);
        self.unshown("looked").await;
        let waits = answer.try_recv().is_err();
        self.withdraw_run(run_id);
        waits
    }

    /// A view on this Mac shows an offer that none did: it waits for the person there, whatever a phone does.
    async fn shown(&self, id: &str) -> bool {
        let (reply, waits) = oneshot::channel();
        if self.tx.send(PermissionMsg::Shown(id.to_owned(), reply)).is_err() {
            return false;
        }
        waits.await.unwrap_or(false)
    }

    /// A paired device leaves a prompt of terminal `run_id` to the terminal, which it shows.
    pub(crate) async fn pass_from_afar(&self, run_id: &str, id: &str) -> bool {
        self.waiting(run_id).await.0.iter().any(|offer| offer.id == id) && self.answer(id, Answer::Pass).await
    }

    /// A paired device's answer to a prompt of terminal `run_id`, the one it was shown: by the offer's
    /// id, so it is never taken for a later prompt's. It may give only what the prompt offers and the
    /// device could show whole, and nothing that is kept past this session.
    pub(crate) async fn answer_from_afar(&self, run_id: &str, id: &str, reply: Reply) -> Result<Waiting, ApiError> {
        let gone = || ApiError::status(StatusCode::GONE, "This no longer waits for an answer.");
        let refused = |why: &str| ApiError::status(StatusCode::FORBIDDEN, why);
        let waiting = self.waiting(run_id).await.0.into_iter().find(|offer| offer.id == id).ok_or_else(gone)?;
        let prompt = &waiting.request["prompt"];
        let choice = prompt["choices"].as_array().into_iter().flatten()
            .find(|choice| choice["id"] == reply.choice.as_str())
            .ok_or_else(|| refused("That was not one of the answers."))?;
        if choice["role"] == "allow" && waiting.request["truncated"] != false {
            return Err(refused("It is too long to show whole. Allow it on your Mac."));
        }
        if choice["id"] == "allow-always" && choice["sessionOnly"] != true {
            return Err(refused("What this allows is kept past this session. Allow it on your Mac."));
        }
        // Some answered, some not, would leave it to the terminal.
        let answered = |question: &Value| match question["id"].as_str().and_then(|id| reply.answers.get(id)) {
            Some(Value::String(text)) => !text.trim().is_empty(),
            Some(Value::Array(picks)) => picks.iter().any(|pick| pick.as_str().is_some_and(|text| !text.trim().is_empty())),
            _ => false,
        };
        if choice["role"] == "allow" && !prompt["questions"].as_array().into_iter().flatten().all(answered) {
            return Err(ApiError::bad_request("Answer every question."));
        }
        if self.answer(id, Answer::Reply(reply)).await { Ok(waiting) } else { Err(gone()) }
    }

    /// What terminal `run_id` asked is past: its turn started or ended, so nothing it asked before
    /// still waits. Each such offer's hook answers nothing, and its card goes.
    pub fn withdraw_run(&self, run_id: &str) {
        let _ = self.tx.send(PermissionMsg::Withdraw(run_id.to_owned(), None));
    }

    /// A tool call of terminal `run_id` ran, so whatever asked about it was answered in the
    /// terminal: Claude shows its own prompt beside the hook's, and an answer there leaves the hook
    /// waiting. Matched by the call's tool and input, as the hooks carry no shared id.
    pub fn withdraw_call(&self, run_id: &str, tool: &str, input: &Value) {
        let call = Some((tool.to_owned(), input.clone()));
        let _ = self.tx.send(PermissionMsg::Withdraw(run_id.to_owned(), call));
    }

    fn forget(&self, id: &str) {
        let _ = self.tx.send(PermissionMsg::Forget(id.to_owned()));
    }
}

#[derive(Default, Deserialize)]
pub struct HookQuery {
    cli: Option<String>,
    #[serde(rename = "runId")]
    run_id: Option<String>,
}

/// Cut to `MAX_DETAIL`, and whether anything was cut.
fn bounded(text: &str) -> (String, bool) {
    if text.chars().count() <= MAX_DETAIL {
        (text.to_string(), false)
    } else {
        (text.chars().take(MAX_DETAIL).collect(), true)
    }
}

/// What a tool call runs or touches, from its input: the command, the file, the address or what it
/// searches for, else the input as it is; cut to `MAX_DETAIL`, and whether anything was cut.
pub(crate) fn tool_detail(input: &Value) -> (String, bool) {
    // `chars` is what Codex's `write_stdin` would type into a process it runs.
    let detail = ["command", "file_path", "notebook_path", "path", "url", "pattern", "query", "chars"]
        .iter()
        .find_map(|key| match &input[*key] {
            Value::String(text) => Some(text.clone()),
            Value::Array(parts) => Some(parts.iter().filter_map(Value::as_str).collect::<Vec<_>>().join(" ")),
            _ => None,
        })
        .or_else(|| (!input.is_null()).then(|| input.to_string()))
        .unwrap_or_default();
    bounded(&detail)
}

/// What a person needs to decide: the tool and what it does, what it would touch, the agent's own
/// reason, and for a file change both sides of it, as the terminal's own prompt shows them. The
/// CLI's adapter reads its own tools; one the app does not know has its tool shown by name.
fn describe(payload: &Value, agent: Option<Agent>) -> Value {
    let tool = payload["tool_name"].as_str().unwrap_or("Tool");
    let input = &payload["tool_input"];
    let text = |key: &str| input[key].as_str();
    let kind = agent.map_or("other", |agent| agent.tool_kind(tool));
    let change = agent.and_then(|agent| agent.tool_change(tool, input));
    let (detail, mut truncated) = tool_detail(input);
    // Codex's `request_permissions` gives its reason as `reason`.
    let reason = text("description").or_else(|| text("justification")).or_else(|| text("reason")).unwrap_or("");
    let mut request = json!({"tool": tool, "kind": kind, "detail": detail, "reason": reason});
    if let Some((_, old, new)) = change {
        let (old, cut_old) = bounded(&old);
        let (new, cut_new) = bounded(&new);
        truncated |= cut_old || cut_new;
        request["old"] = json!(old);
        request["new"] = json!(new);
    }
    let prompt = agent.map_or_else(prompt::approval, |agent| agent.prompt(payload));
    // A question or a plan goes to the card whole, in the prompt: only a tool's detail is cut.
    request["truncated"] = json!(truncated && prompt.kind == "approval");
    request["prompt"] = serde_json::to_value(prompt).unwrap_or_default();
    request["terminalAsks"] = json!(agent.is_some_and(Agent::asks_beside_hook));
    request
}

/// The hook's output for `answer`, written by the CLI's adapter; None answers nothing, and the CLI
/// asks in its terminal. A request too long to have been shown whole is never allowed.
fn hook_output(payload: &Value, agent: Option<Agent>, truncated: bool, answer: &Answer) -> Option<Value> {
    let Answer::Reply(reply) = answer else { return None };
    let prompt = agent.map_or_else(prompt::approval, |agent| agent.prompt(payload));
    let lasting;
    let reply = if reply.choice == prompt::LASTING {
        lasting = Reply { choice: prompt.lasting()?.to_owned(), ..reply.clone() };
        &lasting
    } else {
        reply
    };
    let choice = prompt.choices.iter().find(|choice| choice.id == reply.choice)?;
    if truncated && choice.role == "allow" {
        return None;
    }
    match agent {
        Some(agent) => agent.hook_reply(payload, &prompt, reply),
        None => prompt::plain_reply(&prompt, reply),
    }
}

/// One offered request. Dropped however the hook's request ends — answered, timed out, or
/// abandoned when the CLI kills the hook mid-wait (an interrupt) — so the entry never leaks and
/// the app always hears how it ended: `answered`, `terminal` (the CLI shows its own prompt), or
/// `cancelled` (nothing is waiting any more).
struct Offer {
    id: String,
    run_id: String,
    permissions: Permissions,
    events: broadcast::Sender<Value>,
    outcome: &'static str,
    choice: Option<&'static str>,
}

impl Drop for Offer {
    fn drop(&mut self) {
        self.permissions.forget(&self.id);
        let _ = self.events.send(
            crate::Event::AgentPermissionDone {
                id: self.id.clone(),
                run_id: self.run_id.clone(),
                outcome: self.outcome,
                choice: self.choice,
            }
            .into(),
        );
    }
}

/// Ends once the prompt was turned down in the terminal, where that shows its own beside the hook.
async fn declined(payload: &Value, agent: Option<Agent>) {
    let length = |path: &str| std::fs::metadata(path).map_or(0, |file| file.len());
    let (Some(agent), Some(path)) = (agent.filter(|agent| agent.asks_beside_hook()), payload["transcript_path"].as_str()) else {
        return std::future::pending().await;
    };
    let from = length(path);
    let mut read = from;
    loop {
        tokio::time::sleep(Duration::from_secs(1)).await;
        let now = length(path);
        if now == read {
            continue;
        }
        read = now;
        let payload = payload.clone();
        if tokio::task::spawn_blocking(move || agent.declined(&payload, from)).await.unwrap_or(false) {
            return;
        }
    }
}

/// The hook's request. It answers with the hook's output: a decision, or an empty body, which
/// both CLIs take as "no decision" and show their own prompt.
pub async fn request(
    State(app): State<AppState>,
    headers: HeaderMap,
    Query(query): Query<HookQuery>,
    Json(payload): Json<Value>,
) -> Response {
    let pass = || StatusCode::NO_CONTENT.into_response();
    if crate::local::foreign_origin(&headers) {
        return StatusCode::FORBIDDEN.into_response();
    }
    let run_id = query.run_id.unwrap_or_default();
    if run_id.is_empty() {
        return pass();
    }
    let (sender, receiver) = oneshot::channel();
    let mut offer = Offer {
        id: Uuid::new_v4().to_string(),
        run_id,
        permissions: app.permissions.clone(),
        events: app.events.clone(),
        outcome: "cancelled",
        choice: None,
    };
    let agent = query.cli.as_deref().and_then(Agent::of);
    let request = describe(&payload, agent);
    let truncated = request["truncated"].as_bool().unwrap_or(true);
    let cli = query.cli.unwrap_or_default();
    let waiting = Waiting {
        id: offer.id.clone(),
        cli: cli.clone(),
        tool: payload["tool_name"].as_str().unwrap_or("Tool").to_owned(),
        input: payload["tool_input"].clone(),
        request: request.clone(),
        at: chrono::Utc::now(),
    };
    app.permissions.offer(&offer.id, &offer.run_id, waiting, sender);
    let offered = app.events.send(
        crate::Event::AgentPermission { id: offer.id.clone(), run_id: offer.run_id.clone(), request, cli }.into(),
    );
    let answer = if offered.is_ok() {
        tokio::select! {
            answer = tokio::time::timeout(wait(agent), receiver) => answer.ok().and_then(Result::ok),
            _ = declined(&payload, agent) => Some(Answer::Withdraw),
        }
    } else {
        None
    };
    let output = answer.as_ref().and_then(|answer| hook_output(&payload, agent, truncated, answer));
    offer.outcome = match (&output, &answer) {
        (Some(_), _) => "answered",
        (None, Some(Answer::Withdraw)) => "cancelled",
        (None, _) => "terminal",
    };
    drop(offer);
    match output {
        Some(output) => ([(header::CONTENT_TYPE, "application/json")], output.to_string()).into_response(),
        None => pass(),
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ScreenBody {
    id: String,
    run_id: String,
    cli: String,
    tool: String,
    detail: String,
    #[serde(default)]
    reason: String,
}

/// What an agent asks in its terminal and no hook told of, as the app reads it on the screen: offered with the hooks' own, to the same
/// screens, until it is answered or gone from there (`gone`). A yes or a no is all it takes, and its answer goes to the app, in
/// `agent-permission-done`, to be pressed.
pub async fn screen(State(app): State<AppState>, headers: HeaderMap, Json(body): Json<ScreenBody>) -> StatusCode {
    if crate::local::foreign_origin(&headers) {
        return StatusCode::FORBIDDEN;
    }
    if body.id.is_empty() || body.run_id.is_empty() {
        return StatusCode::BAD_REQUEST;
    }
    let payload = json!({ "tool_name": body.tool, "tool_input": { "command": body.detail, "description": body.reason } });
    let mut request = describe(&payload, Agent::of(&body.cli));
    request["prompt"] = json!({ "kind": "approval", "choices": [{ "id": "allow", "role": "allow" }, { "id": "deny", "role": "deny" }] });
    // It is up in the terminal meanwhile, whatever CLI it is.
    request["terminalAsks"] = json!(true);
    let truncated = request["truncated"] != false;
    let (sender, receiver) = oneshot::channel();
    let offer = Offer {
        id: body.id.clone(),
        run_id: body.run_id.clone(),
        permissions: app.permissions.clone(),
        events: app.events.clone(),
        outcome: "cancelled",
        choice: None,
    };
    let waiting = Waiting {
        id: body.id.clone(),
        cli: body.cli.clone(),
        tool: body.tool,
        input: payload["tool_input"].clone(),
        request: request.clone(),
        at: chrono::Utc::now(),
    };
    app.permissions.offer(&offer.id, &offer.run_id, waiting, sender);
    app.publish(crate::Event::AgentPermission { id: body.id, run_id: body.run_id, request, cli: body.cli });
    tokio::spawn(async move {
        // All of it, or it would be dropped, and told of as over, before this waits.
        let mut offer = offer;
        (offer.outcome, offer.choice) = match receiver.await {
            Ok(Answer::Reply(reply)) => match reply.choice.as_str() {
                "allow" if !truncated => ("answered", Some("allow")),
                "deny" => ("answered", Some("deny")),
                _ => ("terminal", None),
            },
            Ok(Answer::Pass) => ("terminal", None),
            Ok(Answer::Withdraw) | Err(_) => ("cancelled", None),
        };
    });
    StatusCode::NO_CONTENT
}

#[derive(Deserialize)]
pub struct AnswerBody {
    id: String,
    /// `allow`, `deny`, `allow-lasting` (`prompt::LASTING`), or `pass` to hand the prompt back to
    /// the terminal: the chat view's answer, for a card that offers only those. `unshown` hands it back
    /// too, once no phone shows it either: the app's word that nothing on this Mac does. `shown` takes that back.
    /// `gone`: one the app read from the terminal's screen (`screen`) is not there any more.
    #[serde(default)]
    decision: Option<String>,
    /// A choice the prompt offered, by its id, with what goes with it (`prompt::Reply`).
    #[serde(default)]
    reply: Option<Reply>,
}

/// An answer runs a tool on the person's behalf, so a page in a browser must not reach it.
pub async fn answer(
    State(app): State<AppState>,
    headers: HeaderMap,
    Json(body): Json<AnswerBody>,
) -> StatusCode {
    if crate::local::foreign_origin(&headers) {
        return StatusCode::FORBIDDEN;
    }
    if body.reply.is_none() && body.decision.as_deref() == Some("unshown") {
        return if app.permissions.unshown(&body.id).await { StatusCode::NO_CONTENT } else { StatusCode::GONE };
    }
    if body.reply.is_none() && body.decision.as_deref() == Some("shown") {
        return if app.permissions.shown(&body.id).await { StatusCode::NO_CONTENT } else { StatusCode::GONE };
    }
    let answer = match (body.reply, body.decision.as_deref()) {
        (Some(reply), _) => Answer::Reply(reply),
        (None, Some("pass")) => Answer::Pass,
        (None, Some("gone")) => Answer::Withdraw,
        (None, Some(decision @ ("allow" | "deny" | prompt::LASTING))) => Answer::Reply(Reply::choice(decision)),
        _ => return StatusCode::BAD_REQUEST,
    };
    if app.permissions.answer(&body.id, answer).await {
        StatusCode::NO_CONTENT
    } else {
        StatusCode::GONE
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn describes_a_command_and_a_file_edit() {
        let claude = Some(Agent::Claude);
        let mut bash = describe(&json!({"tool_name":"Bash","tool_input":{"command":"gh repo view","description":"Check the branch"}}), claude);
        assert_eq!(bash["prompt"]["kind"], "approval");
        bash.as_object_mut().unwrap().remove("prompt");
        assert_eq!(bash, json!({"tool":"Bash","kind":"run","detail":"gh repo view","reason":"Check the branch","truncated":false,"terminalAsks":true}));
        let edit = describe(&json!({"tool_name":"Edit","tool_input":{"file_path":"/a/b.rs","old_string":"x","new_string":"y"}}), claude);
        assert_eq!((edit["detail"].as_str(), edit["old"].as_str(), edit["new"].as_str()), (Some("/a/b.rs"), Some("x"), Some("y")));
        let multi = describe(&json!({"tool_name":"MultiEdit","tool_input":{"file_path":"/a","edits":[{"old_string":"a","new_string":"b"},{"old_string":"c","new_string":"d"}]}}), claude);
        assert_eq!((multi["old"].as_str(), multi["new"].as_str()), (Some("a\n⋯\nc"), Some("b\n⋯\nd")));
        let write = describe(&json!({"tool_name":"Write","tool_input":{"file_path":"/n.txt","content":"hi"}}), claude);
        assert_eq!((write["old"].as_str(), write["new"].as_str()), (Some(""), Some("hi")));
        let argv = describe(&json!({"tool_name":"shell","tool_input":{"command":["git","push"]}}), Some(Agent::Codex));
        assert_eq!(argv["detail"], "git push");
        assert!(argv.get("old").is_none());
        assert_eq!(argv["kind"], "run", "another CLI's name for the same kind of tool");
        assert_eq!(argv["terminalAsks"], false, "Codex's terminal waits on the hook to ask");
        let unknown = describe(&json!({"tool_name":"Edit","tool_input":{"file_path":"/a"}}), None);
        assert_eq!((unknown["kind"].as_str(), unknown.get("old")), (Some("other"), None), "a CLI the app does not know");
        assert_eq!(unknown["prompt"]["kind"], "approval", "asked as yes or no");
    }

    /// Every way Codex 0.178.0 asks through the hook (`ApprovalAction::permission_request_payload`
    /// in `core/src/tools/approvals.rs`), as the card reads it. Its questions and plans never do.
    #[test]
    fn every_codex_request_reads_as_an_approval() {
        let codex = Some(Agent::Codex);
        let read = |tool: &str, input: Value| describe(&json!({"hook_event_name":"PermissionRequest","tool_name":tool,"tool_input":input}), codex);
        let shell = read("Bash", json!({"command":"touch made.txt","description":"Create the file outside the sandbox"}));
        assert_eq!((shell["kind"].as_str(), shell["detail"].as_str(), shell["reason"].as_str()),
                   (Some("run"), Some("touch made.txt"), Some("Create the file outside the sandbox")));
        let network = read("Bash", json!({"command":"curl https://api.example.com","description":"network-access api.example.com"}));
        assert_eq!(network["reason"], "network-access api.example.com");
        let patch = read("apply_patch", json!({"command":"*** Begin Patch\n*** Add File: a.txt\n+x\n*** End Patch\n"}));
        assert_eq!((patch["kind"].as_str(), patch["detail"].as_str().map(|d| d.starts_with("*** Begin Patch"))), (Some("patch"), Some(true)));
        let mcp = read("mcp__fs__read", json!({"path":"/etc/hosts"}));
        assert_eq!((mcp["kind"].as_str(), mcp["detail"].as_str()), (Some("other"), Some("/etc/hosts")));
        let more = read("request_permissions", json!({"reason":"Needs the network for npm","permissions":{"network":{"enabled":true}}}));
        assert_eq!(more["reason"], "Needs the network for npm");
        let typed = read("write_stdin", json!({"session_id":3,"chars":"y\n","tty":true}));
        assert_eq!(typed["detail"], "y\n");
        for request in [shell, network, patch, mcp, more, typed] {
            assert_eq!(request["prompt"], json!({"kind":"approval","choices":[{"id":"allow","role":"allow"},{"id":"deny","role":"deny","takesText":true}]}));
        }
    }

    /// Codex fails closed on `updatedInput`, `updatedPermissions` and `interrupt`
    /// (`permission-request.command.output.schema.json`): its answers carry none of them.
    #[test]
    fn codex_answers_carry_only_what_it_takes() {
        let bash = json!({"tool_name":"Bash","tool_input":{"command":"ls"}});
        let note = Answer::Reply(Reply { choice: "deny".into(), text: Some("Use rg".into()), ..Reply::default() });
        for answer in [Answer::Reply(Reply::choice("allow")), note] {
            let decision = hook_output(&bash, Some(Agent::Codex), false, &answer).unwrap()["hookSpecificOutput"]["decision"].clone();
            let keys: Vec<&String> = decision.as_object().unwrap().keys().collect();
            assert!(keys.iter().all(|key| ["behavior", "message"].contains(&key.as_str())), "{decision}");
        }
    }

    /// One read from the terminal's screen waits with the hooks' own, is answered as they are, and its answer goes to the app.
    #[tokio::test]
    async fn one_from_the_screen_waits_and_its_answer_is_told() {
        let dir = tempfile::tempdir().unwrap();
        let app = AppState::new(crate::Database::open(dir.path()).unwrap(), None);
        let mut events = app.events.subscribe();
        let ask = |id: &str, detail: String| {
            let body = ScreenBody { id: id.into(), run_id: "r".into(), cli: "codex".into(), tool: "Bash".into(), detail, reason: "Make a file".into() };
            screen(State(app.clone()), HeaderMap::new(), Json(body))
        };
        let mut done = async || loop {
            let event = events.recv().await.unwrap();
            if event["type"] == "agent-permission-done" { return event }
        };
        assert_eq!(ask("one", "touch /etc/x".into()).await, StatusCode::NO_CONTENT);
        let (waiting, _) = app.permissions.waiting("r").await;
        assert_eq!((waiting.len(), waiting[0].request["detail"].as_str(), waiting[0].request["terminalAsks"].as_bool()), (1, Some("touch /etc/x"), Some(true)));
        assert_eq!(waiting[0].request["prompt"]["choices"], json!([{"id":"allow","role":"allow"},{"id":"deny","role":"deny"}]));
        assert!(app.permissions.answer_from_afar("r", "one", Reply::choice("allow-always")).await.is_err(), "it was not offered");
        app.permissions.answer_from_afar("r", "one", Reply::choice("allow")).await.unwrap();
        let told = done().await;
        assert_eq!((told["id"].as_str(), told["outcome"].as_str(), told["choice"].as_str()), (Some("one"), Some("answered"), Some("allow")));

        // Gone from the terminal, and one too long to be shown whole.
        ask("two", "ls".into()).await;
        app.permissions.answer("two", Answer::Withdraw).await;
        let told = done().await;
        assert_eq!((told["outcome"].as_str(), told.get("choice")), (Some("cancelled"), None));
        ask("three", "x".repeat(MAX_DETAIL + 1)).await;
        assert!(app.permissions.answer_from_afar("r", "three", Reply::choice("allow")).await.is_err());
        app.permissions.answer("three", Answer::Reply(Reply::choice("allow"))).await;
        assert_eq!(done().await["outcome"], "terminal");
        assert!(app.permissions.waiting("r").await.0.is_empty());
    }

    #[test]
    fn a_long_plan_is_shown_whole_rather_than_cut() {
        let plan = describe(&json!({"tool_name":"ExitPlanMode","tool_input":{"plan":"x".repeat(MAX_DETAIL + 1)}}), Some(Agent::Claude));
        assert_eq!((plan["truncated"].as_bool(), plan["prompt"]["plan"].as_str().map(str::len)), (Some(false), Some(MAX_DETAIL + 1)));
    }

    #[tokio::test]
    async fn a_call_that_ran_answers_only_the_oldest_prompt_about_it() {
        let permissions = Permissions::new();
        let (first, first_rx) = oneshot::channel();
        let (second, _keep) = oneshot::channel();
        permissions.offer("first", "run", waiting("first"), first);
        let later = Waiting { at: chrono::Utc::now() + chrono::Duration::seconds(1), ..waiting("second") };
        permissions.offer("second", "run", later, second);
        permissions.withdraw_call("run", "Bash", &json!({"command": "ls"}));
        assert_eq!(first_rx.await.unwrap(), Answer::Withdraw);
        let (listed, _) = permissions.waiting("run").await;
        assert_eq!(listed.iter().map(|w| w.id.as_str()).collect::<Vec<_>>(), ["second"]);
    }

    #[test]
    fn a_request_too_long_to_show_says_so() {
        let long = "x".repeat(MAX_DETAIL + 1);
        let bash = describe(&json!({"tool_name":"Bash","tool_input":{"command":long}}), Some(Agent::Claude));
        assert_eq!((bash["truncated"].as_bool(), bash["detail"].as_str().map(str::len)), (Some(true), Some(MAX_DETAIL)));
        let write = describe(&json!({"tool_name":"Write","tool_input":{"file_path":"/a","content":long}}), Some(Agent::Claude));
        assert_eq!(write["truncated"], true);
    }

    #[test]
    fn answers_match_the_hook_schema() {
        let bash = json!({"tool_name":"Bash","tool_input":{"command":"ls"}});
        let reply = |choice: &str| Answer::Reply(Reply::choice(choice));
        for agent in [Some(Agent::Claude), Some(Agent::Codex), None] {
            assert_eq!(
                hook_output(&bash, agent, false, &reply("allow")).unwrap(),
                json!({"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow"}}})
            );
            let deny = hook_output(&bash, agent, false, &reply("deny")).unwrap();
            assert_eq!(deny["hookSpecificOutput"]["decision"]["behavior"], "deny");
            assert!(hook_output(&bash, agent, false, &Answer::Pass).is_none());
            assert!(hook_output(&bash, agent, false, &Answer::Withdraw).is_none());
            assert!(hook_output(&bash, agent, true, &reply("allow")).is_none(), "never allowed unseen");
            assert!(hook_output(&bash, agent, true, &reply("deny")).is_some(), "a refusal needs nothing shown");
        }
    }

    /// A page with only Synara's approval actions answers "Always allow" as `allow-lasting`: the
    /// approval's allow that keeps something for this session alone, or nothing where it has none.
    #[test]
    fn always_allow_is_the_prompts_own_lasting_allow() {
        let lasting = Answer::Reply(Reply::choice(prompt::LASTING));
        let kept = json!({"tool_name":"Bash","tool_input":{"command":"npm test"},
            "permission_suggestions":[{"type":"addRules","rules":[{"toolName":"Bash","ruleContent":"npm test:*"}],
                                       "behavior":"allow","destination":"session"}]});
        let claude = hook_output(&kept, Some(Agent::Claude), false, &lasting).unwrap();
        assert_eq!(claude["hookSpecificOutput"]["decision"]["updatedPermissions"], kept["permission_suggestions"]);
        let mut everywhere = kept.clone();
        everywhere["permission_suggestions"][0]["destination"] = json!("userSettings");
        assert!(hook_output(&everywhere, Some(Agent::Claude), false, &lasting).is_none(), "a rule for every project is not this session's");
        let plan = json!({"tool_name":"ExitPlanMode","tool_input":{"plan":"1. Do it"}});
        assert!(hook_output(&plan, Some(Agent::Claude), false, &lasting).is_none(), "a plan the page cannot show whole");
        let bash = json!({"tool_name":"Bash","tool_input":{"command":"ls"}});
        assert!(hook_output(&bash, Some(Agent::Claude), false, &lasting).is_none(), "nothing to keep: the terminal asks");
        assert!(hook_output(&bash, Some(Agent::Codex), false, &lasting).is_none());
        assert!(hook_output(&kept, Some(Agent::Claude), true, &lasting).is_none(), "never allowed unseen");
    }

    #[tokio::test]
    async fn a_withdrawn_offer_ends_for_its_terminal_alone() {
        let permissions = Permissions::new();
        let (ran, ran_rx) = oneshot::channel();
        let (other_call, other_call_rx) = oneshot::channel();
        let (elsewhere, _keep) = oneshot::channel();
        permissions.offer("ran", "run", waiting("ran"), ran);
        let other = Waiting { input: json!({"command": "pwd"}), ..waiting("other") };
        permissions.offer("other", "run", other, other_call);
        permissions.offer("elsewhere", "run2", waiting("elsewhere"), elsewhere);
        permissions.withdraw_call("run", "Bash", &json!({"command": "ls"}));
        assert_eq!(ran_rx.await.unwrap(), Answer::Withdraw);
        let (listed, _) = permissions.waiting("run").await;
        assert_eq!(listed.iter().map(|w| w.id.as_str()).collect::<Vec<_>>(), ["other"], "another call still asks");
        permissions.withdraw_run("run");
        assert_eq!(other_call_rx.await.unwrap(), Answer::Withdraw);
        assert_eq!(permissions.waiting("run2").await.0.len(), 1, "another terminal's offer stands");
    }

    fn waiting(id: &str) -> Waiting {
        Waiting {
            id: id.into(),
            cli: "claude".into(),
            tool: "Bash".into(),
            input: json!({"command": "ls"}),
            request: json!({}),
            at: chrono::Utc::now(),
        }
    }

    #[tokio::test(start_paused = true)]
    async fn a_prompt_nothing_here_shows_waits_only_while_a_phone_does() {
        let permissions = Permissions::new();
        let (nobody, nobody_rx) = oneshot::channel();
        permissions.offer("nobody", "run", waiting("nobody"), nobody);
        assert!(permissions.unshown("nobody").await);
        assert_eq!(nobody_rx.await.unwrap(), Answer::Pass, "no phone looks: the terminal asks at once");
        permissions.look("run");
        let (seen, mut seen_rx) = oneshot::channel();
        permissions.offer("seen", "run", waiting("seen"), seen);
        assert!(permissions.unshown("seen").await);
        for _ in 0..4 {
            tokio::time::sleep(LOOK / 2).await;
            permissions.look("run");
        }
        assert!(seen_rx.try_recv().is_err(), "it waits for as long as the phone reads");
        let left = tokio::time::Instant::now();
        assert_eq!(seen_rx.await.unwrap(), Answer::Pass, "the phone left");
        assert!(left.elapsed() <= LOOK + Duration::from_secs(2));

        // Opened on the Mac meanwhile, it is the Mac's, and the phone's leaving takes nothing away.
        permissions.look("run");
        let (opened, mut opened_rx) = oneshot::channel();
        permissions.offer("opened", "run", waiting("opened"), opened);
        assert!(permissions.unshown("opened").await && permissions.shown("opened").await);
        tokio::time::sleep(LOOK * 3).await;
        assert!(opened_rx.try_recv().is_err());
        assert!(!permissions.pass_from_afar("other", "opened").await, "another session's");
        assert!(permissions.pass_from_afar("run", "opened").await);
        assert_eq!(opened_rx.await.unwrap(), Answer::Pass);
    }

    #[tokio::test]
    async fn a_prompt_turned_down_in_claudes_terminal_is_over() {
        use std::io::Write;
        let folder = tempfile::tempdir().unwrap();
        let path = folder.path().join("t.jsonl");
        let mut file = std::fs::File::create(&path).unwrap();
        let call = |id: &str, command: &str| json!({"type":"assistant","message":{"content":[{"type":"tool_use","id":id,"name":"Bash","input":{"command":command}}]}});
        let result = |id: &str, error: bool| json!({"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":id,"is_error":error,"content":"x"}]}});
        writeln!(file, "{}\n{}\n{}\n{}", call("t0", "ls"), result("t0", true), call("t1", "ls"), call("t2", "pwd")).unwrap();
        let from = file.metadata().unwrap().len();
        let payload = json!({"tool_name":"Bash","tool_input":{"command":"ls"},"transcript_path":path});
        let declined_now = || Agent::Claude.declined(&payload, from);
        assert!(!declined_now(), "one turned down before is not this one");
        writeln!(file, "{}", result("t2", true)).unwrap();
        assert!(!declined_now(), "another call's");
        let watched = tokio::time::timeout(Duration::from_secs(10), declined(&payload, Some(Agent::Claude)));
        writeln!(file, "{}", result("t1", true)).unwrap();
        assert!(declined_now());
        let stopped = json!({"type":"user","message":{"content":[{"type":"text","text":"[Request interrupted by user for tool use]"}]}});
        let (over, _) = tokio::join!(watched, async {
            tokio::time::sleep(Duration::from_millis(200)).await;
            writeln!(file, "{stopped}").unwrap();
        });
        assert!(over.is_ok(), "Esc ends whatever it asked");
        assert!(!Agent::Codex.declined(&payload, 0));
    }

    #[tokio::test]
    async fn a_paired_device_answers_only_what_it_was_shown() {
        let permissions = Permissions::new();
        let offer = |id: &str, payload: Value| {
            let (sender, receiver) = oneshot::channel();
            permissions.offer(id, "run", Waiting { request: describe(&payload, Some(Agent::Claude)), ..waiting(id) }, sender);
            receiver
        };
        let code = |result: Result<Waiting, ApiError>| result.map(|offer| offer.id).map_err(|error| error.into_response().status().as_u16());
        let suggests = |place: &str| json!({"tool_name":"Bash","tool_input":{"command":"npm test"},
            "permission_suggestions":[{"type":"addRules","rules":[{"toolName":"Bash","ruleContent":"npm test:*"}],"behavior":"allow","destination":place}]});
        let from = |run: &'static str, id: &'static str, reply: Reply| {
            let permissions = permissions.clone();
            async move { code(permissions.answer_from_afar(run, id, reply).await) }
        };
        let kept = offer("kept", suggests("userSettings"));
        assert_eq!(from("run", "kept", Reply::choice("allow-always")).await, Err(403), "a rule for later is given on the Mac");
        assert_eq!(from("run", "kept", Reply::choice("allow-edits")).await, Err(403), "never offered");
        assert_eq!(from("other", "kept", Reply::choice("allow")).await, Err(410), "another session's");
        assert_eq!(from("run", "kept", Reply::choice("allow")).await, Ok("kept".into()));
        assert_eq!(kept.await.unwrap(), Answer::Reply(Reply::choice("allow")));
        let next = offer("next", suggests("session"));
        assert_eq!(from("run", "kept", Reply::choice("allow")).await, Err(410), "said again, it answers nothing that came after");
        assert_eq!(from("run", "next", Reply::choice("allow-always")).await, Ok("next".into()), "this session's alone");
        drop(next);
        let _long = offer("long", json!({"tool_name":"Bash","tool_input":{"command":"x".repeat(MAX_DETAIL + 1)}}));
        assert_eq!(from("run", "long", Reply::choice("allow")).await, Err(403), "never allowed unseen");
        assert_eq!(from("run", "long", Reply::choice("deny")).await, Ok("long".into()));
        let _asked = offer("asked", json!({"tool_name":"AskUserQuestion","tool_input":{"questions":[{"question":"A?","options":[]},{"question":"B?","options":[]}]}}));
        let mut reply = Reply::choice("answer");
        reply.answers.insert("q-0".into(), json!(["Yes"]));
        assert_eq!(from("run", "asked", reply.clone()).await, Err(400), "one of two");
        reply.answers.insert("q-1".into(), json!(["No"]));
        assert_eq!(from("run", "asked", reply).await, Ok("asked".into()));
    }

    #[tokio::test]
    async fn a_terminal_lists_only_its_own_waiting_requests() {
        let permissions = Permissions::new();
        let (first, _keep_first) = oneshot::channel();
        let (other, _keep_other) = oneshot::channel();
        permissions.offer("a", "run", waiting("a"), first);
        permissions.offer("b", "elsewhere", waiting("b"), other);
        let (listed, before) = permissions.waiting("run").await;
        assert_eq!(listed.iter().map(|w| w.id.as_str()).collect::<Vec<_>>(), ["a"]);
        assert!(permissions.answer("a", Answer::Reply(Reply::choice("allow"))).await);
        let (listed, after) = permissions.waiting("run").await;
        assert!(listed.is_empty() && after >= before, "an answer takes it, and moves the time on");
    }

    #[tokio::test]
    async fn an_abandoned_offer_is_removed_and_reported() {
        let permissions = Permissions::new();
        let (events, mut heard) = broadcast::channel(4);
        let (sender, receiver) = oneshot::channel();
        permissions.offer("abandoned", "run", waiting("abandoned"), sender);
        drop(Offer {
            id: "abandoned".into(),
            run_id: "run".into(),
            permissions: permissions.clone(),
            events,
            outcome: "cancelled", choice: None,
        });
        assert!(!permissions.answer("abandoned", Answer::Pass).await, "nothing is waiting");
        assert!(receiver.await.is_err(), "the hook's side was dropped with the offer");
        let done = heard.try_recv().unwrap();
        assert_eq!((done["type"].as_str(), done["outcome"].as_str()), (Some("agent-permission-done"), Some("cancelled")));
    }

    #[tokio::test]
    async fn an_answer_reaches_the_hook_that_is_waiting_once() {
        let permissions = Permissions::new();
        let (sender, receiver) = oneshot::channel();
        permissions.offer("asked", "run", waiting("asked"), sender);
        assert!(permissions.answer("asked", Answer::Reply(Reply::choice("deny"))).await);
        assert_eq!(receiver.await.unwrap(), Answer::Reply(Reply::choice("deny")));
        assert!(!permissions.answer("asked", Answer::Pass).await, "taken already");
        let (sender, receiver) = oneshot::channel();
        permissions.offer("gone", "run", waiting("gone"), sender);
        drop(receiver);
        assert!(!permissions.answer("gone", Answer::Pass).await, "the hook stopped waiting");
    }
}
