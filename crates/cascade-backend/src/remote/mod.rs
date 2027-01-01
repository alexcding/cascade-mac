//! Another Mac's way in (docs/remote/05-mac-to-mac.md): a second server, off until it is turned
//! on, that answers paired Macs over TLS with a token and serves only what `listener` names.
//!
//! `AppState.remote` is its handle. Turning it on makes the certificate the first time, binds the
//! port it had before when it can, and keeps serving across restarts until it is turned off.

mod client;
mod compression;
mod delta;
mod pool;
mod screen;
mod dictation;
mod handshake;
mod identity;
mod invitations;
mod links;
mod listener;
mod mapping;
mod pairing;
mod news;
pub(crate) mod routes;
mod browser;
mod live;
mod store;
pub(crate) mod sync;
pub(crate) mod commands;
pub(crate) mod handover;
pub(crate) mod terminal;
mod punch;
mod quic;
mod tunnels;
#[cfg(test)]
mod bench;
#[cfg(test)]
mod live_tests;
#[cfg(test)]
mod quic_tests;
#[cfg(test)]
mod tests;

use std::net::{IpAddr, Ipv6Addr, SocketAddr};

use anyhow::{Context, Result};
use serde::Serialize;
use serde_json::{json, Value};
use tokio::{
    sync::{broadcast, mpsc, Mutex},
    task::JoinHandle,
};

use crate::{AppState, Event};

/// Where the listener binds: every interface, IPv4 through the dual-stack socket included.
const EVERYWHERE: IpAddr = IpAddr::V6(Ipv6Addr::UNSPECIFIED);

pub struct Remote {
    browser: browser::Pending,
    /// The sessions some screen shows, each kept the same on all of them (`sync`).
    sessions: sync::Sessions,
    /// Direct connections from paired devices on other networks (`tunnels`).
    tunnels: tunnels::Tunnels,
    /// The answers last sent to paired devices, by their hash (`delta`).
    sent: delta::Kept<String>,
    /// How many phones look at this Mac now (`Near`).
    near: std::sync::Mutex<usize>,
    /// How many event streams each paired device holds open: one that does is looking, and is sent no
    /// notification (`news`). Short lock.
    streams: std::sync::Mutex<std::collections::HashMap<String, usize>>,
    /// Devices asking to be let in with an invitation (`invitations`).
    invitations: invitations::Invitations,
    pub(crate) dictation: dictation::Service,
    /// The server while it runs. An async lock: turning it on binds and stores the port under it,
    /// so an enable and a disable never interleave.
    running: Mutex<Option<Running>>,
    /// Ids of revoked clients, so their open streams end.
    revoked: broadcast::Sender<String>,
    /// The pairing window, while the host's sheet is open (`pairing`). A short lock: never held
    /// across an await.
    pairing: std::sync::Mutex<Option<pairing::Window>>,
    /// This Mac's links to the Macs it paired with.
    links: links::Links,
    /// A client that paired again, by its new id, and the old one it replaces: the old goes once
    /// the new token is first used, so a pairing whose answer was lost keeps the old one working.
    /// Short lock; lost on restart, which leaves the old client listed until revoked by hand.
    replacing: std::sync::Mutex<std::collections::HashMap<String, String>>,
    /// The Remote log's one writer, started by the first line: lines are kept in the order told.
    log: std::sync::OnceLock<mpsc::UnboundedSender<(&'static str, &'static str, Value)>>,
    /// Each `log_seldom` kind: when it was last written, and how many were held back since.
    seldom: std::sync::Mutex<std::collections::HashMap<&'static str, Seldom>>,
    /// The terminals paired Macs hold open here (`terminal`), at most `terminal::TERMINALS`. An
    /// upgraded connection leaves the listener's own count, so this is what bounds them.
    terminals: std::sync::Arc<tokio::sync::Semaphore>,
    /// The lines phones watch tabs and simulators on (`live`), bounded the same way.
    lines: std::sync::Arc<tokio::sync::Semaphore>,
    /// Counts the times the listener was turned off: an open terminal ends when it moves, since
    /// an upgraded connection is no longer the listener's to end.
    stopped: tokio::sync::watch::Sender<u64>,
    /// Where the app's terminal daemon listens, as the app said (`routes::set_terminal_daemon`);
    /// until it says, no terminal is offered. A short lock.
    pub(crate) daemon: std::sync::Mutex<Option<std::path::PathBuf>>,
    /// Each session's agent state as the app draws it (live, working, waiting for you), for paired
    /// Macs' sidebars: the backend does not know it, the app tells it (`routes::set_session_status`).
    pub(crate) statuses: std::sync::Mutex<routes::StatusBody>,
    /// What is written in each session's message box and not sent, as the app tells it (`sync::set_draft`). Short lock.
    pub(crate) drafts: std::sync::Mutex<std::collections::HashMap<String, serde_json::Value>>,
    /// The sessions whose news waits to be told, each by when it last changed (`news`). Short lock.
    settling: std::sync::Mutex<std::collections::HashMap<String, std::time::Instant>>,
    /// Commands handed to the app (`commands`), by key: the paired Mac that asked, which alone
    /// hears the answer.
    pub(crate) commands: std::sync::Mutex<std::collections::HashMap<String, (String, std::time::Instant)>>,
}

