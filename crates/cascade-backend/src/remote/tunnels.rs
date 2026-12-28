//! This Mac's end of a direct connection from a paired device on another network
//! (docs/remote/08-anywhere.md). The app reads the device's offer from iCloud and hands it here;
//! what comes back is where this Mac may be reached, for the app to write as the answer. The port
//! opened for it takes what the listener takes, by the same routes, less pairing, and closes when
//! the device goes, is revoked, or remote access or connecting from anywhere is turned off. Nothing
//! is open otherwise.

use std::{
    collections::HashMap,
    future::IntoFuture,
    net::{SocketAddr, UdpSocket},
    sync::Arc,
    time::{Duration, Instant},
};

use anyhow::Result;
use serde_json::json;
use tokio::{
    sync::{mpsc, oneshot, watch, Semaphore},
    task::JoinSet,
};

use super::{listener, log, log_seldom, mapping, punch, quic, store};
use crate::{error::ApiError, AppState};

/// Tunnels open or being opened at once, one for each device.
const TUNNELS: usize = 8;
/// Connections to one tunnel: the device's several tries may each get through before it picks one.
const CONNECTIONS: usize = punch::CANDIDATES;
/// How long the device has to come after the answer went out: iCloud carries that back first.
const COME: Duration = if cfg!(test) { Duration::from_secs(5) } else { punch::OFFER };

/// How often something is sent to a device that is connected, so that this Mac's router lets it in for as long
/// as the connection lasts: QUIC sends less and less to one that iOS stopped.
const HOLD: Duration = Duration::from_secs(10);

/// How long a connection has to show a token.
const PROVE: Duration = if cfg!(test) { Duration::from_secs(3) } else { Duration::from_secs(10) };

pub(crate) struct Tunnels {
    slots: Arc<Semaphore>,
    /// Offers answered, so one is answered once. Short lock.
    answered: std::sync::Mutex<HashMap<String, Instant>>,
    /// Each device's tunnel, which ends when this is dropped: a newer offer of its takes its place, so
    /// one device never holds the others' slots. Short lock.
    current: std::sync::Mutex<HashMap<String, oneshot::Sender<()>>>,
    /// Whether the person lets devices connect from other networks (`allow`).
    allowed: watch::Sender<bool>,
}

impl Default for Tunnels {
    fn default() -> Self {
        Self { slots: Arc::new(Semaphore::new(TUNNELS)), answered: Default::default(), current: Default::default(), allowed: watch::Sender::new(true) }
    }
}

/// Turned off, every tunnel ends and no offer is answered until it is on again.
pub(crate) fn allow(state: &AppState, allowed: bool) {
    let changed = state.remote.tunnels.allowed.send_if_modified(|now| std::mem::replace(now, allowed) != allowed);
    if changed {
        log(state, "info", if allowed { "tunnels_on" } else { "tunnels_off" }, json!({}));
    }
}

/// Opens a port for the paired device that made `offer` and answers where it may be reached.
pub(crate) async fn answer(state: &AppState, offer: punch::Offer) -> Result<Vec<SocketAddr>, ApiError> {
    answer_by(state, offer, punch::STUN).await
}

