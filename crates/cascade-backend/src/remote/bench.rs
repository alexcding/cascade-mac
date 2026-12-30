//! How long a paired device waits, measured over the real listener and client through a relay that is as slow as a
//! network is. Run by hand (a minute), in a debug build, so
//! that the app is a little faster:
//!
//! ```bash
//! cargo test --manifest-path crates/cascade-backend/Cargo.toml --lib -- --ignored --nocapture remote::bench
//! ```
//!
//! With `CASCADE_REMOTE_TCP=1` before it, over TCP alone as an older Cascade is, to compare.

use std::{
    io::Write,
    sync::{
        atomic::{AtomicUsize, Ordering::Relaxed},
        Arc,
    },
    time::{Duration, Instant},
};

use axum::http::Method;
use futures_util::FutureExt;
use serde_json::{json, Value};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, TcpStream, UdpSocket},
};

use super::{links, pool, store, tests};
use crate::AppState;

struct Network {
    name: &'static str,
    /// There and back.
    trip: Duration,
    bytes_a_second: f64,
}

const NETWORKS: [Network; 3] = [
    Network { name: "Wi-Fi", trip: Duration::from_millis(6), bytes_a_second: 12e6 },
    Network { name: "mobile data", trip: Duration::from_millis(60), bytes_a_second: 2e6 },
    Network { name: "weak signal", trip: Duration::from_millis(250), bytes_a_second: 100e3 },
];

/// Passes one direction on, late and no faster than the network, counting what goes by.
async fn pass(mut from: tokio::net::tcp::OwnedReadHalf, mut to: tokio::net::tcp::OwnedWriteHalf, trip: Duration, speed: f64, count: Arc<AtomicUsize>) {
    let (send, mut late) = tokio::sync::mpsc::channel::<(tokio::time::Instant, Vec<u8>)>(1024);
    let writing = async move {
        while let Some((due, piece)) = late.recv().await {
            tokio::time::sleep_until(due).await;
            if to.write_all(&piece).await.is_err() {
                return;
            }
        }
    };
    let reading = async move {
        let mut free = tokio::time::Instant::now();
        let mut piece = vec![0; 16 * 1024];
        while let Ok(read @ 1..) = from.read(&mut piece).await {
            count.fetch_add(read, Relaxed);
            free = free.max(tokio::time::Instant::now()) + Duration::from_secs_f64(read as f64 / speed);
            if send.send((free + trip / 2, piece[..read].to_vec())).await.is_err() {
                return;
            }
        }
    };
    tokio::join!(writing, reading);
}

/// Where the network's near end is, what it carried, and a switch that cuts every connection through it.
async fn relay(network: &Network, to: String) -> (String, Arc<AtomicUsize>, tokio::sync::broadcast::Sender<()>) {
    let (listener, near) = loop {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        if let Ok(near) = UdpSocket::bind(listener.local_addr().unwrap()).await {
            break (listener, near);
        }
    };
    let address = listener.local_addr().unwrap().to_string();
    let (count, (cut, _)) = (Arc::new(AtomicUsize::new(0)), tokio::sync::broadcast::channel(1));
    let (counted, cuts, trip, speed) = (count.clone(), cut.clone(), network.trip, network.bytes_a_second);
    tokio::spawn(packets(near, to.clone(), trip, speed, count.clone(), cut.clone()));
    tokio::spawn(async move {
        while let Ok((near, _)) = listener.accept().await {
            let (to, count, mut cut) = (to.clone(), counted.clone(), cuts.subscribe());
            tokio::spawn(async move {
                // The connection's own first trip.
                tokio::time::sleep(trip).await;
                let far = TcpStream::connect(to).await.unwrap();
                let _ = (near.set_nodelay(true), far.set_nodelay(true));
                let ((near_read, near_write), (far_read, far_write)) = (near.into_split(), far.into_split());
                tokio::select! {
                    _ = async { tokio::join!(pass(near_read, far_write, trip, speed, count.clone()), pass(far_read, near_write, trip, speed, count)) } => {}
                    _ = cut.recv() => {}
                }
            });
        }
    });
    (address, count, cut)
}

