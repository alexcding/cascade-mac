//! Pairing two Macs once, with a 6-digit code the host shows and the person types on the other
//! Mac (docs/remote/05-mac-to-mac.md, "Pairing").
//!
//! The code is never sent. Both sides run SPAKE2 with it (`/pair/start`), which gives them the
//! same key only if they used the same code, and tells someone watching nothing they could test
//! guesses against. Then each proves it has the key with an HMAC over the exchange and the
//! certificate fingerprint as it sees it (`/pair/finish`): a machine in the middle shows the client
//! another certificate, so the two disagree and pairing fails. Only then does the host hand out a
//! token, over that same certificate, which the client pins from then on.
//!
//! A pairing window is open while the host's sheet is: until it is closed, a client pairs, five
//! minutes pass, or three attempts are used.
//!
//! The sheet also shows a QR code for a phone's camera (`invitations::link`). It carries a token of
//! the window's own and the certificate's fingerprint, so there is nothing to type or to prove: whoever
//! sees this Mac's screen is let in at once (`scanned`), as with the code.

use std::{
    collections::HashMap,
    sync::Mutex,
    time::{Duration, Instant},
};

use anyhow::{bail, Context, Result};
use axum::{
    extract::State,
    http::StatusCode,
    Json,
};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use spake2::{Ed25519Group, Identity as Side, Password, Spake2};
use uuid::Uuid;

use super::handshake::{exchange, proof, verify, Transcript, CLIENT, DEADLINE, HOST};
use super::{identity, store};
use crate::{error::ApiError, AppState, Event};

const WINDOW: Duration = Duration::from_secs(5 * 60);
/// How long the host holds an exchange past `/pair/start`: the client's whole `DEADLINE`.
const PENDING: Duration = if cfg!(test) { Duration::from_millis(500) } else { DEADLINE };
pub(crate) const ATTEMPTS: u8 = 3;

/// The host's open pairing window.
pub(crate) struct Window {
    code: String,
    /// What the QR code's token is stored as.
    scan: String,
    name: String,
    /// The listener's certificate, which the client's proof must cover.
    fingerprint: String,
    closes: Instant,
    attempts: u8,
    /// Exchanges past `/pair/start`, by session id, each finished at most once.
    started: HashMap<String, Started>,
}

struct Started {
    /// When `/pair/start` answered: past `PENDING` the client has given up on it.
    at: Instant,
    key: Vec<u8>,
    transcript: Transcript,
    label: String,
}

fn code() -> Result<String> {
    let token = identity::token()?;
    let number = u64::from_str_radix(&token[..15], 16)?;
    Ok(format!("{:06}", number % 1_000_000))
}

// ---- host ------------------------------------------------------------------------------------

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Opened {
    pub code: String,
    pub seconds: u64,
    /// What the QR code says.
    pub link: String,
}

/// Opens a pairing window under `name` (the Mac's name, shown to the other Mac), replacing any
/// open one. The listener must be on: the window is answered there.
pub async fn open(state: &AppState, name: &str) -> Result<Opened> {
    // Under the listener's lock, so turning it off cannot come between the check and the window.
    let running = state.remote.running.lock().await;
    let Some(port) = running.as_ref().map(|running| running.port) else {
        bail!("turn on other Macs' access first");
    };
    let host = store::host(&state.db).await?.context("the listener has no certificate")?;
    let (code, token) = (code()?, identity::token()?);
    let expires = chrono::Utc::now().timestamp() + WINDOW.as_secs() as i64;
    let link = super::invitations::link(state, port, name, &token, expires).await?;
    *lock(&state.remote.pairing) = Some(Window {
        code: code.clone(),
        scan: identity::digest(&token),
        name: name.to_owned(),
        fingerprint: host.identity.fingerprint(),
        closes: Instant::now() + WINDOW,
        attempts: 0,
        started: HashMap::new(),
    });
    drop(running);
    super::log(state, "info", "pairing_opened", json!({ "seconds": WINDOW.as_secs() }));
    state.publish(Event::RemotePairing);
    Ok(Opened { code, seconds: WINDOW.as_secs(), link })
}

/// Lets in the device that read the window's QR code, and closes the window; None when `token` is not
/// an open window's. `replaces` is the token it held here before.
pub(crate) async fn scanned(state: &AppState, token: &str, label: &str, replaces: Option<&str>) -> Result<Option<String>, ApiError> {
    {
        let mut guard = lock(&state.remote.pairing);
        if let Some(reason) = settle(&mut guard) {
            settled(state, reason);
        }
        if guard.as_ref().is_none_or(|window| window.scan != identity::digest(token)) {
            return Ok(None);
        }
        *guard = None;
    }
    let (id, token) = store::add_client(&state.db, label).await.map_err(ApiError::internal)?;
    super::log(state, "info", "client_paired", json!({ "label": label, "client": id, "scanned": true, "again": replaces.is_some() }));
    replace(state, &id, replaces).await;
    state.publish(Event::RemotePairing);
    state.publish(Event::RemoteClients);
    Ok(Some(token))
}

