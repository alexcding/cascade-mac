//! The ways to a paired Mac, and which is used now (docs/remote/08-anywhere.md, "Routes"): its
//! addresses, and from anywhere else a direct connection
//! (`tunnel`), which Swift has made when none of the addresses answers. The quickest address to answer
//! wins. Every way ends in the Mac's pinned certificate, so a wrong
//! one gives nothing away.
//!
//! Nothing runs on a timer: a way is looked for when a connection is wanted.
use super::{client, identity, pool, Mac};
use anyhow::{bail, Context, Result};
use futures_util::{stream::FuturesUnordered, StreamExt};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::{
    collections::HashMap,
    sync::{Arc, LazyLock, Mutex, MutexGuard},
    time::Duration,
};
use tokio::{sync::watch, time::Instant};

/// How a Mac may be reached, as it said itself (`GET /api/reach`), its QR code or its invitation did.
#[derive(Clone, Default, Deserialize, Serialize)]
pub(super) struct Known {
    #[serde(default)]
    pub addresses: Vec<String>,
}

/// By one of its addresses.
const LOCAL: &str = "local";
pub(super) const DIRECT: &str = "direct";

#[derive(Default)]
struct State {
    known: HashMap<String, Known>,
    /// The address that last worked, tried first.
    used: HashMap<String, String>,
    direct: HashMap<String, quinn::Connection>,
    /// One look for a way at a time for each Mac: its requests come several at once.
    looking: HashMap<String, Arc<tokio::sync::Mutex<()>>>,
    /// When the last look found nothing, and why: the answer for all who waited for it.
    missed: HashMap<String, (Instant, Missed)>,
}

static STATE: LazyLock<Mutex<State>> = LazyLock::new(Default::default);
/// Counts the times this device changed network: what was open then is not to be waited for.
static MOVED: LazyLock<watch::Sender<u64>> = LazyLock::new(|| watch::Sender::new(0));

fn state() -> MutexGuard<'static, State> {
    STATE.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

/// What is known of every paired Mac, as Swift keeps it.
pub(super) fn know(macs: HashMap<String, Known>) {
    let mut state = state();
    state.missed.retain(|id, _| macs.contains_key(id));
    state.known = macs;
}

pub(super) fn learn(id: &str, known: Known) {
    state().known.insert(id.to_owned(), known);
}

/// This device is on another network: looks again for every Mac.
pub(super) fn moved() {
    {
        let mut state = state();
        state.used.clear();
        state.missed.clear();
        for (_, tunnel) in state.direct.drain() {
            tunnel.close(0u32.into(), b"");
        }
    }
    pool::clear(None);
    MOVED.send_modify(|count| *count += 1);
}

/// Resolves when `moved` is next called.
pub(super) fn until_moved() -> impl std::future::Future<Output = ()> {
    let mut moves = MOVED.subscribe();
    async move {
        let _ = moves.changed().await;
    }
}

fn live(id: &str) -> Option<quinn::Connection> {
    let mut state = state();
    if state.direct.get(id).is_some_and(|tunnel| tunnel.close_reason().is_some()) {
        state.direct.remove(id);
    }
    state.direct.get(id).cloned()
}

/// The way a request to `id` would take now, once one worked.
pub(super) fn current(id: &str) -> Option<&'static str> {
    live(id).map(|_| DIRECT).or_else(|| state().used.get(id).map(|_| LOCAL))
}

/// No way to the Mac worked: each one tried, and why not.
#[derive(Clone, Debug)]
pub(super) struct NoRoad {
    tried: Vec<(&'static str, String)>,
}

impl NoRoad {
    pub(super) fn why(&self) -> String {
        self.tried.iter().map(|(name, why)| format!("{name}: {why}")).collect::<Vec<_>>().join("; ")
    }
}

impl std::fmt::Display for NoRoad {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str("Can’t reach this Mac. Check its network and Remote settings.")
    }
}

impl std::error::Error for NoRoad {}

/// What a look that failed says to the others that waited for it.
#[derive(Clone)]
enum Missed {
    Changed,
    NoRoad(NoRoad),
}

impl Missed {
    /// `way` is the one way there was, when `error` is its own.
    fn new(error: &anyhow::Error, way: &'static str) -> Self {
        if error.is::<client::CertificateChanged>() {
            return Self::Changed;
        }
        Self::NoRoad(error.downcast_ref::<NoRoad>().cloned().unwrap_or_else(|| NoRoad { tried: vec![(way, format!("{error:#}"))] }))
    }

