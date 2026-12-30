//! The one way a paired Mac is asked anything short, from the iPhone (`ios/Transport`) and from another Mac
//! (`links`): over a connection kept from the last request where there is one, and with an answer read
//! before told by what changed in it (`delta`).
//!
//! Making a connection takes three trips to the Mac and back, and asking over one kept takes one. Never store a
//! bearer token with a socket.
use std::{
    collections::{BTreeMap, BTreeSet},
    sync::{Arc, Mutex},
    time::{Duration, SystemTime},
};

use anyhow::{Context, Result};
use base64::{engine::general_purpose::STANDARD, Engine};
use futures_util::{future::BoxFuture, stream::FuturesUnordered, StreamExt};
use hyper::{Method, StatusCode};
use serde_json::Value;
use tokio::time::Instant;

use super::{client, delta, identity, quic, screen};

struct Idle {
    fingerprint: String,
    /// By the wall's clock: the other one stands still while the phone sleeps, and the Mac closes them meanwhile.
    since: SystemTime,
    channel: client::Channel,
}

/// How many connections are kept to a Mac, and for how long: it closes one idle for a minute, and an older Cascade
/// one idle for ten seconds. A command cannot be asked again, so it takes none that may have died unnoticed.
const KEPT: usize = 4;
const FRESH: Duration = Duration::from_secs(8);
const OLD: Duration = Duration::from_secs(50);
/// A kept connection that says nothing for this long may be dead, so a read is asked over a new one. One whose
/// answer still comes is only slow.
const DOUBTFUL: Duration = Duration::from_secs(2);
/// And one asked for a picture of a page, which the Mac may take six seconds over and makes one of at a time.
const DOUBTFUL_PICTURE: Duration = Duration::from_secs(7);

/// How long a piece of a recording is waited for where the Mac takes one sent again once. An older Cascade refuses it, and the
/// recording with it, so there it has as long as anything else.
const PIECE: Duration = Duration::from_secs(4);

static IDLE: Mutex<Vec<Idle>> = Mutex::new(Vec::new());
/// The answers last read, by the Mac and what was asked.
static READ: delta::Kept<(String, String)> = delta::Kept::new(if cfg!(feature = "host") { 32 << 20 } else { 16 << 20 });
/// Whether each Mac asked so far tells what changed; an older Cascade does not.
static BRIEF: Mutex<BTreeMap<String, bool>> = Mutex::new(BTreeMap::new());
/// The Macs that said they take a piece of a recording once.
static ONCE: Mutex<BTreeSet<String>> = Mutex::new(BTreeSet::new());

/// What is asked of a Mac.
#[derive(Clone, Copy)]
pub(crate) struct Ask<'a> {
    /// Its certificate's fingerprint, and the token it gave.
    pub id: &'a str,
    pub token: &'a str,
    pub method: &'a Method,
    pub path: &'a str,
    pub body: Option<&'a Value>,
    /// A read, asked once more when its connection is lost. A command may have been done though its answer was lost.
    pub retry: bool,
}

impl Ask<'_> {
    fn held(&self) -> bool {
        let has = |name| self.path.split(['?', '&']).skip(1).any(|part| part.starts_with(name));
        (has("since=") || self.bytes()) && has("wait=") && !has("wait=0") || self.path == "/api/session-input" && self.body.is_some_and(|body| body["wait"].is_u64())
    }

    /// It is answered in bytes, not in JSON (`screen::answer`), and with what changed as it is.
    fn bytes(&self) -> bool {
        self.path.split('?').next() == Some(screen::SYNC)
    }

    /// A piece of a recording. Its end waits for the words.
    fn piece(&self) -> bool {
        self.path == "/api/dictation" && self.body.is_some_and(|frame| frame["action"] != "finish")
    }

    /// A read's answers are told apart by all that is asked but how new they should be.
    fn key(&self) -> Option<(String, String)> {
        // A picture of a page is no change to the last one.
        if !self.retry || self.bytes() || matches!(self.path, "/api/session-browser" | "/api/session-input") {
            return None;
        }
        let (path, query) = self.path.split_once('?').unwrap_or((self.path, ""));
        let query: Vec<_> = query.split('&').filter(|part| !part.starts_with("since=") && !part.starts_with("wait=")).collect();
        let mut body = self.body.cloned().unwrap_or_default();
        if let Some(params) = body.pointer_mut("/params").and_then(Value::as_object_mut) {
            params.remove("sinceSequence");
        }
        Some((self.id.to_owned(), format!("{path}?{} {body}", query.join("&"))))
    }
}

