//! This Mac's side of each pairing: a task per peer that keeps the peer's event stream open while
//! it answers, and tells the app what it hears (`Event::Remote`) and whether the peer answers
//! (`Event::RemotePeer`). A peer whose stream ends is tried again for about a minute (`AGAIN`). One that
//! cannot be reached is not tried on a timer: only when someone opens Settings → Remote to look for it (`connect`). Requests the app makes of a peer are
//! forwarded as they are, with the peer's token, over a connection pinned to its certificate.

use std::{
    collections::HashMap,
    sync::{
        atomic::{AtomicU64, Ordering},
        Mutex,
    },
    time::Duration,
};

use anyhow::Result;
use axum::http::{Method, StatusCode};
use futures_util::FutureExt;
use serde::Serialize;
use serde_json::{json, Value};
use tokio::task::JoinHandle;

use super::{client, pool, store};
use crate::{AppState, Event};

/// A reopened stream that lasts less than this is not reopened again (`run`).
const BRIEF: Duration = if cfg!(test) { Duration::from_millis(500) } else { Duration::from_secs(10) };
/// The pauses before a peer just lost is tried again. After them it is left until someone looks for it.
const AGAIN: [Duration; 5] = if cfg!(test) { [Duration::from_millis(50); 5] } else {
    [Duration::from_secs(2), Duration::from_secs(5), Duration::from_secs(10), Duration::from_secs(20), Duration::from_secs(40)]
};
/// The most addresses kept for a peer; the one it last answered at first.
const ADDRESSES: usize = 4;

/// Whether a peer answers.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Reach {
    Connecting,
    Online,
    Offline,
    /// The peer refused this Mac's token: it was revoked there, and only pairing again helps.
    Revoked,
    /// The Mac at the peer's address shows another certificate: not the one paired (its data was
    /// reset, or another took the address). Only pairing again helps.
    Changed,
}

impl Reach {
    fn name(self) -> &'static str {
        match self {
            Reach::Connecting => "connecting",
            Reach::Online => "online",
            Reach::Offline => "offline",
            Reach::Revoked => "revoked",
            Reach::Changed => "changed",
        }
    }
}

/// The running links, by peer id. A short lock: never held across an await.
#[derive(Default)]
pub struct Links {
    links: Mutex<HashMap<String, Link>>,
    /// Numbers each link, so a task that was replaced cannot change its successor's state.
    made: AtomicU64,
}

struct Link {
    task: JoinHandle<()>,
    reach: Reach,
    generation: u64,
    /// Where Bonjour saw the peer, when it is tried there.
    seen: Option<String>,
}

impl Drop for Link {
    fn drop(&mut self) {
        self.task.abort();
    }
}

impl Links {
    fn lock(&self) -> std::sync::MutexGuard<'_, HashMap<String, Link>> {
        self.links.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    pub fn reach(&self, id: &str) -> Reach {
        self.lock().get(id).map_or(Reach::Offline, |link| link.reach)
    }

    #[cfg(test)]
    pub(super) fn linked(&self, id: &str) -> bool {
        self.lock().contains_key(id)
    }
}

/// Links every stored peer; at start.
pub async fn start_all(state: &AppState) {
    match store::peers(&state.db).await {
        Ok(peers) => peers.iter().for_each(|peer| link(state, &peer.id)),
        Err(error) => super::log(state, "error", "peers_unread", json!({ "error": error.to_string() })),
    }
}

/// (Re)links one peer: a pairing replaced its token, or it is new.
pub fn link(state: &AppState, id: &str) {
    pool::clear(Some(id));
    link_at(state, id, None);
}

/// Links a peer, trying `seen` first: an address Bonjour saw it at, kept among its addresses only
/// once the peer answers there.
fn link_at(state: &AppState, id: &str, seen: Option<String>) {
    let generation = state.remote.links.made.fetch_add(1, Ordering::Relaxed);
    // Spawned under the lock, so the task finds its link in place the first time it looks; the
    // link it replaces is dropped, and its task with it.
    let mut links = state.remote.links.lock();
    let task = tokio::spawn(run(state.clone(), id.to_owned(), generation, seen.clone()));
    links.insert(id.to_owned(), Link { task, reach: Reach::Connecting, generation, seen });
}