    fn error(self) -> anyhow::Error {
        match self {
            Self::Changed => client::CertificateChanged.into(),
            Self::NoRoad(none) => none.into(),
        }
    }
}

/// The addresses to try, soonest first, each with when to start.
fn ways(mac: &Mac, state: &State) -> Vec<(Duration, String)> {
    let known = state.known.get(&mac.id).cloned().unwrap_or_default();
    let mut addresses: Vec<String> = Vec::new();
    for address in std::iter::once(&mac.address).chain(&known.addresses) {
        if !address.is_empty() && !addresses.contains(address) {
            addresses.push(address.clone());
        }
    }
    let used = state.used.get(&mac.id);
    let mut ways: Vec<_> = addresses.into_iter().map(|address| (Duration::ZERO, address)).collect();
    let remembered = ways.iter().any(|(_, address)| Some(address) == used);
    for (at, (delay, address)) in ways.iter_mut().enumerate() {
        // On a local network the first answers before the next starts, so the Mac sees one.
        *delay += Duration::from_millis(150) * at as u32;
        if remembered {
            *delay = if Some(&*address) == used { Duration::ZERO } else { *delay + Duration::from_secs(1) };
        }
    }
    ways.sort_by_key(|(delay, _)| *delay);
    ways
}

async fn attempt(id: &str, address: String) -> (String, Result<client::Dialled>) {
    let dialled = async { client::dial(client::Route::Address(&address), identity::pinned_client_config(id)?).await }.await;
    (address, dialled)
}

