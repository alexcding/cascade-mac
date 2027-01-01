//! QUIC to a paired Mac on the same network, beside its TLS listener and on the same port (docs/remote/09-realtime.md).
//!
//! A Mac is met over TCP as it always was. Once it is, the same address is tried over QUIC, and where that answers,
//! everything asked from then on is a stream of the one connection: a request takes one trip, a lost packet holds up
//! its own stream alone, and what a person types goes before a picture (`urgency`). A Mac too old for it, or a network
//! that passes no UDP, answers nothing here, and TCP goes on being used.
//!
//! Compiled into the iPhone app too (`ios/Transport`). The way from another network is `punch`'s.

use std::{
    collections::BTreeMap,
    pin::Pin,
    sync::{
        atomic::{AtomicI32, Ordering::Relaxed},
        Arc, Mutex, MutexGuard,
    },
    task::{Context as Turn, Poll},
    time::{Duration, Instant, SystemTime},
};

use anyhow::{ensure, Context, Result};
use futures_util::{stream::FuturesUnordered, StreamExt};
use hyper::Method;
use tokio::{io::AsyncWrite, sync::watch};

use super::{client, identity, pool, punch};

/// How long an address has to answer. One that does not is left to TCP for a while.
const ANSWER: Duration = Duration::from_secs(3);
const REFUSED: Duration = Duration::from_secs(300);
/// And one that did before, which may be opening its port again: twice as long each time it does not.
const AGAIN: Duration = Duration::from_secs(5);
/// What QUIC has to itself where it answered before, ahead of TCP.
pub(crate) const LEAD: Duration = Duration::from_millis(200);
/// A connection quiet for longer is closed: another is a single trip away.
const IDLE: Duration = Duration::from_secs(60);
/// How often the other end is asked for a word while nothing else is said: a read waits on it for the Mac's news, and
/// would not know of a network that went.
const WORD: Duration = Duration::from_secs(if cfg!(feature = "host") { 3 } else { 1 });
/// Something was sent and nothing at all heard for this long: reads are asked again, and what is asked next goes,
/// another way.
const DOUBTFUL: Duration = Duration::from_secs(1);
/// And for this long: it is gone, and what waits on it is told.
const GONE: Duration = Duration::from_secs(12);
/// A Mac's connection to another is looked at for as long as both are on, a phone's while someone holds it.
const TICK: Duration = Duration::from_millis(if cfg!(feature = "host") { 500 } else { 250 });

struct Line {
    address: String,
    tunnel: quinn::Connection,
    doubtful: watch::Receiver<bool>,
}

#[derive(Default)]
struct State {
    lines: BTreeMap<String, Line>,
    /// Where each Mac last answered over QUIC.
    spoke: BTreeMap<String, String>,
    /// The addresses left to TCP, until when, and how long the wait is.
    refused: BTreeMap<(String, String), (Instant, Duration)>,
    /// Connections another took the place of, for as long as something is still on its way there.
    replaced: Vec<(String, quinn::Connection)>,
    /// One is made at a time for each Mac: its requests come several at once.
    making: BTreeMap<String, Arc<tokio::sync::Mutex<()>>>,
    /// Counts how often every Mac was let go, and each by itself: one still being made then is not kept.
    all_left: u64,
    left: BTreeMap<String, u64>,
}

impl State {
    fn left(&self, id: &str) -> u64 {
        self.all_left + self.left.get(id).copied().unwrap_or(0)
    }

    fn refuses(&self, id: &str, address: &str) -> bool {
        self.refused.get(&(id.to_owned(), address.to_owned())).is_some_and(|(until, _)| *until > Instant::now())
    }
}

static STATE: Mutex<Option<State>> = Mutex::new(None);

fn with<T>(work: impl FnOnce(&mut State) -> T) -> T {
    let mut state: MutexGuard<'_, Option<State>> = STATE.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
    work(state.get_or_insert_default())
}

/// Set by hand to keep to TCP, to tell whether a fault is QUIC's.
pub(crate) fn off() -> bool {
    std::env::var_os("CASCADE_REMOTE_TCP").is_some()
}

/// The connection to `id` that answers now, and the address it is at.
pub(crate) fn line(id: &str) -> Option<(String, quinn::Connection)> {
    with(|state| {
        let line = state.lines.get(id).filter(|line| line.tunnel.close_reason().is_none() && !*line.doubtful.borrow())?;
        Some((line.address.clone(), line.tunnel.clone()))
    })
}

/// Tells when nothing comes on `tunnel` though it should, if it is one of these.
pub(crate) fn doubts(tunnel: &quinn::Connection) -> Option<watch::Receiver<bool>> {
    with(|state| state.lines.values().find(|line| line.tunnel.stable_id() == tunnel.stable_id()).map(|line| line.doubtful.clone()))
}

/// Where `id` answered over QUIC before, unless it did not the last time and is left to TCP for now.
pub(crate) fn spoke(id: &str) -> Option<String> {
    with(|state| state.spoke.get(id).filter(|address| !state.refuses(id, address)).cloned())
}