pub(super) async fn answer_by(state: &AppState, offer: punch::Offer, servers: &[&str]) -> Result<Vec<SocketAddr>, ApiError> {
    // Subscribed before the client is looked up: a revocation in between is not missed.
    let revoked = state.remote.revocations();
    let turned_off = state.remote.turned_off();
    let mut allowed = state.remote.tunnels.allowed.subscribe();
    if !*allowed.borrow() {
        return Err(ApiError::conflict("connecting from other networks is off"));
    }
    let host = store::host(&state.db).await?.filter(|host| host.identity.fingerprint() == offer.host);
    let (Some(host), true) = (host, state.remote.running.lock().await.is_some()) else {
        return Err(ApiError::conflict("remote access is off"));
    };
    if !offer.current() || offer.candidates.len() > punch::CANDIDATES {
        return Err(ApiError::bad_request("the offer has expired"));
    }
    let made = store::holders(&state.db).await?.into_iter().find(|holder| offer.made_with(&holder.digest));
    let Some(store::Holder { id: client, invited, .. }) = made else {
        log_seldom(state, "info", "tunnel_unauthorized", json!({}));
        return Err(ApiError::forbidden("the offer is from no paired device"));
    };
    {
        let mut answered = state.remote.tunnels.answered.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        answered.retain(|_, at| at.elapsed() < punch::OFFER * 3);
        if answered.insert(offer.id.clone(), Instant::now()).is_some() {
            return Err(ApiError::conflict("the offer was answered"));
        }
    }
    let (tunnel, mut replaced) = oneshot::channel::<()>();
    let again = {
        let mut current = state.remote.tunnels.current.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        current.retain(|_, tunnel| !tunnel.is_closed());
        current.insert(client.clone(), tunnel).is_some()
    };
    let slots = state.remote.tunnels.slots.clone();
    let slot = match slots.clone().try_acquire_owned() {
        // The device's own from before, which is being let go of.
        Err(_) if again => tokio::time::timeout(Duration::from_secs(2), slots.acquire_owned()).await.ok().and_then(Result::ok),
        slot => slot.ok(),
    };
    let Some(slot) = slot else {
        return Err(ApiError::status(axum::http::StatusCode::SERVICE_UNAVAILABLE, "too many direct connections"));
    };

    let socket = punch::bind().map_err(ApiError::internal)?;
    let port = socket.local_addr().map_err(ApiError::internal)?.port();
    // A test asks no server, and no router.
    let forwarded = async { if servers.is_empty() { None } else { mapping::open(port).await } };
    let (gathered, mapping) = tokio::select! {
        found = async { tokio::join!(punch::gather(&socket, servers), forwarded) } => found,
        _ = &mut replaced => return Err(ApiError::conflict("a newer offer took its place")),
    };
    let mut candidates: Vec<SocketAddr> = mapping.iter().map(|mapping| mapping.address).collect();
    candidates.extend(gathered.map_err(ApiError::internal)?.candidates);
    let candidates = punch::usable(candidates);

    let theirs = punch::usable(offer.candidates);
    let (punching, probing) = (socket.try_clone().map_err(ApiError::internal)?, socket.try_clone().map_err(ApiError::internal)?);
    let holding = socket.try_clone().map_err(ApiError::internal)?;
    let endpoint = punch::serve(socket, host.identity.server_config().map_err(ApiError::internal)?).map_err(ApiError::internal)?;
    log(state, "info", "tunnel_offered", json!({ "client": client, "invited": invited, "theirs": theirs.len(), "ours": candidates.len(), "forwarded": mapping.is_some(), "port_varies": punch::port_varies(&theirs) }));

    let state = state.clone();
    tokio::spawn(async move {
        // Held for as long as the tunnel is.
        let _mapping = mapping;
        let off = async move {
            let _ = allowed.wait_for(|allowed| !*allowed).await;
        };
        let ended = listener::revoked(state.db.clone(), client.clone(), revoked);
        tokio::select! {
            _ = serve(&state, &client, invited, &endpoint, holding, async { tokio::join!(punch::probe(probing, theirs.clone()), punch::hold(punching, theirs, Duration::from_millis(250))); }) => {}
            _ = ended => {}
            _ = turned_off => {}
            _ = off => {}
            _ = replaced => {}
        }
        drop(slot);
        endpoint.close(0u32.into(), b"");
        // Long enough to say so to the device.
        let _ = tokio::time::timeout(Duration::from_secs(1), endpoint.wait_idle()).await;
    });
    Ok(candidates)
}