/// The same network for packets: one device's, late and no faster than it is, those past its queue lost, and all of them
/// once it was cut.
async fn packets(near: UdpSocket, to: String, trip: Duration, speed: f64, count: Arc<AtomicUsize>, cut: tokio::sync::broadcast::Sender<()>) {
    type Late = tokio::sync::mpsc::Sender<(tokio::time::Instant, Vec<u8>)>;
    let near = Arc::new(near);
    let way = |out: Arc<UdpSocket>, back: Option<std::net::SocketAddr>| -> Late {
        let (send, mut late) = tokio::sync::mpsc::channel::<(tokio::time::Instant, Vec<u8>)>(512);
        tokio::spawn(async move {
            while let Some((due, piece)) = late.recv().await {
                tokio::time::sleep_until(due).await;
                let _ = match back { Some(back) => out.send_to(&piece, back).await, None => out.send(&piece).await };
            }
        });
        send
    };
    let pass = move |late: &Late, free: &mut tokio::time::Instant, piece: &[u8], count: &AtomicUsize| {
        count.fetch_add(piece.len(), Relaxed);
        *free = (*free).max(tokio::time::Instant::now()) + Duration::from_secs_f64(piece.len() as f64 / speed);
        let _ = late.try_send((*free + trip / 2, piece.to_vec()));
    };
    let mut ways = std::collections::HashMap::new();
    let mut piece = [0; 2048];
    while let Ok((length, from)) = near.recv_from(&mut piece).await {
        if let std::collections::hash_map::Entry::Vacant(new) = ways.entry(from) {
            let far = Arc::new(UdpSocket::bind("127.0.0.1:0").await.unwrap());
            far.connect(&to).await.unwrap();
            let alive = Arc::new(std::sync::atomic::AtomicBool::new(true));
            new.insert((way(far.clone(), None), tokio::time::Instant::now(), alive.clone()));
            let (back, count, mut cut) = (way(near.clone(), Some(from)), count.clone(), cut.subscribe());
            tokio::spawn(async move {
                let (mut free, mut piece) = (tokio::time::Instant::now(), [0; 2048]);
                loop {
                    tokio::select! {
                        Ok(length) = far.recv(&mut piece) => pass(&back, &mut free, &piece[..length], &count),
                        _ = cut.recv() => break,
                    }
                }
                alive.store(false, Relaxed);
            });
        }
        let (late, free, alive) = ways.get_mut(&from).unwrap();
        if alive.load(Relaxed) {
            pass(late, free, &piece[..length], &count);
        }
    }
}

fn turn(at: usize) -> String {
    // Words that do not repeat, so nothing packs better than a real conversation does.
    let words = |seed: usize, count: usize| (0..count).map(|n| format!("{:x}", (seed * 7919 + n * 104_729) % 65_521)).collect::<Vec<_>>().join(" ");
    let time = format!("2026-01-01T{:02}:{:02}:{:02}.000Z", at / 3600 % 24, at / 60 % 60, at % 60);
    let asked = json!({ "type": "user", "uuid": format!("u{at}"), "sessionId": "talk", "timestamp": time, "message": { "role": "user", "content": format!("Question {at}: {}", words(at, 30)) } });
    let said = json!({ "type": "assistant", "uuid": format!("a{at}"), "parentUuid": format!("u{at}"), "sessionId": "talk", "timestamp": time,
        "message": { "id": format!("m{at}"), "role": "assistant", "model": "claude", "stop_reason": "end_turn", "content": [{ "type": "text", "text": format!("Answer {at}: {}", words(at + 5000, 200)) }] } });
    format!("{asked}\n{said}\n")
}

async fn read(device: &AppState, id: &str, path: &str) -> Value {
    let (status, answer) = links::forward(device, id, Method::GET, path, None).await.unwrap().unwrap();
    assert!(status.is_success(), "{status} {answer}");
    answer
}

