//! Exercise paired Mac requests against a pinned loopback peer.
use super::*;
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::{TcpListener, TcpStream};
use tokio::time::timeout;
use tokio_rustls::{server::TlsStream, TlsAcceptor};

type Socket = BufReader<TlsStream<TcpStream>>;

async fn request(listener: &TcpListener, tls: &TlsAcceptor, route: &str) -> Socket {
    let (tcp, _) = listener.accept().await.unwrap();
    let mut socket = BufReader::new(tls.accept(tcp).await.unwrap());
    let mut head = String::new();
    while !head.ends_with("\r\n\r\n") {
        assert!(socket.read_line(&mut head).await.unwrap() > 0);
    }
    assert!(head.starts_with(route), "{head}");
    assert!(head
        .to_lowercase()
        .contains("authorization: bearer test\r\n"));
    if route.starts_with("POST /api/session-input") {
        let length = head
            .to_lowercase()
            .lines()
            .find_map(|s| s.strip_prefix("content-length: ")?.parse().ok())
            .unwrap();
        let mut body = vec![0; length];
        socket.read_exact(&mut body).await.unwrap();
        let actual = serde_json::from_slice::<Value>(&body).unwrap();
        assert_eq!(actual, json!({"target":{"task":"s","run":"r","mode":"chat"},"text":"hello"}));
    }
    socket
}

async fn reply(mut socket: Socket, body: Value) {
    let json = body.to_string();
    let response = format!(
        "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{json}",
        json.len()
    );
    socket
        .get_mut()
        .write_all(response.as_bytes())
        .await
        .unwrap();
}

#[tokio::test]
async fn a_chat_message_is_handed_to_the_mac_that_submits_it() {
    let identity = crate::identity::Identity::generate(None).unwrap();
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let tls = TlsAcceptor::from(std::sync::Arc::new(identity.server_config().unwrap()));
    let command = serde_json::from_value(json!({
        "op":"sendChat",
        "mac":{"id":identity.fingerprint(), "address":listener.local_addr().unwrap().to_string(), "token":"test"},
        "chat":{"target":{"task":"s","run":"r","mode":"chat"},"text":"hello"}
    })).unwrap();
    let host = async {
        let socket = request(&listener, &tls, "POST /api/session-input/send ").await;
        reply(socket, json!(true)).await;
    };
    let ((), sent) = timeout(Duration::from_secs(5), async {
        tokio::join!(host, crate::perform(command))
    }).await.unwrap();
    assert_eq!(sent.unwrap(), true);
}

#[cfg(target_vendor = "apple")]
#[tokio::test]
async fn commands_use_gzip_only_on_a_negotiated_connection() {
    for packed in [true, false] {
        let identity = crate::identity::Identity::generate(None).unwrap();
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let mac = Mac {
            id: identity.fingerprint(),
            address: listener.local_addr().unwrap().to_string(),
            token: "test".into(),
        };
        let mut config = identity.server_config().unwrap();
        if !packed {
            config.alpn_protocols.clear();
        }
        let tls = TlsAcceptor::from(std::sync::Arc::new(config));
        let body = json!({"op":"create","project":"p","args":{"prompt":"line\n".repeat(1000)}});
        let host = async {
            let (tcp, _) = listener.accept().await.unwrap();
            let mut socket = BufReader::new(tls.accept(tcp).await.unwrap());
            let mut head = String::new();
            while !head.ends_with("\r\n\r\n") {
                assert_ne!(socket.read_line(&mut head).await.unwrap(), 0);
            }
            let head = head.to_lowercase();
            assert!(head.starts_with("post /api/session-command "));
            assert_eq!(head.contains("content-encoding: gzip\r\n"), packed);
            let size = head
                .lines()
                .find_map(|s| s.strip_prefix("content-length: ")?.parse().ok())
                .unwrap();
            let mut wire = vec![0; size];
            socket.read_exact(&mut wire).await.unwrap();
            if packed {
                assert!(size < body.to_string().len());
                wire = compression::inflate(&wire, compression::REQUEST_LIMIT).unwrap();
            }
            assert_eq!(serde_json::from_slice::<Value>(&wire).unwrap(), body);
            reply(socket, json!({"done":true})).await;
        };
        let client = async {
            let response = mac
                .request(hyper::Method::POST, "/api/session-command", Some(&body))
                .await
                .unwrap();
            assert_eq!(response["done"], true);
        };
        timeout(Duration::from_secs(5), async { tokio::join!(host, client) })
            .await
            .unwrap();
    }
}