/// Tries a peer again that is not linked now, for someone looking for it; `address` is where
/// Bonjour sees it, tried first and kept first among its addresses once the peer answers there
/// (anyone on the network can advertise a peer's id). A peer online is left as it is, and one
/// being reached unless it is seen where it is not tried; a revoked one too: only pairing again helps it.
pub async fn connect(state: &AppState, id: &str, address: Option<&str>) -> Result<Option<Reach>> {
    let Some(peer) = store::peers(&state.db).await?.into_iter().find(|peer| peer.id == id) else { return Ok(None) };
    let seen = address.map(str::trim).filter(|address| !address.is_empty()).map(str::to_owned);
    let reach = state.remote.links.reach(id);
    let tried = || match &seen {
        Some(seen) => peer.addresses.contains(seen) || state.remote.links.lock().get(id).is_some_and(|link| link.seen.as_ref() == Some(seen)),
        None => true,
    };
    if matches!(reach, Reach::Online | Reach::Revoked) || reach == Reach::Connecting && tried() {
        return Ok(Some(reach));
    }
    super::log(state, "info", "peer_retry", json!({ "peer": super::short(id), "seen": seen }));
    link_at(state, id, seen);
    Ok(Some(Reach::Connecting))
}

pub fn unlink(state: &AppState, id: &str) {
    pool::forget(id);
    state.remote.links.lock().remove(id);
}

/// Records how a peer answers and tells the app when that changed. `generation` is the link's
/// that saw it; None for a forwarded request, which speaks for whichever link is current.
pub(super) fn set_reach(state: &AppState, id: &str, generation: Option<u64>, reach: Reach) {
    let changed = match state.remote.links.lock().get_mut(id) {
        Some(link) if link.reach != reach && generation.is_none_or(|generation| generation == link.generation) => {
            link.reach = reach;
            true
        }
        _ => false,
    };
    if changed {
        // "Errors only" in Activity shows what needs pairing again.
        let level = if matches!(reach, Reach::Revoked | Reach::Changed) { "error" } else { "info" };
        super::log(state, level, "peer_reach", json!({ "peer": super::short(id), "reach": reach.name() }));
        state.publish(Event::RemotePeer { peer: id.to_owned(), reach: reach.name() });
    }
}

/// Tries the peer and relays its stream for as long as it lasts. A stream that ends is opened
/// again at once, which hears why: the peer went away, or it revoked this Mac. A reopened stream
/// that ends within `BRIEF` is not opened a third time: a peer that answers and hangs up at once
/// is not tried in a loop.
async fn run(state: AppState, id: String, generation: u64, seen: Option<String>) {
    let mut outcome = listen(&state, &id, generation, seen.as_deref()).await;
    let mut brief = false;
    while let Ok(true) = outcome {
        if brief {
            super::log(&state, "info", "peer_not_reopened", json!({ "peer": super::short(&id), "reason": "its stream ended again within seconds" }));
            break;
        }
        let opened = tokio::time::Instant::now();
        outcome = listen(&state, &id, generation, None).await;
        // It was there a moment ago: this Mac woke, or one of the two changed network.
        for pause in AGAIN {
            if !matches!(outcome, Ok(false)) {
                break;
            }
            set_reach(&state, &id, Some(generation), Reach::Connecting);
            tokio::time::sleep(pause).await;
            outcome = listen(&state, &id, generation, None).await;
        }
        brief = opened.elapsed() < BRIEF;
    }
    let reach = match outcome {
        Ok(_) => Reach::Offline,
        Err(Refused::Revoked) => Reach::Revoked,
        Err(Refused::Changed) => Reach::Changed,
        Err(Refused::Gone) => return,
    };
    set_reach(&state, &id, Some(generation), reach);
}

enum Refused {
    /// The peer answered `401`.
    Revoked,
    /// The address answered with another certificate.
    Changed,
    /// The peer was forgotten here.
    Gone,
}

