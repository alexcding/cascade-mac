//! This device's end of a direct connection to a paired Mac on another network
//! (docs/remote/08-anywhere.md): makes the offer Swift carries through iCloud, dials what the Mac
//! answered, and hands the connection to `roads`, by which every later request to that Mac goes while it lives.
use super::{client, identity, punch, roads, Mac};
use anyhow::{ensure, Context, Result};
use hyper::{Method, StatusCode};
use serde_json::Value;
use std::{
    collections::HashMap,
    net::{SocketAddr, UdpSocket},
    sync::{Arc, Mutex, MutexGuard},
    time::{Duration, Instant, SystemTime},
};
use tokio::{sync::Notify, task::JoinHandle};

/// An offer waiting for the Mac's answer. Its socket keeps sending to the STUN servers, or the
/// router would forget the address offered before iCloud brings the answer.
struct Pending {
    host: String,
    /// What it was signed with: this device's own token, or an invitation's.
    token: String,
    socket: UdpSocket,
    holding: JoinHandle<()>,
    since: Instant,
    /// The network it was made on: its addresses are of no other.
    network: u64,
    /// This network gives the socket another port for each address (`punch::port_varies`).
    port_varies: bool,
}

impl Drop for Pending {
    fn drop(&mut self) {
        self.holding.abort();
    }
}

static PENDING: Mutex<Option<HashMap<String, Pending>>> = Mutex::new(None);
/// Offers whose Mac is being joined, each told when it is given up on (`abandon`).
static JOINING: Mutex<Option<HashMap<String, Arc<Notify>>>> = Mutex::new(None);

fn lock<T>(map: &Mutex<T>) -> MutexGuard<'_, T> {
    map.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

pub(super) async fn offer(mac: &Mac, servers: &[&str]) -> Result<punch::Offer> {
    let network = roads::network();
    let socket = punch::bind()?;
    let gathered = punch::gather(&socket, servers).await?;
    ensure!(!gathered.candidates.is_empty(), "This device is offline.");
    let port_varies = punch::port_varies(&gathered.candidates);
    let offer = punch::Offer::new(&mac.id, &mac.token, gathered.candidates)?;
    let (kept, id) = (socket.try_clone()?, offer.id.clone());
    let holding = tokio::spawn(async move {
        let _ = tokio::time::timeout(punch::OFFER, punch::hold(kept, gathered.servers, Duration::from_secs(5))).await;
        // Past answering, and nobody said so.
        lock(&PENDING).get_or_insert_default().remove(&id);
    });
    let mut pending = lock(&PENDING);
    let pending = pending.get_or_insert_default();
    // One try for each Mac: an earlier one that was given up on lets go of its socket. A pairing the Mac no
    // longer takes goes on trying beside a new invitation to that Mac, and leaves its offer alone.
    pending.retain(|_, waiting| (waiting.host != mac.id || waiting.token != mac.token) && waiting.since.elapsed() < punch::OFFER);
    pending.insert(offer.id.clone(), Pending { host: mac.id.clone(), token: mac.token.clone(), socket, holding, since: Instant::now(), network, port_varies });
    Ok(offer)
}

/// Gives up on an offer: its socket closes, and a Mac being joined, or asked to let this device in, is let go.
pub(super) fn abandon(offer: &str) {
    lock(&PENDING).get_or_insert_default().remove(offer);
    if let Some(joining) = lock(&JOINING).get_or_insert_default().get(offer) {
        joining.notify_one();
    }
}

/// Does `work` until the offer is given up on. What it opened closes with it.
async fn unless_abandoned<T>(offer: &str, work: impl std::future::Future<Output = Result<T>>) -> Result<T> {
    // Before the offer is taken: given up on before that, there is none to take.
    let abandoned = Arc::new(Notify::new());
    lock(&JOINING).get_or_insert_default().insert(offer.to_owned(), abandoned.clone());
    let done = tokio::select! {
        done = work => done,
        _ = abandoned.notified() => Err(anyhow::anyhow!("The connection attempt was given up.")),
    };
    lock(&JOINING).get_or_insert_default().remove(offer);
    done
}