/// Serves the connections that come, sending to the device's addresses until one shows its token;
/// done when none did in time, or the one that did is gone.
async fn serve(state: &AppState, client: &str, invited: bool, endpoint: &quinn::Endpoint, socket: UdpSocket, punching: impl std::future::Future<Output = ()>) {
    let mut connections = JoinSet::new();
    let (proven, mut proofs) = mpsc::channel(1);
    let come = tokio::time::sleep(COME);
    tokio::pin!(come, punching);
    let mut came = false;
    let mut holding = std::pin::pin!(futures_util::future::Either::Left(std::future::pending::<()>()));
    loop {
        tokio::select! {
            incoming = endpoint.accept() => {
                let Some(incoming) = incoming else { return };
                if came || connections.len() >= CONNECTIONS {
                    incoming.refuse();
                    continue;
                }
                connections.spawn(connection(state.clone(), invited, incoming, proven.clone()));
            }
            Some(from) = proofs.recv(), if !came => {
                came = true;
                log(state, "info", "tunnel_open", json!({ "client": client, "from": from.ip().to_string() }));
                if let Ok(socket) = socket.try_clone() {
                    holding.set(futures_util::future::Either::Right(punch::hold(socket, vec![from], HOLD)));
                }
            }
            Some(ended) = connections.join_next(), if !connections.is_empty() => {
                // The tries the device did not pick, and any stranger's, end without a word.
                if ended.unwrap_or(false) {
                    log(state, "info", "tunnel_closed", json!({ "client": client }));
                    return;
                }
            }
            _ = &mut punching, if !came => {}
            _ = &mut holding => {}
            _ = &mut come, if !came => {
                log(state, "info", "tunnel_unreached", json!({ "client": client }));
                return;
            }
        }
    }
}

/// Told by the router that a connection showed a token this Mac gave.
#[derive(Clone)]
pub(super) struct Proof(mpsc::Sender<()>);

impl Proof {
    pub(super) fn given(&self) {
        let _ = self.0.try_send(());
    }
}

/// How long a tunnel is heard nothing on before its device counts as away: one whose app runs is heard every
/// `punch::KEEP_ALIVE`. The tunnel itself stays, for when it is looked at again.
const QUIET: Duration = if cfg!(test) { Duration::from_secs(1) } else { Duration::from_secs(20) };

/// Whether a tunnel went quiet.
#[derive(Clone)]
pub(super) struct Quiet(watch::Receiver<bool>);

impl Quiet {
    /// Resolves once it has, or has ended.
    pub(super) async fn came(mut self) {
        let _ = self.0.wait_for(|quiet| *quiet).await;
    }
}

/// One connection, each of its streams what a TLS connection is on the listener. Answers whether
/// it was the device's: the port is open to anyone, and one that shows no token soon is ended.
pub(super) async fn connection(state: AppState, invited: bool, incoming: quinn::Incoming, came: mpsc::Sender<SocketAddr>) -> bool {
    let from = incoming.remote_address();
    let from = SocketAddr::new(from.ip().to_canonical(), from.port());
    let late = tokio::time::sleep(PROVE);
    tokio::pin!(late);
    let connection = tokio::select! {
        connection = incoming.into_future() => match connection {
            Ok(connection) => connection,
            Err(_) => return false,
        },
        _ = &mut late => return false,
    };
    let packed = punch::packed(&connection);
    let (given, mut proof) = mpsc::channel(1);
    let router = listener::router(state.clone(), if invited { listener::Pairing::Invited } else { listener::Pairing::Refused })
        .layer(axum::Extension(Proof(given)));
    let (quiet, went) = watch::channel(false);
    let router = router.layer(axum::Extension(Quiet(went)));
    let mut look = tokio::time::interval(QUIET / 12);
    let (mut heard, mut since) = (0, tokio::time::Instant::now());
    let mut streams = JoinSet::new();
    let mut proven = false;
    loop {
        tokio::select! {
            // A token shown in time counts, however busy this Mac is.
            biased;
            Some(()) = proof.recv(), if !proven => {
                proven = true;
                punch::proven(&connection);
                let _ = came.try_send(from);
            }
            _ = &mut late, if !proven => {
                log_seldom(&state, "info", "tunnel_unproven", json!({ "from": from.ip().to_string() }));
                return false;
            }
            stream = connection.accept_bi() => {
                let Ok((send, receive)) = stream else { return proven || proof.try_recv().is_ok() };
                since = tokio::time::Instant::now();
                quiet.send_replace(false);
                let (send, level) = quic::Lane::new(send, None);
                streams.spawn(listener::serve_connection(tokio::io::join(receive, send), packed, Some(level), router.clone()));
            }
            Some(_) = streams.join_next(), if !streams.is_empty() => {}
            _ = look.tick() => {
                let now = connection.stats().udp_rx.datagrams;
                if now != heard {
                    (heard, since) = (now, tokio::time::Instant::now());
                }
                quiet.send_if_modified(|quiet| std::mem::replace(quiet, since.elapsed() >= QUIET) != *quiet);
            }
        }
    }
}
