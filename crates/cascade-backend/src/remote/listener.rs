//! What another Mac reaches: a TLS server whose every request needs a paired client's token, and
//! whose routes are named one by one here. Nothing falls through to the loopback router
//! (`build_app`), which has no authentication and trusts its callers.

use std::{collections::HashMap, convert::Infallible, net::IpAddr, sync::Arc, time::Duration};

use axum::{
    extract::{rejection::JsonRejection, DefaultBodyLimit, Query, Request, State},
    http::{header, HeaderValue, StatusCode},
    middleware::{self, Next},
    response::{
        sse::{Event, KeepAlive},
        IntoResponse, Response, Sse,
    },
    routing::{get, post},
    Extension, Json, Router,
};
use futures_util::StreamExt;
use hyper_util::rt::{TokioIo, TokioTimer};
use serde_json::{json, Value};
use tokio::{
    io::{AsyncRead, AsyncWrite},
    net::TcpListener,
    sync::{broadcast::{self, error::RecvError}, Semaphore},
    task::JoinSet,
};
use tokio_rustls::TlsAcceptor;
use tokio_stream::wrappers::BroadcastStream;
use tower::Service;
use tower_http::set_header::SetResponseHeaderLayer;

use super::{compression, delta, invitations, pairing, punch, quic, store, terminal, tunnels};

#[derive(Clone, Copy)]
struct Packed(bool);
use crate::{
    chat::{self, RpcError},
    error::ApiError,
    routes, AppState,
};

/// The chat calls a paired Mac may make: reads only. Anything else is `403`.
pub(crate) const CHAT_METHODS: &[&str] = &[
    "orchestration.getShellSnapshot",
    "orchestration.getThreadDetailSnapshot",
    "orchestration.getTurnDiff",
    "orchestration.getFullThreadDiff",
    "orchestration.getInlineVisual",
    "chat.listThreads",
    "chat.providerStatuses",
];

/// The events a paired Mac's stream carries (`Event`'s `type`s), and a `sync` that names no scope: a project
/// was made, changed or deleted.
pub(crate) const EVENTS: &[&str] = &["tasks", "session-status", "session-command-done", "chat-thread", "chat-shell", "chat-removed", "reload"];

/// How often an idle stream says it is alive; a paired Mac drops one silent for three times as
/// long (`client::SILENT`).
const KEEP_ALIVE: Duration = if cfg!(test) { Duration::from_millis(300) } else { Duration::from_secs(15) };

/// How long a connection may take to finish its TLS handshake, and then each request's headers,
/// the first and every one after it on a kept-alive connection (`pool::OLD` is shorter): a peer that opens
/// connections and sends nothing has them closed rather than holding the app's descriptors.
const HANDSHAKE: Duration = Duration::from_secs(10);
const HEADER_READ: Duration = if cfg!(test) { Duration::from_millis(500) } else { Duration::from_secs(60) };

/// Connections served at once, handshakes included. Past it a new one is closed as it comes:
/// a paired Mac holds a few (its stream and a request or two), and the app's descriptors are few.
pub(crate) const CONNECTIONS: usize = if cfg!(test) { 9 } else { 48 };
/// Of those, the most one address may hold: one device on the network, paired or not, cannot
/// take every slot from the others.
pub(crate) const PER_SOURCE: usize = if cfg!(test) { 8 } else { 12 };
/// And the most one global IPv6 /64 may hold, since a device can take as many addresses in its
/// network as it likes; the Macs sharing that network share this, so it is most of the whole.
pub(crate) const PER_NETWORK: usize = CONNECTIONS * 3 / 4;

/// What a connection from `address` is counted under, each with its limit: the address itself,
/// and for a global IPv6 address its /64 too. Link-local (`fe80::/10`, which every Mac on the
/// link shares as a /64) and IPv4 count by address alone.
pub(crate) fn sources(address: IpAddr) -> Vec<(Source, usize)> {
    let address = address.to_canonical();
    let mut counted = vec![(Source::Address(address), PER_SOURCE)];
    if let IpAddr::V6(v6) = address {
        if !v6.is_unicast_link_local() && !v6.is_loopback() {
            counted.push((Source::Network(std::net::Ipv6Addr::from(v6.to_bits() & !((1u128 << 64) - 1))), PER_NETWORK));
        }
    }
    counted
}

/// A key connections are counted under: an address, or a global IPv6 /64. Apart, so an address
/// whose low 64 bits are zero is not its own network.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub(crate) enum Source {
    Address(IpAddr),
    Network(std::net::Ipv6Addr),
}

/// The connections each address and network holds now. A short lock, never held across an await.
#[derive(Default)]
pub(crate) struct Sources(std::sync::Mutex<HashMap<Source, usize>>);

/// A connection's share of the slots, given back when it ends.
pub(crate) struct SourceSlot {
    sources: Arc<Sources>,
    counted: Vec<Source>,
}

impl Sources {
    pub(crate) fn take(self: &Arc<Self>, address: IpAddr) -> Option<SourceSlot> {
        let counted = sources(address);
        let mut held = self.0.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        if counted.iter().any(|(key, limit)| held.get(key).copied().unwrap_or(0) >= *limit) {
            return None;
        }
        for (key, _) in &counted {
            *held.entry(*key).or_default() += 1;
        }
        Some(SourceSlot { sources: self.clone(), counted: counted.into_iter().map(|(key, _)| key).collect() })
    }
}

impl Drop for SourceSlot {
    fn drop(&mut self) {
        let mut held = self.sources.0.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        for key in &self.counted {
            if let Some(count) = held.get_mut(key) {
                *count -= 1;
                if *count == 0 {
                    held.remove(key);
                }
            }
        }
    }
}

/// The most a pairing request's body may take to arrive.
const PAIR_BODY: Duration = if cfg!(test) { Duration::from_millis(500) } else { Duration::from_secs(10) };