fn say(what: &str, took: Duration, bytes: usize) {
    println!("  {what:<52}{:>7.0} ms{:>10.1} KB", took.as_secs_f64() * 1000.0, bytes as f64 / 1000.0);
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "measures how long a paired device waits, for a minute"]
async fn how_long_a_device_waits() {
    let (home, host_dir, client_dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    // Where the agents' conversations are looked for. Nothing else runs in this process: the test is run by its name.
    std::env::set_var("HOME", home.path());
    let (host, status, device, id) = tests::paired(host_dir.path(), client_dir.path()).await;
    tests::reaches(&device, &id, links::Reach::Online).await;
    let session = |at: usize, title: &str| crate::domain::Session { id: format!("session-{at}"), project_id: "p".into(), workspace: "/w".into(),
        worktree: format!("/w/{at}"), cli: "claude".into(), session_id: "talk".into(), title: title.into(), ..Default::default() };
    for at in 0..60 {
        host.db.upsert_task(&session(at, &format!("Work number {at}"))).await.unwrap();
    }
    let folder = home.path().join(".claude/projects/-w-1");
    std::fs::create_dir_all(&folder).unwrap();
    let talk = folder.join("talk.jsonl");
    std::fs::write(&talk, (0..600).map(turn).collect::<String>()).unwrap();
    println!("\nA conversation of 600 turns, {:.1} MB on disk; 60 tasks.", std::fs::metadata(&talk).unwrap().len() as f64 / 1e6);
    let mut said = 600;

    for network in &NETWORKS {
        println!("\n{} ({} ms, {:.1} MB/s)", network.name, network.trip.as_millis(), network.bytes_a_second / 1e6);
        let (near, carried, cut) = relay(network, tests::address(&status)).await;
        store::set_addresses(&device.db, &id, &[near.clone()]).await.unwrap();
        pool::forget(&id);
        let carried = move || carried.swap(0, Relaxed);
        let trip = network.trip.as_secs_f64();

        let started = Instant::now();
        read(&device, &id, "/api/tasks").await;
        say("tasks, first time", started.elapsed(), carried());
        // Over QUIC from here on, where it is spoken.
        tokio::time::sleep(network.trip * 6 + Duration::from_millis(100)).await;
        carried();
        pool::clear(Some(&id));
        let started = Instant::now();
        read(&device, &id, "/api/tasks").await;
        let connecting = started.elapsed();
        say("tasks again, over a new connection", connecting, carried());
        host.db.upsert_task(&session(7, &format!("Renamed on {}", network.name))).await.unwrap();
        let started = Instant::now();
        let tasks = read(&device, &id, "/api/tasks").await;
        assert!(tasks.to_string().contains(&format!("Renamed on {}", network.name)));
        let kept = started.elapsed();
        say("tasks with one renamed, over the kept connection", kept, carried());
        assert!(kept < connecting, "a kept connection saves its making");

        let rename = json!({ "op": "rename", "task": "session-3", "args": { "name": network.name } });
        for (what, kept) in [("something sent, over the kept connection", true), ("something sent, over a new one (before: always)", false)] {
            if !kept {
                pool::clear(Some(&id));
            }
            let started = Instant::now();
            let (status, _) = links::forward(&device, &id, Method::POST, "/api/session-command", Some(&rename)).await.unwrap().unwrap();
            assert!(status.is_success());
            say(what, started.elapsed(), carried());
        }

        // The app comes back: its event stream is opened, then the four lists are asked for at once.
        let lists = ["/api/projects", "/api/tasks", "/api/session-status?sidebar=true", "/api/session-completions?task=session-1"];
        futures_util::future::join_all(lists.map(|list| read(&device, &id, list))).await;
        carried();
        for (what, ready) in [("back in the app, all lists read", true), ("(before: connections made after the stream)", false)] {
            pool::clear(Some(&id));
            let connect = || async { links::dial(&id, "", &[near.clone()]).await.map(|(_, dialled)| dialled) }.then(|dialled| async { super::client::converse(dialled?).await }).boxed();
            let token = store::peer_token(&device.db, &id).await.unwrap().unwrap();
            let opening = async { connect().await?.open(Method::GET, "/api/stream", Some(&token), None).await };
            let started = Instant::now();
            let _stream = if ready { pool::ready(&id, &connect, opening).await.unwrap() } else { opening.await.unwrap() };
            futures_util::future::join_all(lists.map(|list| links::forward(&device, &id, Method::GET, list, None))).await;
            say(what, started.elapsed(), carried());
        }

        let thread = "/api/session-transcript?task=session-1&format=thread&threadId=transcript-session-1";
        let started = Instant::now();
        let mut now = read(&device, &id, thread).await;
        assert!(now["snapshot"].is_object(), "{}", now.to_string().chars().take(300).collect::<String>());
        say("the conversation, first time", started.elapsed(), carried());

        // Something new is said while the device waits for it, as an open conversation does.
        let (mut waits, mut bytes) = (Vec::new(), Vec::new());
        for round in 0..8 {
            let since = now["revision"].as_str().unwrap().to_owned();
            let path = format!("{thread}&since={since}&wait=10");
            let waiting = read(&device, &id, &path);
            let writing = async {
                tokio::time::sleep(Duration::from_millis(600 + 37 * round)).await;
                std::fs::OpenOptions::new().append(true).open(&talk).unwrap().write_all(turn(said).as_bytes()).unwrap();
                Instant::now()
            };
            let (answer, written) = tokio::join!(waiting, writing);
            waits.push(written.elapsed());
            bytes.push(carried());
            assert!(answer["snapshot"].to_string().contains(&format!("Answer {said}: ")), "the news itself");
            (now, said) = (answer, said + 1);
        }
        waits.sort();
        let sent = bytes.iter().sum::<usize>() / bytes.len();
        say("a new reply on screen, middle of 8", waits[4], sent);
        say("a new reply on screen, slowest of 8", waits[7], *bytes.iter().max().unwrap());
        assert!(waits[7].as_secs_f64() < 0.6 + trip * 2.0, "a reply took {:?}", waits[7]);
        assert!(sent < 20_000, "{sent} bytes a reply");

        // The network goes while the device waits: it asks again by itself, and hears what was said meanwhile.
        let path = format!("{thread}&since={}&wait=10", now["revision"].as_str().unwrap());
        let cutting = async {
            tokio::time::sleep(Duration::from_millis(700)).await;
            std::fs::OpenOptions::new().append(true).open(&talk).unwrap().write_all(turn(said).as_bytes()).unwrap();
            cut.send(()).unwrap();
            Instant::now()
        };
        let (answer, lost) = tokio::join!(read(&device, &id, &path), cutting);
        assert!(answer["snapshot"].to_string().contains(&format!("Answer {said}: ")));
        said += 1;
        say("back after the connection was cut", lost.elapsed(), carried());

        // As before: all of it each time, over a connection of its own, every two seconds.
        let token = store::peer_token(&device.db, &id).await.unwrap().unwrap();
        let (near, whole, _cut) = relay(network, tests::address(&status)).await;
        let started = Instant::now();
        let tls = super::identity::pinned_client_config(&id).unwrap();
        super::client::request(near.as_str(), tls, Method::GET, thread, Some(&token), None, super::client::PAIRED_BODY).await.unwrap();
        say("(before: a reply, and up to 2,000 ms for its turn)", started.elapsed(), whole.load(Relaxed));
    }
}