#[test]
fn a_chats_requests_are_told_apart_from_the_rest_of_it() {
    let told = crate::requests(&json!({"activities":[{"kind":"tool.completed"},{"kind":"approval.requested","payload":{"requestId":"r"}},
        {"kind":"approval.resolved"}], "pendingInteractions":[{"requestId":"r","status":"pending"}], "messages":["long"]}));
    assert_eq!(told, json!({"activities":[{"kind":"approval.requested","payload":{"requestId":"r"}},{"kind":"approval.resolved"}],
        "pendingInteractions":[{"requestId":"r","status":"pending"}]}));
}

/// The conversation is a copy kept with the Mac's, read as the app reads any; a Mac that keeps none is asked as before.
#[tokio::test]
async fn a_conversation_is_kept_with_the_macs() {
    async fn asked(listener: &TcpListener, tls: &TlsAcceptor) -> (Socket, String, Value) {
        let (tcp, _) = listener.accept().await.unwrap();
        let mut socket = BufReader::new(tls.accept(tcp).await.unwrap());
        let (mut route, mut length, mut line) = (String::new(), 0, String::new());
        while line != "\r\n" {
            line.clear();
            assert!(socket.read_line(&mut line).await.unwrap() > 0);
            if route.is_empty() { route = line.clone(); }
            if let Some(told) = line.to_lowercase().strip_prefix("content-length:") { length = told.trim().parse().unwrap(); }
        }
        let mut body = vec![0; length];
        socket.read_exact(&mut body).await.unwrap();
        (socket, route, serde_json::from_slice(&body).unwrap_or(Value::Null))
    }
    async fn answer(mut socket: Socket, status: &str, body: &[u8]) {
        let head = format!("HTTP/1.1 {status}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n", body.len());
        socket.get_mut().write_all(&[head.as_bytes(), body].concat()).await.unwrap();
    }
    use base64::{engine::general_purpose::STANDARD, Engine};
    let identity = crate::identity::Identity::generate(None).unwrap();
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let tls = TlsAcceptor::from(std::sync::Arc::new(identity.server_config().unwrap()));
    let mac = json!({"id":identity.fingerprint(), "address":listener.local_addr().unwrap().to_string(), "token":"test"});
    let read = |task: &str, more: Value| {
        let mut request = json!({"op":"transcript", "mac":mac, "task":task});
        request.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
        perform(serde_json::from_value(request).unwrap())
    };
    let mut owner = cascade_sync::Owner::default();
    let said = |id: &str| json!({"id": id, "of": "message", "role": "user", "text": id});
    owner.set_state(json!({"agent": {}, "asks": [{"id": "ask"}], "thread": {"id": "transcript-t", "earlier": true, "latestTurn": {"turnId": "one"}}}).as_object().unwrap().clone());
    owner.set_log(vec![said("b"), said("c")]);

    let mut kept = async |wait: u64| {
        let (socket, route, body) = asked(&listener, &tls).await;
        assert!(route.starts_with(&format!("POST /api/session-sync?task=t&wait={wait} ")), "{route}");
        match owner.answer(&STANDARD.decode(body["have"].as_str().unwrap()).unwrap()) {
            Some(bytes) => answer(socket, "200 OK", &bytes).await,
            None => answer(socket, "204 No Content", b"").await,
        }
    };
    let (first, ()) = tokio::join!(read("t", json!({"wait": 10, "last": 2})), kept(0));
    let first = first.unwrap();
    let snapshot: Value = serde_json::from_str(first["snapshot"].as_str().unwrap()).unwrap();
    assert_eq!(snapshot["thread"]["messages"].as_array().unwrap().len(), 2);
    assert_eq!((&first["from"], &first["earlier"], &first["asks"], &first["latestTurn"]["turnId"]), (&json!("b"), &json!(true), &json!([{"id": "ask"}]), &json!("one")));
    // It has all there is, and may wait for more.
    let since = first["revision"].clone();
    let (same, ()) = tokio::join!(read("t", json!({"since": since, "wait": 10, "last": 0, "from": "b"})), kept(10));
    assert_eq!(same.unwrap(), json!({"revision": since, "draft": null}));
    // The page before.
    let (older, ()) = tokio::join!(read("t", json!({"last": 10, "from": "b"})), async {
        kept(0).await;
        let (socket, route, _) = asked(&listener, &tls).await;
        assert!(route.starts_with("GET /api/session-page?task=t&before= "), "{route}");
        answer(socket, "200 OK", json!({"items": [said("a"), said("b"), said("c")], "before": "1:0", "earlier": false}).to_string().as_bytes()).await;
    });
    let older = older.unwrap();
    assert_eq!((&older["from"], &older["earlier"]), (&json!("a"), &json!(false)));

    // The app has more on screen than there is here after it started again: it is not cut short.
    let (whole, ()) = tokio::join!(read("w", json!({"since": "0", "wait": 10, "last": 0, "from": "a"})), async {
        let (socket, _, _) = asked(&listener, &tls).await;
        let mut owner = cascade_sync::Owner::default();
        owner.set_state(json!({"thread": {"id": "transcript-w", "earlier": true}}).as_object().unwrap().clone());
        owner.set_log(vec![said("b"), said("c")]);
        answer(socket, "200 OK", &owner.answer(b"").unwrap()).await;
        let (socket, route, _) = asked(&listener, &tls).await;
        assert!(route.starts_with("GET /api/session-page?task=w&before= "), "{route}");
        answer(socket, "200 OK", json!({"items": [said("a"), said("b"), said("c")], "before": "1:0", "earlier": true}).to_string().as_bytes()).await;
    });
    let whole = whole.unwrap();
    assert_eq!((&whole["from"], &whole["earlier"]), (&json!("a"), &json!(true)));

    // What it had is gone: that is asked once, and what there is now is shown.
    let (gone, ()) = tokio::join!(read("x", json!({"since": "0", "wait": 10, "last": 0, "from": "a"})), async {
        let (socket, _, _) = asked(&listener, &tls).await;
        let mut owner = cascade_sync::Owner::default();
        owner.set_state(json!({"thread": {"id": "transcript-x", "earlier": true}}).as_object().unwrap().clone());
        owner.set_log(vec![said("c")]);
        answer(socket, "200 OK", &owner.answer(b"").unwrap()).await;
        let (socket, route, _) = asked(&listener, &tls).await;
        assert!(route.starts_with("GET /api/session-page?task=x&before= "), "{route}");
        answer(socket, "200 OK", br#"{"gone":true}"#).await;
    });
    assert_eq!(gone.unwrap()["from"], json!("c"));

    // A page kept by an app from before names its first turn, whose message is here: nothing is read back for it.
    let (kept, ()) = tokio::join!(read("v", json!({"since": "0", "wait": 10, "last": 0, "from": "b"})), async {
        let (socket, _, _) = asked(&listener, &tls).await;
        let mut owner = cascade_sync::Owner::default();
        owner.set_state(json!({"thread": {"id": "transcript-v", "earlier": true}}).as_object().unwrap().clone());
        owner.set_log(vec![said("user:b"), said("c")]);
        answer(socket, "200 OK", &owner.answer(b"").unwrap()).await;
    });
    assert_eq!(kept.unwrap()["from"], json!("user:b"));

    // An older Cascade: asked as before, and not asked for what it does not have each time.
    let old = json!({"revision": "r", "snapshot": {"thread": {"id": "old"}}});
    let (told, ()) = tokio::join!(read("u", json!({"last": 2})), async {
        let (socket, route, _) = asked(&listener, &tls).await;
        assert!(route.starts_with("POST /api/session-sync?task=u"), "{route}");
        answer(socket, "404 Not Found", br#"{"error":"Not found"}"#).await;
        let (socket, route, _) = asked(&listener, &tls).await;
        assert!(route.starts_with("GET /api/session-transcript?task=u"), "{route}");
        answer(socket, "200 OK", old.to_string().as_bytes()).await;
    });
    assert_eq!(told.unwrap()["revision"], "r");
    let (told, ()) = tokio::join!(read("u", json!({"last": 2})), async {
        let (socket, route, _) = asked(&listener, &tls).await;
        assert!(route.starts_with("GET /api/session-transcript?task=u"), "{route}");
        answer(socket, "200 OK", old.to_string().as_bytes()).await;
    });
    assert_eq!(told.unwrap()["revision"], "r");
}