/// The client a request was authorised as, for the handlers that need it.
#[derive(Clone)]
pub(super) struct Client(pub(super) String);

/// How a new device may pair on a connection: on the listener by the code or a link; not at all on a
/// tunnel, which is made for a device already paired and whose port is open to the internet. One made for an
/// invitation takes its token alone (`invitations`), which cannot be guessed as six digits can.
#[derive(Clone, Copy, PartialEq)]
pub(crate) enum Pairing {
    Offered,
    Refused,
    Invited,
}

pub(crate) fn router(state: AppState, pairing: Pairing) -> Router {
    use tower_http::compression::{CompressionLayer, CompressionLevel, predicate::SizeAbove};
    let no_store = SetResponseHeaderLayer::overriding(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
    let paired = Router::new()
        .route("/api/backend/health", get(health))
        .route("/api/tasks", get(routes::get_tasks))
        .route("/api/projects", get(projects))
        .route("/api/session-status", get(session_status))
        .route("/api/session-transcript", get(session_transcript))
        .route("/api/session-sync", post(super::sync::session_sync))
        .route("/api/session-step", get(super::sync::session_step))
        .route("/api/session-page", get(super::sync::session_page))
        .route("/api/session-agent", get(session_agent))
        .route("/api/usage", get(usage))
        .route("/api/session-browser", post(super::browser::frame))
        .route("/api/session-completions", get(session_completions))
        .route("/api/session-command", post(session_command))
        .route("/api/handover/basis", get(super::handover::basis))
        .route("/api/handover/piece", post(super::handover::piece))
        .route("/api/handover/adopt", post(super::handover::adopt))
        .route("/api/session-answer", post(session_answer))
        .route("/api/session-asks", get(session_asks))
        .route("/api/chat/rpc", post(chat_rpc))
        .route("/api/reach", get(reach))
        .route("/api/notifications", post(notifications))
        .route("/api/drops", post(drops))
        .route("/api/session-input", post(session_input).layer(DefaultBodyLimit::max(160 * 1024)))
        .route("/api/session-input/compose", post(compose).layer(DefaultBodyLimit::max(160 * 1024)))
        .route("/api/session-input/send", post(send_chat).layer(DefaultBodyLimit::max(160 * 1024)))
        .route("/api/session-input/file", post(send_file))
        .route("/api/dictation/send", post(send_dictation).layer(DefaultBodyLimit::max(160 * 1024)))
        .route("/api/dictation", post(dictation).layer(DefaultBodyLimit::max(48 * 1024)))
        // Decode authenticated requests before JSON extraction. Pairing and streams stay separate.
        // A device packs any body worth it, so every route that takes one goes above this.
        .route_layer(middleware::from_fn(decode_request))
        // Under the compression, which packs what is left.
        .route_layer(middleware::from_fn_with_state(state.clone(), tell_changes))
        // Negotiated per JSON response. Never buffer events, PTY upgrades or pairing.
        .route_layer(CompressionLayer::new().quality(CompressionLevel::Precise(4)).compress_when(SizeAbove::new(1024)))
        .route("/api/stream", get(stream))
        .route("/api/terminal", get(open_terminal))
        .route(super::live::PATH, get(super::live::open))
        // Every route above needs a token of this Mac's own; those below are how a device gets one.
        .route_layer(middleware::from_fn_with_state(state.clone(), authorize));
    let invited = Router::new().route("/pair/request", post(invitations::ask)).route_layer(middleware::from_fn(whole));
    let routes = match pairing {
        Pairing::Refused => paired,
        Pairing::Invited => paired.merge(invited),
        Pairing::Offered => paired.merge(invited).merge(
            Router::new()
                .route("/pair/start", post(pairing::start))
                .route("/pair/finish", post(pairing::finish))
                .route_layer(middleware::from_fn_with_state(state.clone(), pairing_gate)),
        ),
    };
    routes
        .fallback(|| async { ApiError::not_found("Not found") })
        .layer(no_store)
        .layer(DefaultBodyLimit::max(compression::REQUEST_LIMIT))
        .with_state(state)
}

/// Anyone can reach the code's two steps: they are answered only while a window is open, before
/// their body is read.
async fn pairing_gate(State(state): State<AppState>, request: Request, next: Next) -> Response {
    if !pairing::accepting(&state) {
        return ApiError::not_found("not pairing").into_response();
    }
    whole(request, next).await
}

/// The body must come whole within `PAIR_BODY`, so a slow sender with no token cannot hold a slot.
async fn whole(request: Request, next: Next) -> Response {
    let (parts, body) = request.into_parts();
    match tokio::time::timeout(PAIR_BODY, axum::body::to_bytes(body, 64 * 1024)).await {
        Ok(Ok(bytes)) => next.run(Request::from_parts(parts, axum::body::Body::from(bytes))).await,
        Ok(Err(_)) => ApiError::bad_request("bad body").into_response(),
        Err(_) => ApiError::status(StatusCode::REQUEST_TIMEOUT, "too slow").into_response(),
    }
}

async fn decode_request(request: Request, next: Next) -> Response {
    let Some(encoding) = request.headers().get(header::CONTENT_ENCODING) else { return next.run(request).await };
    if encoding != "gzip" || request.headers().get_all(header::CONTENT_ENCODING).iter().count() != 1
        || !matches!(request.extensions().get::<Packed>(), Some(Packed(true))) {
        return ApiError::status(StatusCode::UNSUPPORTED_MEDIA_TYPE, "unsupported encoding").into_response();
    }
    let (mut parts, body) = request.into_parts();
    let Ok(bytes) = axum::body::to_bytes(body, compression::REQUEST_LIMIT).await else {
        return ApiError::bad_request("invalid compressed body").into_response();
    };
    let Ok(Ok(decoded)) = tokio::task::spawn_blocking(move || compression::inflate(&bytes, compression::REQUEST_LIMIT)).await else {
        return ApiError::bad_request("invalid compressed body").into_response();
    };
    parts.headers.remove(header::CONTENT_ENCODING);
    parts.headers.remove(header::CONTENT_LENGTH);
    next.run(Request::from_parts(parts, axum::body::Body::from(decoded))).await
}

/// A read that names the answer it has is answered with what changed since (`delta`).
async fn tell_changes(State(state): State<AppState>, request: Request, next: Next) -> Response {
    let Some(have) = request.headers().get(delta::HAVE).and_then(|have| have.to_str().ok()).map(str::to_owned) else {
        return next.run(request).await;
    };
    let response = next.run(request).await;
    if response.status() != StatusCode::OK {
        return response;
    }
    let (mut parts, body) = response.into_parts();
    let Ok(bytes) = axum::body::to_bytes(body, usize::MAX).await else {
        return ApiError::status(StatusCode::INTERNAL_SERVER_ERROR, "unreadable answer").into_response();
    };
    let kept = state.remote.sent.get(|hash| *hash == have);
    let told = tokio::task::spawn_blocking(move || {
        let whole = delta::hash(&bytes);
        let worth = (delta::MINIMUM..=delta::MAXIMUM).contains(&bytes.len());
        let changed = kept.filter(|_| worth).and_then(|kept| delta::encode(&kept, &bytes));
        (whole, worth.then(|| Arc::new(bytes.to_vec())), changed, bytes)
    })
    .await;
    let Ok((whole, keep, changed, bytes)) = told else {
        return ApiError::status(StatusCode::INTERNAL_SERVER_ERROR, "unreadable answer").into_response();
    };
    if let Ok(value) = HeaderValue::from_str(&whole) {
        parts.headers.insert(delta::WHOLE, value);
    }
    if let Some(keep) = keep {
        state.remote.sent.put(whole, keep);
    }
    parts.headers.remove(header::CONTENT_LENGTH);
    let body = match changed {
        Some(changed) => {
            parts.headers.insert(delta::DELTA, HeaderValue::from_static("1"));
            axum::body::Body::from(changed)
        }
        None => axum::body::Body::from(bytes),
    };
    Response::from_parts(parts, body)
}

async fn authorize(State(state): State<AppState>, mut request: Request, next: Next) -> Response {
    let token = request
        .headers()
        .get(header::AUTHORIZATION)
        .and_then(|value| value.to_str().ok())
        .and_then(|value| value.strip_prefix("Bearer "));
    let client = match token {
        Some(token) => store::client_for(&state.db, token).await,
        None => Ok(None),
    };
    match client {
        Ok(Some(id)) => {
            if let Some(proof) = request.extensions().get::<super::tunnels::Proof>() {
                proof.given();
            }
            super::used(&state, &id).await;
            request.extensions_mut().insert(Client(id));
            next.run(request).await
        }
        Ok(None) => {
            // Only a token refused (a request with none is anyone on the network), and seldom:
            // anyone can make up a token.
            if token.is_some() {
                super::log_seldom(&state, "info", "client_unauthorized", json!({}));
            }
            ApiError::status(StatusCode::UNAUTHORIZED, "unauthorized").into_response()
        }
        Err(error) => ApiError::from(error).into_response(),
    }
}

/// `id` is the certificate's fingerprint, what a paired Mac knows this one by.
async fn health(State(state): State<AppState>) -> Result<Json<Value>, ApiError> {
    let id = store::host(&state.db).await?.map(|host| host.identity.fingerprint());
    Ok(Json(json!({ "service": "cascade", "protocol": 1, "id": id, "instanceId": state.instance_id })))
}

/// The ways to this Mac, for a paired device to keep: it was paired by one, and may need another.
async fn reach(State(state): State<AppState>) -> Result<Json<Value>, ApiError> {
    Ok(Json(super::reach(&state).await.map_err(ApiError::internal)?))
}

#[derive(serde::Deserialize)]
struct Notified {
    wanted: bool,
}

/// `{wanted}`: whether this device is told that an agent finished or asks (`news`).
async fn notifications(State(state): State<AppState>, Extension(Client(id)): Extension<Client>, Json(asked): Json<Notified>) -> Result<Json<Value>, ApiError> {
    store::set_notified(&state.db, &id, asked.wanted).await?;
    // Settings → Notifications shows it.
    state.publish(crate::Event::RemoteClients);
    Ok(Json(json!({ "ok": true })))
}

/// A connection this device lost, as it saw it.
#[derive(serde::Deserialize)]
struct Dropped {
    /// Unix seconds.
    at: i64,
    #[serde(default)]
    road: String,
    #[serde(default)]
    seconds: u64,
    #[serde(default)]
    why: String,
}

#[derive(serde::Deserialize)]
struct Drops {
    drops: Vec<Dropped>,
}

/// The device's lost connections since it last told, for Activity's Remote log beside this Mac's own
/// lines: the two sides rarely see the same end of one.
async fn drops(State(state): State<AppState>, Extension(Client(id)): Extension<Client>, Json(told): Json<Drops>) -> Json<Value> {
    let short = |text: &str, length| text.chars().take(length).collect::<String>();
    // As many as a phone keeps (`MacRoads`), since it counts all it sent as told.
    for drop in told.drops.iter().take(50) {
        let at = chrono::DateTime::from_timestamp(drop.at, 0).map(|at| at.to_rfc3339());
        super::log(&state, "info", "client_dropped", json!({ "client": id, "at": at, "road": short(&drop.road, 32), "seconds": drop.seconds, "why": short(&drop.why, 300) }));
    }
    Json(json!({ "ok": true }))
}

/// Each session's agent state as this Mac's app draws it, by session id.
#[derive(serde::Deserialize)]
struct StatusOptions {
    sidebar: Option<bool>,
}

async fn session_status(State(state): State<AppState>, Query(options): Query<StatusOptions>) -> Json<Value> {
    let report = state.remote.statuses.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
    if options.sidebar == Some(true) {
        Json(json!({ "states": report.sessions, "sidebar": report.sidebar }))
    } else {
        Json(Value::Object(report.sessions.clone()))
    }
}

async fn session_input(State(state): State<AppState>, Extension(Client(id)): Extension<Client>, Json(input): Json<Value>) -> Result<Json<Value>, ApiError> {
    let bytes = json!({ "input": input }).to_string();
    super::dictation::exchange(&state.remote.dictation, &id, bytes.as_bytes()).await
}

// Native composer operations return suggestions or an edit. They cannot submit a message.
async fn compose(State(state): State<AppState>, Extension(Client(id)): Extension<Client>, Json(request): Json<Value>) -> Result<Json<Value>, ApiError> {
    let bytes = json!({ "compose": request }).to_string();
    let reply = super::dictation::exchange(&state.remote.dictation, &id, bytes.as_bytes()).await?;
    serde_json::from_str(reply["text"].as_str().unwrap_or_default()).map(Json)
        .map_err(|_| ApiError::status(StatusCode::BAD_GATEWAY, "Invalid composer response"))
}

// A separate, explicit submit. Draft updates never press Send and the text stays off the event stream.
async fn send_chat(State(state): State<AppState>, Extension(Client(id)): Extension<Client>, Json(chat): Json<Value>) -> Result<Json<Value>, ApiError> {
    let bytes = json!({ "chat": chat }).to_string();
    let _ = super::dictation::exchange(&state.remote.dictation, &id, bytes.as_bytes()).await?;
    Ok(Json(json!(true)))
}

/// Part of a file that goes with a message, kept by the app until the message names it.
async fn send_file(State(state): State<AppState>, Extension(Client(id)): Extension<Client>, Json(file): Json<Value>) -> Result<Json<Value>, ApiError> {
    let bytes = json!({ "file": file }).to_string();
    let _ = super::dictation::exchange(&state.remote.dictation, &id, bytes.as_bytes()).await?;
    Ok(Json(json!(true)))
}

async fn send_dictation(State(state): State<AppState>, Extension(Client(id)): Extension<Client>, Json(delivery): Json<Value>) -> Result<Json<Value>, ApiError> {
    let bytes = json!({ "delivery": delivery }).to_string();
    let _ = super::dictation::exchange(&state.remote.dictation, &id, bytes.as_bytes()).await?;
    Ok(Json(json!(true)))
}

async fn dictation(State(state): State<AppState>, Extension(Client(id)): Extension<Client>, Json(frame): Json<Value>) -> Result<Json<Value>, ApiError> {
    let bytes = json!({ "frame": frame }).to_string();
    let _ = super::dictation::exchange(&state.remote.dictation, &id, bytes.as_bytes()).await?;
    // `once`: a piece sent again is taken once (`DictationService`), so it may be, soon (`pool::PIECE`).
    Ok(Json(json!({ "ok": true, "once": true })))
}

/// A paired Mac's command for a session or project here (`commands::run`).
async fn session_command(State(state): State<AppState>, Extension(Client(id)): Extension<Client>, command: Result<Json<super::commands::Command>, JsonRejection>) -> Response {
    match command {
        Ok(Json(command)) => super::commands::run(&state, &id, command).await,
        Err(rejection) => ApiError::bad_request(rejection.body_text()).into_response(),
    }
}

#[derive(serde::Deserialize)]
struct SessionAnswer {
    task: String,
    /// The prompt's (`asks` of its conversation), so an answer that comes late answers nothing else.
    id: String,
    reply: crate::agents::prompt::Reply,
}

/// The person's answer to what an agent asks, from a phone that shows it: a session's, or a chat's of our own (`thread`).
async fn session_answer(State(state): State<AppState>, Extension(Client(client)): Extension<Client>, Json(asked): Json<Value>) -> Response {
    if asked["thread"].is_string() {
        let thread = asked["thread"].clone();
        return match chat::answer_from_afar(&state, asked).await {
            Ok(()) => {
                super::log(&state, "info", "client_answered", json!({ "client": client, "thread": thread }));
                Json(json!(true)).into_response()
            }
            Err(refused) => refused.into_response(),
        };
    }
    match serde_json::from_value(asked) {
        Ok(asked) => answer_session(&state, &client, asked).await.into_response(),
        Err(error) => ApiError::bad_request(error.to_string()).into_response(),
    }
}

#[derive(serde::Deserialize)]
struct SessionAsks {
    task: String,
    since: Option<String>,
    wait: Option<u64>,
}

/// What a session's agent asks, `{revision, asks}`, held until it is not `since`: for a Mac, which reads the
/// conversation apart from it. A phone has both in one (`asks` of its transcript).
async fn session_asks(State(state): State<AppState>, Query(asked): Query<SessionAsks>) -> Result<Json<Value>, ApiError> {
    if state.db.task(&asked.task).await?.is_none() {
        return Err(ApiError::not_found("No such session"));
    }
    let until = tokio::time::Instant::now() + Duration::from_secs(asked.wait.unwrap_or(0).min(HOLD));
    loop {
        let run = reported(&state, &asked.task, "runId");
        // They are kept for as long as a paired device looks.
        if let Some(run) = &run {
            state.permissions.look(run);
        }
        let asks = asks(&state, run.as_deref()).await;
        let revision = asks.iter().filter_map(|ask| ask["id"].as_str()).collect::<Vec<_>>().join(",");
        if asked.since.as_ref() != Some(&revision) || tokio::time::Instant::now() + GLANCE > until {
            return Ok(Json(json!({ "revision": revision, "asks": asks })));
        }
        tokio::time::sleep(GLANCE).await;
    }
}

/// The prompts waiting in a terminal.
async fn asks(state: &AppState, run: Option<&str>) -> Vec<Value> {
    let Some(run) = run else { return Vec::new() };
    state.permissions.waiting(run).await.0.into_iter().map(|offer| json!({ "id": offer.id, "request": offer.request })).collect()
}

async fn answer_session(state: &AppState, client: &str, asked: SessionAnswer) -> Result<Json<Value>, ApiError> {
    if state.db.task(&asked.task).await?.is_none() {
        return Err(ApiError::not_found("No such session"));
    }
    let run = reported(state, &asked.task, "runId").unwrap_or_default();
    // Left to the terminal, which that device shows.
    if asked.reply.choice == "pass" {
        return Ok(Json(json!(state.permissions.pass_from_afar(&run, &asked.id).await)));
    }
    let choice = asked.reply.choice.clone();
    let answered = state.permissions.answer_from_afar(&run, &asked.id, asked.reply).await?;
    super::log(state, "info", "client_answered", json!({ "client": client, "task": asked.task, "tool": answered.tool, "choice": choice }));
    Ok(Json(json!(true)))
}

/// What this Mac's app last said of a session.
pub(super) fn reported(state: &AppState, task: &str, key: &str) -> Option<String> {
    let statuses = state.remote.statuses.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
    statuses.sessions.get(task).and_then(|told| told[key].as_str()).filter(|value| !value.is_empty()).map(str::to_string)
}

#[derive(serde::Deserialize)]
struct Completions {
    task: String,
    // Missing for the agent's command list. An empty string lists initial file matches.
    files: Option<String>,
}

/// Never accept a CLI or working directory from the phone.
async fn session_completions(State(state): State<AppState>, Query(asked): Query<Completions>) -> Response {
    let session = match state.db.task(&asked.task).await {
        Ok(Some(session)) if !session.cli.is_empty() && session.worktree.starts_with('/') => session,
        Ok(_) => return ApiError::not_found("No such session").into_response(),
        Err(error) => return ApiError::from(error).into_response(),
    };
    if let Some(query) = asked.files {
        if query.len() > 512 {
            return ApiError::bad_request("File search is too long").into_response();
        }
        return match chat::session_entries(&state, &session.worktree, &query).await {
            Ok(entries) => Json(entries).into_response(),
            Err(error) => error.into_response(),
        };
    }
    let Some(agent) = crate::agents::Agent::of(&session.cli) else {
        return Json(json!({"commands": []})).into_response();
    };
    Json(crate::agents::commands_in(agent, session.worktree.into()).await).into_response()
}

/// What a paired Mac names a session's transcript by: the session, never a folder, a CLI or a
/// conversation, so it reads only its sessions' conversations.
#[derive(serde::Deserialize)]
pub(super) struct SessionTranscript {
    task: String,
    #[serde(default)]
    since: Option<String>,
    #[serde(default)]
    format: Option<String>,
    #[serde(default, rename = "threadId")]
    thread_id: Option<String>,
    /// Seconds to wait for something newer than `since`, for a reader that shows it as it is written.
    #[serde(default)]
    wait: Option<u64>,
    /// The part of it to send (`TranscriptQuery`): a phone reads a long one from its end.
    #[serde(default)]
    last: Option<usize>,
    #[serde(default)]
    from: Option<String>,
    #[serde(default)]
    lines: Option<usize>,
    #[serde(default)]
    pub(super) before: Option<String>,
    /// A short row for each call (`chat::steps`), whose reader asks for what is in one as it is opened (`sync::session_step`).
    #[serde(default)]
    brief: bool,
    /// One call alone.
    #[serde(skip)]
    pub(super) step: Option<String>,
    /// The reader shows what the agent asks and takes the answer (`session_answer`): it is told each prompt whole.
    #[serde(default)]
    asks: bool,
    /// It is not read for a paired device by itself: whoever reads for one says that it looks.
    #[serde(skip)]
    quiet: bool,
}

impl SessionTranscript {
    /// The end of `task`'s conversation, with what its agent asks (`sync`).
    pub(super) fn latest(task: &str, since: Option<String>) -> Self {
        Self { task: task.to_owned(), since, format: Some("thread".into()), thread_id: Some(format!("transcript-{task}")), wait: None, last: Some(2), from: None, lines: Some(200), before: None, brief: false, step: None, asks: true, quiet: true }
    }
}

/// The longest a read is held, well within what a reader waits for any answer (`client::EXCHANGE`).
pub(super) const HOLD: u64 = 10;
/// How often the transcript is looked at meanwhile: its size and time alone.
pub(super) const GLANCE: Duration = Duration::from_millis(100);

/// A session's conversation, as its Chat mode reads it here (`routes::agent_transcript`): the
/// folder and the CLI are the session's record's, the conversation and the terminal (for the
/// approval it waits on) the ones this Mac's app last reported for it (`Remote.statuses`).
async fn session_transcript(State(state): State<AppState>, Query(asked): Query<SessionTranscript>) -> Response {
    match held(asked.since.as_deref(), asked.wait, || transcript(&state, &asked)).await {
        Ok(answer) => Json(answer).into_response(),
        Err(refused) => refused.into_response(),
    }
}

/// `read`'s answer once it is not the one the reader has (`since`), or as it is after `wait` seconds.
pub(super) async fn held<Read: std::future::Future<Output = Result<Value, ApiError>>>(since: Option<&str>, wait: Option<u64>, read: impl Fn() -> Read) -> Result<Value, ApiError> {
    let until = tokio::time::Instant::now() + Duration::from_secs(wait.unwrap_or(0).min(HOLD));
    loop {
        let answer = read().await?;
        // A session with no conversation yet is told by an empty revision.
        let told = answer.get("turns").is_some() || answer.get("snapshot").is_some();
        let unchanged = since.is_some_and(|since| !told || answer["revision"] == since);
        if !unchanged || tokio::time::Instant::now() + GLANCE > until {
            return Ok(answer);
        }
        tokio::time::sleep(GLANCE).await;
    }
}

pub(super) async fn transcript(state: &AppState, asked: &SessionTranscript) -> Result<Value, ApiError> {
    let session = match state.db.task(&asked.task).await {
        Ok(Some(session)) if !session.cli.is_empty() && session.worktree.starts_with('/') => session,
        Ok(_) => return Err(ApiError::not_found(super::sync::NO_SESSION)),
        Err(error) => return Err(error.into()),
    };
    let run = reported(state, &session.id, "runId");
    if let Some(run) = run.as_deref().filter(|_| asked.asks && !asked.quiet) {
        state.permissions.look(run);
    }
    let conversation = reported(state, &session.id, "conversation").or_else(|| Some(session.session_id.clone()).filter(|id| !id.is_empty()));
    let query = serde_json::from_value(json!({
        "cli": session.cli, "worktree": session.worktree, "since": asked.since, "session": conversation,
        "format": asked.format, "runId": run, "threadId": asked.thread_id, "projectId": session.project_id,
        "last": asked.last, "from": asked.from, "lines": asked.lines, "before": asked.before, "step": asked.step, "brief": asked.brief,
    }));
    let query = serde_json::Result::<crate::agents::TranscriptQuery>::map_err(query, |error| ApiError::bad_request(error.to_string()))?;
    let mut answer = routes::agent_transcript(State(state.clone()), Query(query)).await.0;
    // With the conversation they came with: a change of them is a new revision of it.
    if asked.asks && answer.get("snapshot").is_some() {
        answer["asks"] = json!(asks(state, run.as_deref()).await);
    }
    Ok(answer)
}

#[derive(serde::Deserialize)]
struct SessionAgent {
    task: String,
    /// With the models its agent can switch to, which a device asks for once.
    #[serde(default)]
    models: bool,
}

/// What a session's agent runs on, how full its conversation is and what is used of its plan: `{status, busy, limits, models, stops}`.
/// `stops`: this Mac takes `interrupt`, which an older one refuses.
/// Read from the agent's own files, for the one session a device shows.
async fn session_agent(State(state): State<AppState>, Query(asked): Query<SessionAgent>) -> Result<Json<Value>, ApiError> {
    let session = match state.db.task(&asked.task).await? {
        Some(session) if !session.cli.is_empty() && session.worktree.starts_with('/') => session,
        _ => return Err(ApiError::not_found("No such session")),
    };
    let busy = {
        let report = state.remote.statuses.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        report.sessions.get(&session.id).is_none_or(|told| told["live"] != true || told["busy"] == true || told["needsInput"] == true)
    };
    let limits = crate::usage::get(State(state.clone())).await.0["agents"][&session.cli]["limits"].take();
    let mut answer = json!({ "busy": busy, "limits": limits, "stops": true });
    if asked.models {
        answer["models"] = crate::agents::models(&session.cli).await;
    }
    answer["status"] = crate::agents::status_of(session.cli, session.worktree, session.id).await;
    Ok(Json(answer))
}

/// What each agent's plan has used, as last read, for a device's Settings: `{agents: {<cli>: {limits}}, refreshing}`. Only the
/// allowances, as a session's agent readout has them, nothing of this Mac's token counts or costs; and whether they are being read
/// again now, so a device asks once more when that is done.
async fn usage(State(state): State<AppState>) -> Json<Value> {
    let all = crate::usage::get(State(state.clone())).await.0;
    let refreshing = state.usage.refreshing();
    let agents: serde_json::Map<String, Value> = all["agents"]
        .as_object()
        .map(|agents| agents.iter().map(|(cli, agent)| (cli.clone(), json!({ "limits": agent["limits"] }))).collect())
        .unwrap_or_default();
    Json(json!({ "agents": agents, "refreshing": refreshing }))
}

/// Each project's name and icon, for the label beside a remote session; nothing of its paths,
/// repository or Jira.
async fn projects(State(state): State<AppState>) -> Result<Json<Value>, ApiError> {
    let projects = state.db.projects().await?;
    // Its repository, so that a session handed over finds the project it goes to.
    Ok(Json(projects.iter().map(|project| json!({ "id": project.id, "name": project.name, "icon": project.icon, "repo": project.repo })).collect()))
}

#[derive(serde::Deserialize)]
struct StreamOptions {
    changes: Option<bool>,
}

/// Resolves once `client` is revoked, as heard on `revoked`, which was subscribed to before the
/// client was last looked up.
pub(super) async fn revoked(db: Arc<crate::Database>, client: String, mut revoked: broadcast::Receiver<String>) {
    loop {
        match revoked.recv().await {
            Ok(gone) if gone == client => return,
            Ok(_) => {}
            Err(RecvError::Closed) => return,
            // Revocations were missed, maybe this one's: ask the store.
            Err(RecvError::Lagged(_)) => {
                if !store::known(&db, &client).await.unwrap_or(false) {
                    return;
                }
            }
        }
    }
}

/// The loopback stream's events, only those a paired Mac may hear (`EVENTS`), until this client is revoked.
async fn stream(State(state): State<AppState>, Extension(Client(id)): Extension<Client>, Query(options): Query<StreamOptions>, Extension(Packed(packed)): Extension<Packed>, quiet: Option<Extension<super::tunnels::Quiet>>) -> Response {
    let listener = id.clone();
    // A phone asks for changes alone; a paired Mac listens for as long as it is on.
    let listening = (super::Listening::new(&state, &id), (options.changes == Some(true)).then(|| super::Near::new(&state)));
    // Listening before looking again: a revoke between `authorize` and here is seen either way.
    let revocations = state.remote.revocations();
    match store::client_exists(&state.db, &id).await {
        Ok(true) => super::log(&state, "info", "client_stream", json!({ "client": id })),
        Ok(false) => return ApiError::status(StatusCode::UNAUTHORIZED, "unauthorized").into_response(),
        Err(error) => return ApiError::from(error).into_response(),
    }
    let revoked = revoked(state.db.clone(), id, revocations);
    // A phone gone without a word is not looking, and is sent its notifications. One back begins another stream.
    let away = async move {
        match quiet {
            Some(Extension(quiet)) => quiet.came().await,
            None => std::future::pending().await,
        }
    };
    let ended = async move { tokio::select! { _ = revoked => {}, _ = away => {} } };
    let initial = futures_util::stream::once(async {
        Ok::<_, Infallible>(Event::default().comment("connected").retry(Duration::from_secs(1)))
    });
    let record = move |data: String| {
        let bytes = if packed { compression::event(&data).unwrap_or(data) } else { data };
        Event::default().data(bytes)
    };
    let events = BroadcastStream::new(state.events.subscribe()).filter_map(move |message| {
        // Counted for as long as the stream is.
        let _ = &listening;
        let listener = listener.clone();
        async move {
        match message {
            // A sidebar needs invalidations only. Do not stream other conversations' contents.
            Ok(value) if options.changes == Some(true) => {
                let kind = value["type"].as_str()?;
                let data = match kind {
                    "chat-thread" => json!({"type":kind, "threadId":value["threadId"]}),
                    "tasks" | "session-status" | "chat-shell" | "chat-removed" | "reload" => json!({"type":kind}),
                    "sync" if value.get("scope").is_none() => json!({"type":kind}),
                    _ => return None,
                };
                Some(Ok(record(data.to_string())))
            }
            // An answer to a command goes to the Mac that asked, without saying who that was.
            Ok(mut value) if value["type"] == "session-command-done" => (value["client"].as_str() == Some(listener.as_str())).then(|| {
                if let Some(fields) = value.as_object_mut() { fields.remove("client"); }
                Ok(record(value.to_string()))
            }),
            Ok(value) => (EVENTS.contains(&value["type"].as_str().unwrap_or_default())
                || value["type"] == "sync" && value.get("scope").is_none())
                .then(|| Ok(record(value.to_string()))),
            Err(_) => Some(Ok(Event::default().data(crate::Event::lagged()))),
        }
        }
    });
    Sse::new(initial.chain(events).take_until(Box::pin(ended)))
        .keep_alive(KeepAlive::new().interval(KEEP_ALIVE))
        .into_response()
}

async fn chat_rpc(State(app): State<AppState>, request: Result<Json<chat::RpcRequest>, JsonRejection>) -> Response {
    let request = match request {
        Ok(Json(request)) => request,
        Err(rejection) => return RpcError::from(rejection).into_response(),
    };
    if !CHAT_METHODS.contains(&request.method()) {
        // Routine: a read-only page still asks for what it may not have (file references).
        super::log(&app, "info", "client_chat_refused", json!({ "method": request.method() }));
        return (StatusCode::FORBIDDEN, Json(json!({ "error": { "message": "not allowed from another Mac", "code": "forbidden" } })))
            .into_response();
    }
    chat::answer(&app, request).await
}

/// `GET /api/terminal` with `Upgrade: cascade-pty`: the connection becomes a filtered line to
/// this Mac's terminal daemon (`terminal`), until it closes or its client is revoked.
async fn open_terminal(State(state): State<AppState>, Extension(Client(id)): Extension<Client>, mut request: Request) -> Response {
    let packed = matches!(request.extensions().get::<Packed>(), Some(Packed(true)));
    let asked = request.headers().get(header::UPGRADE).and_then(|value| value.to_str().ok()) == Some(terminal::UPGRADE);
    if !asked {
        return ApiError::status(StatusCode::UPGRADE_REQUIRED, "upgrade to cascade-pty").into_response();
    }
    // Heard from before the client is checked again below, so a revocation in between is not missed.
    let revocations = state.remote.revocations();
    let turned_off = state.remote.turned_off();
    let Some(upgrade) = request.extensions_mut().remove::<hyper::upgrade::OnUpgrade>() else {
        return ApiError::bad_request("cannot upgrade this connection").into_response();
    };
    let Ok(slot) = state.remote.terminals.clone().try_acquire_owned() else {
        super::log_seldom(&state, "error", "client_terminal_refused", json!({ "client": id, "limit": terminal::TERMINALS }));
        return ApiError::status(StatusCode::SERVICE_UNAVAILABLE, "too many terminals open from other Macs").into_response();
    };
    let daemon = match terminal::connect_daemon(&state).await {
        Ok(daemon) => daemon,
        Err(error) => {
            super::log(&state, "error", "client_terminal_failed", json!({ "client": id, "error": error.to_string() }));
            return ApiError::status(StatusCode::SERVICE_UNAVAILABLE, "this Mac's terminals are not available").into_response();
        }
    };
    match store::client_exists(&state.db, &id).await {
        Ok(true) => super::log(&state, "info", "client_terminal", json!({ "client": id })),
        Ok(false) => return ApiError::status(StatusCode::UNAUTHORIZED, "unauthorized").into_response(),
        Err(error) => return ApiError::from(error).into_response(),
    }
    let revocation = revoked(state.db.clone(), id, revocations);
    // Ends with its client's revocation or the listener turned off, whichever comes first.
    let ended = async move {
        tokio::select! {
            _ = revocation => {}
            _ = turned_off => {}
        }
    };
    tokio::spawn(async move {
        let _slot = slot;
        let Ok(upgraded) = upgrade.await else { return };
        terminal::relay(state, TokioIo::new(upgraded), daemon, packed, ended).await;
    });
    Response::builder()
        .status(StatusCode::SWITCHING_PROTOCOLS)
        .header(header::CONNECTION, "upgrade")
        .header(header::UPGRADE, terminal::UPGRADE)
        .body(axum::body::Body::empty())
        .unwrap_or_else(|_| StatusCode::INTERNAL_SERVER_ERROR.into_response())
}

/// One HTTP/1 connection to `router`, over TLS or a tunnel's stream, whose `level` each request sets.
/// What is held of a request's headers, which are a few hundred bytes; hyper would hold 400 KB for each stream.
const HEADERS: usize = 64 * 1024;

pub(super) async fn serve_connection(io: impl AsyncRead + AsyncWrite + Send + Unpin + 'static, packed: bool, level: Option<quic::Level>, router: Router) {
    let service = hyper::service::service_fn(move |mut request: hyper::Request<hyper::body::Incoming>| {
        if let Some(level) = &level {
            level.store(quic::urgency(request.uri().path()), std::sync::atomic::Ordering::Relaxed);
        }
        request.extensions_mut().insert(Packed(packed));
        router.clone().call(request)
    });
    let _ = hyper::server::conn::http1::Builder::new()
        .timer(TokioTimer::new())
        .header_read_timeout(HEADER_READ)
        // Of a request no token was read from yet, too.
        .max_buf_size(HEADERS)
        .serve_connection(TokioIo::new(io), service)
        // A terminal (`/api/terminal`) leaves HTTP for the daemon's protocol.
        .with_upgrades()
        .await;
}

/// Serves `router` over TLS on `listener` until the task running it is aborted, which ends every
/// connection with it: a stream never finishes by itself, so it is never waited for.
pub(crate) async fn serve(state: AppState, listener: TcpListener, tls: rustls::ServerConfig, router: Router) {
    let acceptor = TlsAcceptor::from(Arc::new(tls));
    let slots = Arc::new(Semaphore::new(CONNECTIONS));
    let sources = Arc::new(Sources::default());
    let mut connections = JoinSet::new();
    // A full listener is worth knowing of; a flood of refusals is not worth the log.
    let turned_away = |peer: std::net::SocketAddr, limit: &'static str| {
        super::log_seldom(&state, "error", "connection_refused", json!({ "from": peer.ip().to_string(), "limit": limit }));
    };
    loop {
        tokio::select! {
            accepted = listener.accept() => {
                let Ok((stream, peer)) = accepted else {
                    // Out of descriptors and the like: wait rather than spin.
                    tokio::time::sleep(Duration::from_millis(100)).await;
                    continue;
                };
                super::client::keep_alive(&stream);
                let Some(source) = sources.take(peer.ip()) else {
                    turned_away(peer, "per address or network");
                    continue;
                };
                let Ok(slot) = slots.clone().try_acquire_owned() else {
                    turned_away(peer, "all connections");
                    continue;
                };
                let (acceptor, router) = (acceptor.clone(), router.clone());
                connections.spawn(async move {
                    let _slots = (slot, source);
                    let Ok(Ok(tls)) = tokio::time::timeout(HANDSHAKE, acceptor.accept(stream)).await else { return };
                    let packed = tls.get_ref().1.alpn_protocol() == Some(compression::PROTOCOL);
                    serve_connection(tls, packed, None, router).await;
                });
            }
            Some(_) = connections.join_next() => {}
        }
    }
}