async fn meet(mac: &Mac, offer: &str, candidates: Vec<SocketAddr>) -> Result<(quinn::Connection, u64)> {
    let waiting = lock(&PENDING).get_or_insert_default().remove(offer).context("The connection attempt expired.")?;
    ensure!(waiting.host == mac.id, "The connection attempt was for another Mac.");
    let (socket, network, port_varies) = (waiting.socket.try_clone()?, waiting.network, waiting.port_varies);
    drop(waiting);
    let mut candidates = candidates;
    if roads::anywhere_only() {
        candidates.retain(|address| match address.ip().to_canonical() {
            std::net::IpAddr::V4(ip) => !(ip.is_private() || ip.is_link_local()),
            std::net::IpAddr::V6(ip) => ip.segments()[0] & 0xe000 == 0x2000,
        });
    }
    match punch::dial(socket, &mac.id, &punch::usable(candidates), port_varies).await {
        Ok(tunnel) => Ok((tunnel, network)),
        // Searched for and not found. The one cause the person can do something about, at the Mac's end.
        Err(_) if port_varies => anyhow::bail!("This network changes ports, and none of those tried reached the Mac. Turning on UPnP or NAT-PMP in the Mac’s router can help."),
        Err(error) => Err(error),
    }
}

/// Meets the Mac that sent an invitation (`mac.token` is the invitation's) and asks to be let in, for
/// as long as `patience`. Answers the token this device has from now on.
pub(super) async fn redeem(mac: &Mac, offer: &str, candidates: Vec<SocketAddr>, body: &Value, patience: Duration) -> Result<String> {
    unless_abandoned(offer, ask(mac, offer, candidates, body, patience)).await
}

async fn ask(mac: &Mac, offer: &str, candidates: Vec<SocketAddr>, body: &Value, patience: Duration) -> Result<String> {
    let (tunnel, network) = meet(mac, offer, candidates).await?;
    let until = Instant::now() + patience;
    while Instant::now() < until {
        let (status, answer) = client::request(
            client::Route::Tunnel(tunnel.clone()),
            identity::pinned_client_config(&mac.id)?,
            Method::POST,
            "/pair/request",
            Some(&mac.token),
            Some(body),
            client::PAIRING_BODY,
        )
        .await?;
        match status {
            StatusCode::OK => {
                let token = answer["token"].as_str().context("Unexpected response from the Mac.")?.to_owned();
                // The token is this device's, whichever way it goes on.
                let _ = roads::met(&mac.id, tunnel, network);
                return Ok(token);
            }
            StatusCode::ACCEPTED => {}
            _ => anyhow::bail!("The Mac didn’t let this device in. Ask for a new invitation."),
        }
    }
    tunnel.close(0u32.into(), b"");
    anyhow::bail!("Nobody answered on the Mac. Ask its owner to allow this device, then try again.")
}

pub(super) async fn join(mac: &Mac, offer: &str, candidates: Vec<SocketAddr>) -> Result<()> {
    unless_abandoned(offer, enter(mac, offer, candidates)).await
}

/// Closes `tunnel` once the Mac is silent on it, so that another way is looked for. It is heard from every five
/// seconds while there is anything to hear (`punch::KEEP_ALIVE`). After iOS had this app stopped, what is asked
/// first is answered at once or not at all.
pub(super) async fn watch(tunnel: quinn::Connection) {
    const TICK: Duration = Duration::from_millis(500);
    const SILENT: Duration = Duration::from_secs(12);
    const WOKEN: Duration = Duration::from_millis(2500);
    let mut heard = tunnel.stats().udp_rx.datagrams;
    let (mut quiet, mut allowed) = (Duration::ZERO, SILENT);
    // The wall's clock: the other one stands still while the phone sleeps.
    let mut last = SystemTime::now();
    loop {
        tokio::select! {
            _ = tunnel.closed() => return,
            _ = tokio::time::sleep(TICK) => {}
        }
        let slept = last.elapsed().unwrap_or_default() > TICK + Duration::from_secs(3);
        last = SystemTime::now();
        let now = tunnel.stats().udp_rx.datagrams;
        if now != heard {
            (heard, quiet, allowed) = (now, Duration::ZERO, SILENT);
            continue;
        }
        if slept {
            (quiet, allowed) = (Duration::ZERO, WOKEN);
            // Something to answer, should nobody be asking for anything: a stream opened and closed.
            if let Ok(Ok((mut send, _))) = tokio::time::timeout(TICK, tunnel.open_bi()).await {
                let _ = send.finish();
            }
            continue;
        }
        quiet += TICK;
        if quiet >= allowed {
            tunnel.close(0u32.into(), b"");
            return;
        }
    }
}