struct Running {
    port: u16,
    task: JoinHandle<()>,
}

impl Drop for Running {
    fn drop(&mut self) {
        self.task.abort();
    }
}

impl Default for Remote {
    fn default() -> Self {
        Self { sessions: Default::default(), tunnels: Default::default(), sent: delta::Kept::new(32 << 20), near: Default::default(), streams: Default::default(), invitations: Default::default(), dictation: Default::default(), browser: Default::default(), running: Mutex::new(None), revoked: broadcast::channel(16).0, pairing: std::sync::Mutex::new(None), links: links::Links::default(), replacing: Default::default(), log: Default::default(), seldom: Default::default(), terminals: std::sync::Arc::new(tokio::sync::Semaphore::new(terminal::TERMINALS)), lines: std::sync::Arc::new(tokio::sync::Semaphore::new(live::LINES)), stopped: tokio::sync::watch::channel(0).0, daemon: Default::default(), statuses: Default::default(), drafts: Default::default(), settling: Default::default(), commands: Default::default() }
    }
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Status {
    pub enabled: bool,
    pub port: Option<u16>,
    /// SHA-256 of the certificate, once one is made.
    pub fingerprint: Option<String>,
}

/// Counts one open event stream of a device's, until dropped.
pub(crate) struct Listening(AppState, String);

impl Listening {
    pub(crate) fn new(state: &AppState, client: &str) -> Self {
        *state.remote.streams.lock().unwrap_or_else(|poisoned| poisoned.into_inner()).entry(client.to_owned()).or_default() += 1;
        Self(state.clone(), client.to_owned())
    }
}

impl Drop for Listening {
    fn drop(&mut self) {
        let mut streams = self.0.remote.streams.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        if let Some(count) = streams.get_mut(&self.1) {
            *count -= 1;
            if *count == 0 {
                streams.remove(&self.1);
            }
        }
    }
}

/// A phone looks at this Mac, until dropped; the app is told of the first and of the last.
pub(crate) struct Near(AppState);

impl Near {
    pub(crate) fn new(state: &AppState) -> Self {
        // Told under the lock, so what is told last is how it is.
        let mut near = state.remote.near.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        *near += 1;
        if *near == 1 {
            state.publish(Event::RemoteListening { listening: true });
        }
        drop(near);
        Self(state.clone())
    }
}

impl Drop for Near {
    fn drop(&mut self) {
        let mut near = self.0.remote.near.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        *near -= 1;
        if *near == 0 {
            self.0.publish(Event::RemoteListening { listening: false });
        }
    }
}

impl Remote {
    /// Lets go of what is kept of a session that was removed, its file too (`sync`).
    pub(crate) async fn forget_session(&self, data: &std::path::Path, task: &str) {
        self.sessions.forget(data, task).await;
    }