/// Opens the peer's stream at the first address that answers, `seen` before the stored ones, and
/// relays it until it ends. Answers whether it was ever online; `Changed` only when no address got
/// through and a stored one showed another certificate (an address only seen proves nothing).
async fn listen(state: &AppState, id: &str, generation: u64, seen: Option<&str>) -> Result<bool, Refused> {
    let (peer, token) = match peer(state, id).await {
        Ok(Some(found)) => found,
        Ok(None) => return Err(Refused::Gone),
        // Not read now: offline, so the next look tries it again.
        Err(error) => {
            super::log(state, "error", "peer_unread", json!({ "peer": super::short(id), "error": error.to_string() }));
            return Ok(false);
        }
    };
    let seen = seen.filter(|seen| !peer.addresses.iter().any(|known| known == seen));
    let addresses: Vec<_> = seen.into_iter().map(str::to_owned).chain(peer.addresses.iter().cloned()).collect();
    let failed = |address: &str, why: Value| {
        let mut told = json!({ "peer": super::short(id), "name": peer.name, "address": address, "seen": Some(address) == seen });
        told.as_object_mut().unwrap().extend(why.as_object().cloned().unwrap_or_default());
        super::log(state, "info", "peer_address_failed", told);
    };
    let (address, dialled) = match pool::reach(&peer.id, &token, pool::ways(&addresses, addresses.first().filter(|_| seen.is_none()))).await {
        Ok(reached) => reached,
        Err(tried) => {
            let mut changed = false;
            for (address, error) in tried {
                let other = error.is::<client::CertificateChanged>();
                failed(&address, json!({ "certificateChanged": other, "error": format!("{error:#}") }));
                changed |= Some(address.as_str()) != seen && other;
            }
            return if changed { Err(Refused::Changed) } else { Ok(false) };
        }
    };
    let opening = async { client::converse(dialled).await?.open(Method::GET, "/api/stream", Some(&token), None).await };
    let near = [address.clone()];
    let connect = || async { client::converse(dial(&peer.id, &token, &near).await?.1).await }.boxed();
    let open = match opening.await {
        Ok(open) => open,
        Err(error) => {
            failed(&address, json!({ "error": format!("{error:#}") }));
            return Ok(false);
        }
    };
    match open.response.status() {
        StatusCode::OK => {}
        StatusCode::UNAUTHORIZED => {
            super::log(state, "error", "peer_refused_token", json!({ "peer": super::short(id), "name": peer.name, "address": address }));
            return Err(Refused::Revoked);
        }
        status => {
            failed(&address, json!({ "status": status.as_u16() }));
            return Ok(false);
        }
    }
    super::log(state, "info", "peer_online", json!({ "peer": super::short(id), "name": peer.name, "address": address }));
    set_reach(state, id, Some(generation), Reach::Online);
    if peer.addresses.first() != Some(&address) {
        remember(state, &peer, &address).await;
    }
    let ended = tokio::select! { ended = relay(state, id, client::Events::new(open)) => ended, never = pool::warm(id, &connect) => never };
    // The connections kept beside it are as dead. One over QUIC is known for itself (`quic`).
    pool::rest(id);
    super::log(state, "info", "peer_stream_ended", json!({ "peer": super::short(id), "name": peer.name, "address": address, "reason": ended }));
    Ok(true)
}

/// The peer answered at `address`: it goes first among its addresses, the oldest dropped past
/// `ADDRESSES`.
async fn remember(state: &AppState, peer: &store::Peer, address: &str) {
    let mut addresses = peer.addresses.clone();
    addresses.retain(|known| known != address);
    addresses.insert(0, address.to_owned());
    addresses.truncate(ADDRESSES);
    match store::set_addresses(&state.db, &peer.id, &addresses).await {
        Ok(()) => super::log(state, "info", "peer_address_kept", json!({ "peer": super::short(&peer.id), "addresses": addresses })),
        Err(error) => super::log(state, "error", "peer_address_unkept", json!({ "peer": super::short(&peer.id), "error": error.to_string() })),
    }
}

/// Passes each event the peer tells on as `Event::Remote`; answers why there are no more.
async fn relay(state: &AppState, id: &str, mut events: client::Events) -> String {
    loop {
        match events.next().await {
            Ok(Value::Null) => {}
            Ok(event) => state.publish(Event::Remote { peer: id.to_owned(), relayed: event }),
            Err(ended) => return format!("{ended:#}"),
        }
    }
}

async fn peer(state: &AppState, id: &str) -> Result<Option<(store::Peer, String)>> {
    let peer = store::peers(&state.db).await?.into_iter().find(|peer| peer.id == id);
    let token = store::peer_token(&state.db, id).await?;
    Ok(peer.zip(token))
}

/// A connection to the peer at the first of `addresses` to answer.
pub(super) async fn dial(id: &str, token: &str, addresses: &[String]) -> Result<(String, client::Dialled)> {
    pool::reach(id, token, pool::ways(addresses, addresses.first())).await.map_err(|failed| {
        // A changed certificate is the failure told, over an address that did not answer.
        let (mut changed, rest): (Vec<_>, Vec<_>) = failed.into_iter().map(|(_, error)| error).partition(|error| error.is::<client::CertificateChanged>());
        changed.pop().or_else(|| rest.into_iter().next_back()).unwrap_or_else(|| anyhow::anyhow!("no address is known"))
    })
}