/// The first of `ways` to reach the Mac `id`. One starts early when all before it failed.
async fn race(id: &str, ways: Vec<(Duration, String)>) -> Result<(String, client::Dialled)> {
    let start = Instant::now();
    let mut waiting = std::collections::VecDeque::from(ways);
    let mut running = FuturesUnordered::new();
    let mut failed: Vec<(String, anyhow::Error)> = Vec::new();
    loop {
        if running.is_empty() {
            let Some((_, way)) = waiting.pop_front() else { break };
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
    // Every answer was another Mac's, or there was one way and it says enough by itself.
    if !failed.is_empty() && (failed.len() == 1 || failed.iter().all(|(_, error)| error.is::<client::CertificateChanged>())) {
        return Err(failed.remove(0).1);
    }
    let tried = failed.iter().map(|(_, error)| (LOCAL, format!("{error:#}"))).collect();
    Err(NoRoad { tried }.into())
}

/// A connection to `mac` by the best way now, and that way's name.
pub(super) async fn dial(mac: &Mac) -> Result<(&'static str, client::Dialled)> {
    if let Some(tunnel) = live(&mac.id) {
        match client::dial(client::Route::Tunnel(tunnel), identity::pinned_client_config(&mac.id)?).await {
            Ok(dialled) => return Ok((DIRECT, dialled)),
            Err(_) => drop(state().direct.remove(&mac.id)),
        }
    }
    let (_, dialled) = find(mac, true).await?;
    Ok((LOCAL, dialled))
}

/// Looks for a way among the known ones, less a direct connection already there, and keeps which it was.
/// With `share`, one that waited for another's look takes its word that the Mac cannot be reached: each
/// look can last many seconds, and one after another they would add up.
async fn find(mac: &Mac, share: bool) -> Result<(String, client::Dialled)> {
    let asked = Instant::now();
    let looking = {
        let mut state = state();
        (!state.used.contains_key(&mac.id)).then(|| state.looking.entry(mac.id.clone()).or_default().clone())
    };
    let _looking = match &looking {
        Some(one) => Some(one.lock().await),
        None => None,
    };
    if share && looking.is_some() {
        if let Some((_, missed)) = state().missed.get(&mac.id).filter(|(at, _)| *at >= asked) {
            return Err(missed.clone().error());
        }
    }
    let moves = *MOVED.borrow();
    let tries = ways(mac, &state());
    let first = tries.first().map_or(DIRECT, |_| LOCAL);
    let raced = race(&mac.id, tries).await;
    let mut state = state();
    // A way found on the last network says nothing of this one.
    if moves == *MOVED.borrow() {
        match &raced {
            Ok((way, _)) => drop(state.used.insert(mac.id.clone(), way.clone())),
            Err(error) => {
                state.used.remove(&mac.id);
                state.missed.insert(mac.id.clone(), (Instant::now(), Missed::new(error, first)));
            }
        }
    }
    raced
}

/// A connection to ask a Mac to let this device in: never the direct one of a pairing before, which
/// takes no such request, and none is made with the link's token, which opens nothing else. Nor another
/// look's failure, which may not have known the link's ways.
pub(super) async fn knock(mac: &Mac) -> Result<client::Channel> {
    client::converse(find(mac, false).await?.1).await
}

/// A connection by the best way now, to send one request on.
pub(super) async fn channel(mac: &Mac) -> Result<client::Channel> {
    client::converse(dial(mac).await?.1).await
}

/// Lets go of what is open to `id`: the Mac was forgotten here, or paired just now, and what is open is
/// of the pairing before.
pub(super) fn leave(id: &str) {
    let tunnel = state().direct.remove(id);
    if let Some(tunnel) = tunnel {
        tunnel.close(0u32.into(), b"");
    }
    pool::clear(Some(id));
}

/// A direct connection to the Mac `id` was made (`tunnel`), begun when `moves` was `network()`: every
/// request takes it from now on.
pub(super) fn met(id: &str, tunnel: quinn::Connection, moves: u64) -> Result<()> {
    let old = {
        let mut state = state();
        if moves != network() {
            tunnel.close(0u32.into(), b"");
            bail!("this device changed network");
        }
        state.direct.insert(id.to_owned(), tunnel)
    };
    if let Some(old) = old {
        old.close(0u32.into(), b"");
    }
    pool::clear(Some(id));
    Ok(())
}

/// Which network this device is on, as a count of those it was on before.
pub(super) fn network() -> u64 {
    *MOVED.borrow()
}

/// Asks the Mac how else it is reached, and keeps it.
pub(super) async fn ask(mac: &Mac) -> Result<Value> {
    let answer = mac.get("/api/reach").await?;
    let known: Known = serde_json::from_value(answer).context("the Mac's addresses")?;
    learn(&mac.id, known.clone());
    Ok(serde_json::to_value(known)?)
}

#[cfg(test)]
pub(super) mod tests {
    use super::*;

    fn mac(id: &str, address: &str) -> Mac {
        Mac { id: id.into(), address: address.into(), token: "token".into() }
    }

    #[test]
    fn each_address_is_tried_once_and_the_last_that_worked_first() {
        let mac = mac("order", "192.168.1.5:8010");
        let addresses = ["10.0.0.2:8010", "192.168.1.5:8010", "Studio.local:8010"].map(String::from).to_vec();
        let mut state = State::default();
        state.known.insert("order".into(), Known { addresses });
        let tried: Vec<_> = ways(&mac, &state).into_iter().map(|(_, address)| address).collect();
        assert_eq!(tried, ["192.168.1.5:8010", "10.0.0.2:8010", "Studio.local:8010"]);

        state.used.insert("order".into(), "10.0.0.2:8010".into());
        let tried = ways(&mac, &state);
        assert!(tried[0].1 == "10.0.0.2:8010" && tried[0].0.is_zero());
        assert!(tried[1].0 >= Duration::from_secs(1));
    }

    #[tokio::test]
    async fn with_no_way_left_each_ones_reason_is_told() {
        // Ports nothing listens on: refused at once, so nothing is waited for.
        let mac = mac("nowhere", "127.0.0.1:1");
        learn("nowhere", Known { addresses: vec!["127.0.0.1:2".into()] });
        let started = Instant::now();
        let Err(error) = dial(&mac).await else { panic!("reached") };
        assert!(started.elapsed() < Duration::from_millis(500), "one starts as soon as those before it failed");
        let why = error.downcast_ref::<NoRoad>().unwrap().why();
        assert_eq!(why.matches("local: ").count(), 2, "{why}");
        assert_eq!(current("nowhere"), None);
    }

    #[tokio::test]
    async fn requests_that_wait_for_one_look_are_answered_by_it() {
        // Takes connections and never says a word, as a Mac falling asleep does.
        let silent = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let mac = mac("asleep", &silent.local_addr().unwrap().to_string());
        let held = tokio::spawn(async move {
            let mut held = Vec::new();
            while let Ok((stream, _)) = silent.accept().await {
                held.push(stream);
            }
        });
        let started = Instant::now();
        let ask = || async { channel(&mac).await.err().unwrap() };
        let (one, two, three) = tokio::join!(ask(), ask(), ask());
        let once = started.elapsed();
        assert!(once < Duration::from_secs(8), "one look's time, not three: {once:?}");
        assert!([&one, &two, &three].iter().filter(|error| error.is::<NoRoad>()).count() == 2, "{one:#} {two:#} {three:#}");
        // Asked after that, it is looked for again.
        assert!(tokio::time::timeout(Duration::from_millis(300), channel(&mac)).await.is_err());
        held.abort();
    }
}
