//! A paired device moved to QUIC, over the real listener and a network as slow, or as broken, as one is.
use std::{
    net::SocketAddr,
    sync::{atomic::{AtomicBool, Ordering::Relaxed}, Arc},
    time::{Duration, Instant},
};

use axum::http::Method;
use serde_json::json;
use tokio::net::{TcpListener, TcpStream, UdpSocket};

use super::{client, disable, identity, links::{self, Reach}, pool, punch, quic, revoke, start, store, tests};
use crate::AppState;

const LOOPBACK: std::net::IpAddr = std::net::IpAddr::V4(std::net::Ipv4Addr::LOCALHOST);

async fn climbed(id: &str) -> quinn::Connection {
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            if let Some((_, tunnel)) = quic::line(id) {
                return tunnel;
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    })
    .await
    .expect("QUIC was never spoken")
}

async fn tasks(device: &AppState, id: &str) -> u16 {
    links::forward(device, id, Method::GET, "/api/tasks", None).await.unwrap().unwrap().0.as_u16()
}

/// One port over both protocols, on to `to`: what goes back is `slow` later and no faster than `speed` bytes a second, and
/// over UDP nothing goes at all while `dead`.
struct Network {
    address: String,
    dead: Arc<AtomicBool>,
}

async fn network(to: SocketAddr, udp: bool, slow: Duration, speed: f64) -> Network {
    let (tcp, near) = loop {
        let tcp = TcpListener::bind("127.0.0.1:0").await.unwrap();
        if let Ok(near) = UdpSocket::bind(tcp.local_addr().unwrap()).await {
            break (tcp, near);
        }
    };
    let address = tcp.local_addr().unwrap().to_string();
    tokio::spawn(async move {
        while let Ok((mut near, _)) = tcp.accept().await {
            tokio::spawn(async move {
                let mut far = TcpStream::connect(to).await.unwrap();
                let _ = tokio::io::copy_bidirectional(&mut near, &mut far).await;
            });
        }
    });
    let dead = Arc::new(AtomicBool::new(!udp));
    let (near, off) = (Arc::new(near), dead.clone());
    tokio::spawn(async move {
        let mut ways = std::collections::HashMap::<SocketAddr, Arc<UdpSocket>>::new();
        let mut packet = [0; 2048];
        loop {
            let Ok((length, from)) = near.recv_from(&mut packet).await else { continue };
            if off.load(Relaxed) { continue }
            if let std::collections::hash_map::Entry::Vacant(new) = ways.entry(from) {
                let far = Arc::new(UdpSocket::bind("127.0.0.1:0").await.unwrap());
                far.connect(to).await.unwrap();
                new.insert(far.clone());
                let (near, off) = (near.clone(), off.clone());
                let (send, mut late) = tokio::sync::mpsc::channel::<(tokio::time::Instant, Vec<u8>)>(256);
                tokio::spawn(async move {
                    while let Some((due, piece)) = late.recv().await {
                        tokio::time::sleep_until(due).await;
                        if !off.load(Relaxed) { let _ = near.send_to(&piece, from).await; }
                    }
                });
                tokio::spawn(async move {
                    let (mut free, mut packet) = (tokio::time::Instant::now(), [0; 2048]);
                    while let Ok(length) = far.recv(&mut packet).await {
                        free = free.max(tokio::time::Instant::now()) + Duration::from_secs_f64(length as f64 / speed);
                        // Full, it drops what comes, as a router does.
                        let _ = send.try_send((free + slow, packet[..length].to_vec()));
                    }
                });
            }
            let _ = ways[&from].send(&packet[..length]).await;
        }
    });
    Network { address, dead }
}

/// A host and a Mac paired with it that reaches it through `network`.
async fn through(host_dir: &std::path::Path, client_dir: &std::path::Path, udp: bool, slow: Duration, speed: f64) -> (AppState, AppState, String, Network) {
    let (host, status, device, id) = tests::paired(host_dir, client_dir).await;
    tests::reaches(&device, &id, Reach::Online).await;
    // Alone from here on: its link would go on asking the listener itself.
    links::unlink(&device, &id);
    let network = network(tests::address(&status).parse().unwrap(), udp, slow, speed).await;
    store::set_addresses(&device.db, &id, &[network.address.clone()]).await.unwrap();
    (host, device, id, network)
}