/// Lets go of the connection to `id`, or to every Mac.
pub(crate) fn leave(id: Option<&str>) {
    let gone: Vec<quinn::Connection> = with(|state| {
        match id {
            Some(id) => {
                *state.left.entry(id.to_owned()).or_default() += 1;
                let (gone, stay) = std::mem::take(&mut state.replaced).into_iter().partition(|(mac, _)| mac == id);
                state.replaced = stay;
                gone.into_iter().map(|(_, tunnel)| tunnel).chain(state.lines.remove(id).map(|line| line.tunnel)).collect()
            }
            None => {
                state.all_left += 1;
                state.refused.clear();
                let replaced = std::mem::take(&mut state.replaced).into_iter().map(|(_, tunnel)| tunnel);
                replaced.chain(std::mem::take(&mut state.lines).into_values().map(|line| line.tunnel)).collect()
            }
        }
    });
    for tunnel in gone {
        tunnel.close(0u32.into(), b"");
    }
}

/// And of where it answered: it was forgotten.
pub(crate) fn forget(id: &str) {
    leave(Some(id));
    with(|state| {
        state.spoke.remove(id);
        state.making.remove(id);
        state.refused.retain(|(mac, _), _| mac != id);
    });
}

fn turn(id: &str) -> Arc<tokio::sync::Mutex<()>> {
    with(|state| state.making.entry(id.to_owned()).or_default().clone())
}

/// `id` answered at `address` over TCP: has it answer over QUIC too, behind whatever is being asked.
pub(crate) fn climb(id: &str, address: &str, token: &str) {
    let tried = (id.to_owned(), address.to_owned());
    if off() || line(id).is_some() || with(|state| state.refuses(id, address)) {
        return;
    }
    let Ok(turn) = turn(id).try_lock_owned() else { return };
    let token = token.to_owned();
    // Nothing asked meanwhile waits for it.
    let wait = with(|state| {
        let wait = match state.refused.get(&tried) {
            Some((_, wait)) => (*wait * 2).min(REFUSED),
            None if state.spoke.contains_key(id) => AGAIN,
            None => REFUSED,
        };
        state.refused.insert(tried.clone(), (Instant::now() + ANSWER * 2, wait));
        wait
    });
    tokio::spawn(async move {
        let _turn = turn;
        let (id, address) = &tried;
        let left = with(|state| state.left(id));
        let made = async {
            let tunnel = make(id, address).await?;
            // The Mac ends one that shows it no token soon, and nothing may be asked for a while.
            let tls = identity::pinned_client_config(id)?;
            let (status, _) = client::request(client::Route::Tunnel(tunnel.clone()), tls, Method::GET, "/api/backend/health", Some(&token), None, client::PAIRING_BODY).await?;
            ensure!(status.is_success(), "the Mac returned {status}");
            Ok::<_, anyhow::Error>(tunnel)
        };
        match made.await {
            Ok(tunnel) => drop(keep(id, address, tunnel, left)),
            // Let go of meanwhile, it may be another network, where it was not tried.
            Err(_) => with(|state| if state.left(id) == left { state.refused.insert(tried.clone(), (Instant::now() + wait, wait)); }),
        }
    });
}

/// A connection to `id` where it answered over QUIC before, for something to ask at once.
pub(crate) async fn again(id: &str, address: &str) -> Result<quinn::Connection> {
    ensure!(!off(), "QUIC is off");
    let turn = turn(id);
    let _turn = turn.lock().await;
    if let Some((_, tunnel)) = line(id) {
        return Ok(tunnel);
    }
    let left = with(|state| state.left(id));
    let tunnel = make(id, address).await?;
    keep(id, address, tunnel, left).context("it was let go of meanwhile")
}

async fn make(id: &str, address: &str) -> Result<quinn::Connection> {
    tokio::time::timeout(ANSWER, async {
        let endpoint = punch::client(punch::bind()?, id, IDLE, WORD)?;
        let mut attempts: FuturesUnordered<_> =
            tokio::net::lookup_host(address).await?.take(4).filter_map(|address| endpoint.connect(address, "cascade").ok()).collect();
        while let Some(attempt) = attempts.next().await {
            if let Ok(tunnel) = attempt {
                return Ok(tunnel);
            }
        }
        anyhow::bail!("no address answers over QUIC")
    })
    .await
    .context("nothing answers over QUIC")?
}

/// Answers the connection to use from now on: `tunnel`, or the one there was when that is heard again, since something may
/// be on its way there. None when the Mac was let go of since `left`. What is open on the one it replaces, a terminal or a
/// command, goes on there: it was silent, and may be heard again.
fn keep(id: &str, address: &str, tunnel: quinn::Connection, left: u64) -> Option<quinn::Connection> {
    let (doubtful, told) = watch::channel(false);
    let line = Line { address: address.to_owned(), tunnel: tunnel.clone(), doubtful: told };
    let kept = with(|state| {
        if state.left(id) != left {
            return None;
        }
        state.spoke.insert(id.to_owned(), address.to_owned());
        state.refused.remove(&(id.to_owned(), address.to_owned()));
        if let Some(old) = state.lines.get(id).filter(|old| old.tunnel.close_reason().is_none() && !*old.doubtful.borrow()) {
            return Some(old.tunnel.clone());
        }
        if let Some(old) = state.lines.insert(id.to_owned(), line) {
            state.replaced.push((id.to_owned(), old.tunnel));
        }
        Some(tunnel.clone())
    });
    if kept.as_ref().is_some_and(|kept| kept.stable_id() == tunnel.stable_id()) {
        tokio::spawn(watch(id.to_owned(), tunnel, doubtful));
    } else {
        tunnel.close(0u32.into(), b"");
    }
    kept
}