    /// Resolves once the listener is next turned off.
    pub(crate) fn turned_off(&self) -> impl std::future::Future<Output = ()> + Send + 'static {
        let mut stopped = self.stopped.subscribe();
        async move {
            let _ = stopped.changed().await;
        }
    }

    pub(crate) fn listening(&self, client: &str) -> bool {
        self.streams.lock().unwrap_or_else(|poisoned| poisoned.into_inner()).contains_key(client)
    }

    pub(crate) fn revocations(&self) -> broadcast::Receiver<String> {
        self.revoked.subscribe()
    }
}

/// A line in Activity's Remote log (`logs.db`, category `remote`): what went on between this Mac
/// and another, for a pairing or a link that misbehaves where nobody can attach a debugger. Written
/// behind the caller by one writer, in the order told, so a short lock may be held; never a token
/// or a code.
pub(crate) fn log(state: &AppState, level: &'static str, kind: &'static str, payload: Value) {
    tracing::info!(kind, %payload, "remote");
    let writer = state.remote.log.get_or_init(|| {
        let (sender, mut lines) = mpsc::unbounded_channel::<(&'static str, &'static str, Value)>();
        let db = state.db.clone();
        tokio::spawn(async move {
            while let Some((level, kind, payload)) = lines.recv().await {
                let _ = db.add_log("remote", level, kind, &payload).await;
            }
        });
        sender
    });
    let _ = writer.send((level, kind, payload));
}