async fn enter(mac: &Mac, offer: &str, candidates: Vec<SocketAddr>) -> Result<()> {
    let (tunnel, network) = meet(mac, offer, candidates).await?;
    // Kept only once it takes this device's token.
    let (status, _) = client::request(
        client::Route::Tunnel(tunnel.clone()),
        identity::pinned_client_config(&mac.id)?,
        Method::GET,
        "/api/backend/health",
        Some(&mac.token),
        None,
        client::PAIRING_BODY,
    )
    .await?;
    ensure!(status != StatusCode::UNAUTHORIZED, "Access was revoked. Pair this Mac again.");
    ensure!(status.is_success(), "The Mac returned {status}.");
    roads::met(&mac.id, tunnel, network)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn requests_go_through_the_tunnel_until_it_closes() {
        let host = identity::Identity::generate(None).unwrap();
        // Nothing listens at the address: every answer came through the tunnel.
        let mac = Mac { id: host.fingerprint(), address: "127.0.0.1:1".into(), token: "held".into() };
        let offered = offer(&mac, &[]).await.unwrap();
        assert!(offered.made_with(&identity::digest("held")));

        let socket = punch::bind().unwrap();
        let answer = punch::gather(&socket, &[]).await.unwrap().candidates;
        let endpoint = punch::serve(socket, host.server_config().unwrap()).unwrap();
        let server = tokio::spawn(async move {
            while let Some(incoming) = endpoint.accept().await {
                tokio::spawn(async move {
                    let Ok(connection) = incoming.await else { return };
                    while let Ok((mut send, mut receive)) = connection.accept_bi().await {
                        let mut request = vec![0; 2048];
                        let length = receive.read(&mut request).await.unwrap().unwrap();
                        assert!(String::from_utf8_lossy(&request[..length]).to_lowercase().contains("authorization: bearer held"));
                        send.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n[]").await.unwrap();
                    }
                });
            }
        });

        assert!(mac.get("/api/tasks").await.is_err());
        join(&mac, &offered.id, answer.clone()).await.unwrap();
        assert_eq!(mac.get("/api/tasks").await.unwrap(), serde_json::json!([]));
        assert_eq!(roads::current(&mac.id), Some("direct"));
        assert!(join(&mac, &offered.id, answer).await.is_err(), "an offer is dialled once");
        roads::leave(&mac.id);
        assert!(roads::current(&mac.id).is_none() && mac.get("/api/tasks").await.is_err());
        server.abort();
    }

    #[tokio::test]
    async fn an_earlier_pairings_tries_leave_an_invitations_offer_alone() {
        let id = identity::Identity::generate(None).unwrap().fingerprint();
        let mac = |token: &str| Mac { id: id.clone(), address: String::new(), token: token.into() };
        let waits = |offer: &punch::Offer| lock(&PENDING).get_or_insert_default().contains_key(&offer.id);
        let invited = offer(&mac("invitation"), &[]).await.unwrap();
        let first = offer(&mac("before"), &[]).await.unwrap();
        let second = offer(&mac("before"), &[]).await.unwrap();
        assert!(waits(&invited) && waits(&second) && !waits(&first));
        abandon(&invited.id);
        abandon(&second.id);
    }

    #[tokio::test]
    async fn an_abandoned_invitation_leaves_the_mac_nobody_to_let_in() {
        let host = identity::Identity::generate(None).unwrap();
        let mac = Mac { id: host.fingerprint(), address: String::new(), token: "invitation".into() };
        let early = offer(&mac, &[]).await.unwrap();
        abandon(&early.id);
        assert!(redeem(&mac, &early.id, vec![], &serde_json::json!({ "label": "iPhone" }), Duration::from_secs(10)).await.is_err());

        let id = offer(&mac, &[]).await.unwrap().id;
        let socket = punch::bind().unwrap();
        let answer = punch::gather(&socket, &[]).await.unwrap().candidates;
        let endpoint = punch::serve(socket, host.server_config().unwrap()).unwrap();
        let given_up = id.clone();
        // The Mac's owner never answers: each connection is over once the device has gone.
        let server = tokio::spawn(async move {
            let mut asked = 0;
            while let Some(incoming) = endpoint.accept().await {
                let Ok(connection) = incoming.await else { continue };
                if let Ok(_stream) = connection.accept_bi().await {
                    asked += 1;
                    abandon(&given_up);
                    connection.closed().await;
                    return asked;
                }
            }
            asked
        });
        let redeemed = tokio::time::timeout(Duration::from_secs(5), redeem(&mac, &id, answer, &serde_json::json!({ "label": "iPhone" }), Duration::from_secs(60))).await;
        assert!(redeemed.expect("not waited out").is_err());
        assert_eq!(tokio::time::timeout(Duration::from_secs(5), server).await.expect("the tunnel closed").unwrap(), 1);
        assert!(roads::current(&mac.id).is_none());
    }

    #[tokio::test]
    async fn joining_a_mac_nobody_answers_at_ends_when_it_is_given_up() {
        let mac = Mac { id: identity::Identity::generate(None).unwrap().fingerprint(), address: String::new(), token: "held".into() };
        let id = offer(&mac, &[]).await.unwrap().id;
        // Takes what is sent and never says a word, as an address of the network left does.
        let silent = UdpSocket::bind("127.0.0.1:0").unwrap();
        let answer = vec![silent.local_addr().unwrap()];
        let started = Instant::now();
        let (joined, ()) = tokio::join!(join(&mac, &id, answer), async {
            tokio::time::sleep(Duration::from_millis(300)).await;
            abandon(&id);
        });
        assert!(joined.is_err() && started.elapsed() >= Duration::from_millis(290), "it was dialling: {joined:?}");
        assert!(started.elapsed() < Duration::from_secs(3), "{:?}", started.elapsed());
        assert!(roads::current(&mac.id).is_none());
    }

    #[tokio::test]
    async fn an_invited_device_asks_until_it_is_answered() {
        let host = identity::Identity::generate(None).unwrap();
        for (answers, outcome) in [(["202 Accepted", "200 OK"], Some("own")), (["202 Accepted", "403 Forbidden"], None)] {
            let mac = Mac { id: host.fingerprint(), address: String::new(), token: "invitation".into() };
            let offered = offer(&mac, &[]).await.unwrap();
            let socket = punch::bind().unwrap();
            let answer = punch::gather(&socket, &[]).await.unwrap().candidates;
            let endpoint = punch::serve(socket, host.server_config().unwrap()).unwrap();
            let asked = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
            let server = tokio::spawn(async move {
                while let Some(incoming) = endpoint.accept().await {
                    let asked = asked.clone();
                    tokio::spawn(async move {
                        let Ok(connection) = incoming.await else { return };
                        while let Ok((mut send, mut receive)) = connection.accept_bi().await {
                            let mut request = vec![0; 2048];
                            let length = receive.read(&mut request).await.unwrap().unwrap();
                            assert!(String::from_utf8_lossy(&request[..length]).starts_with("POST /pair/request "));
                            let status = answers[asked.fetch_add(1, std::sync::atomic::Ordering::SeqCst).min(1)];
                            let body = r#"{"token":"own"}"#;
                            let reply = format!("HTTP/1.1 {status}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len());
                            send.write_all(reply.as_bytes()).await.unwrap();
                        }
                    });
                }
            });
            let redeemed = redeem(&mac, &offered.id, answer, &serde_json::json!({ "label": "iPhone" }), Duration::from_secs(10)).await;
            assert_eq!(redeemed.ok().as_deref(), outcome);
            assert_eq!(roads::current(&mac.id).is_some(), outcome.is_some(), "kept only once it is let in");
            roads::leave(&mac.id);
            server.abort();
        }
    }
}