/// Tells when the Mac is silent on `tunnel`. While something is asked of it, it is heard within a trip.
async fn watch(id: String, tunnel: quinn::Connection, doubtful: watch::Sender<bool>) {
    // One packet more may only have acknowledged what was heard last. What is not answered is sent again and again.
    let unanswered = |stats: &quinn::ConnectionStats, then: u64| stats.udp_tx.datagrams > then + 1;
    let stats = tunnel.stats();
    let (mut heard, mut then) = (stats.udp_rx.datagrams, stats.udp_tx.datagrams);
    let mut waiting: Option<Instant> = None;
    // The wall's clock: the other one stands still while the phone sleeps.
    let mut last = SystemTime::now();
    loop {
        tokio::select! {
            _ = tunnel.closed() => break,
            _ = tokio::time::sleep(TICK) => {}
        }
        let slept = last.elapsed().unwrap_or_default() > TICK + Duration::from_secs(3);
        last = SystemTime::now();
        // Each stream has a receiver (`Lane`), and the line itself while it is the one in use.
        if doubtful.receiver_count() == 0 {
            tunnel.close(0u32.into(), b"");
            break;
        }
        let stats = tunnel.stats();
        if stats.udp_rx.datagrams != heard {
            (heard, then, waiting) = (stats.udp_rx.datagrams, stats.udp_tx.datagrams, None);
            doubtful.send_if_modified(|doubtful| std::mem::take(doubtful));
            continue;
        }
        if slept {
            // It may have been let go of meanwhile. A stream opened and closed is something to answer.
            doubtful.send_replace(true);
            waiting = Some(Instant::now());
            if let Ok(Ok((mut send, _))) = tokio::time::timeout(TICK, tunnel.open_bi()).await {
                let _ = send.finish();
            }
            continue;
        }
        if waiting.is_none() && unanswered(&stats, then) {
            waiting = Some(Instant::now());
        }
        let quiet = waiting.map_or(Duration::ZERO, |since| since.elapsed());
        if quiet >= DOUBTFUL && doubtful.send_if_modified(|doubtful| !std::mem::replace(doubtful, true)) {
            pool::rest(&id);
        }
        if quiet >= GONE {
            tunnel.close(0u32.into(), b"");
            break;
        }
    }
    with(|state| {
        if state.lines.get(&id).is_some_and(|line| line.tunnel.stable_id() == tunnel.stable_id()) {
            state.lines.remove(&id);
        }
        state.replaced.retain(|(_, old)| old.stable_id() != tunnel.stable_id());
    });
}

/// What goes first on a connection that carries everything: what a person does, then what is read, then pictures and
/// files, which are many times the size.
pub(crate) fn urgency(path: &str) -> i32 {
    match path.split('?').next().unwrap_or_default() {
        "/api/session-input" | "/api/session-input/send" | "/api/session-input/compose" | "/api/dictation" | "/api/dictation/send"
        | "/api/session-command" | "/api/session-answer" | "/api/terminal" | "/api/stream" => 2,
        "/api/session-live" | "/api/session-browser" | "/api/session-input/file" | "/api/handover/piece" => -1,
        _ => 0,
    }
}

/// A stream's place among the others, changed as it goes from one request to the next.
pub(crate) type Level = Arc<AtomicI32>;

/// The sending half of a stream, which keeps to its `Level`.
pub(crate) struct Lane {
    send: quinn::SendStream,
    level: Level,
    now: i32,
    /// Says that the connection is in use.
    _doubts: Option<watch::Receiver<bool>>,
}

impl Lane {
    pub(crate) fn new(send: quinn::SendStream, doubts: Option<watch::Receiver<bool>>) -> (Self, Level) {
        let level = Level::default();
        (Self { send, level: level.clone(), now: 0, _doubts: doubts }, level)
    }
}

impl AsyncWrite for Lane {
    fn poll_write(mut self: Pin<&mut Self>, turn: &mut Turn<'_>, bytes: &[u8]) -> Poll<std::io::Result<usize>> {
        let level = self.level.load(Relaxed);
        if level != self.now && self.send.set_priority(level).is_ok() {
            self.now = level;
        }
        AsyncWrite::poll_write(Pin::new(&mut self.send), turn, bytes)
    }

    fn poll_flush(mut self: Pin<&mut Self>, turn: &mut Turn<'_>) -> Poll<std::io::Result<()>> {
        AsyncWrite::poll_flush(Pin::new(&mut self.send), turn)
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, turn: &mut Turn<'_>) -> Poll<std::io::Result<()>> {
        AsyncWrite::poll_shutdown(Pin::new(&mut self.send), turn)
    }
}