/// A `log_seldom` kind: when it was last written, and the lines held back since, the last kept.
#[derive(Default)]
struct Seldom {
    at: Option<std::time::Instant>,
    held: u64,
    last: Option<(&'static str, Value)>,
}

const SELDOM: std::time::Duration = std::time::Duration::from_secs(60);

/// `log`, at most once a minute per `kind`: for what anyone on the network can make happen, which
/// must not push everything else out of `logs.db`. Lines held back are told when the minute ends,
/// as the last of them with how many there were (`heldBack`).
pub(crate) fn log_seldom(state: &AppState, level: &'static str, kind: &'static str, mut payload: Value) {
    let now = std::time::Instant::now();
    {
        let mut seldom = state.remote.seldom.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        let entry = seldom.entry(kind).or_default();
        if let Some(at) = entry.at.filter(|at| now.duration_since(*at) < SELDOM) {
            entry.held += 1;
            entry.last = Some((level, payload));
            if entry.held == 1 {
                let state = state.clone();
                let wait = SELDOM - now.duration_since(at);
                tokio::spawn(async move {
                    tokio::time::sleep(wait).await;
                    let told = take_held(&mut state.remote.seldom.lock().unwrap_or_else(|poisoned| poisoned.into_inner()), kind);
                    if let Some((level, payload)) = told {
                        log(&state, level, kind, payload);
                    }
                });
            }
            return;
        }
        // Held lines not told yet (their timer is late) go first, so the log keeps its order.
        let held = take_held(&mut seldom, kind);
        seldom.entry(kind).or_default().at = Some(now);
        if let Some((level, payload)) = held {
            log(state, level, kind, payload);
        }
        // Under the lock too: a late timer cannot tell a newer line ahead of this one.
        payload["heldBack"] = json!(0);
        log(state, level, kind, payload);
    }
}

/// The last line held back of `kind`, with how many were, its minute started again; None when
/// none is held.
fn take_held(seldom: &mut std::collections::HashMap<&'static str, Seldom>, kind: &'static str) -> Option<(&'static str, Value)> {
    let entry = seldom.get_mut(kind)?;
    let (level, mut payload) = entry.last.take()?;
    payload["heldBack"] = json!(std::mem::take(&mut entry.held));
    entry.at = Some(std::time::Instant::now());
    Some((level, payload))
}

/// A certificate fingerprint, shortened for a log line.
pub(crate) fn short(id: &str) -> &str {
    id.get(..12).unwrap_or(id)
}

pub async fn status(state: &AppState) -> Result<Status> {
    let port = state.remote.running.lock().await.as_ref().map(|running| running.port);
    let host = store::host(&state.db).await?;
    Ok(Status { enabled: port.is_some(), port, fingerprint: host.map(|host| host.identity.fingerprint()) })
}

/// Where a device that was given `port` may reach this Mac by itself, at an address
/// of its own. From anywhere else iCloud introduces the two (`tunnels`).
fn addresses(port: u16) -> Vec<String> {
    let interfaces = if_addrs::get_if_addrs().unwrap_or_default().into_iter();
    let found = interfaces.filter(|interface| !interface.is_loopback() || cfg!(test)).map(|interface| (interface.ip(), interface.name)).collect();
    let mut found: Vec<String> = offered(found).into_iter().map(|address| SocketAddr::new(address, port).to_string()).collect();
    // Its name goes on working when the router gives it another address.
    if let Some(name) = host_name().filter(|name| name.ends_with(".local")) {
        found.push(format!("{name}:{port}"));
    }
    found
}

/// The five of this Mac's addresses to give a device, its network cards' first. IPv6 is left to the name.
fn offered(mut found: Vec<(IpAddr, String)>) -> Vec<IpAddr> {
    found.retain(|(address, _)| matches!(address, IpAddr::V4(ip) if !ip.is_link_local()));
    found.sort_by_key(|(_, name)| !name.starts_with("en"));
    found.into_iter().map(|(address, _)| address).take(5).collect()
}

/// This Mac's name on the network (`Studio.local`).
fn host_name() -> Option<String> {
    let mut buffer = [0u8; 256];
    let named = unsafe { libc::gethostname(buffer.as_mut_ptr().cast(), buffer.len()) } == 0;
    let end = buffer.iter().position(|byte| *byte == 0).unwrap_or(buffer.len());
    let name = String::from_utf8_lossy(&buffer[..end]).into_owned();
    (named && !name.is_empty()).then_some(name)
}

/// Every way to this Mac a paired device may keep.
pub(crate) async fn reach(state: &AppState) -> Result<Value> {
    let port = state.remote.running.lock().await.as_ref().map(|running| running.port);
    Ok(json!({ "addresses": port.map(addresses).unwrap_or_default(), "model": model() }))
}

/// What this Mac is, as macOS names it (`Mac Studio (2025)`), for a device to draw it by.
fn model() -> Option<String> {
    #[link(name = "IOKit", kind = "framework")]
    unsafe extern "C" {
        fn IORegistryEntryFromPath(port: u32, path: *const libc::c_char) -> u32;
        fn IORegistryEntryGetProperty(entry: u32, name: *const libc::c_char, value: *mut u8, size: *mut u32) -> i32;
        fn IOObjectRelease(object: u32) -> i32;
    }
    // `IORegistryEntryGetProperty` writes up to an `io_struct_inband_t`, and `size` says how much that was.
    let mut value = [0u8; 4096];
    let mut size = value.len() as u32;
    let found = unsafe {
        let entry = IORegistryEntryFromPath(0, c"IODeviceTree:/product".as_ptr());
        if entry == 0 {
            return None;
        }
        let found = IORegistryEntryGetProperty(entry, c"product-name".as_ptr(), value.as_mut_ptr(), &mut size);
        IOObjectRelease(entry);
        found == 0
    };
    let name = value[..size as usize].split(|byte| *byte == 0).next().unwrap_or_default();
    (found && !name.is_empty()).then(|| String::from_utf8_lossy(name).into_owned())
}

pub async fn enable(state: &AppState) -> Result<Status> {
    start(state, EVERYWHERE).await
}

/// Turns the listener on at `address`, on the port it had before when that is free.
async fn start(state: &AppState, address: IpAddr) -> Result<Status> {
    let mut running = state.remote.running.lock().await;
    if running.is_none() {
        let host = match store::host(&state.db).await? {
            Some(host) => host,
            None => store::keep_identity(&state.db, identity::Identity::generate(state.instance_id.as_deref())?).await?,
        };
        let listener = match tokio::net::TcpListener::bind(SocketAddr::new(address, host.port)).await {
            Ok(listener) => listener,
            // Taken since, or never chosen: any free port, which a paired Mac finds again by Bonjour.
            Err(error) => {
                log(state, "info", "port_taken", json!({ "port": host.port, "error": error.to_string() }));
                tokio::net::TcpListener::bind(SocketAddr::new(address, 0)).await.context("bind the remote port")?
            }
        };
        let port = listener.local_addr()?.port();
        let tls = host.identity.server_config()?;
        // Stored before it serves, so a listener never runs that the next start would not resume.
        store::set_enabled(&state.db, true, Some(port)).await?;
        // The same port over UDP, for a device that met this Mac over TCP (`quic`).
        let quick = listener::serve_quic(state.clone(), SocketAddr::new(address, port), tls.clone());
        let slow = listener::serve(state.clone(), listener, tls, listener::router(state.clone(), listener::Pairing::Offered));
        let task = tokio::spawn(async move {
            tokio::join!(slow, quick);
        });
        *running = Some(Running { port, task });
        log(state, "info", "listener_on", json!({ "port": port }));
        state.publish(Event::RemoteHost);
    }
    drop(running);
    status(state).await
}

pub async fn disable(state: &AppState) -> Result<Status> {
    let mut running = state.remote.running.lock().await;
    pairing::close(state);
    if running.take().is_some() {
        state.remote.stopped.send_modify(|count| *count += 1);
        log(state, "info", "listener_off", json!({}));
        state.publish(Event::RemoteHost);
    }
    if store::host(&state.db).await?.is_some() {
        store::set_enabled(&state.db, false, None).await?;
    }
    drop(running);
    status(state).await
}

/// At start: the listener on again if it was on when the app last ran, and the links to the
/// paired Macs.
pub async fn resume(state: &AppState) {
    links::start_all(state).await;
    match store::host(&state.db).await {
        Ok(Some(host)) if host.enabled => {
            if let Err(error) = enable(state).await {
                log(state, "error", "listener_failed", json!({ "error": format!("{error:#}") }));
            }
        }
        Ok(_) => {}
        Err(error) => log(state, "error", "listener_unread", json!({ "error": format!("{error:#}") })),
    }
}

/// `new` was given in place of `old` (`pairing::finish`); `old` goes when `new` is first used.
pub(crate) fn replace(state: &AppState, new: String, old: String) {
    if new != old {
        state.remote.replacing.lock().unwrap_or_else(|poisoned| poisoned.into_inner()).insert(new, old);
    }
}

/// A client's token was used: the client it replaced, if any, is revoked now.
pub(crate) async fn used(state: &AppState, id: &str) {
    let old = state.remote.replacing.lock().unwrap_or_else(|poisoned| poisoned.into_inner()).remove(id);
    if let Some(old) = old {
        log(state, "info", "client_replaced", json!({ "old": old, "new": id }));
        // Before the old one goes: its place in iCloud is never without a client.
        let _ = store::inherit(&state.db, id, &old).await;
        let _ = revoke(state, &old).await;
    }
}

/// Forgets a paired client and ends its open stream. Its next request is refused.
pub async fn revoke(state: &AppState, id: &str) -> Result<bool> {
    let removed = store::remove_client(&state.db, id).await?;
    let _ = state.remote.revoked.send(id.to_owned());
    if removed {
        log(state, "info", "client_revoked", json!({ "client": id }));
        state.publish(Event::RemoteClients);
    }
    Ok(removed)
}