/// Client `id` held `old` before, a token this host gave: that client goes once the new token is used
/// (`listener::authorize`), since until then the answer may not have arrived.
pub(super) async fn replace(state: &AppState, id: &str, old: Option<&str>) {
    if let Some(old) = old {
        if let Ok(Some(old)) = store::client_for(&state.db, old).await {
            super::replace(state, id.to_owned(), old);
        }
    }
}

pub fn close(state: &AppState) {
    if lock(&state.remote.pairing).take().is_some() {
        super::log(state, "info", "pairing_closed", json!({ "reason": "closed" }));
        state.publish(Event::RemotePairing);
    }
}

/// `GET /api/remote/pairing`: whether a window is open, and what is left of it. The host's sheet
/// reads it on a `remote-pairing` event, to say when the window is used up or a Mac paired.
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct WindowState {
    pub open: bool,
    pub attempts_left: u8,
    pub seconds: u64,
}

pub fn window(state: &AppState) -> WindowState {
    let now = Instant::now();
    let mut guard = lock(&state.remote.pairing);
    if let Some(reason) = settle(&mut guard) {
        settled(state, reason);
    }
    match guard.as_ref() {
        Some(window) => WindowState {
            open: true,
            attempts_left: ATTEMPTS.saturating_sub(window.attempts),
            seconds: (window.closes - now).as_secs(),
        },
        None => WindowState { open: false, attempts_left: 0, seconds: 0 },
    }
}

/// Closes a window past its time, or past its attempts with none still pending (an exchange
/// started more than `DEADLINE` ago is one the client gave up). Says why when it closed one.
fn settle(window: &mut Option<Window>) -> Option<&'static str> {
    let now = Instant::now();
    let open = window.as_mut()?;
    open.started.retain(|_, started| now.duration_since(started.at) < PENDING);
    let reason = if open.closes <= now {
        "expired"
    } else if open.attempts >= ATTEMPTS && open.started.is_empty() {
        "attempts used"
    } else {
        return None;
    };
    *window = None;
    Some(reason)
}

/// A window `settle` closed, told to the app and the log.
fn settled(state: &AppState, reason: &'static str) {
    super::log(state, "info", "pairing_closed", json!({ "reason": reason }));
    state.publish(Event::RemotePairing);
}

/// Whether `/pair/*` is answered now: a window is open with an attempt left, or one pending.
pub(crate) fn accepting(state: &AppState) -> bool {
    let mut guard = lock(&state.remote.pairing);
    if let Some(reason) = settle(&mut guard) {
        settled(state, reason);
    }
    guard.is_some()
}

fn lock(window: &Mutex<Option<Window>>) -> std::sync::MutexGuard<'_, Option<Window>> {
    window.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

#[derive(Deserialize)]
pub(crate) struct StartBody {
    message: String,
    #[serde(default)]
    label: String,
}

fn refused(status: StatusCode, message: &str) -> ApiError {
    ApiError::status(status, message)
}

/// `POST /pair/start` `{message, label}` → `{message, session}`. Each call is one attempt.
pub(crate) async fn start(State(state): State<AppState>, Json(body): Json<StartBody>) -> Result<Json<Value>, ApiError> {
    let from_client = identity::unhex(&body.message).ok_or_else(|| ApiError::bad_request("bad message"))?;
    let mut guard = lock(&state.remote.pairing);
    if let Some(reason) = settle(&mut guard) {
        settled(&state, reason);
    }
    // Past its attempts the window stays, refusing new ones, so an attempt already started can
    // still finish; it closes when that one fails (`finish`) or is given up (`settle`).
    let Some(window) = guard.as_mut().filter(|window| window.attempts < ATTEMPTS) else {
        return Err(refused(StatusCode::NOT_FOUND, "not pairing"));
    };
    window.attempts += 1;
    let used_up = window.attempts == ATTEMPTS;
    let (spake, from_host) =
        Spake2::<Ed25519Group>::start_b(&Password::new(window.code.as_bytes()), &Side::new(CLIENT), &Side::new(HOST));
    // A bad message still spent its attempt, and is told as one when it was the last.
    let answer = spake.finish(&from_client).map(|key| {
        let session = Uuid::new_v4().to_string();
        let label = body.label.chars().take(64).collect();
        window.started.insert(session.clone(), Started { at: Instant::now(), key, transcript: Transcript { from_client, from_host: from_host.clone() }, label });
        json!({ "message": identity::hex(&from_host), "session": session })
    });
    // The last attempt: the window closes now if it left nothing pending, else once what it left
    // is finished or given up.
    let attempt = window.attempts;
    let closed = used_up && settle(&mut guard).is_some();
    drop(guard);
    super::log(&state, "info", "pairing_attempt", json!({ "label": body.label.chars().take(64).collect::<String>(), "attempt": attempt, "of": ATTEMPTS, "readable": answer.is_ok() }));
    if closed {
        super::log(&state, "info", "pairing_closed", json!({ "reason": "attempts used" }));
    }
    if used_up {
        state.publish(Event::RemotePairing);
    }
    if used_up && !closed {
        let state = state.clone();
        tokio::spawn(async move {
            tokio::time::sleep(PENDING).await;
            let reason = settle(&mut lock(&state.remote.pairing));
            if let Some(reason) = reason {
                settled(&state, reason);
            }
        });
    }
    answer.map(Json).map_err(|_| ApiError::bad_request("bad message"))
}