/// Sends the app's request on to the peer, at the first of its addresses that answers, and
/// answers what the peer did; None for a peer not paired. A `401` marks the peer revoked, another
/// certificate marks it changed.
pub async fn forward(
    state: &AppState,
    id: &str,
    method: Method,
    path: &str,
    body: Option<&Value>,
) -> Result<Option<(StatusCode, Value)>> {
    // A Chat mode reads its transcript every few seconds: what goes wrong with it is told seldom.
    let log = if ["/api/session-transcript", "/api/session-asks", "/api/session-input", super::screen::SYNC].iter().any(|often| path.starts_with(often)) { super::log_seldom } else { super::log };
    let Some((peer, token)) = peer(state, id).await? else { return Ok(None) };
    // Asked again on another connection only where that does no harm: a command may have been done though its
    // answer was lost.
    let read = method == Method::GET
        || path.starts_with(super::screen::SYNC)
        || path == "/api/chat/rpc" && matches!(body.and_then(|body| body["method"].as_str()), Some("chat.listThreads" | "orchestration.getThreadDetailSnapshot"))
        // Its draft, waited for until it is another.
        || path == "/api/session-input" && body.is_some_and(|body| body["wait"].is_u64());
    let ask = pool::Ask { id: &peer.id, token: &token, method: &method, path, body, retry: read };
    let connect = || async { client::converse(dial(&peer.id, &token, &peer.addresses).await?.1).await }.boxed();
    let failure = match pool::exchange(ask, &connect).await {
        Ok((StatusCode::UNAUTHORIZED, answer)) => {
            set_reach(state, id, None, Reach::Revoked);
            return Ok(Some((StatusCode::UNAUTHORIZED, answer)));
        }
        Ok(answer) => {
            if !answer.0.is_success() {
                // A refusal is the other Mac's list at work (a read-only page asks for more);
                // anything else went wrong there.
                let level = if answer.0 == StatusCode::FORBIDDEN { "info" } else { "error" };
                log(state, level, "peer_request_refused", json!({
                    "peer": super::short(id), "name": peer.name, "path": path, "status": answer.0.as_u16(),
                    // What it said, not a whole body it may have sent.
                    "answer": answer.1.get("error").cloned().unwrap_or_else(|| json!(answer.1.to_string().chars().take(1000).collect::<String>())),
                }));
            }
            return Ok(Some(answer));
        }
        Err(error) => error,
    };
    log(state, "error", "peer_request_failed", json!({
        "peer": super::short(id), "name": peer.name, "path": path, "addresses": peer.addresses, "error": format!("{failure:#}"),
    }));
    if failure.is::<client::CertificateChanged>() {
        set_reach(state, id, None, Reach::Changed);
    }
    Err(failure)
}

/// Opens a terminal connection to the peer (`terminal`), at the first of its addresses that
/// answers; None for a peer not paired.
pub async fn terminal(state: &AppState, id: &str) -> Result<Option<client::Upgraded>> {
    match line(state, id, "/api/terminal", super::terminal::UPGRADE).await? {
        None => Ok(None),
        Some((_, Ok(upgraded))) => Ok(Some(upgraded)),
        // An older Cascade there has no terminals to give (`404`), or it has none free.
        Some((name, Err(status))) => {
            super::log(state, "error", "peer_terminal_refused", json!({ "peer": super::short(id), "name": name, "status": status.as_u16() }));
            anyhow::bail!(match status {
                StatusCode::NOT_FOUND => format!("{name} runs a Cascade without remote terminals; update it"),
                StatusCode::SERVICE_UNAVAILABLE => format!("{name} cannot open its terminals now"),
                other => format!("{name} refused the terminal ({other})"),
            });
        }
    }
}

/// Opens `path` on the peer as a line of `protocol`, with the peer's name, or the status it refused with. A `401`
/// marks the peer revoked, another certificate marks it changed, as for `forward`.
pub async fn line(state: &AppState, id: &str, path: &str, protocol: &str) -> Result<Option<(String, std::result::Result<client::Upgraded, StatusCode>)>> {
    let Some((peer, token)) = peer(state, id).await? else { return Ok(None) };
    let opened = async { client::upgraded(dial(&peer.id, &token, &peer.addresses).await?.1, path, protocol, &token).await };
    let failure = match opened.await {
        Ok(Err(StatusCode::UNAUTHORIZED)) => {
            set_reach(state, id, None, Reach::Revoked);
            anyhow::bail!("{} removed this Mac; pair it again", peer.name);
        }
        Ok(answered) => return Ok(Some((peer.name, answered))),
        Err(error) => error,
    };
    super::log(state, "error", "peer_line_failed", json!({ "peer": super::short(id), "name": peer.name, "protocol": protocol, "error": format!("{failure:#}") }));
    if failure.is::<client::CertificateChanged>() {
        set_reach(state, id, None, Reach::Changed);
    }
    Err(failure)
}
