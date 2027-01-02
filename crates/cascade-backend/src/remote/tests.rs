//! The listener over real TLS on loopback, with a client that pins its certificate as a paired
//! Mac does.

use std::{
    net::{IpAddr, Ipv4Addr},
    sync::Arc,
    time::Duration,
};

use serde_json::{json, Value};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpStream,
};
use tokio_rustls::{client::TlsStream, TlsConnector};

use super::{client, delta, identity, invitations, listener, mapping, pairing, pool, punch, start, store, tunnels, Status};
use crate::{AppState, Event};

const LOOPBACK: IpAddr = IpAddr::V4(Ipv4Addr::LOCALHOST);

async fn listening(dir: &std::path::Path) -> (AppState, Status) {
    let state = AppState::new(crate::Database::open(dir).unwrap(), Some("test-host".into()));
    let status = start(&state, LOOPBACK).await.unwrap();
    (state, status)
}

async fn connect(status: &Status, fingerprint: &str) -> std::io::Result<TlsStream<TcpStream>> {
    let config = identity::pinned_client_config(fingerprint).unwrap();
    let tcp = TcpStream::connect((LOOPBACK, status.port.unwrap())).await?;
    let name = rustls::pki_types::ServerName::try_from("cascade").unwrap();
    TlsConnector::from(Arc::new(config)).connect(name, tcp).await
}

async fn send(stream: &mut TlsStream<TcpStream>, method: &str, path: &str, token: Option<&str>, body: Option<Value>) {
    let body = body.map(|body| body.to_string()).unwrap_or_default();
    let auth = token.map(|token| format!("Authorization: Bearer {token}\r\n")).unwrap_or_default();
    let head = format!(
        "{method} {path} HTTP/1.1\r\nHost: cascade\r\n{auth}Content-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        body.len()
    );
    stream.write_all(format!("{head}{body}").as_bytes()).await.unwrap();
}

/// One request; its status and body, the body decoded as JSON when it is.
async fn call(status: &Status, method: &str, path: &str, token: Option<&str>, body: Option<Value>) -> (u16, Value) {
    let mut stream = connect(status, status.fingerprint.as_deref().unwrap()).await.unwrap();
    send(&mut stream, method, path, token, body).await;
    let mut raw = Vec::new();
    stream.read_to_end(&mut raw).await.unwrap();
    let text = String::from_utf8(raw).unwrap();
    let (head, body) = text.split_once("\r\n\r\n").unwrap();
    let code = head.split(' ').nth(1).unwrap().parse().unwrap();
    let body = if head.to_ascii_lowercase().contains("transfer-encoding: chunked") { unchunk(body) } else { body.to_owned() };
    (code, serde_json::from_str(&body).unwrap_or(Value::String(body)))
}

fn unchunk(mut body: &str) -> String {
    let mut out = String::new();
    while let Some((size, rest)) = body.split_once("\r\n") {
        let size = usize::from_str_radix(size.trim(), 16).unwrap_or(0);
        if size == 0 {
            break;
        }
        out.push_str(&rest[..size]);
        body = &rest[size + 2..];
    }
    out
}

#[tokio::test]
async fn a_request_needs_a_paired_clients_token() {
    let dir = tempfile::tempdir().unwrap();
    let (state, status) = listening(dir.path()).await;
    let (_, token) = store::add_client(&state.db, "MacBook").await.unwrap();

    assert_eq!(call(&status, "GET", "/api/tasks", None, None).await.0, 401);
    assert_eq!(call(&status, "GET", "/api/tasks", Some("not-a-token"), None).await.0, 401);
    // Unknown paths are not found, token or none.
    assert_eq!(call(&status, "GET", "/api/nowhere", None, None).await.0, 404);
    assert_eq!(call(&status, "GET", "/api/config", None, None).await.0, 404);

    let (code, tasks) = call(&status, "GET", "/api/tasks", Some(&token), None).await;
    assert_eq!((code, tasks), (200, json!([])));
    let (code, health) = call(&status, "GET", "/api/backend/health", Some(&token), None).await;
    assert_eq!((code, health["instanceId"].as_str()), (200, Some("test-host")));
}

#[tokio::test]
async fn only_the_allowlist_is_served() {
    let dir = tempfile::tempdir().unwrap();
    let (state, status) = listening(dir.path()).await;
    let (_, token) = store::add_client(&state.db, "MacBook").await.unwrap();

    // Routes the loopback router serves, which a paired Mac must not reach: unknown here (404), or
    // a method the allowlisted path does not take (405).
    for (method, path) in [("GET", "/api/config"), ("GET", "/api/db"), ("POST", "/api/tasks"), ("GET", "/api/remote/clients"), ("POST", "/api/remote/enable")] {
        let code = call(&status, method, path, Some(&token), Some(json!({}))).await.0;
        assert!(matches!(code, 404 | 405), "{method} {path}: {code}");
    }
    // A project shows its name and icon, none of its paths.
    state.db.add_project(json!({ "name": "cascade-mac", "workspace": "/Users/someone/cascade-mac" }).as_object().unwrap()).await.unwrap();
    let (_, projects) = call(&status, "GET", "/api/projects", Some(&token), None).await;
    assert_eq!(projects[0]["name"], "cascade-mac");
    assert!(!projects.to_string().contains("/Users/someone"), "{projects}");
}

#[tokio::test]
async fn the_chat_answers_reads_and_refuses_everything_else() {
    let dir = tempfile::tempdir().unwrap();
    let (state, status) = listening(dir.path()).await;
    let (_, token) = store::add_client(&state.db, "MacBook").await.unwrap();

    for method in ["orchestration.dispatchCommand", "projects.readFile", "attachments.save", "provider.compactThread"] {
        let (code, reply) = call(&status, "POST", "/api/chat/rpc", Some(&token), Some(json!({ "method": method, "params": {} }))).await;
        assert_eq!((code, reply["error"]["code"].as_str()), (403, Some("forbidden")), "{method}");
    }
    // Allowed, and passed to the chat, which has no engine in this test. A visual its agent showed
    // is a read of what the chat stored, as a turn's diff is.
    for method in ["chat.listThreads", "orchestration.getInlineVisual"] {
        let (code, reply) = call(&status, "POST", "/api/chat/rpc", Some(&token), Some(json!({ "method": method, "params": { "threadId": "t", "visualId": "vis_1" } }))).await;
        assert_eq!((code, reply["error"]["code"].as_str()), (404, Some("unavailable")), "{method}");
    }
}

#[tokio::test]
async fn a_client_trusts_only_the_pinned_certificate() {
    let dir = tempfile::tempdir().unwrap();
    let (_state, status) = listening(dir.path()).await;
    let other = identity::Identity::generate(None).unwrap().fingerprint();
    assert!(connect(&status, &other).await.is_err());
    assert!(connect(&status, status.fingerprint.as_deref().unwrap()).await.is_ok());
}

#[tokio::test]
async fn only_a_hash_of_the_token_is_stored() {
    let dir = tempfile::tempdir().unwrap();
    let state = AppState::new(crate::Database::open(dir.path()).unwrap(), None);
    let (_, token) = store::add_client(&state.db, "MacBook").await.unwrap();
    let stored = std::fs::read(dir.path().join("cascade.db")).unwrap();
    let wal = std::fs::read(dir.path().join("cascade.db-wal")).unwrap_or_default();
    for bytes in [&stored, &wal] {
        assert!(!bytes.windows(token.len()).any(|window| window == token.as_bytes()));
    }
}

#[tokio::test]
async fn change_stream_omits_chat_contents_and_keeps_thread_identity() {
    let dir = tempfile::tempdir().unwrap();
    let (state, status) = listening(dir.path()).await;
    let (_, token) = store::add_client(&state.db, "Phone").await.unwrap();
    let mut stream = connect(&status, status.fingerprint.as_deref().unwrap()).await.unwrap();
    send(&mut stream, "GET", "/api/stream?changes=true", Some(&token), None).await;
    let mut seen = String::new();
    let mut buffer = [0u8; 4096];
    for marker in ["connected", "session-status"] {
        while !seen.contains(marker) {
            let read = tokio::time::timeout(Duration::from_secs(5), stream.read(&mut buffer)).await.unwrap().unwrap();
            assert!(read > 0);
            seen.push_str(&String::from_utf8_lossy(&buffer[..read]));
        }
        if marker == "connected" {
            state.publish(Event::ChatThread { thread_id: "t1".into(), events: json!([{"content":"private"}]) });
            state.publish(Event::ChatShell { shell: json!({"title":"private"}) });
            state.publish(Event::SessionStatus);
        }
    }
    assert!(seen.contains("chat-thread") && seen.contains("t1") && seen.contains("chat-shell"));
    assert!(!seen.contains("private"));
}

#[tokio::test]
async fn the_stream_carries_only_the_allowed_events_and_ends_when_its_client_is_revoked() {
    let dir = tempfile::tempdir().unwrap();
    let (state, status) = listening(dir.path()).await;
    let (id, token) = store::add_client(&state.db, "MacBook").await.unwrap();
    let mut stream = connect(&status, status.fingerprint.as_deref().unwrap()).await.unwrap();
    send(&mut stream, "GET", "/api/stream", Some(&token), None).await;
    let mut seen = String::new();
    let mut buffer = [0u8; 4096];
    while !seen.contains("connected") {
        let read = stream.read(&mut buffer).await.unwrap();
        seen.push_str(&String::from_utf8_lossy(&buffer[..read]));
    }

    state.publish(Event::Config);
    state.publish(Event::Tasks);
    while !seen.contains(r#"{"type":"tasks"}"#) {
        let read = tokio::time::timeout(Duration::from_secs(5), stream.read(&mut buffer)).await.unwrap().unwrap();
        seen.push_str(&String::from_utf8_lossy(&buffer[..read]));
    }
    assert!(!seen.contains("config"), "{seen}");

    assert!(super::revoke(&state, &id).await.unwrap());
    let ended = tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            match stream.read(&mut buffer).await {
                Ok(0) | Err(_) => return,
                Ok(_) => {}
            }
        }
    })
    .await;
    assert!(ended.is_ok(), "the revoked client's stream stayed open");
    assert_eq!(call(&status, "GET", "/api/tasks", Some(&token), None).await.0, 401);
}

#[tokio::test]
async fn turned_off_it_refuses_connections_and_turned_on_again_it_keeps_its_port_and_certificate() {
    let dir = tempfile::tempdir().unwrap();
    let (state, first) = listening(dir.path()).await;
    let (_, token) = store::add_client(&state.db, "MacBook").await.unwrap();

    let off = super::disable(&state).await.unwrap();
    assert!(!off.enabled);
    assert!(TcpStream::connect((LOOPBACK, first.port.unwrap())).await.is_err());

    let again = start(&state, LOOPBACK).await.unwrap();
    assert_eq!((again.port, &again.fingerprint), (first.port, &first.fingerprint));
    assert_eq!(call(&again, "GET", "/api/tasks", Some(&token), None).await.0, 200);
}

#[tokio::test]
async fn the_app_turns_it_on_and_off_and_a_browser_page_cannot() {
    use axum::{body::Body, http::Request};
    use tower::ServiceExt;

    let dir = tempfile::tempdir().unwrap();
    let state = AppState::new(crate::Database::open(dir.path()).unwrap(), None);
    let router = crate::build_app(state.clone());
    let foreign = Request::post("/api/remote/enable").header("origin", "https://example.com").body(Body::empty()).unwrap();
    assert_eq!(router.clone().oneshot(foreign).await.unwrap().status(), 403);
    assert!(!super::status(&state).await.unwrap().enabled);

    let status = router.clone().oneshot(Request::get("/api/remote").body(Body::empty()).unwrap()).await.unwrap();
    assert_eq!(status.status(), 200);
    let off = router.oneshot(Request::post("/api/remote/disable").body(Body::empty()).unwrap()).await.unwrap();
    assert_eq!(off.status(), 200);
}

#[tokio::test]
async fn a_connection_that_sends_nothing_is_closed() {
    let dir = tempfile::tempdir().unwrap();
    let (state, status) = listening(dir.path()).await;
    let (_, token) = store::add_client(&state.db, "MacBook").await.unwrap();
    let mut buffer = [0u8; 4096];

    // Silent from the start.
    let mut silent = connect(&status, status.fingerprint.as_deref().unwrap()).await.unwrap();
    let closed = tokio::time::timeout(Duration::from_secs(5), silent.read(&mut buffer)).await;
    assert!(matches!(closed, Ok(Ok(0) | Err(_))), "a silent connection stayed open");

    // Silent after a request on a kept-alive connection.
    let mut kept = connect(&status, status.fingerprint.as_deref().unwrap()).await.unwrap();
    let head = format!("GET /api/tasks HTTP/1.1\r\nHost: cascade\r\nAuthorization: Bearer {token}\r\n\r\n");
    kept.write_all(head.as_bytes()).await.unwrap();
    let ended = tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            match kept.read(&mut buffer).await {
                Ok(0) | Err(_) => return,
                Ok(_) => {}
            }
        }
    })
    .await;
    assert!(ended.is_ok(), "an idle kept-alive connection stayed open");
}