/// How long a port let go of a moment ago is waited for: its last connections close first.
const FREED: Duration = Duration::from_secs(10);

/// Serves paired devices over QUIC at `address`, each request a stream (`quic`), as a tunnel's are: by the same routes
/// less pairing, and closed when no token is shown. Where the port is not to be had, TCP does it all.
pub(crate) async fn serve_quic(state: AppState, address: std::net::SocketAddr, tls: rustls::ServerConfig) {
    if quic::off() {
        return;
    }
    let until = tokio::time::Instant::now() + FREED;
    let endpoint = loop {
        match punch::bind_at(address).map_err(anyhow::Error::from).and_then(|socket| punch::serve(socket, tls.clone())) {
            Ok(endpoint) => break endpoint,
            Err(error) if tokio::time::Instant::now() > until => {
                super::log(&state, "error", "quic_off", json!({ "port": address.port(), "error": format!("{error:#}") }));
                return;
            }
            Err(_) => tokio::time::sleep(Duration::from_millis(100)).await,
        }
    };
    let slots = Arc::new(Semaphore::new(CONNECTIONS));
    let sources = Arc::new(Sources::default());
    let mut connections = JoinSet::new();
    // Nobody waits to hear that a token was shown.
    let (proven, _) = tokio::sync::mpsc::channel(1);
    loop {
        tokio::select! {
            incoming = endpoint.accept() => {
                let Some(incoming) = incoming else { return };
                // Anyone can write any address on a packet. With the room half gone, one has to show that it is there, which
                // takes a trip more.
                if slots.available_permits() < CONNECTIONS.div_ceil(2) && incoming.may_retry() {
                    let _ = incoming.retry();
                    continue;
                }
                let (Some(source), Ok(slot)) = (sources.take(incoming.remote_address().ip()), slots.clone().try_acquire_owned()) else {
                    super::log_seldom(&state, "error", "connection_refused", json!({ "from": incoming.remote_address().ip().to_string(), "limit": "quic" }));
                    incoming.refuse();
                    continue;
                };
                let serving = tunnels::connection(state.clone(), false, incoming, proven.clone());
                connections.spawn(async move {
                    let _slots = (slot, source);
                    serving.await;
                });
            }
            Some(_) = connections.join_next(), if !connections.is_empty() => {}
        }
    }
}