#[derive(Deserialize)]
pub(crate) struct FinishBody {
    session: String,
    proof: String,
    /// The token this client held from an earlier pairing with this host, revoked once the new
    /// one is first used: pairing again replaces the client rather than listing it twice.
    #[serde(default)]
    replaces: Option<String>,
}

/// `POST /pair/finish` `{session, proof}` → `{proof, token, name}`, or `403` for a wrong code. A
/// right one closes the window.
///
/// The client is kept, and its token sent, before the client has checked the host's proof: if
/// this answer is lost, the host lists a Mac that holds no token until it is revoked. Accepted for
/// v1 (docs/remote/05-mac-to-mac.md).
pub(crate) async fn finish(State(state): State<AppState>, Json(body): Json<FinishBody>) -> Result<Json<Value>, ApiError> {
    let (started, name, fingerprint) = {
        let mut guard = lock(&state.remote.pairing);
        let Some(window) = guard.as_mut().filter(|window| window.closes > Instant::now()) else {
            *guard = None;
            return Err(refused(StatusCode::NOT_FOUND, "not pairing"));
        };
        let started = window.started.remove(&body.session).ok_or_else(|| refused(StatusCode::NOT_FOUND, "not pairing"))?;
        if !verify(&started.key, CLIENT, &started.transcript, &window.fingerprint, &body.proof) {
            super::log(&state, "error", "pairing_refused", json!({ "label": started.label, "reason": "wrong code" }));
            if window.attempts >= ATTEMPTS && window.started.is_empty() {
                *guard = None;
                drop(guard);
                settled(&state, "attempts used");
            }
            return Err(refused(StatusCode::FORBIDDEN, "wrong code"));
        }
        let taken = (started, window.name.clone(), window.fingerprint.clone());
        *guard = None;
        taken
    };
    let (id, token) = store::add_client(&state.db, &started.label).await.map_err(|error| {
        super::log(&state, "error", "client_unkept", json!({ "label": started.label, "error": error.to_string() }));
        ApiError::internal(error)
    })?;
    super::log(&state, "info", "client_paired", json!({ "label": started.label, "client": id, "again": body.replaces.is_some() }));
    // Only now the code is proven.
    replace(&state, &id, body.replaces.as_deref()).await;
    state.publish(Event::RemotePairing);
    state.publish(Event::RemoteClients);
    let proof = proof(&started.key, HOST, &started.transcript, &fingerprint);
    Ok(Json(json!({ "proof": proof, "token": token, "name": name })))
}

// ---- client ----------------------------------------------------------------------------------

/// Pairs with the Mac at `address` (`host:port`) using the code it shows, and keeps it as a peer
/// under `label`, the name this Mac gives itself there.
pub async fn pair(state: &AppState, address: &str, code: &str, label: &str) -> Result<store::Peer> {
    // The deadline bounds the talk with the other Mac only, never keeping what it gave.
    // A Mac paired before hands back its old token, for the host to revoke.
    let held = store::peer_tokens(&state.db).await?;
    let exchanged =
        tokio::time::timeout(DEADLINE, exchange(address, code, label, &held)).await.context("the other Mac stopped answering").and_then(|done| done);
    let (peer, token) = match exchanged {
        Ok(paired) => paired,
        Err(error) => {
            super::log(state, "error", "pair_failed", json!({ "address": address, "error": format!("{error:#}") }));
            return Err(error);
        }
    };
    if let Err(error) = store::keep_peer(&state.db, &peer, &token).await {
        super::log(state, "error", "pair_unkept", json!({ "peer": super::short(&peer.id), "error": error.to_string() }));
        return Err(error.into());
    }
    super::log(state, "info", "paired", json!({ "peer": super::short(&peer.id), "name": peer.name, "address": address, "again": held.contains_key(&peer.id) }));
    super::links::link(state, &peer.id);
    state.publish(Event::RemotePeers);
    Ok(peer)
}

#[cfg(test)]
pub(crate) mod testing {
    //! Steps of `pair` a test drives by hand, to play a machine in the middle.
    use super::*;

    pub(crate) fn proof_for(key: &[u8], from_client: &[u8], from_host: &[u8], fingerprint: &str) -> String {
        let transcript = Transcript { from_client: from_client.to_vec(), from_host: from_host.to_vec() };
        proof(key, CLIENT, &transcript, fingerprint)
    }

    pub(crate) fn start(code: &str) -> (Spake2<Ed25519Group>, Vec<u8>) {
        Spake2::<Ed25519Group>::start_a(&Password::new(code.as_bytes()), &Side::new(CLIENT), &Side::new(HOST))
    }
}