#[tokio::test(flavor = "multi_thread")]
async fn a_paired_device_goes_on_over_quic_and_back_to_tcp() {
    let (host_dir, client_dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let (host, status, device, id) = tests::paired(host_dir.path(), client_dir.path()).await;
    tests::reaches(&device, &id, Reach::Online).await;
    let tunnel = climbed(&id).await;
    pool::rest(&id);
    let before = tunnel.stats().frame_tx.stream;
    assert_eq!(tasks(&device, &id).await, 200);
    assert!(tunnel.stats().frame_tx.stream > before, "it was asked over QUIC");

    // Turned off, it is closed at once; on again, it is the same port and the same way.
    disable(&host).await.unwrap();
    tokio::time::timeout(Duration::from_secs(2), tunnel.closed()).await.expect("closed with the listener");
    assert_eq!(start(&host, LOOPBACK).await.unwrap().port, status.port);
    assert_eq!(tasks(&device, &id).await, 200);
    climbed(&id).await;

    // A token no longer good opens nothing there either.
    let client = store::clients(&host.db).await.unwrap()[0].id.clone();
    revoke(&host, &client).await.unwrap();
    pool::rest(&id);
    assert_eq!(tasks(&device, &id).await, 401);
}

#[tokio::test(flavor = "multi_thread")]
async fn a_stranger_and_pairing_get_nothing_over_quic() {
    let (host_dir, client_dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let (_host, _status, device, id) = tests::paired(host_dir.path(), client_dir.path()).await;
    tests::reaches(&device, &id, Reach::Online).await;
    let tunnel = climbed(&id).await;
    let ask = |path: &'static str, token: Option<&'static str>| {
        let (tunnel, tls) = (tunnel.clone(), identity::pinned_client_config(&id).unwrap());
        async move { client::request(client::Route::Tunnel(tunnel), tls, Method::POST, path, token, Some(&json!({})), client::PAIRING_BODY).await.unwrap().0.as_u16() }
    };
    assert_eq!(ask("/api/session-input", Some("made up")).await, 401);
    assert_eq!(ask("/api/session-input", None).await, 401);
    assert_eq!(ask("/pair/start", None).await, 404);
}

#[tokio::test(flavor = "multi_thread")]
async fn where_udp_does_not_pass_nothing_is_waited_for() {
    let (host_dir, client_dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let (_host, device, id, _network) = through(host_dir.path(), client_dir.path(), false, Duration::ZERO, 1e9).await;
    let started = Instant::now();
    for _ in 0..5 {
        pool::rest(&id);
        assert_eq!(tasks(&device, &id).await, 200);
    }
    assert!(started.elapsed() < Duration::from_secs(1), "{:?}", started.elapsed());
    assert!(quic::line(&id).is_none());
}

#[tokio::test(flavor = "multi_thread")]
async fn a_connection_that_dies_without_a_word_is_left_for_tcp() {
    let (host_dir, client_dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let (_host, device, id, network) = through(host_dir.path(), client_dir.path(), true, Duration::ZERO, 1e9).await;
    assert_eq!(tasks(&device, &id).await, 200);
    climbed(&id).await;
    pool::rest(&id);
    assert_eq!(tasks(&device, &id).await, 200);
    network.dead.store(true, Relaxed);
    let started = Instant::now();
    assert_eq!(tasks(&device, &id).await, 200);
    assert!(started.elapsed() < Duration::from_secs(5), "{:?}", started.elapsed());
    // And those after it are not held up by it.
    let started = Instant::now();
    assert_eq!(tasks(&device, &id).await, 200);
    assert!(started.elapsed() < Duration::from_millis(500), "{:?}", started.elapsed());
}

/// With many connections open a new one has to answer from its address first, and is let in all the same.
#[tokio::test(flavor = "multi_thread")]
async fn a_busy_mac_still_lets_a_device_in() {
    let (host_dir, client_dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let (_host, status, device, id) = tests::paired(host_dir.path(), client_dir.path()).await;
    tests::reaches(&device, &id, Reach::Online).await;
    climbed(&id).await;
    let address: SocketAddr = tests::address(&status).parse().unwrap();
    let mut open = Vec::new();
    for _ in 0..5 {
        let endpoint = punch::client(punch::bind().unwrap(), &id, Duration::from_secs(20), Duration::from_secs(1)).unwrap();
        open.push(tokio::time::timeout(Duration::from_secs(3), endpoint.connect(address, "cascade").unwrap()).await.unwrap().unwrap());
    }
    assert!(open.iter().all(|tunnel| tunnel.close_reason().is_none()));
}

/// UDP that passes no longer is found out once, not by every connection that is made.
#[tokio::test(flavor = "multi_thread")]
async fn where_udp_stops_passing_only_the_first_waits() {
    let (host_dir, client_dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let (_host, device, id, network) = through(host_dir.path(), client_dir.path(), true, Duration::ZERO, 1e9).await;
    assert_eq!(tasks(&device, &id).await, 200);
    climbed(&id).await;
    network.dead.store(true, Relaxed);
    pool::clear(Some(&id));
    assert_eq!(tasks(&device, &id).await, 200);
    let started = Instant::now();
    for _ in 0..5 {
        pool::rest(&id);
        assert_eq!(tasks(&device, &id).await, 200);
    }
    assert!(started.elapsed() < quic::LEAD * 2, "{:?}", started.elapsed());
}

/// A terminal goes on over a network that was away for a moment, though what was asked meanwhile made another connection.
#[tokio::test(flavor = "multi_thread")]
async fn what_is_open_outlives_the_connection_that_replaces_its_own() {
    let (host_dir, client_dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let (_host, device, id, network) = through(host_dir.path(), client_dir.path(), true, Duration::ZERO, 1e9).await;
    assert_eq!(tasks(&device, &id).await, 200);
    let tunnel = climbed(&id).await;
    let (address, _) = quic::line(&id).unwrap();
    pool::rest(&id);
    let open = client::dial(client::Route::Tunnel(tunnel.clone()), identity::pinned_client_config(&id).unwrap()).await.unwrap();
    network.dead.store(true, Relaxed);
    tokio::time::timeout(Duration::from_secs(8), async {
        while quic::line(&id).is_some() { tokio::time::sleep(Duration::from_millis(5)).await }
    }).await.expect("it is doubted");
    network.dead.store(false, Relaxed);
    let next = quic::again(&id, &address).await.unwrap();
    assert_ne!(next.stable_id(), tunnel.stable_id());
    tokio::time::sleep(Duration::from_millis(1200)).await;
    assert!(tunnel.close_reason().is_none(), "something is open there");
    drop(open);
    tokio::time::timeout(Duration::from_secs(3), tunnel.closed()).await.expect("closed once nothing is");
    assert!(next.close_reason().is_none());
}

/// The point of one connection with an order in it: a big answer on its way does not hold up what is typed.
#[tokio::test(flavor = "multi_thread")]
async fn what_is_typed_goes_before_what_is_large() {
    let (host_dir, client_dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    // Mobile data: 30 ms each way back, 1 MB a second.
    let (host, device, id, _network) = through(host_dir.path(), client_dir.path(), true, Duration::from_millis(30), 1e6).await;
    for at in 0..40 {
        // Nothing in it packs.
        let title: String = (0..2000).map(|n| format!("{:x}", (at * 7919 + n * 104_729usize) ^ (n * n * 31 + at) * 2_654_435_761usize)).collect();
        host.db.upsert_task(&crate::domain::Session { id: format!("s{at}"), project_id: "p".into(), workspace: "/w".into(), worktree: format!("/w/{at}"), cli: "claude".into(), title, ..Default::default() }).await.unwrap();
    }
    assert!(links::forward(&device, &id, Method::GET, "/api/projects", None).await.unwrap().unwrap().0.is_success());
    let tunnel = climbed(&id).await;
    let tls = || identity::pinned_client_config(&id).unwrap();
    let token = store::peer_token(&device.db, &id).await.unwrap().unwrap();
    let ask = |method: Method, path: &'static str| {
        let (tunnel, tls, token) = (tunnel.clone(), tls(), token.clone());
        async move { client::request(client::Route::Tunnel(tunnel), tls, method, path, Some(&token), None, client::PAIRED_BODY).await.unwrap() }
    };
    let large = tokio::spawn(ask(Method::GET, "/api/tasks"));
    tokio::time::sleep(Duration::from_millis(250)).await;
    let mut took = Vec::new();
    while !large.is_finished() {
        let started = Instant::now();
        ask(Method::POST, "/api/session-command").await;
        took.push(started.elapsed());
    }
    let (status, all) = large.await.unwrap();
    assert!(status.is_success() && all.to_string().len() > 600_000, "{}", all.to_string().len());
    took.sort();
    println!("{} asked beside it, middle {:?}, slowest {:?}", took.len(), took[took.len() / 2], took[took.len() - 1]);
    assert!(took.len() > 3 && took[took.len() / 2] < Duration::from_millis(200), "{took:?}");
}

/// Opens as many streams as `tunnel` lets it, up to 64, and sends on each for as long as it is taken: how many, and how much.
async fn pour(tunnel: &quinn::Connection) -> (usize, usize) {
    let (mut open, taken) = (Vec::new(), std::sync::atomic::AtomicUsize::new(0));
    while open.len() < 64 {
        let Ok(stream) = tokio::time::timeout(Duration::from_millis(200), tunnel.open_bi()).await else { break };
        open.push(stream.unwrap());
    }
    let count = open.len();
    let all = open.iter_mut().map(|(send, _)| async {
        let mut piece = &b"POST /api/session-input HTTP/1.1\r\nx: "[..];
        while let Ok(sent) = send.write(piece).await {
            taken.fetch_add(sent, Relaxed);
            piece = &[b'a'; 16 * 1024];
        }
    });
    let _ = tokio::time::timeout(Duration::from_millis(700), futures_util::future::join_all(all)).await;
    (count, taken.load(Relaxed))
}

/// Anyone on the network may connect. What they send stays small, and a paired device is not held to it.
#[tokio::test(flavor = "multi_thread")]
async fn a_stranger_cannot_fill_the_macs_memory() {
    let (host_dir, client_dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let (host, status, device, id) = tests::paired(host_dir.path(), client_dir.path()).await;
    let address: SocketAddr = tests::address(&status).parse().unwrap();
    let endpoint = punch::client(punch::bind().unwrap(), &id, Duration::from_secs(20), Duration::from_secs(1)).unwrap();
    // Requests that never end.
    let (streams, taken) = pour(&endpoint.connect(address, "cascade").unwrap().await.unwrap()).await;
    assert!(streams == 16 && taken < 2 << 20, "{streams} streams, {taken} bytes");

    // And what nothing reads.
    let tls = store::host(&host.db).await.unwrap().unwrap().identity.server_config().unwrap();
    let unread = punch::serve(std::net::UdpSocket::bind("127.0.0.1:0").unwrap(), tls).unwrap();
    let connecting = endpoint.connect(unread.local_addr().unwrap(), "cascade").unwrap();
    let (theirs, ours) = tokio::join!(connecting, async { unread.accept().await.unwrap().await.unwrap() });
    let theirs = theirs.unwrap();
    let (_, taken) = pour(&theirs).await;
    assert!(taken <= 64 * 1024, "{taken}");
    punch::proven(&ours);
    let (streams, taken) = pour(&theirs).await;
    assert!(streams > 16 && taken > 1 << 20, "{streams} streams, {taken} bytes");

    // Several times that at once, from a device that showed its token.
    let tunnel = endpoint.connect(address, "cascade").unwrap().await.unwrap();
    let token = store::peer_token(&device.db, &id).await.unwrap().unwrap();
    let ask = |method, path: &'static str, body: Option<serde_json::Value>| {
        let (tunnel, tls, token) = (tunnel.clone(), identity::pinned_client_config(&id).unwrap(), token.clone());
        async move { client::request(client::Route::Tunnel(tunnel), tls, method, path, Some(&token), body.as_ref(), client::PAIRING_BODY).await.unwrap().0.as_u16() }
    };
    let files = (0..6).map(|_| ask(Method::POST, "/api/session-input", Some(json!({ "text": "a".repeat(150 * 1024) }))));
    let answers = tokio::time::timeout(Duration::from_secs(5), futures_util::future::join_all(files)).await.expect("not held up");
    assert!(answers.iter().all(|status| *status == 503), "{answers:?}");
}

/// A piece of a recording is given up on soon only where the Mac said that it takes one sent again once.
#[tokio::test(start_paused = true)]
async fn an_older_mac_has_longer_for_a_piece_of_a_recording() {
    use axum::{routing::post, Json, Router};
    let frame = json!({ "action": "audio" });
    for (id, once) in [("older", false), ("newer", true)] {
        let asked = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let app = Router::new().route("/api/dictation", post(move || {
            let first = asked.fetch_add(1, Relaxed) == 0;
            async move {
                if !first { tokio::time::sleep(Duration::from_secs(8)).await }
                Json(if once { json!({ "ok": true, "once": true }) } else { json!({ "ok": true }) })
            }
        }));
        let connect: pool::Connect<'static> = Box::leak(Box::new(move || -> futures_util::future::BoxFuture<'static, anyhow::Result<client::Channel>> {
            let app = app.clone();
            Box::pin(async move {
                let (near, far) = tokio::io::duplex(64 * 1024);
                tokio::spawn(async move {
                    let service = hyper_util::service::TowerToHyperService::new(app);
                    let _ = hyper::server::conn::http1::Builder::new().serve_connection(hyper_util::rt::TokioIo::new(far), service).await;
                });
                client::converse(client::Dialled { io: Box::new(near), packed: false, level: None, doubts: None }).await
            })
        }));
        let ask = pool::Ask { id, token: "token", method: &Method::POST, path: "/api/dictation", body: Some(&frame), retry: false };
        assert!(pool::exchange(ask, connect).await.is_ok());
        let late = pool::exchange(ask, connect).await;
        assert_eq!(late.is_err_and(|error| error.is::<client::Unanswered>()), once, "{id}");
    }
}