#[tokio::test]
async fn connections_past_one_addresss_share_are_closed_as_they_come() {
    let dir = tempfile::tempdir().unwrap();
    let (_state, status) = listening(dir.path()).await;
    let fingerprint = status.fingerprint.clone().unwrap();
    // One address cannot take every slot: its share is less than the whole.
    const { assert!(super::listener::PER_SOURCE < super::listener::CONNECTIONS) };
    let mut held = Vec::new();
    for _ in 0..super::listener::PER_SOURCE {
        held.push(connect(&status, &fingerprint).await.unwrap());
    }
    assert!(connect(&status, &fingerprint).await.is_err(), "a connection past the limit was served");
    drop(held);
    // Slots come back as the held ones close.
    let served = tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            if connect(&status, &fingerprint).await.is_ok() {
                return;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await;
    assert!(served.is_ok());
}

// ---- pairing ---------------------------------------------------------------------------------

use axum::http::Method;

/// A host listening with its pairing window open, a second Mac's state, and the code.
async fn pairing_pair(host_dir: &std::path::Path, client_dir: &std::path::Path) -> (AppState, Status, AppState, String) {
    let (host, status) = listening(host_dir).await;
    let code = pairing::open(&host, "mac-mini").await.unwrap().code;
    let other = AppState::new(crate::Database::open(client_dir).unwrap(), Some("test-client".into()));
    (host, status, other, code)
}

pub(super) fn address(status: &Status) -> String {
    format!("127.0.0.1:{}", status.port.unwrap())
}

fn wrong(code: &str) -> String {
    format!("{:06}", (code.parse::<u32>().unwrap() + 1) % 1_000_000)
}

#[tokio::test]
async fn a_mac_pairs_with_the_code_and_its_token_then_works() {
    let (host_dir, client_dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let (host, status, other, code) = pairing_pair(host_dir.path(), client_dir.path()).await;

    let peer = pairing::pair(&other, &address(&status), &code, "MacBook").await.unwrap();
    assert_eq!((Some(&peer.id), peer.name.as_str()), (status.fingerprint.as_ref(), "mac-mini"));
    assert_eq!(store::peers(&other.db).await.unwrap().len(), 1);
    let clients = store::clients(&host.db).await.unwrap();
    assert_eq!(clients.iter().map(|c| c.label.as_str()).collect::<Vec<_>>(), ["MacBook"]);

    let token = store::peer_token(&other.db, &peer.id).await.unwrap().unwrap();
    let tls = identity::pinned_client_config(&peer.id).unwrap();
    let (code_now, tasks) = client::request(&address(&status), tls, Method::GET, "/api/tasks", Some(&token), None, client::PAIRED_BODY).await.unwrap();
    assert_eq!((code_now.as_u16(), tasks), (200, json!([])));

    // The window closed with the pairing: the same code pairs nothing more.
    let again = pairing::pair(&other, &address(&status), &code, "MacBook").await.unwrap_err();
    assert!(again.to_string().contains("not pairing"), "{again:#}");
}

#[tokio::test]
async fn paired_devices_can_connect_together_and_be_revoked_separately() {
    let dir = tempfile::tempdir().unwrap();
    let (host, status) = listening(dir.path()).await;
    let endpoint = address(&status);
    // Device names can be identical. Each pairing still gets a separate grant.
    let pair = async || {
        let code = pairing::open(&host, "mac-mini").await.unwrap().code;
        super::handshake::exchange(&endpoint, &code, "iPhone", &Default::default()).await.unwrap().1
    };
    let first = pair().await;
    let second = pair().await;
    assert_ne!(first, second);
    assert_eq!(store::clients(&host.db).await.unwrap().len(), 2);
    let read = async |token: &str| call(&status, "GET", "/api/tasks", Some(token), None).await.0;
    assert_eq!(tokio::join!(read(&first), read(&second)), (200, 200));
    let id = store::client_for(&host.db, &second).await.unwrap().unwrap();
    assert!(super::revoke(&host, &id).await.unwrap());
    assert_eq!(tokio::join!(read(&first), read(&second)), (200, 401));
}

#[tokio::test]
async fn a_wrong_code_fails_and_three_close_the_window() {
    let (host_dir, client_dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let (host, status, other, code) = pairing_pair(host_dir.path(), client_dir.path()).await;

    let error = pairing::pair(&other, &address(&status), &wrong(&code), "MacBook").await.unwrap_err();
    assert!(error.to_string().contains("wrong code"), "{error:#}");
    // A second attempt with the right code still pairs.
    pairing::pair(&other, &address(&status), &code, "MacBook").await.unwrap();

    let code = pairing::open(&host, "mac-mini").await.unwrap().code;
    for _ in 0..pairing::ATTEMPTS {
        assert!(pairing::pair(&other, &address(&status), &wrong(&code), "MacBook").await.is_err());
    }
    let error = pairing::pair(&other, &address(&status), &code, "MacBook").await.unwrap_err();
    assert!(error.to_string().contains("not pairing"), "{error:#}");
    assert!(store::peer_token(&other.db, status.fingerprint.as_deref().unwrap()).await.unwrap().is_some(), "the first pairing stands");
    assert_eq!(store::clients(&host.db).await.unwrap().len(), 1);
}

#[tokio::test]
async fn nothing_pairs_without_an_open_window_or_with_the_listener_off() {
    let (host_dir, client_dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let (host, status, other, code) = pairing_pair(host_dir.path(), client_dir.path()).await;
    pairing::close(&host);
    let error = pairing::pair(&other, &address(&status), &code, "MacBook").await.unwrap_err();
    assert!(error.to_string().contains("not pairing"), "{error:#}");

    super::disable(&host).await.unwrap();
    assert!(pairing::open(&host, "mac-mini").await.is_err());
}

#[tokio::test]
async fn a_proof_made_over_another_certificate_is_refused() {
    // A machine in the middle shows the client its own certificate, so the client's proof covers
    // that fingerprint, not the host's.
    let (host_dir, client_dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let (host, status, _other, code) = pairing_pair(host_dir.path(), client_dir.path()).await;
    let (spake, from_client) = pairing::testing::start(&code);
    let tls = identity::pinned_client_config(status.fingerprint.as_deref().unwrap()).unwrap();
    let body = json!({ "message": identity::hex(&from_client), "label": "MacBook" });
    let (_, started) = client::request(&address(&status), tls.clone(), Method::POST, "/pair/start", None, Some(&body), client::PAIRED_BODY).await.unwrap();
    let from_host = identity::unhex(started["message"].as_str().unwrap()).unwrap();
    let key = spake.finish(&from_host).unwrap();

    let impostor = identity::Identity::generate(None).unwrap().fingerprint();
    let proof = pairing::testing::proof_for(&key, &from_client, &from_host, &impostor);
    let body = json!({ "session": started["session"], "proof": proof });
    let (refused, _) = client::request(&address(&status), tls, Method::POST, "/pair/finish", None, Some(&body), client::PAIRED_BODY).await.unwrap();
    assert_eq!(refused.as_u16(), 403);
    assert!(store::clients(&host.db).await.unwrap().is_empty());
}

#[tokio::test]
async fn a_browser_page_cannot_open_pairing_or_pair() {
    use axum::{body::Body, http::Request};
    use tower::ServiceExt;

    let dir = tempfile::tempdir().unwrap();
    let router = crate::build_app(AppState::new(crate::Database::open(dir.path()).unwrap(), None));
    for (path, body) in [("/api/remote/pairing", "{}"), ("/api/remote/peers/pair", r#"{"address":"127.0.0.1:1","code":"123456"}"#)] {
        let request = Request::post(path)
            .header("origin", "https://example.com")
            .header("content-type", "application/json")
            .body(Body::from(body))
            .unwrap();
        assert_eq!(router.clone().oneshot(request).await.unwrap().status(), 403, "{path}");
    }
}

#[tokio::test]
async fn a_host_is_the_same_peer_across_its_restarts_and_needs_no_instance_id() {
    let (host_dir, client_dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let other = AppState::new(crate::Database::open(client_dir.path()).unwrap(), None);
    let mut first_token = None;
    // Each launch of the app gives the backend a new instance id, or none.
    for instance in [Some("launch-1"), None] {
        let host = AppState::new(crate::Database::open(host_dir.path()).unwrap(), instance.map(String::from));
        let status = start(&host, LOOPBACK).await.unwrap();
        let code = pairing::open(&host, "mac-mini").await.unwrap().code;
        let peer = pairing::pair(&other, &address(&status), &code, "MacBook").await.unwrap();
        assert_eq!(Some(&peer.id), status.fingerprint.as_ref());
        let token = store::peer_token(&other.db, &peer.id).await.unwrap();
        assert_ne!(token, first_token, "pairing again replaces the token");
        first_token = token;
        super::disable(&host).await.unwrap();
    }
    assert_eq!(store::peers(&other.db).await.unwrap().len(), 1);
}

#[tokio::test]
async fn an_exchange_finishes_at_most_once() {
    let (host_dir, client_dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let (host, status, _other, code) = pairing_pair(host_dir.path(), client_dir.path()).await;
    let fingerprint = status.fingerprint.clone().unwrap();
    let tls = identity::pinned_client_config(&fingerprint).unwrap();
    // Two exchanges with the right code; the window must still be open for the second finish.
    let mut exchanges = Vec::new();
    for _ in 0..2 {
        let (spake, from_client) = pairing::testing::start(&code);
        let body = json!({ "message": identity::hex(&from_client), "label": "MacBook" });
        let (_, started) = client::request(&address(&status), tls.clone(), Method::POST, "/pair/start", None, Some(&body), client::PAIRED_BODY).await.unwrap();
        let from_host = identity::unhex(started["message"].as_str().unwrap()).unwrap();
        let key = spake.finish(&from_host).unwrap();
        let proof = pairing::testing::proof_for(&key, &from_client, &from_host, &fingerprint);
        exchanges.push(json!({ "session": started["session"], "proof": proof }));
    }
    let wrong = json!({ "session": exchanges[0]["session"], "proof": "00" });
    let (refused, _) = client::request(&address(&status), tls.clone(), Method::POST, "/pair/finish", None, Some(&wrong), client::PAIRED_BODY).await.unwrap();
    assert_eq!(refused.as_u16(), 403);
    // The session the wrong proof used is spent, right proof or not.
    let (gone, _) = client::request(&address(&status), tls.clone(), Method::POST, "/pair/finish", None, Some(&exchanges[0]), client::PAIRED_BODY).await.unwrap();
    assert_eq!(gone.as_u16(), 404);
    let (paired, _) = client::request(&address(&status), tls.clone(), Method::POST, "/pair/finish", None, Some(&exchanges[1]), client::PAIRED_BODY).await.unwrap();
    assert_eq!(paired.as_u16(), 200);
    let (again, _) = client::request(&address(&status), tls, Method::POST, "/pair/finish", None, Some(&exchanges[1]), client::PAIRED_BODY).await.unwrap();
    assert_eq!(again.as_u16(), 404);
    assert_eq!(store::clients(&host.db).await.unwrap().len(), 1);
}

#[tokio::test]
async fn starts_that_never_finish_use_the_window_up_and_the_host_hears_of_it() {
    let (host_dir, client_dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let (host, status, other, code) = pairing_pair(host_dir.path(), client_dir.path()).await;
    let mut events = host.events.subscribe();
    let tls = identity::pinned_client_config(status.fingerprint.as_deref().unwrap()).unwrap();
    for attempt in 1..=pairing::ATTEMPTS {
        let (_, mut from_client) = pairing::testing::start("000000");
        // The last is well-formed hex but no SPAKE2 message: refused, and still an attempt.
        let last = attempt == pairing::ATTEMPTS;
        if last {
            from_client.truncate(5);
        }
        let body = json!({ "message": identity::hex(&from_client) });
        let (started, _) = client::request(&address(&status), tls.clone(), Method::POST, "/pair/start", None, Some(&body), client::PAIRED_BODY).await.unwrap();
        assert_eq!(started.as_u16(), if last { 400 } else { 200 });
    }
    let window = pairing::window(&host);
    assert!(window.open && window.attempts_left == 0);
    let mut heard = false;
    while let Ok(event) = events.try_recv() {
        heard |= event["type"] == "remote-pairing";
    }
    assert!(heard, "the window's end was not told");
    let error = pairing::pair(&other, &address(&status), &code, "MacBook").await.unwrap_err();
    assert!(error.to_string().contains("not pairing"), "{error:#}");

    // The two left pending are given up after a while, and the window closes then, told.
    tokio::time::sleep(Duration::from_millis(800)).await;
    assert!(!pairing::window(&host).open);
}

#[tokio::test]
async fn three_bad_starts_close_the_window_at_once() {
    let (host_dir, client_dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let (host, status, _other, _code) = pairing_pair(host_dir.path(), client_dir.path()).await;
    let tls = identity::pinned_client_config(status.fingerprint.as_deref().unwrap()).unwrap();
    for _ in 0..pairing::ATTEMPTS {
        let body = json!({ "message": "00" });
        let (started, _) = client::request(&address(&status), tls.clone(), Method::POST, "/pair/start", None, Some(&body), client::PAIRED_BODY).await.unwrap();
        assert_eq!(started.as_u16(), 400);
    }
    assert!(!pairing::window(&host).open, "nothing is pending, so nothing is left to finish");
}

// ---- links: this Mac's side ------------------------------------------------------------------

use super::links::{self, Reach};

/// A host and a second Mac paired with it, and the peer's id.
pub(super) async fn paired(host_dir: &std::path::Path, client_dir: &std::path::Path) -> (AppState, Status, AppState, String) {
    let (host, status, other, code) = pairing_pair(host_dir, client_dir).await;
    let peer = pairing::pair(&other, &address(&status), &code, "MacBook").await.unwrap();
    (host, status, other, peer.id)
}

pub(super) async fn reaches(state: &AppState, id: &str, reach: Reach) {
    let reached = tokio::time::timeout(Duration::from_secs(5), async {
        while state.remote.links.reach(id) != reach {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await;
    assert!(reached.is_ok(), "{id} never became {reach:?}, still {:?}", state.remote.links.reach(id));
}

async fn get(router: &axum::Router, path: &str) -> (u16, Value) {
    use axum::{body::Body, http::Request};
    use http_body_util::BodyExt;
    use tower::ServiceExt;
    let response = router.clone().oneshot(Request::get(path).body(Body::empty()).unwrap()).await.unwrap();
    let status = response.status().as_u16();
    let bytes = response.into_body().collect().await.unwrap().to_bytes();
    (status, serde_json::from_slice(&bytes).unwrap_or(Value::Null))
}

#[tokio::test]
async fn a_paired_mac_hears_the_hosts_allowed_events() {
    let (host_dir, client_dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let (host, _status, other, id) = paired(host_dir.path(), client_dir.path()).await;
    reaches(&other, &id, Reach::Online).await;
    let mut events = other.events.subscribe();

    host.publish(Event::Config);
    host.publish(Event::Sync { scope: Some("prs"), project_id: Some("p".into()) });
    host.publish(Event::Sync { scope: None, project_id: Some("p".into()) });
    let relayed = tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let event = events.recv().await.unwrap();
            if event["type"] == "remote" {
                return event;
            }
        }
    })
    .await
    .unwrap();
    // Neither `config` nor a snapshot's sync is on the host's list: the first event relayed is the project's edit.
    assert_eq!(relayed, json!({ "type": "remote", "peer": id, "relayed": { "type": "sync", "projectId": "p" } }));
}

#[tokio::test]
async fn the_app_reads_a_peers_sessions_projects_and_chat_through_its_own_backend() {
    let (host_dir, client_dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let (host, _status, other, id) = paired(host_dir.path(), client_dir.path()).await;
    host.db.add_project(json!({ "name": "cascade-mac", "workspace": "/Users/someone/cascade-mac" }).as_object().unwrap()).await.unwrap();
    let router = crate::build_app(other.clone());

    let (code, peers) = get(&router, "/api/remote/peers").await;
    assert_eq!((code, peers[0]["id"].as_str(), peers[0]["name"].as_str()), (200, Some(id.as_str()), Some("mac-mini")));
    assert_eq!(get(&router, &format!("/api/remote/peers/{id}/tasks")).await, (200, json!([])));
    let (code, projects) = get(&router, &format!("/api/remote/peers/{id}/projects")).await;
    assert_eq!((code, projects[0]["name"].as_str()), (200, Some("cascade-mac")));

    // The host's own list decides which chat calls pass.
    let (code, refused) = links::forward(&other, &id, Method::POST, "/api/chat/rpc", Some(&json!({ "method": "orchestration.dispatchCommand" }))).await.unwrap().unwrap();
    assert_eq!((code.as_u16(), refused["error"]["code"].as_str()), (403, Some("forbidden")));
    let (code, _) = links::forward(&other, &id, Method::POST, "/api/chat/rpc", Some(&json!({ "method": "chat.listThreads" }))).await.unwrap().unwrap();
    assert_eq!(code.as_u16(), 404, "passed on to a chat with no engine");
}

#[tokio::test]
async fn a_peer_reads_the_session_states_the_hosts_app_reported() {
    use axum::{body::Body, http::{Method, Request}};
    use super::links;
    use tower::ServiceExt;
    let (host_dir, client_dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let (host, _status, other, id) = paired(host_dir.path(), client_dir.path()).await;
    let router = crate::build_app(other.clone());
    assert_eq!(get(&router, &format!("/api/remote/peers/{id}/session-status")).await, (200, json!({})));

    let mut events = host.events.subscribe();
    let report = |body: Value| {
        let host = crate::build_app(host.clone());
        async move {
            let request = Request::post("/api/remote/session-status").header("content-type", "application/json")
                .body(Body::from(body.to_string())).unwrap();
            host.oneshot(request).await.unwrap().status().as_u16()
        }
    };
    let states = json!({ "s1": { "live": true, "busy": true, "needsInput": false } });
    assert_eq!(report(json!({ "sessions": states })).await, 200);
    assert_eq!(events.recv().await.unwrap(), json!({ "type": "session-status" }));
    assert_eq!(get(&router, &format!("/api/remote/peers/{id}/session-status")).await, (200, states.clone()));
    // The same states again are not a change.
    assert_eq!(report(json!({ "sessions": states })).await, 200);
    assert!(events.try_recv().is_err());
    // Reordering alone wakes the phone. Existing clients still get a bare state map.
    for order in [json!(["s2","s1"]), json!(["s1","s2"])] {
        let sidebar = json!([{ "folder":"p", "items": order }]);
        assert_eq!(report(json!({ "sessions": states, "sidebar": sidebar })).await, 200);
        assert_eq!(events.try_recv().unwrap(), json!({ "type": "session-status" }));
        let (_, result) = links::forward(&other, &id, Method::GET, "/api/session-status?sidebar=true", None).await.unwrap().unwrap();
        assert_eq!(result, json!({ "states": states, "sidebar": sidebar }));
        assert_eq!(get(&router, &format!("/api/remote/peers/{id}/session-status")).await, (200, states.clone()));
    }
}

#[tokio::test]
async fn mobile_completions_only_list_the_named_session_worktree() {
    let dir = tempfile::tempdir().unwrap();
    let (host, status) = listening(dir.path()).await;
    let (_, token) = store::add_client(&host.db, "iPhone").await.unwrap();
    let root = dir.path().join("worktree");
    std::fs::create_dir(&root).unwrap();
    std::fs::write(root.join("mobile.swift"), "private file contents").unwrap();
    std::fs::write(dir.path().join("outside.swift"), "").unwrap();
    let session = crate::domain::Session { id: "s".into(), project_id: "p".into(), workspace: "/w".into(),
        worktree: root.to_string_lossy().into(), cli: "codex".into(), ..Default::default() };
    host.db.upsert_task(&session).await.unwrap();
    let path = "/api/session-completions?task=s&files=swift&worktree=/&cli=unknown";
    assert_eq!(call(&status, "GET", path, None, None).await.0, 401);
    let (code, body) = call(&status, "GET", path, Some(&token), None).await;
    assert_eq!(code, 200);
    assert_eq!(body["entries"], json!([{"path":"mobile.swift","kind":"file"}]));
    assert_eq!(call(&status, "GET", "/api/session-completions?task=missing", Some(&token), None).await.0, 404);
    let (code, body) = call(&status, "GET", "/api/session-completions?task=s&cli=unknown", Some(&token), None).await;
    assert_eq!(code, 200);
    assert!(body["commands"].as_array().is_some_and(|list| !list.is_empty()));
}

#[tokio::test]
async fn a_device_reads_what_a_sessions_agent_runs_on_and_has_used() {
    let dir = tempfile::tempdir().unwrap();
    let (host, status) = listening(dir.path()).await;
    let (_, token) = store::add_client(&host.db, "iPhone").await.unwrap();
    let session = crate::domain::Session { id: "s".into(), project_id: "p".into(), workspace: "/w".into(),
        worktree: dir.path().join("wt").to_string_lossy().into(), cli: "claude".into(), ..Default::default() };
    host.db.upsert_task(&session).await.unwrap();
    let weekly = json!({ "weekly": { "usedPct": 20.0, "resetsAt": null } });
    host.usage.known(json!({ "agents": { "claude": { "limits": weekly } } }));
    assert_eq!(call(&status, "GET", "/api/session-agent?task=s", None, None).await.0, 401);
    assert_eq!(call(&status, "GET", "/api/session-agent?task=nope", Some(&token), None).await.0, 404);
    // Not running as far as the app said: nothing can be typed to it.
    let (code, told) = call(&status, "GET", "/api/session-agent?task=s&models=false", Some(&token), None).await;
    assert_eq!((code, told), (200, json!({ "busy": true, "limits": weekly, "status": null, "stops": true })));
    host.remote.statuses.lock().unwrap().sessions = json!({ "s": { "live": true, "busy": false } }).as_object().unwrap().clone();
    assert_eq!(call(&status, "GET", "/api/session-agent?task=s", Some(&token), None).await.1["busy"], false);
}

#[tokio::test]
async fn a_device_reads_what_each_agents_plan_has_used_and_nothing_else() {
    let dir = tempfile::tempdir().unwrap();
    let (host, status) = listening(dir.path()).await;
    let (_, token) = store::add_client(&host.db, "iPhone").await.unwrap();
    let weekly = json!({ "weekly": { "usedPct": 20.0, "resetsAt": null } });
    host.usage.known(json!({ "agents": { "claude": { "limits": weekly, "usage": { "cost": 3.5 } }, "codex": { "limits": null } } }));
    assert_eq!(call(&status, "GET", "/api/usage", None, None).await.0, 401);
    let (code, told) = call(&status, "GET", "/api/usage", Some(&token), None).await;
    assert_eq!((code, told), (200, json!({ "agents": { "claude": { "limits": weekly }, "codex": { "limits": null } }, "refreshing": false })));
}

#[tokio::test]
async fn a_peer_reads_a_sessions_transcript_named_by_the_session_alone() {
    let (host_dir, client_dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let (host, _status, other, id) = paired(host_dir.path(), client_dir.path()).await;
    let worktree = host_dir.path().join("wt");
    let session = crate::domain::Session { id: "session-1".into(), project_id: "p".into(), workspace: "/w".into(),
                                           worktree: worktree.to_string_lossy().into(), cli: "claude".into(), ..Default::default() };
    assert!(host.db.upsert_task(&session).await.unwrap());
    let router = crate::build_app(other.clone());

    // Not a session there: refused, whatever folder the query names.
    let (code, _) = get(&router, &format!("/api/remote/peers/{id}/session-transcript?task=nope&worktree=/etc&cli=claude")).await;
    assert_eq!(code, 404);
    // A session: its transcript, empty while its agent has written none.
    let (code, transcript) = get(&router, &format!("/api/remote/peers/{id}/session-transcript?task=session-1")).await;
    assert_eq!((code, transcript["turns"].clone()), (200, json!([])), "{transcript}");
    let (code, thread) = get(&router, &format!("/api/remote/peers/{id}/session-transcript?task=session-1&format=thread&threadId=transcript-session-1")).await;
    assert_eq!(code, 200, "{thread}");
    // A phone names the part of it to read.
    let (code, part) = get(&router, &format!("/api/remote/peers/{id}/session-transcript?task=session-1&format=thread&last=20&from=u%2F1")).await;
    assert_eq!((code, &part["earlier"]), (200, &json!(false)), "{part}");
    // What is in a step there, asked of that Mac, which has no such one.
    let (code, refused) = get(&router, &format!("/api/remote/peers/{id}/session-step?task=session-1&step=toolu_1")).await;
    assert_eq!((code, refused["error"].as_str()), (404, Some("No such step")), "{refused}");
}

#[tokio::test]
async fn a_read_asked_again_is_told_what_changed_over_the_same_connection() {
    let (host_dir, client_dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let (host, status, other, id) = paired(host_dir.path(), client_dir.path()).await;
    let session = |at: usize, title: &str| crate::domain::Session { id: format!("session-{at}"), project_id: "p".into(), workspace: "/w".into(),
        worktree: format!("/w/{at}"), cli: "claude".into(), title: title.into(), ..Default::default() };
    for at in 0..200 {
        host.db.upsert_task(&session(at, &format!("Work number {at}"))).await.unwrap();
    }
    let token = store::peer_token(&other.db, &id).await.unwrap().unwrap();
    let mut channel = client::connect(address(&status).as_str(), identity::pinned_client_config(&id).unwrap()).await.unwrap();
    let mut ask = async |have: &str| {
        let response = channel.ask(Method::GET, "/api/tasks", Some(&token), None, Some(have)).await.unwrap();
        client::read(response, client::PAIRED_BODY).await.unwrap()
    };
    let first = ask(delta::NONE).await;
    assert!(!first.delta && first.whole == Some(delta::hash(&first.bytes)));
    host.db.upsert_task(&session(7, "Renamed since")).await.unwrap();
    let next = ask(&delta::hash(&first.bytes)).await;
    assert!(next.delta && next.bytes.len() < first.bytes.len() / 20, "{} of {}", next.bytes.len(), first.bytes.len());
    let whole = delta::apply(&first.bytes, &next.bytes, usize::MAX).unwrap();
    assert_eq!(Some(delta::hash(&whole)), next.whole);
    assert!(String::from_utf8(whole).unwrap().contains("Renamed since"));
    // What the host no longer has, or never sent, is answered whole.
    assert!(!ask(&delta::hash(b"another")).await.delta);

    // The app's own reads go the same way, and see each change.
    for title in ["One", "Two", "Three"] {
        host.db.upsert_task(&session(9, title)).await.unwrap();
        let (code, tasks) = links::forward(&other, &id, Method::GET, "/api/tasks", None).await.unwrap().unwrap();
        assert_eq!(code, 200);
        assert!(tasks.as_array().unwrap().iter().any(|task| task["title"] == title), "{title}");
        assert!(pool::idle(&id) && pool::brief(&id) == Some(true));
    }
    links::unlink(&other, &id);
    assert!(!pool::idle(&id) && pool::brief(&id).is_none());
}

#[tokio::test(start_paused = true)]
async fn a_read_of_a_conversation_is_held_until_there_is_something_new() {
    let reads = std::sync::atomic::AtomicUsize::new(0);
    // Written to at the third look.
    let writing = || std::future::ready(Ok(match reads.fetch_add(1, std::sync::atomic::Ordering::Relaxed) {
        0 | 1 => json!({ "revision": "1" }),
        _ => json!({ "revision": "2", "snapshot": {} }),
    }));
    let started = tokio::time::Instant::now();
    assert_eq!(listener::held(Some("1"), Some(10), writing).await.unwrap()["revision"], "2");
    assert!(started.elapsed() < Duration::from_secs(1), "{:?}", started.elapsed());

    let still = || std::future::ready(Ok(json!({ "revision": "", "snapshot": null })));
    let started = tokio::time::Instant::now();
    listener::held(None, Some(10), still).await.unwrap();
    listener::held(Some("1"), Some(10), still).await.unwrap();
    listener::held(Some(""), None, still).await.unwrap();
    assert!(started.elapsed().is_zero(), "nothing held yet, or not asked to wait");
    listener::held(Some(""), Some(1000), still).await.unwrap();
    assert!((9..=10).contains(&started.elapsed().as_secs()), "{:?}", started.elapsed());
}

#[tokio::test]
async fn a_command_whose_answer_is_lost_is_not_asked_again_at_another_address() {
    let (host_dir, client_dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let (host, status, other, id) = paired(host_dir.path(), client_dir.path()).await;
    reaches(&other, &id, Reach::Online).await;

    // An address that passes the handshake and the request on, and loses the answer.
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let lossy = listener.local_addr().unwrap().to_string();
    let (lost, mut losing) = tokio::sync::watch::channel(false);
    let direct = address(&status);
    let upstream = direct.clone();
    tokio::spawn(async move {
        let (near, _) = listener.accept().await.unwrap();
        let (mut near_read, mut near_write) = near.into_split();
        let (mut far_read, mut far_write) = TcpStream::connect(upstream).await.unwrap().into_split();
        let (mut asked, mut answered) = ([0u8; 4096], [0u8; 4096]);
        let mut sent = 0;
        loop {
            tokio::select! {
                read = near_read.read(&mut asked) => {
                    let Ok(read @ 1..) = read else { return };
                    sent += 1;
                    far_write.write_all(&asked[..read]).await.unwrap();
                }
                read = far_read.read(&mut answered) => {
                    let Ok(read @ 1..) = read else { return };
                    // The client's second piece ends the handshake: what comes after it is the answer.
                    if sent < 2 { near_write.write_all(&answered[..read]).await.unwrap(); }
                }
                _ = losing.changed() => return,
            }
        }
    });
    store::set_addresses(&other.db, &id, &[lossy, direct]).await.unwrap();
    // Asked over a connection of its own, by the first address: none is there, nor known to speak QUIC.
    pool::forget(&id);

    let mut events = host.events.subscribe();
    let body = json!({ "op": "folders", "args": {} });
    let asking = links::forward(&other, &id, Method::POST, "/api/session-command", Some(&body));
    let losing_it = async {
        while events.recv().await.unwrap()["type"] != "remote-command" {}
        lost.send(true).unwrap();
    };
    let (answer, ()) = tokio::time::timeout(Duration::from_secs(10), async { tokio::join!(asking, losing_it) }).await.unwrap();
    assert!(answer.unwrap_err().is::<client::Unanswered>());
    while let Ok(event) = events.try_recv() {
        assert_ne!(event["type"], "remote-command", "asked once");
    }
    // A read is asked again at the next address.
    assert_eq!(links::forward(&other, &id, Method::GET, "/api/tasks", None).await.unwrap().unwrap().0, 200);
}

#[tokio::test]
async fn a_peer_renames_a_session_here_and_asks_the_app_for_the_rest() {
    use axum::{body::Body, http::Request};
    use tower::ServiceExt;
    let (host_dir, client_dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let (host, _status, other, id) = paired(host_dir.path(), client_dir.path()).await;
    let session = crate::domain::Session { id: "session-1".into(), project_id: "p".into(), workspace: "/w".into(), worktree: "/w".into(), cli: "claude".into(), ..Default::default() };
    assert!(host.db.upsert_task(&session).await.unwrap());
    let router = crate::build_app(other.clone());
    let post = |router: axum::Router, path: String, body: Value| async move {
        let request = Request::post(path).header("content-type", "application/json").body(Body::from(body.to_string())).unwrap();
        let response = router.oneshot(request).await.unwrap();
        let code = response.status().as_u16();
        let bytes = http_body_util::BodyExt::collect(response.into_body()).await.unwrap().to_bytes();
        (code, serde_json::from_slice::<Value>(&bytes).unwrap_or(Value::Null))
    };
    let command = format!("/api/remote/peers/{id}/session-command");

    // A rename is done there at once.
    let (code, _) = post(router.clone(), command.clone(), json!({ "op": "rename", "task": "session-1", "args": { "name": " Build " } })).await;
    assert_eq!(code, 200);
    assert_eq!(host.db.task("session-1").await.unwrap().unwrap().name, "Build");
    // Not a session there, or not something a paired Mac may ask: refused.
    assert_eq!(post(router.clone(), command.clone(), json!({ "op": "rename", "task": "nope", "args": { "name": "x" } })).await.0, 404);
    assert_eq!(post(router.clone(), command.clone(), json!({ "op": "kill", "task": "session-1" })).await.0, 403);
    // What may be asked is checked before what it names: a refused op says nothing of sessions.
    assert_eq!(post(router.clone(), command.clone(), json!({ "op": "kill", "task": "nope" })).await.0, 403);
    assert_eq!(post(router.clone(), command.clone(), json!({ "op": "rename" })).await.0, 400);

    // Anything else goes to that Mac's app, which answers by the key.
    let mut events = host.events.subscribe();
    let (code, accepted) = post(router.clone(), command.clone(), json!({ "op": "start", "task": "session-1" })).await;
    assert_eq!(code, 202);
    let key = accepted["key"].as_str().unwrap().to_string();
    assert_eq!(events.recv().await.unwrap(), json!({ "type": "remote-command", "key": key, "op": "start", "task": "session-1", "args": null }));
    let (code, _) = post(crate::build_app(host.clone()), "/api/remote/command-result".into(), json!({ "key": key, "ok": true })).await;
    assert_eq!(code, 200);
    let done = events.recv().await.unwrap();
    assert_eq!((done["type"].as_str(), done["key"].as_str(), done["ok"].as_bool()), (Some("session-command-done"), Some(key.as_str()), Some(true)));
    assert!(done["client"].as_str().is_some_and(|client| !client.is_empty()), "kept for the asking Mac's stream alone: {done}");
    // A prompt check is scoped to an existing session. The app checks the live run.
    let probe = json!({"op":"agent-prompt","task":"session-1","args":{"runId":"r"}});
    assert_eq!(post(router.clone(), command.clone(), json!({"op":"agent-prompt","task":"gone"})).await.0, 404);
    let (code, accepted) = post(router.clone(), command.clone(), probe).await;
    assert_eq!(code, 202);
    let asked = events.recv().await.unwrap();
    assert_eq!(asked["op"], "agent-prompt");
    assert_eq!(asked["key"], accepted["key"]);
    assert_eq!(asked["args"]["runId"], "r");
    // A handoff is performed by the host app for an existing session only.
    let args = json!({"from":"claude","cli":"codex"});
    assert_eq!(post(router.clone(), command.clone(), json!({"op":"handoff","task":"gone","args":args})).await.0, 404);
    let (code, accepted) = post(router.clone(), command.clone(), json!({"op":"handoff","task":"session-1","args":args})).await;
    assert_eq!(code, 202);
    let asked = events.recv().await.unwrap();
    assert_eq!(asked["op"], "handoff");
    assert_eq!(asked["key"], accepted["key"]);
    assert_eq!(asked["args"], args);
    // A project there is asked for by no session or project: the app is told, with what it is given.
    let (code, accepted) = post(router.clone(), command.clone(), json!({ "op": "folders", "args": { "path": "/w" } })).await;
    assert_eq!(code, 202);
    let asked = events.recv().await.unwrap();
    assert_eq!((asked["op"].as_str(), asked["key"].as_str(), asked["args"]["path"].as_str()), (Some("folders"), accepted["key"].as_str(), Some("/w")));
    // An answer to nothing asked, or answered twice, is told to nobody.
    assert_eq!(post(crate::build_app(host.clone()), "/api/remote/command-result".into(), json!({ "key": key, "ok": true })).await.0, 200);
    assert!(events.try_recv().is_err());
}

#[tokio::test]
async fn a_message_for_a_paired_macs_session_is_typed_there_and_outlasts_a_lost_network() {
    async fn post(router: axum::Router, path: String, body: Value) -> (u16, Value) {
        use axum::{body::Body, http::Request};
        use http_body_util::BodyExt;
        use tower::ServiceExt;
        let request = Request::post(path).header("content-type", "application/json").body(Body::from(body.to_string())).unwrap();
        let response = router.oneshot(request).await.unwrap();
        (response.status().as_u16(), serde_json::from_slice(&response.into_body().collect().await.unwrap().to_bytes()).unwrap_or(Value::Null))
    }
    let (host_dir, client_dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let (host, _status, other, id) = paired(host_dir.path(), client_dir.path()).await;
    let (typed, mut taken) = tokio::sync::mpsc::unbounded_channel();
    assert!(host.remote.dictation.set(Box::new(move |_, bytes, reply| {
        let chat = serde_json::from_slice::<Value>(bytes).unwrap()["chat"].take();
        let _ = reply.send(if chat["text"] == "refused" { Err("Claude is asking something in the terminal.".into()) } else { Ok(String::new()) });
        let _ = typed.send(chat);
    })).is_ok());
    let (router, path) = (crate::build_app(other.clone()), format!("/api/remote/peers/{id}/session-send"));
    let message = |text: &str| json!({ "target": { "task": "session-1", "run": "pty7", "mode": "chat" }, "text": text, "id": text, "was": ["ru"] });

    assert_eq!(post(router.clone(), path.clone(), message("run")).await, (200, json!(true)));
    assert_eq!(taken.recv().await.unwrap(), message("run"));
    // Its own word against it comes as it is, and is not asked again.
    let refused = post(router.clone(), path.clone(), message("refused")).await;
    assert_eq!((refused.0, refused.1["error"].as_str()), (400, Some("Claude is asking something in the terminal.")));
    assert_eq!(taken.recv().await.unwrap(), message("refused"));
    // One with no name could be typed twice.
    assert_eq!(post(router.clone(), path.clone(), json!({ "text": "run" })).await.0, 400);

    super::disable(&host).await.unwrap();
    let sending = tokio::spawn(post(router, path, message("later")));
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert!(!sending.is_finished());
    start(&host, LOOPBACK).await.unwrap();
    assert_eq!(tokio::time::timeout(Duration::from_secs(10), sending).await.unwrap().unwrap(), (200, json!(true)));
    assert_eq!(taken.recv().await.unwrap(), message("later"));
    assert!(taken.try_recv().is_err());
}

#[tokio::test]
async fn a_peer_gone_offline_is_tried_again_only_when_someone_looks_for_it() {
    let (host_dir, client_dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let (host, _status, other, id) = paired(host_dir.path(), client_dir.path()).await;
    reaches(&other, &id, Reach::Online).await;

    super::disable(&host).await.unwrap();
    reaches(&other, &id, Reach::Offline).await;
    let router = crate::build_app(other.clone());
    assert_eq!(get(&router, &format!("/api/remote/peers/{id}/tasks")).await.0, 502);

    start(&host, LOOPBACK).await.unwrap();
    // No timer tries it again.
    tokio::time::sleep(Duration::from_millis(500)).await;
    assert_eq!(other.remote.links.reach(&id), Reach::Offline);

    use axum::{body::Body, http::Request};
    use tower::ServiceExt;
    let connect = Request::post(format!("/api/remote/peers/{id}/connect")).body(Body::empty()).unwrap();
    assert_eq!(router.clone().oneshot(connect).await.unwrap().status(), 200);
    reaches(&other, &id, Reach::Online).await;
    // A peer online is left as it is, and one not paired is not found.
    assert_eq!(links::connect(&other, &id, None).await.unwrap(), Some(Reach::Online));
    assert_eq!(links::connect(&other, "nobody", None).await.unwrap(), None);
}

#[tokio::test]
async fn a_revoked_mac_learns_it_and_stops_trying() {
    let (host_dir, client_dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let (host, _status, other, id) = paired(host_dir.path(), client_dir.path()).await;
    reaches(&other, &id, Reach::Online).await;

    let client = store::clients(&host.db).await.unwrap().remove(0);
    super::revoke(&host, &client.id).await.unwrap();
    reaches(&other, &id, Reach::Revoked).await;
    let (code, _) = links::forward(&other, &id, Method::GET, "/api/tasks", None).await.unwrap().unwrap();
    assert_eq!(code.as_u16(), 401);
}

#[tokio::test]
async fn a_forgotten_peer_is_unlinked() {
    use axum::{body::Body, http::Request};
    use tower::ServiceExt;

    let (host_dir, client_dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let (_host, _status, other, id) = paired(host_dir.path(), client_dir.path()).await;
    reaches(&other, &id, Reach::Online).await;
    let router = crate::build_app(other.clone());
    let forget = Request::delete(format!("/api/remote/peers/{id}")).body(Body::empty()).unwrap();
    assert_eq!(router.clone().oneshot(forget).await.unwrap().status(), 200);
    assert!(!other.remote.links.linked(&id));
    assert_eq!(get(&router, "/api/remote/peers").await.1, json!([]));
    assert_eq!(get(&router, &format!("/api/remote/peers/{id}/tasks")).await.0, 404);
}

#[test]
fn server_sent_events_are_read_across_pieces_and_line_ends() {
    let mut sse = client::Sse::default();
    assert!(sse.push(b": connected\n\nda").is_empty(), "a comment is no event");
    assert_eq!(sse.push(b"ta: {\"a\":1}\n\n"), [r#"{"a":1}"#]);
    // CRLF, a CR split from its LF across pieces, and lone CRs all end lines.
    assert!(sse.push(b"data: one\r").is_empty());
    assert_eq!(sse.push(b"\ndata:two\r\n\r\ndata: three\r\r"), ["one\ntwo", "three"]);
    // Many small pieces of one large event make one event.
    let large = format!("data: {}\n\n", "x".repeat(100_000));
    let mut events = Vec::new();
    for piece in large.as_bytes().chunks(1000) {
        events.extend(sse.push(piece));
    }
    assert_eq!(events.len(), 1);
    assert_eq!(events[0].len(), 100_000);
}

#[tokio::test]
async fn a_replaced_link_cannot_change_its_successors_reach() {
    let dir = tempfile::tempdir().unwrap();
    let state = AppState::new(crate::Database::open(dir.path()).unwrap(), None);
    // Links to a peer that is not stored end at once; only their records matter here.
    links::link(&state, "peer");
    links::link(&state, "peer");
    links::set_reach(&state, "peer", Some(0), Reach::Revoked);
    assert_ne!(state.remote.links.reach("peer"), Reach::Revoked);
    links::set_reach(&state, "peer", Some(1), Reach::Revoked);
    assert_eq!(state.remote.links.reach("peer"), Reach::Revoked);
}

#[tokio::test]
async fn a_peer_being_reached_is_tried_where_it_is_seen_now() {
    let (host_dir, client_dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let (_host, status, other, id) = paired(host_dir.path(), client_dir.path()).await;
    reaches(&other, &id, Reach::Online).await;
    // Its old address takes a connection and never says a word.
    let silent = tokio::net::TcpListener::bind((LOOPBACK, 0)).await.unwrap();
    let old = silent.local_addr().unwrap().to_string();
    let token = store::peer_token(&other.db, &id).await.unwrap().unwrap();
    store::keep_peer(&other.db, &store::Peer { id: id.clone(), name: "mac-mini".into(), addresses: vec![old.clone()] }, &token).await.unwrap();
    links::link(&other, &id);
    assert_eq!(links::connect(&other, &id, Some(&old)).await.unwrap(), Some(Reach::Connecting));
    links::connect(&other, &id, Some(&address(&status))).await.unwrap();
    reaches(&other, &id, Reach::Online).await;
    // And the connections its first requests go over are made beside the stream.
    tokio::time::timeout(Duration::from_secs(3), async {
        while !pool::idle(&id) {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    }).await.expect("made");
}

#[tokio::test]
async fn another_certificate_at_a_peers_address_stops_the_link() {
    let (host_dir, client_dir, impostor_dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let (_host, status, other, id) = paired(host_dir.path(), client_dir.path()).await;
    reaches(&other, &id, Reach::Online).await;
    // The paired address now answers with another Mac's certificate, as after a data reset.
    let (_impostor, elsewhere) = listening(impostor_dir.path()).await;
    let peer = store::Peer { id: id.clone(), name: "mac-mini".into(), addresses: vec![address(&elsewhere)] };
    let token = store::peer_token(&other.db, &id).await.unwrap().unwrap();
    store::keep_peer(&other.db, &peer, &token).await.unwrap();
    links::link(&other, &id);
    reaches(&other, &id, Reach::Changed).await;
    let error = links::forward(&other, &id, Method::GET, "/api/tasks", None).await.unwrap_err();
    assert!(error.is::<client::CertificateChanged>(), "{error:#}");

    // Bonjour sees the paired Mac at its own address: it is tried there, first.
    assert_eq!(links::connect(&other, &id, Some(&address(&status))).await.unwrap(), Some(Reach::Connecting));
    reaches(&other, &id, Reach::Online).await;
    let addresses = store::peers(&other.db).await.unwrap().remove(0).addresses;
    assert_eq!(addresses, [address(&status), address(&elsewhere)]);
}

#[tokio::test]
async fn an_idle_stream_is_kept_alive() {
    let (host_dir, client_dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let (_host, _status, other, id) = paired(host_dir.path(), client_dir.path()).await;
    reaches(&other, &id, Reach::Online).await;
    let mut events = other.events.subscribe();
    // Past the silence a link allows under test (2 s), with nothing published.
    tokio::time::sleep(Duration::from_millis(3000)).await;
    assert_eq!(other.remote.links.reach(&id), Reach::Online);
    while let Ok(event) = events.try_recv() {
        assert_ne!(event["type"], "remote-peer", "the link dropped: {event}");
    }
}

#[tokio::test]
async fn another_certificate_at_one_address_does_not_stop_a_peer_reached_at_another() {
    let (host_dir, client_dir, impostor_dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let (_host, status, other, id) = paired(host_dir.path(), client_dir.path()).await;
    let (_impostor, elsewhere) = listening(impostor_dir.path()).await;
    // The first address answers with another certificate; the second is the paired Mac.
    let peer = store::Peer { id: id.clone(), name: "mac-mini".into(), addresses: vec![address(&elsewhere), address(&status)] };
    let token = store::peer_token(&other.db, &id).await.unwrap().unwrap();
    store::keep_peer(&other.db, &peer, &token).await.unwrap();
    links::link(&other, &id);
    reaches(&other, &id, Reach::Online).await;
    let (code, _) = links::forward(&other, &id, Method::GET, "/api/tasks", None).await.unwrap().unwrap();
    assert_eq!(code.as_u16(), 200);
    assert_eq!(other.remote.links.reach(&id), Reach::Online);
}

#[tokio::test]
async fn an_address_only_seen_is_kept_once_the_peer_answers_there() {
    let (host_dir, client_dir, impostor_dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let (host, status, other, id) = paired(host_dir.path(), client_dir.path()).await;
    reaches(&other, &id, Reach::Online).await;
    super::disable(&host).await.unwrap();
    reaches(&other, &id, Reach::Offline).await;

    // Something else on the network advertises the peer's id: another certificate there is not
    // the peer's doing, and the address is not kept.
    let (_impostor, elsewhere) = listening(impostor_dir.path()).await;
    links::connect(&other, &id, Some(&address(&elsewhere))).await.unwrap();
    reaches(&other, &id, Reach::Offline).await;
    assert_eq!(store::peers(&other.db).await.unwrap().remove(0).addresses, [address(&status)]);
}

#[tokio::test]
async fn pairing_again_replaces_the_client_and_its_old_token() {
    let (host_dir, client_dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let (host, status, other, code) = pairing_pair(host_dir.path(), client_dir.path()).await;
    let peer = pairing::pair(&other, &address(&status), &code, "MacBook").await.unwrap();
    let old = store::peer_token(&other.db, &peer.id).await.unwrap().unwrap();

    let again = pairing::open(&host, "mac-mini").await.unwrap();
    pairing::pair(&other, &address(&status), &again.code, "MacBook").await.unwrap();
    // The old goes once the new token is used: the link uses it at once.
    reaches(&other, &peer.id, Reach::Online).await;
    let replaced = tokio::time::timeout(Duration::from_secs(5), async {
        while store::clients(&host.db).await.unwrap().len() != 1 {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await;
    assert!(replaced.is_ok(), "listed once");
    assert_eq!(store::client_for(&host.db, &old).await.unwrap(), None, "the old token no longer works");
}

#[tokio::test]
async fn a_repairing_whose_answer_is_lost_keeps_the_old_token_working() {
    let (host_dir, client_dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let (host, status, other, code) = pairing_pair(host_dir.path(), client_dir.path()).await;
    let peer = pairing::pair(&other, &address(&status), &code, "MacBook").await.unwrap();
    let old = store::peer_token(&other.db, &peer.id).await.unwrap().unwrap();
    let (old_id, _) = store::clients(&host.db).await.unwrap().into_iter().map(|client| (client.id, ())).next().unwrap();
    // The host gave a new client in place of the old, and the answer never arrived.
    let (new_id, _) = store::add_client(&host.db, "MacBook").await.unwrap();
    super::replace(&host, new_id, old_id);
    let (code, _) = links::forward(&other, &peer.id, Method::GET, "/api/tasks", None).await.unwrap().unwrap();
    assert_eq!(code.as_u16(), 200, "the old token still works");
    assert!(store::client_for(&host.db, &old).await.unwrap().is_some());
}

#[test]
fn a_connection_counts_under_its_address_and_a_global_ipv6_address_under_its_network_too() {
    use super::listener::{sources, Source, PER_NETWORK, PER_SOURCE};
    let ip = |text: &str| text.parse::<std::net::IpAddr>().unwrap();
    assert_eq!(sources(ip("192.168.1.5")), [(Source::Address(ip("192.168.1.5")), PER_SOURCE)]);
    assert_eq!(sources(ip("::ffff:192.168.1.5")), [(Source::Address(ip("192.168.1.5")), PER_SOURCE)]);
    // Every Mac on the link shares fe80::/64: each counts by its own address.
    assert_eq!(sources(ip("fe80::1:2:3:4")), [(Source::Address(ip("fe80::1:2:3:4")), PER_SOURCE)]);
    assert_eq!(
        sources(ip("2001:db8:0:1::5")),
        [(Source::Address(ip("2001:db8:0:1::5")), PER_SOURCE), (Source::Network("2001:db8:0:1::".parse().unwrap()), PER_NETWORK)]
    );
}

#[test]
fn one_network_cannot_take_more_than_its_share() {
    use super::listener::{Sources, PER_NETWORK, PER_SOURCE};
    let sources = std::sync::Arc::new(Sources::default());
    let ip = |text: &str| text.parse::<std::net::IpAddr>().unwrap();
    // One address per connection, all in one /64: the network's limit is what refuses.
    let held: Vec<_> = (1..=PER_NETWORK).map(|n| sources.take(ip(&format!("2001:db8:0:1::{n}"))).expect("within the share")).collect();
    assert!(sources.take(ip("2001:db8:0:1::ff")).is_none(), "past the network's share");
    assert!(sources.take(ip("2001:db8:0:2::1")).is_some(), "another network is not held back");
    // Its address alone: the address limit refuses.
    let one: Vec<_> = (0..PER_SOURCE).map(|_| sources.take(ip("10.0.0.1")).unwrap()).collect();
    assert!(sources.take(ip("10.0.0.1")).is_none());
    drop((held, one));
    assert!(sources.take(ip("2001:db8:0:1::ff")).is_some() && sources.take(ip("10.0.0.1")).is_some(), "given back");
}

// ---- terminals -------------------------------------------------------------------------------

/// A terminal daemon that answers as `cascade-ptyd` does, for the ops a paired Mac may send, and
/// tells the test every request that reached it.
fn fake_daemon(path: &std::path::Path) -> tokio::sync::mpsc::UnboundedReceiver<Value> {
    use tokio::io::{AsyncBufReadExt, BufReader};
    let listener = tokio::net::UnixListener::bind(path).unwrap();
    let (heard, hears) = tokio::sync::mpsc::unbounded_channel();
    tokio::spawn(async move {
        while let Ok((stream, _)) = listener.accept().await {
            let heard = heard.clone();
            tokio::spawn(async move {
                let (read, mut write) = stream.into_split();
                let mut lines = BufReader::new(read).lines();
                while let Ok(Some(line)) = lines.next_line().await {
                    let request: Value = serde_json::from_str(&line).unwrap();
                    let _ = heard.send(request.clone());
                    // As the daemon does: a request without an id gets no answer.
                    if request.get("id").is_none() {
                        continue;
                    }
                    let ok = match request["op"].as_str().unwrap() {
                        "hello" => json!({ "protocol": 2, "eventScope": request["eventScope"] }),
                        "snapshotRead" => json!({"bytes": "Y29kZXg=".repeat(20000)}),
                        "list" => json!([
                            { "id": "pty1", "pairKey": "session-1", "paired": true },
                            { "id": "pty2", "pairKey": "shell:task:session-1:1", "paired": false },
                        ]),
                        _ => Value::Null,
                    };
                    let mut out = json!({ "id": request["id"], "ok": ok }).to_string();
                    if request["op"] == "attach" {
                        out.push('\n');
                        out.push_str(&json!({ "ev": "data", "id": "pty1", "bytes": "aGk=", "seq": 1 }).to_string());
                    }
                    out.push('\n');
                    if write.write_all(out.as_bytes()).await.is_err() {
                        return;
                    }
                }
            });
        }
    });
    hears
}

/// TLS keeps what the socket would not take until it is flushed or written to again. A snapshot
/// chunk is larger than a socket's buffer, and the paired Mac asks for the next only once it has
/// the whole of this one: left unflushed over a quiet terminal, both ends waited for ever.
#[tokio::test]
async fn a_terminal_answer_reaches_the_paired_mac_with_nothing_sent_after_it() {
    use tokio::io::{AsyncBufReadExt, BufReader, BufWriter};
    let dir = tempfile::tempdir().unwrap();
    let state = AppState::new(crate::Database::open(dir.path()).unwrap(), Some("test-host".into()));
    let (ours, theirs) = tokio::io::duplex(1 << 20);
    let (daemon, relayed) = tokio::net::UnixStream::pair().unwrap();
    // Holds what it is given until it is flushed, as TLS does past a full socket.
    let held = BufWriter::with_capacity(1 << 20, theirs);
    tokio::spawn(super::terminal::relay(state, held, relayed, false, std::future::pending()));

    let chunk = "A".repeat(174_764);
    let answer = chunk.clone();
    tokio::spawn(async move {
        let (read, mut write) = daemon.into_split();
        let mut lines = BufReader::new(read).lines();
        while let Ok(Some(line)) = lines.next_line().await {
            let request: Value = serde_json::from_str(&line).unwrap();
            if request["op"] == "snapshotRead" {
                let out = json!({ "id": request["id"], "ok": { "bytes": answer } });
                write.write_all(format!("{out}\n").as_bytes()).await.unwrap();
            }
        }
    });

    let (read, mut write) = tokio::io::split(ours);
    write.write_all(b"{\"id\":1,\"op\":\"snapshotRead\",\"token\":1,\"offset\":0}\n").await.unwrap();
    let mut lines = BufReader::new(read).lines();
    let line = tokio::time::timeout(Duration::from_secs(5), lines.next_line()).await.expect("the answer was held back").unwrap().unwrap();
    assert_eq!(serde_json::from_str::<Value>(&line).unwrap()["ok"]["bytes"], chunk);
}

#[tokio::test]
async fn the_app_types_into_a_peers_session_terminal_through_its_own_socket() {
    use tokio::io::{AsyncBufReadExt, BufReader};
    let (host_dir, client_dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let (host, _status, other, id) = paired(host_dir.path(), client_dir.path()).await;
    let session = crate::domain::Session { id: "session-1".into(), project_id: "p".into(), workspace: "/w".into(), worktree: "/w".into(), cli: "claude".into(), ..Default::default() };
    assert!(host.db.upsert_task(&session).await.unwrap());
    let daemon_dir = tempfile::tempdir().unwrap();
    let daemon = daemon_dir.path().join("d.sock");
    let mut heard = fake_daemon(&daemon);
    *host.remote.daemon.lock().unwrap() = Some(daemon);

    use axum::{body::Body, http::Request};
    use tower::ServiceExt;
    let router = crate::build_app(other.clone());
    let response = router.clone().oneshot(Request::post(format!("/api/remote/peers/{id}/terminal")).body(Body::empty()).unwrap()).await.unwrap();
    assert_eq!(response.status(), 200);
    let body = axum::body::to_bytes(response.into_body(), 1 << 16).await.unwrap();
    let socket: Value = serde_json::from_slice(&body).unwrap();
    let path = std::path::PathBuf::from(socket["socket"].as_str().unwrap());

    let stream = tokio::net::UnixStream::connect(&path).await.unwrap();
    let (read, mut write) = stream.into_split();
    let mut lines = BufReader::new(read).lines();
    let next = async |lines: &mut tokio::io::Lines<BufReader<tokio::net::unix::OwnedReadHalf>>| -> Value {
        let line = tokio::time::timeout(Duration::from_secs(5), lines.next_line()).await.unwrap().unwrap().unwrap();
        serde_json::from_str(&line).unwrap()
    };
    macro_rules! ask {
        ($request:expr) => {{
            write.write_all(format!("{}\n", $request).as_bytes()).await.unwrap();
            next(&mut lines).await
        }};
    }

    // The scope is narrowed whatever was asked.
    assert_eq!(ask!(json!({ "id": 1, "op": "hello", "eventScope": "all" }))["ok"]["eventScope"], "attached");
    // Only the session's own terminal is listed, and only it may be named.
    let listed = ask!(json!({ "id": 2, "op": "list" }));
    assert_eq!(listed["ok"], json!([{ "id": "pty1", "pairKey": "session-1", "paired": true }]));
    assert_eq!(ask!(json!({ "id": 3, "op": "attach", "term": "pty2" }))["err"], "not a session terminal of this Mac");
    assert_eq!(ask!(json!({ "id": 4, "op": "resize", "term": "pty1", "cols": 10, "rows": 5 }))["err"], "not allowed from another Mac");
    assert_eq!(ask!(json!({ "id": 5, "op": "create", "opts": {} }))["err"], "not allowed from another Mac");
    assert_eq!(ask!(json!({ "id": 6, "op": "attach", "term": "pty1" }))["ok"], Value::Null);
    let event = next(&mut lines).await;
    assert_eq!(event["ev"], "data");
    assert_eq!(ask!(json!({ "id": 7, "op": "write", "term": "pty1", "data": "ls\r" }))["ok"], Value::Null);

    // Cross the actual TLS bridge in both directions. The daemon sees a paste
    // byte for byte and the next small key does not wait on a batch.
    let paste = format!("\x1b[200~{}\x1b[201~", "line 一\r\n".repeat(1000));
    assert_eq!(ask!(json!({"id":8,"op":"write","term":"pty1","data":paste}))["ok"], Value::Null);
    assert_eq!(ask!(json!({"id":9,"op":"write","term":"pty1","data":"\t"}))["ok"], Value::Null);
    assert_eq!(ask!(json!({"id":10,"op":"snapshotRead","token":1}))["ok"]["bytes"], "Y29kZXg=".repeat(20000));

    // What reached the daemon: nothing it refused.
    let mut requests = Vec::new();
    while let Ok(request) = heard.try_recv() {
        requests.push(request);
    }
    // The relay's own narrowing hello first, wanting no answer and holding nothing up; then the
    // app's, held to the same.
    assert_eq!(requests[0], json!({ "op": "hello", "eventScope": "attached", "backpressure": false }));
    assert_eq!(requests[1]["backpressure"], false);
    let ops: Vec<&str> = requests.iter().map(|request| request["op"].as_str().unwrap()).collect();
    assert_eq!(ops, ["hello", "hello", "list", "attach", "write", "write", "write", "snapshotRead"]);
    assert_eq!(requests[5]["data"], paste);
    assert_eq!(requests[6]["data"], "\t");
    // The socket took its one connection and is gone.
    assert!(!path.exists());

    // Turning the listener off ends the terminal too.
    super::disable(&host).await.unwrap();
    let ended = tokio::time::timeout(Duration::from_secs(5), lines.next_line()).await.expect("the terminal stayed open");
    assert!(matches!(ended, Ok(None) | Err(_)), "{ended:?}");
}

#[tokio::test]
async fn a_host_without_a_terminal_daemon_says_so() {
    let (host_dir, client_dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let (_host, _status, other, id) = paired(host_dir.path(), client_dir.path()).await;
    let error = match links::terminal(&other, &id).await {
        Ok(_) => panic!("opened a terminal with no daemon"),
        Err(error) => error,
    };
    assert!(format!("{error:#}").contains("cannot open its terminals"), "{error:#}");
}

#[tokio::test]
async fn paired_reads_negotiate_gzip_and_bound_the_decoded_size() {
    use super::client;
    use http_body_util::BodyExt;
    use hyper::{header, Method};

    let dir = tempfile::tempdir().unwrap();
    let (state, status) = listening(dir.path()).await;
    let (_, token) = store::add_client(&state.db, "Phone").await.unwrap();
    let rows: serde_json::Map<_, _> = (0..100).map(|i| (format!("task-{i}"),
        json!({"said":format!("Read source file {i} and updated the tests"),"busy":false,"live":true,"cli":"codex","runId":format!("pty-{i}")}))).collect();
    state.remote.statuses.lock().unwrap().sessions = rows.clone();
    let expected = Value::Object(rows);
    let path = "/api/session-status";
    let pinned = || identity::pinned_client_config(status.fingerprint.as_deref().unwrap()).unwrap();
    let open = client::open(&address(&status), pinned(), Method::GET, path, Some(&token), None).await.unwrap();
    assert_eq!(open.response.headers()[header::CONTENT_ENCODING], "gzip");
    let compressed = open.response.into_body().collect().await.unwrap().to_bytes();
    let len = expected.to_string().len();
    eprintln!("100 tasks: {len} JSON bytes, {} gzip bytes", compressed.len());
    assert!(compressed.len() < len / 2);
    let read = |limit| { let addr = address(&status); let token = token.clone(); let tls = pinned();
        async move { client::request(&addr, tls, Method::GET, path, Some(&token), None, limit).await }
    };
    assert_eq!(read(len).await.unwrap().1, expected);
    assert!(read(len - 1).await.is_err());
    assert_eq!(call(&status, "GET", path, Some(&token), None).await.1, expected);
}

#[tokio::test]
async fn browser_frames_only_answer_the_requesting_device() {
    use axum::{body::Body, http::Request};
    use http_body_util::BodyExt;
    use tower::ServiceExt;

    let (host_dir, client_dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let (host, status, other, peer) = paired(host_dir.path(), client_dir.path()).await;
    let (phone, token) = store::add_client(&host.db, "Phone").await.unwrap();
    let session = crate::domain::Session { id: "s".into(), project_id: "p".into(), workspace: "/w".into(),
        worktree: "/wt".into(), ..Default::default() };
    assert!(host.db.upsert_task(&session).await.unwrap());
    let path = "/api/session-browser";
    let ask = |body| call(&status, "POST", path, Some(&token), Some(body));
    let stream = uuid::Uuid::new_v4().to_string();
    let body = json!({"task":"s","width":390,"height":700,"lowData":true,"stream":stream});
    assert_eq!(ask(json!({"task":"s","width":390,"height":700,"close":true})).await.0, 400);
    assert_eq!(call(&status, "POST", path, None, Some(body.clone())).await.0, 401);
    assert_eq!(ask(json!({"task":"s","width":65535,"height":700})).await.0, 400);
    assert_eq!(ask(json!({"task":"s","width":390,"height":700,"input":{"x":0.2,"y":0.5}})).await.0, 400);
    assert_eq!(ask(json!({"task":"missing","width":390,"height":700})).await.0, 404);
    // What is typed is words, or a key by its name.
    for stroke in [
        json!({"text":"x","key":"return"}), json!({}), json!({"text":""}), json!({"text":"\u{1b}[A"}), json!({"text":"x","held":["command"]}),
        json!({"key":"q"}), json!({"key":"power"}), json!({"key":"return","held":["fn"]}), json!({"key":"return","code":36}),
    ] {
        let mut typed = body.clone();
        (typed["tab"], typed["cursor"]) = (json!("one"), json!("c1"));
        typed["input"] = json!({"x":0.5,"y":0.5,"typed":[stroke]});
        assert!((400..500).contains(&ask(typed).await.0), "{stroke}");
    }
    for typed in [json!([]), json!(vec![json!({"text":"x"}); 65]), json!([{"text":"x".repeat(16 * 1024 + 1)}])] {
        let mut long = body.clone();
        (long["tab"], long["cursor"], long["input"]) = (json!("one"), json!("c1"), json!({"x":0.5,"y":0.5,"typed":typed}));
        assert_eq!(ask(long).await.0, 400);
    }
    for field in ["url", "viewer", "script"] {
        let mut injected = body.clone();
        injected[field] = json!("unexpected");
        assert_ne!(ask(injected).await.0, 200);
    }
    let mut events = host.events.subscribe();
    let router = crate::build_app(other);
    let proxy = |origin| router.clone().oneshot(Request::post(format!("/api/remote/peers/{peer}/session-browser"))
        .header("Content-Type", "application/json").header("Origin", origin)
        .body(Body::from(body.to_string())).unwrap());
    assert_eq!(proxy("https://example.com").await.unwrap().status(), 403);
    let pending = tokio::spawn(proxy("http://localhost"));
    let command = tokio::time::timeout(Duration::from_secs(2), events.recv()).await.unwrap().unwrap();
    assert_eq!(command["op"], "browser-frame");
    assert_eq!(command["args"]["width"], 390);
    assert_eq!(command["args"]["lowData"], true);
    assert_eq!(command["args"]["stream"], stream);
    assert_ne!(command["args"]["viewer"], phone);
    let answer = |key: &Value| super::commands::done(&host, serde_json::from_value(
        json!({"key":key,"ok":true,"data":{"packet":"private"}})).unwrap());
    answer(&command["key"]);
    let response = pending.await.unwrap().unwrap();
    assert_eq!(response.status(), 200);
    let bytes = response.into_body().collect().await.unwrap().to_bytes();
    assert_eq!(serde_json::from_slice::<Value>(&bytes).unwrap()["packet"], "private");
    assert!(events.try_recv().is_err(), "no browser content on the event bus");
    // The next ones are the phone's, from the same address.
    pool::clear(Some(&peer));

    let mut typing = body.clone();
    (typing["tab"], typing["cursor"]) = (json!("one"), json!("c1"));
    let typed = json!({"x":0.5,"y":0.5,"scroll":null,"typed":[{"text":"h\u{e9}llo \u{4f60}\n"},{"key":"left","held":["shift","option"]},{"key":"c","held":["control"]}]});
    typing["input"] = typed.clone();
    let (sent, ()) = tokio::join!(ask(typing), async {
        let command = events.recv().await.unwrap();
        assert_eq!(command["args"]["input"], typed, "in order, and as typed");
        answer(&command["key"]);
    });
    assert_eq!(sent.0, 200);

    let request = ask(body.clone());
    let revoke = async {
        let command = events.recv().await.unwrap();
        assert_eq!(command["args"]["viewer"], phone);
        assert_eq!(ask(body.clone()).await.0, 429);
        assert!(super::revoke(&host, &phone).await.unwrap());
        answer(&command["key"]);
    };
    let (result, ()) = tokio::join!(request, revoke);
    assert_eq!(result.0, 401);
}

#[cfg(target_vendor = "apple")]
#[tokio::test]
async fn paired_stream_compresses_an_event_only_when_negotiated() {
    use super::client;
    use http_body_util::BodyExt;
    use hyper::Method;
    let dir = tempfile::tempdir().unwrap();
    let (state, status) = listening(dir.path()).await;
    let (_, token) = store::add_client(&state.db, "Phone").await.unwrap();
    let addr = address(&status);
    let pinned = || identity::pinned_client_config(status.fingerprint.as_deref().unwrap()).unwrap();
    for packed in [true, false] {
        let mut tls = pinned();
        if !packed { tls.alpn_protocols.clear(); }
        let mut stream = client::open(&addr, tls.clone(), Method::GET, "/api/stream", Some(&token), None).await.unwrap();
        assert_eq!(stream.packed, packed);
        let text = "Updated one file\n".repeat(500);
        let mut received = state.events.subscribe();
        let command = json!({"op":"folders", "args":{"text":text}});
        let (status, accepted) = client::request(&addr, tls, Method::POST, "/api/session-command",
            Some(&token), Some(&command), client::PAIRED_BODY).await.unwrap();
        assert_eq!(status, 202);
        let request = received.recv().await.unwrap();
        assert_eq!(request["args"], command["args"]);
        super::commands::done(&state, serde_json::from_value(json!({
            "key":accepted["key"],"ok":true,"data":{"text":text}
        })).unwrap());
        let mut parser = client::Sse::default();
        let mut wire = Vec::new();
        let event = tokio::time::timeout(Duration::from_secs(3), async {
            loop {
                let frame = stream.response.body_mut().frame().await.unwrap().unwrap().into_data().unwrap();
                wire.extend_from_slice(&frame);
                if let Some(item) = parser.events(&frame, packed).next() { break item.unwrap(); }
            }
        }).await.unwrap();
        assert_eq!(wire.windows(4).any(|w| w == b"lz4:"), packed);
        let event: Value = serde_json::from_str(&event).unwrap();
        assert_eq!(event["key"], accepted["key"]);
        assert_eq!(event["data"]["text"], text);
        assert!(event.get("client").is_none());
    }
}

#[cfg(target_vendor = "apple")]
#[tokio::test]
async fn invalid_or_oversized_compressed_posts_never_dispatch() {
    let dir = tempfile::tempdir().unwrap();
    let (state, status) = listening(dir.path()).await;
    let (_, token) = store::add_client(&state.db, "Phone").await.unwrap();
    let mut events = state.events.subscribe();
    let huge = json!({"op":"folders", "args":{"text":"A".repeat(super::compression::REQUEST_LIMIT)}});
    for body in [b"invalid gzip".to_vec(), super::compression::gzip(huge.to_string().as_bytes()).unwrap()] {
        let mut stream = connect(&status, status.fingerprint.as_deref().unwrap()).await.unwrap();
        let head = format!("POST /api/session-command HTTP/1.1\r\nHost: cascade\r\nAuthorization: Bearer {token}\r\nContent-Encoding: gzip\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n", body.len());
        stream.write_all(head.as_bytes()).await.unwrap();
        stream.write_all(&body).await.unwrap();
        let mut raw = Vec::new();
        stream.read_to_end(&mut raw).await.unwrap();
        assert!(raw.starts_with(b"HTTP/1.1 400"));
    }
    assert!(events.try_recv().is_err());
}

#[tokio::test]
async fn dictation_is_private_to_the_paired_request_and_bounded() {
    let dir = tempfile::tempdir().unwrap();
    let (state, status) = listening(dir.path()).await;
    let (id, token) = store::add_client(&state.db, "Phone").await.unwrap();
    let path = "/api/dictation";
    let frame = json!({"action":"audio", "audio":"AAA="});
    assert_eq!(call(&status, "POST", path, None, Some(frame.clone())).await.0, 401);
    assert_eq!(call(&status, "POST", path, Some(&token), Some(frame.clone())).await.0, 503);
    assert!(state.remote.dictation.set(Box::new(move |client, bytes, reply| {
        assert_eq!(client, id);
        let request = serde_json::from_slice::<Value>(bytes).unwrap();
        if request["compose"]["action"] == "commands" {
            let _ = reply.send(Ok(json!({"items":[]}).to_string()));
            return;
        }
        assert!(request["frame"]["audio"] == "AAA=" || request["input"]["target"]["run"] == "test"
            || request["delivery"]["id"] == "test" || request["chat"]["text"] == "hello" || request["file"]["name"] == "a.jpg");
        let _ = reply.send(Ok("partial".to_owned()));
    })).is_ok());
    assert_eq!(call(&status, "POST", path, Some(&token), Some(frame)).await, (200, json!({"ok":true,"once":true})));
    // The audio path never returns even an accidental transcript. Only
    // the input path reads one, and it too must authenticate each request.
    let input = json!({"target":{"run":"test"}});
    assert_eq!(call(&status, "POST", "/api/session-input", None, Some(input.clone())).await.0, 401);
    assert_eq!(call(&status, "POST", "/api/session-input", Some(&token), Some(input)).await, (200, json!({"text":"partial"})));
    let compose = json!({"action":"commands"});
    assert_eq!(call(&status, "POST", "/api/session-input/compose", None, Some(compose.clone())).await.0, 401);
    assert_eq!(call(&status, "POST", "/api/session-input/compose", Some(&token), Some(compose)).await, (200, json!({"items":[]})));
    let chat = json!({"target":{"run":"test"}, "text":"hello"});
    assert_eq!(call(&status, "POST", "/api/session-input/send", None, Some(chat.clone())).await.0, 401);
    assert_eq!(call(&status, "POST", "/api/session-input/send", Some(&token), Some(chat)).await, (200, json!(true)));
    let piece = json!({"name":"a.jpg", "offset":0, "data":"A".repeat(300_000)});
    assert_eq!(call(&status, "POST", "/api/session-input/file", None, Some(piece.clone())).await.0, 401);
    assert_eq!(call(&status, "POST", "/api/session-input/file", Some(&token), Some(piece)).await, (200, json!(true)));
    let send = "/api/dictation/send";
    let delivery = json!({"id":"test"});
    assert_eq!(call(&status, "POST", send, None, Some(delivery.clone())).await.0, 401);
    assert_eq!(call(&status, "POST", send, Some(&token), Some(delivery)).await, (200, json!(true)));
    let large = json!({"audio":"A".repeat(50_000)});
    assert_eq!(call(&status, "POST", path, Some(&token), Some(large)).await.0, 413);
}

#[tokio::test]
async fn a_paired_device_can_read_the_mac_model_but_cannot_start_speech() {
    let dir = tempfile::tempdir().unwrap();
    let (state, status) = listening(dir.path()).await;
    let (_, token) = store::add_client(&state.db, "Phone").await.unwrap();
    assert_eq!(call(&status, "POST", "/api/speech", Some(&token), Some(json!({}))).await.0, 404);
    let (code, reach) = call(&status, "GET", "/api/reach", Some(&token), None).await;
    assert!(code == 200 && (reach["model"].is_null() || reach["model"].as_str().is_some_and(|model| !model.is_empty())), "{reach}");
    println!("model: {}", reach["model"]);
}

// ---- direct connections ----------------------------------------------------------------------

/// What the phone does with an answer: dials it, and asks over the tunnel as over TLS.
async fn dialled(state: &AppState, status: &Status, token: &str) -> quinn::Connection {
    let fingerprint = status.fingerprint.as_deref().unwrap();
    let socket = punch::bind().unwrap();
    let mine = punch::gather(&socket, &[]).await.unwrap();
    let offer = punch::Offer::new(fingerprint, token, mine.candidates).unwrap();
    let theirs = tunnels::answer_by(state, offer, &[]).await.unwrap();
    punch::dial(socket, fingerprint, &theirs, false).await.unwrap()
}

async fn through(tunnel: &quinn::Connection, method: hyper::Method, path: &str, token: Option<&str>) -> anyhow::Result<u16> {
    let tls = identity::pinned_client_config("unused").unwrap();
    client::request(client::Route::Tunnel(tunnel.clone()), tls, method, path, token, None, client::PAIRED_BODY).await.map(|(status, _)| status.as_u16())
}

#[tokio::test]
async fn a_tunnel_serves_the_listeners_routes_and_no_pairing() {
    let dir = tempfile::tempdir().unwrap();
    let (state, status) = listening(dir.path()).await;
    let (_, token) = store::add_client(&state.db, "iPhone").await.unwrap();
    let tunnel = dialled(&state, &status, &token).await;
    assert!(punch::packed(&tunnel));

    assert_eq!(through(&tunnel, hyper::Method::GET, "/api/tasks", Some(&token)).await.unwrap(), 200);
    assert_eq!(through(&tunnel, hyper::Method::GET, "/api/tasks", None).await.unwrap(), 401);
    assert_eq!(through(&tunnel, hyper::Method::GET, "/api/config", Some(&token)).await.unwrap(), 404);
    // Pairing is the listener's alone, a window open or not.
    pairing::open(&state, "Mac").await.unwrap();
    assert_eq!(through(&tunnel, hyper::Method::POST, "/pair/start", None).await.unwrap(), 404);
}

#[tokio::test]
async fn a_tunnel_ends_with_its_client_and_with_the_listener() {
    let dir = tempfile::tempdir().unwrap();
    let (state, status) = listening(dir.path()).await;
    let (id, token) = store::add_client(&state.db, "iPhone").await.unwrap();
    let (_, other) = store::add_client(&state.db, "iPad").await.unwrap();
    let (first, second) = (dialled(&state, &status, &token).await, dialled(&state, &status, &other).await);

    super::revoke(&state, &id).await.unwrap();
    tokio::time::timeout(Duration::from_secs(3), first.closed()).await.expect("revoked");
    assert_eq!(through(&second, hyper::Method::GET, "/api/tasks", Some(&other)).await.unwrap(), 200);
    super::disable(&state).await.unwrap();
    tokio::time::timeout(Duration::from_secs(3), second.closed()).await.expect("turned off");
}

#[tokio::test]
async fn a_device_gone_without_a_word_is_not_looking_and_keeps_its_tunnel() {
    let dir = tempfile::tempdir().unwrap();
    let (state, status) = listening(dir.path()).await;
    let (id, token) = store::add_client(&state.db, "iPhone").await.unwrap();
    // The device is a runtime of its own: with its one thread held it says nothing more, not even that it goes.
    let phone = tokio::runtime::Builder::new_multi_thread().worker_threads(1).enable_all().build().unwrap();
    let host = status.fingerprint.clone().unwrap();
    let socket = punch::bind().unwrap();
    let offer = punch::Offer::new(&host, &token, punch::gather(&socket, &[]).await.unwrap().candidates).unwrap();
    let theirs = tunnels::answer_by(&state, offer, &[]).await.unwrap();
    let (made, tunnel) = tokio::sync::oneshot::channel();
    let shown = token.clone();
    phone.spawn(async move {
        let tunnel = punch::dial(socket, &host, &theirs, false).await.unwrap();
        let _ = made.send(tunnel.clone());
        let _ = through(&tunnel, hyper::Method::GET, "/api/stream?changes=true", Some(&shown)).await;
    });
    let until = |wanted: bool| {
        let (state, id) = (state.clone(), id.clone());
        async move {
            tokio::time::timeout(Duration::from_secs(6), async {
                while state.remote.listening(&id) != wanted {
                    tokio::time::sleep(Duration::from_millis(20)).await;
                }
            }).await
        }
    };
    until(true).await.expect("it looks");
    tokio::time::sleep(Duration::from_secs(2)).await;
    assert!(state.remote.listening(&id), "still there, with nothing to say");
    let (wake, held) = std::sync::mpsc::channel::<()>();
    phone.spawn(async move { held.recv() });
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert!(state.remote.listening(&id), "it said that it goes");
    until(false).await.expect("it is away");
    drop(wake);
    assert_eq!(through(&tunnel.await.unwrap(), hyper::Method::GET, "/api/tasks", Some(&token)).await.unwrap(), 200, "back, it goes on");
    phone.shutdown_background();
}

#[tokio::test]
async fn only_a_paired_devices_offer_is_answered_and_once() {
    let dir = tempfile::tempdir().unwrap();
    let (state, status) = listening(dir.path()).await;
    let (_, token) = store::add_client(&state.db, "iPhone").await.unwrap();
    let host = status.fingerprint.as_deref().unwrap();
    let stranger = punch::Offer::new(host, "made up", vec![]).unwrap();
    assert!(tunnels::answer_by(&state, stranger, &[]).await.is_err());
    let elsewhere = punch::Offer::new("another Mac", &token, vec![]).unwrap();
    assert!(tunnels::answer_by(&state, elsewhere, &[]).await.is_err());

    let offer = punch::Offer::new(host, &token, vec![]).unwrap();
    assert!(!tunnels::answer_by(&state, offer.clone(), &[]).await.unwrap().is_empty());
    assert!(tunnels::answer_by(&state, offer, &[]).await.is_err(), "answered twice");

    super::disable(&state).await.unwrap();
    let late = punch::Offer::new(host, &token, vec![]).unwrap();
    assert!(tunnels::answer_by(&state, late, &[]).await.is_err(), "remote access is off");
}

#[tokio::test]
async fn a_tunnel_pins_the_macs_certificate() {
    let dir = tempfile::tempdir().unwrap();
    let (state, status) = listening(dir.path()).await;
    let (_, token) = store::add_client(&state.db, "iPhone").await.unwrap();
    let offer = punch::Offer::new(status.fingerprint.as_deref().unwrap(), &token, vec![]).unwrap();
    let theirs = tunnels::answer_by(&state, offer, &[]).await.unwrap();
    let other = identity::Identity::generate(None).unwrap().fingerprint();
    let refused = tokio::time::timeout(Duration::from_secs(20), punch::dial(punch::bind().unwrap(), &other, &theirs, false)).await.unwrap();
    assert!(refused.is_err());
}

#[tokio::test]
async fn turned_off_every_tunnel_ends_and_no_offer_is_answered() {
    let dir = tempfile::tempdir().unwrap();
    let (state, status) = listening(dir.path()).await;
    let (_, token) = store::add_client(&state.db, "iPhone").await.unwrap();
    let tunnel = dialled(&state, &status, &token).await;
    assert_eq!(through(&tunnel, hyper::Method::GET, "/api/tasks", Some(&token)).await.unwrap(), 200);
    tunnels::allow(&state, false);
    tokio::time::timeout(Duration::from_secs(2), tunnel.closed()).await.expect("ended");
    let offer = || punch::Offer::new(status.fingerprint.as_deref().unwrap(), &token, vec![]).unwrap();
    assert!(tunnels::answer_by(&state, offer(), &[]).await.is_err());
    assert_eq!(call(&status, "GET", "/api/tasks", Some(&token), None).await.0, 200, "the local network is not touched");
    tunnels::allow(&state, true);
    assert!(tunnels::answer_by(&state, offer(), &[]).await.is_ok());
}

#[tokio::test]
async fn a_devices_offers_never_use_up_the_others_tunnels() {
    let dir = tempfile::tempdir().unwrap();
    let (state, status) = listening(dir.path()).await;
    let (_, token) = store::add_client(&state.db, "iPhone").await.unwrap();
    let invited = invitations::make(&state).await.unwrap();
    let first = dialled(&state, &status, &invited.token).await;
    for _ in 0..12 {
        let offer = punch::Offer::new(status.fingerprint.as_deref().unwrap(), &invited.token, vec![]).unwrap();
        tunnels::answer_by(&state, offer, &[]).await.unwrap();
    }
    tokio::time::timeout(Duration::from_secs(2), first.closed()).await.expect("replaced");
    let tunnel = dialled(&state, &status, &token).await;
    assert_eq!(through(&tunnel, hyper::Method::GET, "/api/tasks", Some(&token)).await.unwrap(), 200);
}

#[tokio::test]
async fn with_every_tunnel_taken_a_device_that_comes_again_is_answered() {
    let dir = tempfile::tempdir().unwrap();
    let (state, status) = listening(dir.path()).await;
    let host = status.fingerprint.as_deref().unwrap();
    let mut tokens = Vec::new();
    for at in 0..9 {
        tokens.push(store::add_client(&state.db, &format!("iPhone {at}")).await.unwrap().1);
    }
    let ask = async |token: &str| tunnels::answer_by(&state, punch::Offer::new(host, token, vec![]).unwrap(), &[]).await;
    for token in &tokens[..8] {
        ask(token).await.unwrap();
    }
    assert!(ask(&tokens[8]).await.is_err(), "no more than eight");
    ask(&tokens[0]).await.expect("its own tunnel from before makes way");
}

#[test]
fn a_device_is_given_the_network_cards_addresses_first() {
    let found = [("bridge100", "192.168.64.1"), ("utun3", "10.8.0.2"), ("vmnet1", "172.16.1.1"), ("vmnet8", "172.16.8.1"), ("en7", "169.254.3.4"),
        ("en0", "192.168.1.20"), ("en1", "192.168.1.21"), ("en0", "2001:db8::1")];
    let offered = super::offered(found.iter().map(|(name, address)| (address.parse().unwrap(), (*name).to_owned())).collect());
    let offered: Vec<String> = offered.iter().map(ToString::to_string).collect();
    assert_eq!(offered, ["192.168.1.20", "192.168.1.21", "192.168.64.1", "10.8.0.2", "172.16.1.1"]);
}

#[tokio::test]
async fn a_stranger_on_a_tunnels_port_is_ended_and_ends_nothing() {
    let dir = tempfile::tempdir().unwrap();
    let (state, status) = listening(dir.path()).await;
    let (_, token) = store::add_client(&state.db, "iPhone").await.unwrap();
    let host = status.fingerprint.as_deref().unwrap();
    // One of the device's addresses, to see what this Mac sends there.
    let address = tokio::net::UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let offer = punch::Offer::new(host, &token, vec![address.local_addr().unwrap()]).unwrap();
    let theirs = tunnels::answer_by(&state, offer, &[]).await.unwrap();
    // One comes and goes, one stays without a token; neither is taken for the device.
    let gone = punch::dial(punch::bind().unwrap(), host, &theirs, false).await.unwrap();
    gone.close(0u32.into(), b"");
    let stranger = punch::dial(punch::bind().unwrap(), host, &theirs, false).await.unwrap();
    assert_eq!(through(&stranger, hyper::Method::GET, "/api/tasks", Some("made up")).await.unwrap(), 401);
    let device = punch::dial(punch::bind().unwrap(), host, &theirs, false).await.unwrap();
    assert_eq!(through(&device, hyper::Method::GET, "/api/tasks", Some(&token)).await.unwrap(), 200);
    tokio::time::timeout(Duration::from_secs(5), stranger.closed()).await.expect("no token, no connection");
    assert_eq!(through(&device, hyper::Method::GET, "/api/tasks", Some(&token)).await.unwrap(), 200);

    let mut byte = [0; 1];
    while address.try_recv_from(&mut byte).is_ok() {}
    assert!(tokio::time::timeout(Duration::from_millis(700), address.recv_from(&mut byte)).await.is_err(), "nothing is sent once it came");
}

#[tokio::test]
async fn a_device_that_pairs_again_is_met_where_it_was_invited() {
    let dir = tempfile::tempdir().unwrap();
    let (state, status) = listening(dir.path()).await;
    let made = invitations::make(&state).await.unwrap();
    store::accept_invitation(&state.db, &made.id, "iPhone").await.unwrap().unwrap();
    let mut old = made.id.clone();
    for _ in 0..2 {
        let (id, token) = store::add_client(&state.db, "iPhone").await.unwrap();
        super::replace(&state, id.clone(), old);
        assert_eq!(call(&status, "GET", "/api/tasks", Some(&token), None).await.0, 200);
        let clients = store::clients(&state.db).await.unwrap();
        assert_eq!(clients.iter().map(|client| (client.id.as_str(), client.place.as_str())).collect::<Vec<_>>(), [(id.as_str(), made.id.as_str())]);
        old = id;
    }
    // Invited anew, it is met at the new place.
    let again = invitations::make(&state).await.unwrap();
    let token = store::accept_invitation(&state.db, &again.id, "iPhone").await.unwrap().unwrap();
    super::replace(&state, again.id.clone(), old);
    assert_eq!(call(&status, "GET", "/api/tasks", Some(&token), None).await.0, 200);
    let clients = store::clients(&state.db).await.unwrap();
    assert_eq!(clients.iter().map(|client| (&client.id, &client.place)).collect::<Vec<_>>(), [(&again.id, &again.id)]);
}

// ---- pairing by a link and by invitation -------------------------------------------------------------------------

/// A pairing link's fields, as the iPhone app reads them.
fn read_link(link: &str) -> std::collections::HashMap<String, String> {
    let link = url::Url::parse(link).unwrap();
    assert_eq!((link.scheme(), link.host_str()), ("cascade-pair", Some("mac")));
    assert!(!link.query().unwrap().contains('+'), "a space is %20, which every reader takes");
    link.query_pairs().into_owned().collect()
}

#[tokio::test]
async fn the_sheets_qr_code_lets_its_reader_in_once() {
    let dir = tempfile::tempdir().unwrap();
    let (state, status) = listening(dir.path()).await;
    let (old, held) = store::add_client(&state.db, "iPhone").await.unwrap();
    let link = read_link(&pairing::open(&state, "Studio Mac").await.unwrap().link);
    assert_eq!((link["name"].as_str(), Some(&link["id"])), ("Studio Mac", status.fingerprint.as_ref()));
    assert!(link["at"].ends_with(&format!(":{}", status.port.unwrap())));

    assert_eq!(call(&status, "POST", "/pair/request", Some("made up"), Some(json!({}))).await.0, 403);
    let asked = json!({ "label": "iPhone", "replaces": held });
    let (code, given) = call(&status, "POST", "/pair/request", Some(&link["token"]), Some(asked.clone())).await;
    assert_eq!(code, 200);
    assert_eq!(call(&status, "GET", "/api/tasks", given["token"].as_str(), None).await.0, 200);
    assert!(!store::client_exists(&state.db, &old).await.unwrap(), "paired again, it is listed once");
    assert!(!pairing::window(&state).open);
    assert_eq!(call(&status, "POST", "/pair/request", Some(&link["token"]), Some(asked)).await.0, 403, "used up");

    let link = read_link(&pairing::open(&state, "Mac").await.unwrap().link);
    pairing::close(&state);
    assert_eq!(call(&status, "POST", "/pair/request", Some(&link["token"]), Some(json!({}))).await.0, 403, "the sheet was closed");
}

async fn ask(tunnel: &quinn::Connection, token: &str, asker: &str) -> anyhow::Result<(u16, Value)> {
    let tls = identity::pinned_client_config("unused").unwrap();
    let body = json!({ "label": format!("{asker}’s iPhone"), "asker": asker });
    let route = client::Route::Tunnel(tunnel.clone());
    client::request(route, tls, hyper::Method::POST, "/pair/request", Some(token), Some(&body), client::PAIRING_BODY).await.map(|(status, value)| (status.as_u16(), value))
}

#[tokio::test]
async fn an_invited_device_gets_nothing_until_it_is_allowed() {
    let dir = tempfile::tempdir().unwrap();
    let (state, status) = listening(dir.path()).await;
    let made = invitations::make(&state).await.unwrap();
    assert!(invitations::answer(&state, &made.id, "Sam", true).await.is_err(), "nobody asks: a yes is not kept");
    let tunnel = dialled(&state, &status, &made.token).await;
    assert_eq!(through(&tunnel, hyper::Method::GET, "/api/tasks", Some(&made.token)).await.unwrap(), 401);
    assert_eq!(through(&tunnel, hyper::Method::POST, "/pair/start", None).await.unwrap(), 404);
    assert_eq!(ask(&tunnel, "made up", "Sam").await.unwrap().0, 403);

    assert_eq!(ask(&tunnel, &made.token, "Sam").await.unwrap(), (202, json!({ "waiting": true })));
    // Another device that has the token too.
    assert_eq!(ask(&tunnel, &made.token, "Eve").await.unwrap().0, 202);
    let shown = invitations::list(&state).await.unwrap().remove(0);
    assert_eq!((shown.asking.as_deref(), shown.asker.as_deref()), (Some("Sam’s iPhone"), Some("Sam")));
    assert!(invitations::answer(&state, &made.id, "Eve", true).await.is_err(), "a yes about one that has gone is not another's");
    assert!(store::clients(&state.db).await.unwrap().is_empty());
    invitations::answer(&state, &made.id, "Sam", true).await.unwrap();
    assert_eq!(ask(&tunnel, &made.token, "Eve").await.unwrap().0, 202, "the yes was for the device that was shown");
    let (code, given) = ask(&tunnel, &made.token, "Sam").await.unwrap();
    let token = given["token"].as_str().unwrap();
    assert!(code == 200 && token != made.token);

    // The same tunnel now serves it, as the client of the invitation's id, which is used up.
    assert_eq!(through(&tunnel, hyper::Method::GET, "/api/tasks", Some(token)).await.unwrap(), 200);
    assert_eq!(store::clients(&state.db).await.unwrap()[0].id, made.id);
    assert!(invitations::list(&state).await.unwrap().is_empty());
    assert_eq!(ask(&tunnel, &made.token, "Sam").await.unwrap().0, 403);
    let again = punch::Offer::new(status.fingerprint.as_deref().unwrap(), &made.token, vec![]).unwrap();
    assert!(tunnels::answer_by(&state, again, &[]).await.is_err());
    super::revoke(&state, &made.id).await.unwrap();
    tokio::time::timeout(Duration::from_secs(3), tunnel.closed()).await.expect("revoked");
}

#[tokio::test]
async fn a_refused_or_expired_invitation_is_worth_nothing() {
    let dir = tempfile::tempdir().unwrap();
    let (state, status) = listening(dir.path()).await;
    let made = invitations::make(&state).await.unwrap();
    let tunnel = dialled(&state, &status, &made.token).await;
    let (asked, refused) = tokio::join!(ask(&tunnel, &made.token, "Sam"), async {
        tokio::time::sleep(Duration::from_millis(50)).await;
        invitations::answer(&state, &made.id, "Sam", false).await
    });
    refused.unwrap();
    assert_eq!(asked.unwrap().0, 403);
    tokio::time::timeout(Duration::from_secs(4), tunnel.closed()).await.expect("its tunnel goes too");
    assert!(store::clients(&state.db).await.unwrap().is_empty());

    let (_, token) = store::add_invitation(&state.db, chrono::Utc::now().timestamp() - 1).await.unwrap();
    let late = punch::Offer::new(status.fingerprint.as_deref().unwrap(), &token, vec![]).unwrap();
    assert!(tunnels::answer_by(&state, late, &[]).await.is_err());
}

// ---- notifications and the log ------------------------------------------------------------------

async fn until<F: std::future::Future<Output = bool>>(mut done: impl FnMut() -> F) {
    tokio::time::timeout(Duration::from_secs(8), async {
        while !done().await {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .expect("it never came about");
}

#[tokio::test]
async fn a_device_that_is_not_looking_has_the_app_tell_it() {
    let dir = tempfile::tempdir().unwrap();
    let (state, status) = listening(dir.path()).await;
    let (id, token) = store::add_client(&state.db, "iPhone").await.unwrap();
    let mut events = state.events.subscribe();
    let mut told = move || {
        let mut told = Vec::new();
        while let Ok(event) = events.try_recv() {
            let event: Value = event;
            if event["type"] == "remote-news" {
                told.push(event);
            }
        }
        told
    };
    let report = async |sessions: Value| {
        let body = serde_json::from_value(json!({ "sessions": sessions })).unwrap();
        let _ = super::routes::set_session_status(axum::extract::State(state.clone()), Default::default(), axum::Json(body)).await.unwrap();
    };
    let settle = || tokio::time::sleep(Duration::from_millis(400));
    report(json!({ "s1": { "busy": true } })).await;
    report(json!({ "s1": { "busy": true, "needsInput": true } })).await;
    settle().await;
    assert!(told().is_empty(), "no device wants any");
    assert_eq!(call(&status, "POST", "/api/notifications", Some(&token), Some(json!({ "wanted": true }))).await.0, 200);

    // Looking: its stream is open.
    let tls = identity::pinned_client_config(status.fingerprint.as_deref().unwrap()).unwrap();
    let address = format!("127.0.0.1:{}", status.port.unwrap());
    let open = client::open(&address, tls, hyper::Method::GET, "/api/stream?changes=true", Some(&token), None).await.unwrap();
    report(json!({ "s1": { "busy": true } })).await;
    report(json!({ "s1": { "busy": true, "needsInput": true } })).await;
    settle().await;
    assert!(told().is_empty());
    drop(open);
    until(|| async { !state.remote.listening(&id) }).await;

    // Answered at the Mac before it was told: nothing to say.
    report(json!({ "s1": { "busy": true } })).await;
    report(json!({ "s1": { "busy": true, "needsInput": true } })).await;
    report(json!({ "s1": { "busy": true } })).await;
    settle().await;
    assert!(told().is_empty());
    // Asked, answered and asked again at once: told once.
    report(json!({ "s1": { "busy": true, "needsInput": true } })).await;
    report(json!({ "s1": { "busy": true } })).await;
    report(json!({ "s1": { "busy": true, "needsInput": true } })).await;
    settle().await;
    assert_eq!(told().len(), 1);
    report(json!({ "s1": { "done": true, "completionId": "t1" } })).await;
    settle().await;
    assert_eq!(told(), [json!({ "type": "remote-news", "task": "s1", "asks": false, "places": [id] })]);

    // Settings → Notifications' kinds: a finished turn turned off, a question still told.
    let config = json!({ super::news::DONE: "false" });
    state.db.set_config(config.as_object().unwrap()).await.unwrap();
    report(json!({ "s1": { "done": true, "completionId": "t2" } })).await;
    settle().await;
    assert!(told().is_empty(), "finished turns are off");
    report(json!({ "s1": { "busy": true, "needsInput": true } })).await;
    settle().await;
    assert_eq!(told().len(), 1, "questions are still on");
    let config = json!({ super::news::DONE: "true" });
    state.db.set_config(config.as_object().unwrap()).await.unwrap();

    // The Mac's switch for the device is the device's own: either turns it off.
    let clients = super::store::clients(&state.db).await.unwrap();
    assert!(clients.iter().any(|client| client.id == id && client.notified));
    let headers = axum::http::HeaderMap::new();
    let off = super::routes::NotifiedBody::off();
    let _ = super::routes::notify_client(axum::extract::State(state.clone()), headers.clone(), axum::extract::Path(id.clone()), axum::Json(off)).await.unwrap();
    assert!(super::store::clients(&state.db).await.unwrap().iter().all(|client| !client.notified));
    report(json!({ "s1": { "done": true, "completionId": "t3" } })).await;
    settle().await;
    assert!(told().is_empty(), "turned off at the Mac");
    let missing = super::routes::notify_client(axum::extract::State(state.clone()), headers, axum::extract::Path("nobody".into()), axum::Json(super::routes::NotifiedBody::off())).await;
    assert!(missing.is_err(), "only a paired device");

    assert_eq!(call(&status, "POST", "/api/notifications", Some(&token), Some(json!({ "wanted": true }))).await.0, 200);
    assert!(super::store::clients(&state.db).await.unwrap().iter().any(|client| client.id == id && client.notified), "and back on from the device");
    assert_eq!(call(&status, "POST", "/api/notifications", Some(&token), Some(json!({ "wanted": false }))).await.0, 200);
    report(json!({ "s1": { "done": true, "completionId": "t4" } })).await;
    settle().await;
    assert!(told().is_empty());
}

#[tokio::test]
async fn a_devices_lost_connections_are_kept_in_the_log() {
    let dir = tempfile::tempdir().unwrap();
    let (state, status) = listening(dir.path()).await;
    let (_, token) = store::add_client(&state.db, "iPhone").await.unwrap();
    let drops = json!({ "drops": [{ "at": 1_766_000_000, "road": "direct", "seconds": 90, "why": "x".repeat(1000) }] });
    assert_eq!(call(&status, "POST", "/api/drops", None, Some(drops.clone())).await.0, 401);
    assert_eq!(call(&status, "POST", "/api/drops", Some(&token), Some(drops)).await.0, 200);
    until(|| async {
        let logged = serde_json::to_string(&state.db.query_logs(Some("remote"), None, 20).await.unwrap()).unwrap();
        logged.contains("client_dropped") && !logged.contains(&"x".repeat(301))
    })
    .await;
}

#[tokio::test]
async fn every_route_a_device_posts_to_takes_a_packed_body() {
    use super::client;
    let dir = tempfile::tempdir().unwrap();
    let (state, status) = listening(dir.path()).await;
    let (_, token) = store::add_client(&state.db, "iPhone").await.unwrap();
    assert!(state.remote.dictation.set(Box::new(|_, _, reply| drop(reply.send(Ok("heard".to_owned()))))).is_ok());
    let long = "a".repeat(2000);
    let lost: Vec<_> = (0..35).map(|at| json!({ "at": 1_766_000_000 + at, "road": "direct", "seconds": at, "why": "timed out" })).collect();
    for (path, body) in [
        ("/api/drops", json!({ "drops": lost })),
        ("/api/notifications", json!({ "wanted": true, "more": long })),
        ("/api/session-input", json!({ "text": long })),
        ("/api/dictation/send", json!({ "line": long })),
        ("/api/dictation", json!({ "audio": long })),
    ] {
        let tls = identity::pinned_client_config(status.fingerprint.as_deref().unwrap()).unwrap();
        let (code, answer) = client::request(&address(&status), tls, hyper::Method::POST, path, Some(&token), Some(&body), client::PAIRED_BODY).await.unwrap();
        assert_eq!(code, 200, "{path}: {answer}");
    }
    until(|| async {
        let logged = serde_json::to_string(&state.db.query_logs(Some("remote"), None, 100).await.unwrap()).unwrap();
        logged.matches("client_dropped").count() == 35
    })
    .await;
}

/// Against the real internet, by hand: `cargo test … what_this_network_allows -- --ignored --nocapture`.
#[tokio::test]
#[ignore = "asks real STUN servers and the router"]
async fn what_this_network_allows() {
    let socket = punch::bind().unwrap();
    let gathered = punch::gather(&socket, punch::STUN).await.unwrap();
    println!("servers {:?}\ncandidates {:?}", gathered.servers, gathered.candidates);
    let mapping = mapping::open(socket.local_addr().unwrap().port()).await;
    println!("forwarded {:?}", mapping.as_ref().map(|mapping| mapping.address));
    assert!(!gathered.servers.is_empty());
}

#[tokio::test]
async fn a_phone_is_told_what_an_agent_asks_and_answers_it() {
    let (host_dir, client_dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let (host, _status, other, id) = paired(host_dir.path(), client_dir.path()).await;
    let _app_listening = host.events.subscribe();
    let session = crate::domain::Session { id: "session-1".into(), project_id: "p".into(), workspace: "/w".into(), worktree: "/w".into(), cli: "claude".into(), ..Default::default() };
    assert!(host.db.upsert_task(&session).await.unwrap());
    host.remote.statuses.lock().unwrap().sessions.insert("session-1".into(), json!({ "live": true, "runId": "pty7" }));
    let hook = tokio::spawn(local(host.clone(), "/api/hooks/permission?cli=claude&runId=pty7", json!({ "tool_name": "Bash", "tool_input": { "command": "git push" } })));
    tokio::time::timeout(Duration::from_secs(5), async {
        while host.permissions.waiting("pty7").await.0.is_empty() { tokio::time::sleep(Duration::from_millis(10)).await; }
    }).await.expect("the hook's request was offered");
    let ask = async |method: Method, path: &str, body: Option<&Value>| links::forward(&other, &id, method, path, body).await.unwrap().unwrap();

    // Another Mac's app reads them by themselves, through its own backend.
    let router = crate::build_app(other.clone());
    let told = get(&router, &format!("/api/remote/peers/{id}/session-asks?task=session-1&wait=10")).await;
    assert_eq!((told.0, told.1["asks"][0]["request"]["detail"].as_str()), (200, Some("git push")));
    let waiting = { let (router, since) = (router.clone(), told.1["revision"].as_str().unwrap().to_owned()); let id = id.clone();
        tokio::spawn(async move { get(&router, &format!("/api/remote/peers/{id}/session-asks?task=session-1&since={since}&wait=10")).await }) };
    assert_eq!(get(&router, &format!("/api/remote/peers/{id}/session-asks?task=gone")).await.0, 404);

    let path = "/api/session-transcript?task=session-1&format=thread";
    assert!(ask(Method::GET, path, None).await.1.get("asks").is_none(), "a reader that cannot answer is told of none");
    let (code, read) = ask(Method::GET, &format!("{path}&asks=true"), None).await;
    let asked = &read["asks"][0];
    assert_eq!((code.as_u16(), asked["request"]["detail"].as_str(), asked["request"]["truncated"].as_bool()), (200, Some("git push"), Some(false)));
    let offer = asked["id"].as_str().unwrap();

    let answer = |task: &str, id: &str, choice: &str| json!({ "task": task, "id": id, "reply": { "choice": choice } });
    for (body, refused) in [(answer("gone", offer, "allow"), 404), (answer("session-1", "another", "allow"), 410), (answer("session-1", offer, "allow-always"), 403)] {
        assert_eq!(ask(Method::POST, "/api/session-answer", Some(&body)).await.0.as_u16(), refused, "{body}");
    }
    assert_eq!(ask(Method::POST, "/api/session-answer", Some(&answer("session-1", offer, "allow"))).await.0.as_u16(), 200);
    assert_eq!(hook.await.unwrap()["hookSpecificOutput"]["decision"]["behavior"], "allow");
    assert_eq!(ask(Method::POST, "/api/session-answer", Some(&answer("session-1", offer, "allow"))).await.0.as_u16(), 410, "once");
    assert_eq!(ask(Method::GET, &format!("{path}&asks=true"), None).await.1["asks"], json!([]));
    let over = tokio::time::timeout(Duration::from_secs(5), waiting).await.expect("told as it is answered").unwrap();
    assert_eq!(over, (200, json!({ "revision": "", "asks": [] })));
}

/// A screen that shows a session: `cascade_sync::Client` over the one route.
struct Screen {
    copy: cascade_sync::Client,
    /// A paired device's way in, or this Mac's own backend with none.
    device: Option<(String, String, String)>,
}

impl Screen {
    /// The answer to one held request, taken; and its size.
    async fn follow(&mut self, state: &AppState, wait: u64) -> (u16, usize) {
        use {base64::Engine, http_body_util::BodyExt, tower::ServiceExt};
        let path = format!("/api/session-sync?task=session-1&wait={wait}");
        let body = json!({ "have": base64::engine::general_purpose::STANDARD.encode(self.copy.have()) });
        let (code, bytes) = match &self.device {
            None => {
                let request = axum::http::Request::post(path).header("content-type", "application/json").body(axum::body::Body::from(body.to_string())).unwrap();
                let response = crate::build_app(state.clone()).oneshot(request).await.unwrap();
                (response.status().as_u16(), response.into_body().collect().await.unwrap().to_bytes().to_vec())
            }
            Some((address, fingerprint, token)) => {
                let tls = identity::pinned_client_config(fingerprint).unwrap();
                let answer = super::client::open(address.as_str(), tls, Method::POST, &path, Some(token), Some(&body)).await.unwrap();
                let packed = answer.response.headers().get("content-encoding").is_some();
                let (code, bytes) = (answer.response.status().as_u16(), answer.response.into_body().collect().await.unwrap().to_bytes().to_vec());
                (code, if packed { super::compression::inflate(&bytes, 1 << 24).unwrap() } else { bytes })
            }
        };
        if code == 200 {
            self.copy.take(&bytes).unwrap();
        }
        (code, bytes.len())
    }
}

#[tokio::test]
async fn a_prompt_answered_on_one_screen_goes_from_every_other() {
    let dir = tempfile::tempdir().unwrap();
    let (host, status) = listening(dir.path()).await;
    let (_, token) = store::add_client(&host.db, "iPhone").await.unwrap();
    let _app_listening = host.events.subscribe();
    let session = crate::domain::Session { id: "session-1".into(), project_id: "p".into(), workspace: "/w".into(), worktree: "/w".into(), cli: "claude".into(), ..Default::default() };
    let mut mac = Screen { copy: Default::default(), device: None };
    let mut phone = Screen { copy: Default::default(), device: Some((address(&status), status.fingerprint.clone().unwrap(), token)) };
    assert_eq!((mac.follow(&host, 0).await.0, phone.follow(&host, 0).await.0), (404, 404));
    assert!(host.db.upsert_task(&session).await.unwrap());
    host.remote.statuses.lock().unwrap().sessions.insert("session-1".into(), json!({ "live": true, "busy": true, "runId": "pty7" }));
    for screen in [&mut mac, &mut phone] {
        assert_eq!(screen.follow(&host, 0).await.0, 200);
        assert_eq!((&screen.copy.state()["agent"]["busy"], &screen.copy.state()["asks"]), (&json!(true), &json!([])));
        assert_eq!(screen.follow(&host, 0).await.0, 204, "nothing new");
    }

    // Both are held as the agent asks, and both are told.
    let ask = async {
        tokio::time::sleep(Duration::from_millis(150)).await;
        tokio::spawn(local(host.clone(), "/api/hooks/permission?cli=claude&runId=pty7", json!({ "tool_name": "Bash", "tool_input": { "command": "git push" } })))
    };
    let (hook, on_mac, on_phone) = tokio::join!(ask, mac.follow(&host, 5), phone.follow(&host, 5));
    assert_eq!((on_mac.0, on_phone.0), (200, 200));
    for screen in [&mac, &phone] {
        assert_eq!(screen.copy.state()["asks"][0]["request"]["detail"], "git push");
    }

    // Answered on one, it goes from both.
    let offer = mac.copy.state()["asks"][0]["id"].as_str().unwrap().to_owned();
    let answer = async { host.permissions.answer_from_afar("pty7", &offer, serde_json::from_value(json!({ "choice": "allow" })).unwrap()).await.is_ok() };
    let (answered, _, _) = tokio::join!(answer, mac.follow(&host, 5), phone.follow(&host, 5));
    assert!(answered);
    assert_eq!(hook.await.unwrap()["hookSpecificOutput"]["decision"]["behavior"], "allow");
    for screen in [&mut mac, &mut phone] {
        assert_eq!(screen.copy.state()["asks"], json!([]));
        assert_eq!(screen.follow(&host, 0).await.0, 204);
    }
    assert_eq!(mac.copy.state(), phone.copy.state());

    // The app starts again: a screen that has all of it is sent nothing, one that ends and opens its own file only the state.
    let kept = dir.path().join("chats/session-1.loro");
    assert!(kept.exists());
    let again = AppState { remote: std::sync::Arc::new(super::Remote::default()), ..host.clone() };
    again.remote.statuses.lock().unwrap().sessions.insert("session-1".into(), json!({ "live": true, "busy": true, "runId": "pty7" }));
    assert_eq!(mac.follow(&again, 0).await.0, 204);
    mac.copy = cascade_sync::Client::open(&mac.copy.save()).unwrap();
    assert_eq!((mac.copy.state(), mac.follow(&again, 0).await.0), (json!({}), 200));
    assert_eq!(mac.copy.state(), phone.copy.state());

    // Its file goes with the session.
    let gone = axum::http::Request::delete("/api/tasks?id=session-1").body(axum::body::Body::empty()).unwrap();
    assert!(tower::ServiceExt::oneshot(crate::build_app(again.clone()), gone).await.unwrap().status().is_success());
    assert!(!kept.exists());
    assert_eq!((mac.follow(&again, 0).await.0, kept.exists()), (404, false));
}

#[tokio::test]
async fn a_conversation_is_the_same_on_every_screen_as_it_is_written() {
    use std::io::Write;
    let (home, dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let app = AppState::new(crate::Database::open(dir.path()).unwrap(), None);
    let id = "5f0c0c52-0000-4000-8000-000000000001";
    let folder = home.path().join(".claude/projects/-w-sync");
    std::fs::create_dir_all(&folder).unwrap();
    let mut file = std::fs::File::create(folder.join(format!("{id}.jsonl"))).unwrap();
    let mut write = |line: Value| writeln!(file, "{line}").unwrap();
    let said = |id: String, role: &str, content: Value| json!({ "type": role, "uuid": id, "timestamp": "2026-12-29T10:00:00.000Z", "cwd": "/w/sync", "message": { "role": role, "model": "m", "content": content } });
    let mut kept = super::sync::Kept::new(None);
    let mut screens = [cascade_sync::Client::default(), cascade_sync::Client::default()];
    let mut sizes = Vec::new();
    for n in 0..200 {
        match n % 40 {
            0 => write(said(format!("u{n}"), "user", json!(format!("ask {n}")))),
            1 => write(said(format!("c{n}"), "assistant", json!([{ "type": "tool_use", "id": format!("t{n}"), "name": "Bash", "input": { "command": "ls" } }]))),
            2 => write(said(format!("r{n}"), "user", json!([{ "type": "tool_result", "tool_use_id": format!("t{}", n - 1), "content": "a file" }]))),
            _ => write(said(format!("a{n}"), "assistant", json!([{ "type": "text", "text": format!("step {n}") }]))),
        }
        let query = json!({ "cli": "claude", "worktree": "/w/sync", "session": id, "format": "thread", "threadId": "s", "since": kept.revision(), "last": 2, "lines": 200 });
        let read = crate::chat::transcript_thread_in(&app, serde_json::from_value(query).unwrap(), home.path().to_path_buf()).await;
        kept.show(read, json!({ "busy": true }));
        for (which, screen) in screens.iter_mut().enumerate() {
            // One is away now and then.
            if which == 0 || n % 30 == 29 || n == 199 {
                let answer = kept.owner().answer(&screen.have()).unwrap();
                if which == 0 { sizes.push(answer.len()) }
                screen.take(&answer).unwrap();
            }
        }
    }
    let log = screens[0].log();
    let log = log.as_array().unwrap();
    assert_eq!((log.len(), &log[49]["text"], &log[49]["of"]), (50, &json!("step 199"), &json!("message")));
    assert!(log.iter().any(|item| item["of"] == "activity"));
    assert_eq!((screens[0].log(), screens[0].state()), (screens[1].log(), screens[1].state()));
    assert_eq!(screens[0].state()["thread"]["earlier"], true);
    let steps: Vec<_> = log.iter().filter(|item| item["of"] == "activity").collect();
    assert!(steps.iter().all(|step| step["payload"]["status"] == "completed" && step["payload"]["data"].get("result").is_none()), "one row for each, and what it gave is not sent");
    sizes.sort();
    println!("an update: median {}, most {}", sizes[100], sizes[199]);
    assert!(sizes[100] < 1500 && sizes[199] < 8000, "a line is sent, and not the page: {} {}", sizes[100], sizes[199]);
}

/// A step under way as fifty lines come after it is told of when it ends.
#[test]
fn a_step_that_left_the_latest_page_is_told_as_it_ends() {
    let mut kept = super::sync::Kept::new(None);
    let mut screen = cascade_sync::Screen::default();
    let mut shown = |said: usize, kind: &str| {
        let messages: Vec<Value> = (0..said).map(|n| json!({ "id": format!("m{n}"), "createdAt": format!("2026-12-29T10:00:{n:02}.000Z") })).collect();
        let step = json!({ "id": "a", "kind": kind, "createdAt": "2026-12-29T09:59:00.000Z", "payload": { "data": { "toolCallId": "1" } } });
        kept.show(json!({ "revision": said.to_string(), "snapshot": { "thread": { "id": "t", "messages": messages, "activities": [step] } } }), json!({}));
        screen.take(&kept.owner().answer(&screen.have()).unwrap()).unwrap();
        screen.read(None)["snapshot"]["thread"]["activities"][0]["kind"].clone()
    };
    assert_eq!(shown(10, "tool.started"), "tool.started");
    assert_eq!(shown(55, "tool.started"), "tool.started");
    assert_eq!(shown(56, "tool.completed"), "tool.completed");
    assert_eq!(shown(57, "tool.completed"), "tool.completed");
}

/// On real ones of Claude's: `CASCADE_TRANSCRIPTS` names them, with `:` between. They are read, never written.
#[tokio::test]
#[ignore = "needs real transcripts"]
async fn real_conversations_come_as_they_are() {
    for real in std::env::var("CASCADE_TRANSCRIPTS").unwrap().split(':') {
        let (home, dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
        let app = AppState::new(crate::Database::open(dir.path()).unwrap(), None);
        let folder = home.path().join(".claude/projects/-w-sync");
        std::fs::create_dir_all(&folder).unwrap();
        let id = std::path::Path::new(real).file_stem().unwrap().to_str().unwrap();
        std::os::unix::fs::symlink(real, folder.join(format!("{id}.jsonl"))).unwrap();
        let query = json!({ "cli": "claude", "worktree": "/w/sync", "session": id, "format": "thread", "threadId": "s", "last": 2, "lines": 200 });
        let read = crate::chat::transcript_thread_in(&app, serde_json::from_value(query).unwrap(), home.path().to_path_buf()).await;
        let mut said: std::collections::HashMap<String, Value> = Default::default();
        for of in ["messages", "activities"] {
            for item in read["snapshot"]["thread"][of].as_array().unwrap() { said.insert(item["id"].to_string(), item.clone()); }
        }
        let mut kept = super::sync::Kept::new(None);
        kept.show(read.clone(), json!({}));
        let mut screen = cascade_sync::Client::default();
        let answer = kept.owner().answer(&screen.have()).unwrap();
        screen.take(&answer).unwrap();
        let log = screen.log();
        for item in log.as_array().unwrap() {
            let mut told = item.clone();
            told.as_object_mut().unwrap().remove("of");
            // A step is a short row, and what is in it is what the thread has.
            if let Some(call) = item["payload"]["data"]["toolCallId"].as_str().filter(|_| item["payload"]["data"]["more"] == true) {
                let opened = crate::chat::steps::step(read.clone(), call).unwrap();
                let last = said.get(&json!(format!("tool:{call}:completed")).to_string()).unwrap_or_else(|| &said[&json!(format!("tool:{call}:started")).to_string()]);
                assert_eq!((opened["data"].to_string(), &opened["status"]), (last["payload"]["data"].to_string(), &last["payload"]["status"]));
                assert_eq!(item["payload"]["status"], opened["status"]);
                assert!(item.to_string().len() < 2500, "{item}");
                continue;
            }
            let mut said = said[&item["id"].to_string()].clone();
            said.as_object_mut().unwrap().remove("sequence");
            // Field by field: the order of an item's own fields is nobody's, that of what is in them the agent's.
            assert_eq!(told.as_object().unwrap().len(), said.as_object().unwrap().len());
            for (field, value) in said.as_object().unwrap() { assert_eq!(told[field].to_string(), value.to_string(), "{field}"); }
        }
        let started = std::time::Instant::now();
        let saved = kept.owner().save();
        cascade_sync::file::write(&dir.path().join("kept"), &saved).unwrap();
        println!("kept in {:?}, {} KB", started.elapsed(), saved.len() / 1000);
        println!("{} items the same, {} KB as JSON, {} KB sent", log.as_array().unwrap().len(), log.to_string().len() / 1000, answer.len() / 1000);
    }
}

/// A conversation read back to its beginning while it is written: every item once, in order, and only the latest page kept after.
/// `lines` are the file's, of which some are there at first.
async fn read_back_while_it_grows(id: &str, lines: &[String], most: usize) {
    use std::io::Write;
    let (home, dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let app = AppState::new(crate::Database::open(dir.path()).unwrap(), None);
    let folder = home.path().join(".claude/projects/-w-sync");
    std::fs::create_dir_all(&folder).unwrap();
    let mut file = std::fs::File::create(folder.join(format!("{id}.jsonl"))).unwrap();
    let begin = lines.len() * 3 / 4;
    file.write_all((lines[..begin].join("\n") + "\n").as_bytes()).unwrap();
    let read = async |more: Value| {
        let mut query = json!({ "cli": "claude", "worktree": "/w/sync", "session": id, "format": "thread", "threadId": "s" });
        query.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
        crate::chat::transcript_thread_in(&app, serde_json::from_value(query).unwrap(), home.path().to_path_buf()).await
    };
    let (mut kept, mut screen) = (super::sync::Kept::new(None), cascade_sync::Client::default());
    let mut rest = lines[begin..].iter();
    let (mut pages, mut longest) = (0, 0);
    loop {
        kept.show(read(json!({ "last": 2, "lines": 200, "since": kept.revision() })).await, json!({}));
        if let Some(answer) = kept.owner().answer(&screen.have()) {
            assert!(!screen.take(&answer).unwrap().history, "it still joins");
        }
        screen.read_back();
        let Some(asked) = screen.older().map(str::to_owned).filter(|_| pages < most) else { break };
        // Some of it is written between the question and the last answer.
        for line in rest.by_ref().take(3) { writeln!(file, "{line}").unwrap(); }
        let started = std::time::Instant::now();
        let page = super::sync::older(read(json!({ "before": asked })).await);
        longest = longest.max(started.elapsed().as_millis());
        assert!(matches!(screen.take_page(&asked, page), cascade_sync::Page::Added(_)), "page {pages}");
        pages += 1;
    }
    for line in rest { writeln!(file, "{line}").unwrap(); kept.show(read(json!({ "last": 2, "lines": 200, "since": kept.revision() })).await, json!({}));
        if let Some(answer) = kept.owner().answer(&screen.have()) { screen.take(&answer).unwrap(); } }
    // Against the same file read back in one go, now that it is whole.
    let mut all: Vec<Value> = Vec::new();
    let mut steps = std::collections::HashMap::new();
    let mut before = String::new();
    loop {
        let page = read(json!({ "before": before })).await;
        for call in page["snapshot"]["thread"]["activities"].as_array().unwrap().iter().filter_map(|step| step["payload"]["data"]["toolCallId"].as_str()) {
            // Some of what an agent does names a call and is no step.
            if let Some(step) = crate::chat::steps::step(page.clone(), call) { steps.entry(call.to_owned()).or_insert(step.to_string()); }
        }
        let page = super::sync::older(page);
        all.splice(0..0, page["items"].as_array().unwrap().iter().cloned());
        if page["earlier"] != true || all.iter().any(|item| item["id"] == screen.items()[0]["id"]) { break }
        before = page["before"].as_str().unwrap().to_owned();
    }
    let names = |items: &[Value]| items.iter().map(|item| item["id"].as_str().unwrap().to_owned()).collect::<Vec<_>>();
    let (shown, all) = (names(&screen.items()), names(&all));
    let from = all.iter().position(|name| *name == shown[0]).unwrap();
    assert_eq!(shown, all[from..]);
    // Every step there opens, however far back it is, and is what its page has. (A whole thread has only its last ones.)
    let (mut opened, mut slowest) = (0, 0);
    for item in screen.items().iter().filter(|item| item["payload"]["data"]["more"] == true) {
        let call = item["payload"]["data"]["toolCallId"].as_str().unwrap();
        let started = std::time::Instant::now();
        let alone = read(json!({ "step": call })).await;
        slowest = slowest.max(started.elapsed().as_millis());
        assert_eq!(alone.to_string(), steps[call]);
        opened += 1;
    }
    println!("{opened} steps opened, the slowest in {slowest} ms");
    let size = json!(screen.items()).to_string().len();
    screen.show_latest();
    println!("{} items over {pages} pages, {} KB, the slowest page {longest} ms; {} at the end", shown.len(), size / 1000, screen.items().len());
    assert!(screen.items().len() <= 50);
}

#[tokio::test]
async fn a_long_conversation_is_read_back_while_it_grows() {
    let said = |id: String, role: &str, content: Value| json!({ "type": role, "uuid": id, "timestamp": "2026-12-29T10:00:00.000Z", "cwd": "/w/sync", "message": { "role": role, "model": "m", "content": content } }).to_string();
    let lines: Vec<String> = (0..700).map(|n| match n % 35 {
        0 => said(format!("u{n}"), "user", json!(format!("ask {n}"))),
        4 | 9 => said(format!("c{n}"), "assistant", json!([{ "type": "tool_use", "id": format!("t{n}"), "name": "Bash", "input": { "command": "ls" } }])),
        7 | 12 => said(format!("r{n}"), "user", json!([{ "type": "tool_result", "tool_use_id": format!("t{}", n - 3), "content": "a file" }])),
        _ => said(format!("a{n}"), "assistant", json!([{ "type": "text", "text": format!("step {n}") }])),
    }).collect();
    read_back_while_it_grows("5f0c0c52-0000-4000-8000-000000000002", &lines, usize::MAX).await;
}

/// `GET /api/session-chat`, as this app's own chat reads it.
async fn chat(state: &AppState, more: &str) -> Value {
    use tower::ServiceExt;
    let request = axum::http::Request::get(format!("/api/session-chat?task=session-1{more}")).body(axum::body::Body::empty()).unwrap();
    let response = crate::build_app(state.clone()).oneshot(request).await.unwrap();
    assert_eq!(response.status(), 200);
    serde_json::from_slice(&http_body_util::BodyExt::collect(response.into_body()).await.unwrap().to_bytes()).unwrap()
}

/// A session whose conversation is `lines`, on a home folder of its own, and its file.
async fn session_with(home: &std::path::Path, data: &std::path::Path, id: &str, lines: &[String]) -> (AppState, std::fs::File) {
    let app = AppState::new(crate::Database::open(data).unwrap(), None);
    let file = has_session(&app, home, id, lines).await;
    (app, file)
}

async fn has_session(app: &AppState, home: &std::path::Path, id: &str, lines: &[String]) -> std::fs::File {
    use std::io::Write;
    crate::agents::TEST_HOME.set(Some(home.to_path_buf()));
    let session = crate::domain::Session { id: "session-1".into(), project_id: "p".into(), workspace: "/w".into(), worktree: "/w/sync".into(), cli: "claude".into(), ..Default::default() };
    assert!(app.db.upsert_task(&session).await.unwrap());
    app.remote.statuses.lock().unwrap().sessions.insert("session-1".into(), json!({ "live": true, "busy": true, "conversation": id }));
    let folder = home.join(".claude/projects/-w-sync");
    std::fs::create_dir_all(&folder).unwrap();
    let mut file = std::fs::File::create(folder.join(format!("{id}.jsonl"))).unwrap();
    file.write_all((lines.join("\n") + "\n").as_bytes()).unwrap();
    file
}

/// Another Mac's session here is that Mac's own copy: what changed is sent, and what was shown is on screen before it is asked.
#[tokio::test]
async fn a_paired_macs_chat_is_kept_here_and_kept_up_with_it() {
    use std::io::Write;
    let (home, host_dir, client_dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let (host, status, other, id) = paired(host_dir.path(), client_dir.path()).await;
    let said = |n: usize| {
        let role = if n % 30 == 0 { "user" } else { "assistant" };
        json!({ "type": role, "uuid": format!("i{n}"), "timestamp": "2026-12-29T10:00:00.000Z", "cwd": "/w/sync", "message": { "role": role, "model": "m", "content": if n % 30 == 0 { json!(format!("said {n}")) } else { json!([{ "type": "text", "text": format!("said {n}") }]) } } }).to_string()
    };
    let mut file = has_session(&host, home.path(), "5f0c0c52-0000-4000-8000-000000000005", &(0..200).map(said).collect::<Vec<_>>()).await;
    let names = |read: &Value| read["snapshot"]["thread"]["messages"].as_array().unwrap_or_else(|| panic!("{read}")).iter().map(|item| item["text"].as_str().unwrap().to_owned()).collect::<Vec<_>>();
    let all = |from: usize, to: usize| (from..to).map(|n| format!("said {n}")).collect::<Vec<_>>();
    let path = format!("/api/remote/peers/{id}/session-chat?task=session-1");
    let router = crate::build_app(other.clone());

    let (code, first) = get(&router, &path).await;
    assert_eq!((code, names(&first), &first["partial"], &first["earlier"]), (200, all(150, 200), &json!(false), &json!(true)));
    let revision = first["revision"].as_str().unwrap();
    assert_eq!(get(&router, &format!("{path}&since={revision}")).await, (200, json!({ "revision": revision, "draft": null })));
    let (_, older) = get(&router, &format!("{path}&older=true")).await;
    assert_eq!(names(&older), all(100, 200));
    writeln!(file, "{}", said(200)).unwrap();
    let (_, grown) = get(&router, &format!("{path}&since={}", older["revision"].as_str().unwrap())).await;
    assert_eq!(names(&grown), all(100, 201));
    assert_eq!((&first["agent"]["asking"], &first["agent"]["profile"]["id"]), (&json!(false), &json!("claude")));

    // One that has it all waits there, and is told as it is written.
    let waits = format!("{path}&wait=10&since={}", grown["revision"].as_str().unwrap());
    let asked = std::time::Instant::now();
    let ((_, told), ()) = tokio::join!(get(&router, &waits), async {
        tokio::time::sleep(Duration::from_millis(600)).await;
        writeln!(file, "{}", said(201)).unwrap();
    });
    assert_eq!(names(&told), all(100, 202));
    assert!((Duration::from_millis(600)..Duration::from_secs(5)).contains(&asked.elapsed()), "{:?}", asked.elapsed());

    // What is written there is told as it changes, without the conversation again.
    let revision = told["revision"].as_str().unwrap();
    let draft = json!({ "run": "pty7", "text": "and the", "n": 5 });
    let waits = format!("{path}&wait=10&since={revision}");
    let ((_, told), ()) = tokio::join!(get(&router, &waits), async {
        tokio::time::sleep(Duration::from_millis(300)).await;
        host.remote.drafts.lock().unwrap().insert("session-1".into(), draft.clone());
    });
    assert_eq!(told, json!({ "revision": revision, "draft": draft }));

    // The app starts again, and that Mac is away: what was shown last is there at once, and that it cannot be asked is told next.
    let kept = client_dir.path().join(format!("chats/peers/{id}/session-1.loro"));
    assert!(kept.exists());
    super::disable(&host).await.unwrap();
    super::sync::forget_screens(&other);
    let (code, saved) = get(&router, &path).await;
    assert_eq!((code, names(&saved), &saved["partial"], &saved["agent"]), (200, all(152, 202), &json!(true), &Value::Null));
    assert_eq!((&saved["snapshot"]["thread"]["id"], &saved["draft"]), (&json!("transcript-session-1"), &Value::Null), "the chat view shows no thread without one");
    let since = format!("{path}&since={}", saved["revision"].as_str().unwrap());
    assert_eq!(get(&router, &since).await.0, 502);

    // It is back: the same conversation, now with how it stands there.
    assert_eq!(super::start(&host, std::net::Ipv4Addr::LOCALHOST.into()).await.unwrap().port, status.port);
    let (code, back) = get(&router, &since).await;
    assert_eq!((code, names(&back), &back["partial"], &back["snapshot"]["thread"]["id"]), (200, all(152, 202), &json!(false), &json!("transcript-session-1")));

    // Removed there, or that Mac unpaired: nothing of it stays here.
    host.db.delete_task("session-1").await.unwrap();
    assert_eq!(get(&router, &since).await.0, 404);
    assert!(!kept.exists());
    cascade_sync::file::write(&kept, b"left").unwrap();
    super::sync::forget_peer(&other, &id, Some(&["session-1"]));
    assert!(kept.exists());
    super::sync::forget_peer(&other, &id, None);
    assert!(!kept.parent().unwrap().exists());
}

#[tokio::test]
async fn this_macs_own_chat_is_a_screen_like_any_other() {
    use std::io::Write;
    let (home, dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let said = |id: String, role: &str, content: Value| json!({ "type": role, "uuid": id, "timestamp": "2026-12-29T10:00:00.000Z", "cwd": "/w/sync", "message": { "role": role, "model": "m", "content": content } }).to_string();
    // Turns longer than a page.
    let lines: Vec<String> = (0..400).map(|n| match n % 130 {
        0 => said(format!("u{n}"), "user", json!(format!("ask {n}"))),
        _ => said(format!("a{n}"), "assistant", json!([{ "type": "text", "text": format!("step {n}") }])),
    }).collect();
    let (app, mut file) = session_with(home.path(), dir.path(), "5f0c0c52-0000-4000-8000-000000000003", &lines).await;
    let id = "5f0c0c52-0000-4000-8000-000000000003";
    let names = |read: &Value| read["snapshot"]["thread"]["messages"].as_array().unwrap().iter().map(|item| item["text"].as_str().unwrap().to_owned()).collect::<Vec<_>>();
    let all: Vec<String> = (0..400).map(|n| format!("{} {n}", if n % 130 == 0 { "ask" } else { "step" })).collect();

    let first = chat(&app, "").await;
    assert_eq!((names(&first), &first["earlier"], &first["partial"]), (all[350..].to_vec(), &json!(true), &json!(false)));
    assert_eq!((&first["snapshot"]["thread"]["session"]["status"], &first["snapshot"]["thread"]["id"]), (&json!("running"), &json!("transcript-session-1")));
    let revision = first["revision"].as_str().unwrap().to_owned();
    assert_eq!(chat(&app, &format!("&since={revision}")).await, json!({ "revision": revision, "draft": null }));

    // Each time back to a message of the person's, however many pages that takes, and to the beginning.
    let mut last = first;
    for from in [260, 130, 0] {
        let read = chat(&app, "&older=true").await;
        let shown = names(&read);
        assert!(shown == all[400 - shown.len()..] && shown.len() >= 400 - from, "{} of {from}", shown.len());
        assert!(read["snapshot"]["snapshotSequence"].as_u64() > last["snapshot"]["snapshotSequence"].as_u64());
        assert_eq!(read["earlier"], json!(shown.len() < 400));
        last = read;
    }
    assert_eq!(names(&chat(&app, "&older=true").await), all, "there is no more");

    // What is written comes under all of it, a phone's look a moment before or not.
    writeln!(file, "{}", said("a400".into(), "assistant", json!([{ "type": "text", "text": "step 400" }]))).unwrap();
    let mut phone = Screen { copy: Default::default(), device: None };
    assert_eq!(phone.follow(&app, 0).await.0, 200);
    let grown = chat(&app, &format!("&since={}", last["revision"].as_str().unwrap())).await;
    assert_eq!((names(&grown).len(), names(&grown).pop().unwrap()), (401, "step 400".to_owned()));

    // Not looked at while the agent wrote pages more: nothing goes from it, and nothing is missing between.
    let all: Vec<String> = (0..1000).map(|n| format!("{} {n}", if n < 400 && n % 130 == 0 { "ask" } else { "step" })).collect();
    for n in 401..1000 {
        writeln!(file, "{}", said(format!("a{n}"), "assistant", json!([{ "type": "text", "text": format!("step {n}") }]))).unwrap();
    }
    assert_eq!(names(&chat(&app, "").await), all);
    // Nor in one that was not read to its beginning, which goes on from where it was.
    app.remote.sessions.forget(dir.path(), "session-1").await;
    chat(&app, "").await;
    for n in 1000..1300 {
        writeln!(file, "{}", said(format!("a{n}"), "assistant", json!([{ "type": "text", "text": format!("step {n}") }]))).unwrap();
    }
    let read = chat(&app, "").await;
    assert_eq!((names(&read).len(), names(&read)[0].as_str(), &read["earlier"]), (350, "step 950", &json!(true)));
    // What slid by as it was watched is no page: older ones come all the same, however many are here already.
    for n in 1300..1900 {
        writeln!(file, "{}", said(format!("a{n}"), "assistant", json!([{ "type": "text", "text": format!("step {n}") }]))).unwrap();
        if n % 40 == 0 {
            chat(&app, "").await;
        }
    }
    let read = chat(&app, "&older=true").await;
    assert!(names(&read).len() > 950 && names(&read).last().unwrap() == "step 1899", "{}", names(&read).len());

    // A prompt is no paired device's for being read here.
    app.remote.statuses.lock().unwrap().sessions.insert("session-1".into(), json!({ "live": true, "runId": "run", "conversation": id }));
    chat(&app, "").await;
    assert!(!app.permissions.looked("run").await);
    assert_eq!(phone.follow(&app, 0).await.0, 200);
    assert!(app.permissions.looked("run").await);

    // `/clear`: another conversation, and nothing of this one.
    let other = "5f0c0c52-0000-4000-8000-000000000004";
    std::fs::write(home.path().join(format!(".claude/projects/-w-sync/{other}.jsonl")), said("b0".into(), "user", json!("anew")) + "\n").unwrap();
    app.remote.statuses.lock().unwrap().sessions.insert("session-1".into(), json!({ "live": true, "conversation": other }));
    let anew = chat(&app, "").await;
    assert_eq!((names(&anew), &anew["earlier"]), (vec!["anew".to_owned()], &json!(false)));

    // And back to the long one, as after `/resume`: from its end, not with all that was read to look for what was shown.
    app.remote.statuses.lock().unwrap().sessions.insert("session-1".into(), json!({ "live": true, "conversation": id }));
    let back = chat(&app, "").await;
    assert_eq!((names(&back).len(), names(&back).pop().unwrap(), &back["earlier"]), (50, "step 1899".to_owned(), &json!(true)));
    assert!(names(&chat(&app, "&older=true").await).len() > 50);
}

/// How long the first read of a chat takes, and one when nothing changed, on real ones.
#[tokio::test]
#[ignore = "needs real transcripts"]
async fn real_chats_open_at_once() {
    for real in std::env::var("CASCADE_TRANSCRIPTS").unwrap().split(':') {
        let (home, dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
        let id = std::path::Path::new(real).file_stem().unwrap().to_str().unwrap();
        let (app, _file) = session_with(home.path(), dir.path(), id, &[]).await;
        let link = home.path().join(format!(".claude/projects/-w-sync/{id}.jsonl"));
        std::fs::remove_file(&link).unwrap();
        std::os::unix::fs::symlink(real, &link).unwrap();
        let mut took = vec![];
        for more in ["", "&since=0", "&older=true"] {
            let started = std::time::Instant::now();
            let read = chat(&app, more).await;
            took.push((more, started.elapsed(), read.to_string().len() / 1000));
        }
        let started = std::time::Instant::now();
        let saved = std::fs::read(dir.path().join("chats/session-1.loro")).unwrap();
        assert!(cascade_sync::Owner::open(&saved).is_some());
        println!("{} MB: {took:?}; the saved file alone {:?}", std::fs::metadata(real).unwrap().len() / 1_000_000, started.elapsed());
    }
}

/// As `real_conversations_come_as_they_are`; the last 1,500 lines of each, read back to 60 pages.
#[tokio::test]
#[ignore = "needs real transcripts"]
async fn real_conversations_are_read_back_while_they_grow() {
    for real in std::env::var("CASCADE_TRANSCRIPTS").unwrap().split(':') {
        let lines: Vec<String> = std::fs::read_to_string(real).unwrap().lines().map(str::to_owned).collect();
        let id = std::path::Path::new(real).file_stem().unwrap().to_str().unwrap();
        read_back_while_it_grows(id, &lines[lines.len().saturating_sub(1500)..], 60).await;
    }
}

/// A request this Mac's own terminals make of its backend.
async fn local(state: AppState, path: &'static str, body: Value) -> Value {
    use tower::ServiceExt;
    let request = axum::http::Request::post(path).header("content-type", "application/json").body(axum::body::Body::from(body.to_string())).unwrap();
    let response = crate::build_app(state).oneshot(request).await.unwrap();
    let bytes = http_body_util::BodyExt::collect(response.into_body()).await.unwrap().to_bytes();
    serde_json::from_slice(&bytes).unwrap_or(Value::Null)
}