/// How a connection is made when none is kept.
pub(crate) type Connect<'a> = &'a (dyn Fn() -> BoxFuture<'a, Result<client::Channel>> + Sync);

/// One request and its answer.
pub(crate) async fn exchange(ask: Ask<'_>, connect: Connect<'_>) -> Result<(StatusCode, Value)> {
    let answered = converse_whole(ask, connect).await;
    // What is kept beside one that died is as dead, and a command would wait on each.
    if answered.as_ref().is_err_and(|error| error.is::<client::Unanswered>()) {
        rest(ask.id);
    }
    answered
}

async fn converse_whole(ask: Ask<'_>, connect: Connect<'_>) -> Result<(StatusCode, Value)> {
    // A read that asks to be held (`wait`) is asked again as soon as it is answered. An older Cascade does not hold
    // it and sends all of it each time, so there it is held off here.
    if ask.method == Method::GET && ask.held() && brief(ask.id) == Some(false) {
        tokio::time::sleep(Duration::from_secs(2)).await;
    }
    let key = ask.key();
    let held = key.as_ref().and_then(|key| READ.get(|kept| kept == key));
    let (channel, mut answer) = send(ask, connect, key.is_some().then_some(held.as_deref())).await?;
    if answer.status.is_success() {
        put(ask.id, channel);
    }
    if answer.delta {
        let (have, bytes, whole) = (held.context("a change to nothing")?, std::mem::take(&mut answer.bytes), answer.whole.clone());
        let made = tokio::task::spawn_blocking(move || {
            delta::apply(&have, &bytes, client::PAIRED_BODY).filter(|made| Some(delta::hash(made)) == whole)
        })
        .await?;
        match made {
            Some(made) => answer.bytes = made,
            // Asked again for all of it.
            None => {
                let (channel, all) = send(ask, connect, Some(None)).await?;
                if all.status.is_success() {
                    put(ask.id, channel);
                }
                answer = all;
            }
        }
    }
    let value = match answer.status {
        StatusCode::OK if ask.bytes() => Value::String(STANDARD.encode(&answer.bytes)),
        _ => serde_json::from_slice(&answer.bytes).unwrap_or(Value::Null),
    };
    if ask.path == "/api/dictation" && value["once"] == true {
        ONCE.lock().unwrap().insert(ask.id.to_owned());
    }
    if let Some(key) = key.filter(|_| answer.status.is_success()) {
        BRIEF.lock().unwrap().insert(ask.id.to_owned(), answer.whole.is_some());
        if answer.whole.is_some() && (delta::MINIMUM..=delta::MAXIMUM).contains(&answer.bytes.len()) {
            READ.put(key, Arc::new(answer.bytes));
        }
    }
    Ok((answer.status, value))
}

/// `held` is None for what is no read, and what was last read of it otherwise.
async fn send(ask: Ask<'_>, connect: Connect<'_>, held: Option<Option<&Vec<u8>>>) -> Result<(client::Channel, client::Answer)> {
    let have = held.map(|held| held.map_or_else(|| delta::NONE.to_owned(), |held| delta::hash(held)));
    let have = have.as_deref();
    if let Some(mut channel) = take(ask.id, if ask.retry { OLD } else { FRESH }) {
        // A held read is answered when there is something new.
        let doubtful = match ask.path {
            _ if !ask.retry || ask.held() => Duration::MAX,
            "/api/session-browser" => DOUBTFUL_PICTURE,
            _ => DOUBTFUL,
        };
        match converse(ask, &mut channel, have, doubtful).await {
            Ok(answer) => return Ok((channel, answer)),
            Err(error) if !again(ask, &error) => return Err(error),
            Err(_) => {}
        }
    }
    let mut channel = connect().await?;
    match converse(ask, &mut channel, have, Duration::MAX).await {
        Ok(answer) => Ok((channel, answer)),
        Err(error) if again(ask, &error) => {
            channel = connect().await?;
            let answer = converse(ask, &mut channel, have, Duration::MAX).await?;
            Ok((channel, answer))
        }
        Err(error) => Err(error),
    }
}

/// Whether what failed may be asked again: a read, or what never left.
fn again(ask: Ask<'_>, error: &anyhow::Error) -> bool {
    error.is::<client::Unsent>() || ask.retry && error.is::<client::Unanswered>()
}

/// Given up once nothing was heard for `quiet`.
async fn converse(ask: Ask<'_>, channel: &mut client::Channel, have: Option<&str>, quiet: Duration) -> Result<client::Answer> {
    // One that is told when its connection goes quiet needs no guess: a slow Mac is not asked twice.
    let doubted = channel.doubted().filter(|_| ask.retry);
    let quiet = match doubted {
        Some(_) => Duration::MAX,
        None if ask.piece() && ONCE.lock().unwrap().contains(ask.id) => PIECE,
        None => quiet,
    };
    let answered = async {
        let asking = channel.ask(ask.method.clone(), ask.path, Some(ask.token), ask.body, have);
        let response = tokio::time::timeout(quiet, asking).await.context(client::Unanswered)??;
        client::read_within(response, client::PAIRED_BODY, quiet).await
    };
    match doubted {
        None => answered.await,
        Some(doubted) => tokio::select! {
            answer = answered => answer,
            () = doubted => Err(client::Unanswered.into()),
        },
    }
}

/// The connection to `id` used last, if within `age`.
fn take(id: &str, age: Duration) -> Option<client::Channel> {
    let mut idle = IDLE.lock().unwrap();
    idle.retain(|kept| {
        let most = if brief(&kept.fingerprint) == Some(true) { OLD } else { FRESH };
        kept.since.elapsed().is_ok_and(|since| since < most)
    });
    let last = idle.iter().rposition(|kept| kept.fingerprint == id && kept.since.elapsed().is_ok_and(|since| since < age))?;
    Some(idle.remove(last).channel)
}

/// `opening`, a stream's, with connections to `id` made beside it: the lists asked for once it is open take one trip.
#[cfg_attr(feature = "host", allow(dead_code))]
pub(crate) async fn ready<T>(id: &str, connect: Connect<'_>, opening: impl std::future::Future<Output = Result<T>>) -> Result<T> {
    tokio::select! { biased; opened = opening => opened, never = warm(id, connect) => never }
}

/// Makes the connections to `id` that are kept, beside something that lasts: it never ends by itself.
pub(crate) async fn warm<T>(id: &str, connect: Connect<'_>) -> T {
    let kept = IDLE.lock().unwrap().iter().filter(|kept| kept.fingerprint == id).count();
    let mut making: FuturesUnordered<_> = (kept..KEPT).map(|_| connect()).collect();
    while let Some(made) = making.next().await {
        if let Ok(channel) = made {
            put(id, channel);
        }
    }
    std::future::pending().await
}

/// Lets go of the idle connections to `id`, or to every Mac: a better way was found, or they are of
/// a network this device left.
pub(crate) fn clear(id: Option<&str>) {
    IDLE.lock()
        .unwrap()
        .retain(|c| id.is_some_and(|id| c.fingerprint != id));
    quic::leave(id);
}

/// Lets go of the idle connections to `id` alone: what they are streams of may still answer.
pub(crate) fn rest(id: &str) {
    IDLE.lock().unwrap().retain(|c| c.fingerprint != id);
}

/// And of what it said: it was forgotten.
pub(crate) fn forget(id: &str) {
    clear(Some(id));
    quic::forget(id);
    READ.drop_where(|(mac, _)| mac == id);
    BRIEF.lock().unwrap().remove(id);
    ONCE.lock().unwrap().remove(id);
}

/// Whether the Mac tells what changed, once it was asked.
pub(crate) fn brief(id: &str) -> Option<bool> {
    BRIEF.lock().unwrap().get(id).copied()
}

#[cfg(test)]
#[cfg_attr(feature = "host", allow(dead_code))]
pub(crate) fn idle(id: &str) -> bool {
    IDLE.lock().unwrap().iter().any(|kept| kept.fingerprint == id)
}

/// Keeps the connection for what is asked next.
fn put(id: &str, channel: client::Channel) {
    let mut idle = IDLE.lock().unwrap();
    if idle.iter().filter(|kept| kept.fingerprint == id).count() < KEPT {
        if idle.len() >= 12 {
            idle.remove(0);
        }
        idle.push(Idle { fingerprint: id.to_owned(), since: SystemTime::now(), channel });
    }
}

/// When to try each address of a Mac, soonest first: `best`, where it last answered, has a second to itself. On a
/// local network the first answers before the next is tried, so the Mac sees one.
pub(crate) fn ways(addresses: &[String], best: Option<&String>) -> Vec<(Duration, String)> {
    let best = best.filter(|best| addresses.contains(best));
    let (first, rest): (Vec<_>, Vec<_>) = addresses.iter().partition(|address| Some(*address) == best);
    let lead = Duration::from_secs(if best.is_some() { 1 } else { 0 });
    let rest = rest.into_iter().enumerate().map(|(at, address)| (lead + Duration::from_millis(150) * at as u32, address.clone()));
    first.into_iter().map(|address| (Duration::ZERO, address.clone())).chain(rest).collect()
}

/// A connection to the paired Mac `id`, and the address it is at: a stream of the QUIC one there is, or that is made
/// again where it answered before; else the first of `ways`, which is then asked for QUIC behind this (`quic`).
pub(crate) async fn reach(id: &str, token: &str, ways: Vec<(Duration, String)>) -> Result<(String, client::Dialled), Vec<(String, anyhow::Error)>> {
    let known = |address: &String| ways.iter().any(|(_, way)| way == address);
    let stream = |tunnel| async { client::dial(client::Route::Tunnel(tunnel), identity::pinned_client_config(id)?).await };
    if let Some((address, tunnel)) = quic::line(id).filter(|(address, _)| known(address)) {
        if let Ok(dialled) = stream(tunnel).await {
            return Ok((address, dialled));
        }
    }
    let before = quic::spoke(id).filter(known);
    let quick = async {
        let address = before.clone().context("QUIC was not spoken")?;
        let dialled = stream(quic::again(id, &address).await?).await?;
        Ok::<_, anyhow::Error>((address, dialled))
    };
    let (mut quick, mut quicker) = (Box::pin(quick), before.is_some());
    if quicker {
        if let Ok(tried) = tokio::time::timeout(quic::LEAD, &mut quick).await {
            match tried {
                Ok(reached) => return Ok(reached),
                Err(_) => quicker = false,
            }
        }
    }
    let mut raced = std::pin::pin!(race(id, ways.clone()));
    let reached = loop {
        tokio::select! {
            biased;
            tried = &mut quick, if quicker => match tried {
                Ok(reached) => return Ok(reached),
                Err(_) => quicker = false,
            },
            reached = &mut raced => break reached?,
        }
    };
    // It has the turn `climb` takes.
    drop(quick);
    quic::climb(id, &reached.0, token);
    Ok(reached)
}

/// The first of `ways` to reach the Mac `id`, each an address and when to try it; or why none did. One
/// starts early when all before it failed.
pub(crate) async fn race(id: &str, ways: Vec<(Duration, String)>) -> Result<(String, client::Dialled), Vec<(String, anyhow::Error)>> {
    let start = Instant::now();
    let mut waiting = std::collections::VecDeque::from(ways);
    let mut running = FuturesUnordered::new();
    let mut failed = Vec::new();
    loop {
        if running.is_empty() {
            let Some((_, way)) = waiting.pop_front() else { return Err(failed) };
            running.push(attempt(id, way));
        }
        let next = waiting.front().map(|(delay, _)| start + *delay);
        tokio::select! {
            Some((way, dialled)) = running.next() => match dialled {
                Ok(dialled) => return Ok((way, dialled)),
                Err(error) => failed.push((way, error)),
            },
            _ = tokio::time::sleep_until(next.unwrap_or(start)), if next.is_some() => {
                if let Some((_, way)) = waiting.pop_front() {
                    running.push(attempt(id, way));
                }
            }
        }
    }
}

async fn attempt(id: &str, address: String) -> (String, Result<client::Dialled>) {
    let dialled = async { client::dial(client::Route::Address(&address), identity::pinned_client_config(id)?).await }.await;
    (address, dialled)
}
