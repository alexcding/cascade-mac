//! Exercise the actual mobile send path against a pinned loopback peer. A
//! fresh agent has no idle hook yet, then paste replaces its empty input line.
use super::*;
use tokio::io::{AsyncBufReadExt, AsyncReadExt, BufReader};
use tokio::net::{TcpListener, TcpStream};
use tokio_rustls::{server::TlsStream, TlsAcceptor};

type Socket = BufReader<TlsStream<TcpStream>>;

async fn request(listener: &TcpListener, tls: &TlsAcceptor, route: &str, pasted: Option<&str>) -> Socket {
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
    if route.starts_with("POST") {
        let length = head
            .to_lowercase()
            .lines()
            .find_map(|s| s.strip_prefix("content-length: ")?.parse().ok())
            .unwrap();
        let mut body = vec![0; length];
        socket.read_exact(&mut body).await.unwrap();
        let actual = serde_json::from_slice::<Value>(&body).unwrap();
        let mut expected = json!({"op":"agent-prompt","task":"s","args":{"runId":"r"}});
        if let Some(text) = pasted {
            expected["args"]["pasted"] = json!(text);
        }
        assert_eq!(actual, expected);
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

async fn terminal_request(socket: &mut Socket, op: &str, ok: Value) -> Value {
    let mut line = String::new();
    socket.read_line(&mut line).await.unwrap();
    let req: Value = serde_json::from_str(&line).unwrap();
    assert_eq!(req["op"], op);
    send(socket.get_mut(), json!({"id":req["id"],"ok":ok}))
        .await
        .unwrap();
    req
}

async fn exercise(busy: bool, block_return: bool) {
    let identity = identity::Identity::generate(None).unwrap();
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let mac = Mac {
        id: identity.fingerprint(),
        address: listener.local_addr().unwrap().to_string(),
        token: "test".into(),
    };
    let tls = TlsAcceptor::from(std::sync::Arc::new(identity.server_config().unwrap()));
    let host = async {
        let mut pty = request(&listener, &tls, "GET /api/terminal ", None).await;
        pty.get_mut().write_all(b"HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: cascade-pty\r\n\r\n").await.unwrap();
        terminal_request(
            &mut pty,
            "list",
            json!([{"id":"r","paired":true,"pairKey":"s"}]),
        )
        .await;
        reply(
            request(&listener, &tls, "GET /api/session-status ", None).await,
            json!({
                "s":{"live":true,"runId":"r","agentPgid":42,"idle":false,"busy":busy,"promptCheck":true}
            }),
        )
        .await;
        for paste in [true, false] {
            let mut events = request(&listener, &tls, "GET /api/stream ", None).await;
            events
                .get_mut()
                .write_all(
                    b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n: connected\n\n",
                )
                .await
                .unwrap();
            reply(
                request(&listener, &tls, "POST /api/session-command ", (!paste).then_some("hello")).await,
                json!({"key":"k"}),
            )
            .await;
            let blocked = !paste && block_return;
            let event = json!({"type":"session-command-done","key":"k","ok":true,
                "data":{"runId":"r","agentPgid":42,"revision":"1","busy":busy,"asking":false,"ready":!blocked}});
            events
                .get_mut()
                .write_all(format!("data: {event}\n\n").as_bytes())
                .await
                .unwrap();
            if blocked {
                // No Return or fallback keystroke follows the veto.
                assert_eq!(pty.read_line(&mut String::new()).await.unwrap_or(0), 0);
                break;
            }
            terminal_request(
                &mut pty,
                "foreground",
                json!({"pgid":42,"atShell":false,"subshell":false}),
            )
            .await;
            let write = terminal_request(&mut pty, "write", Value::Null).await;
            assert_eq!(write["agentPgid"], 42);
            assert_eq!(
                write["data"],
                if paste {
                    chat_paste("hello")
                } else {
                    "\r".into()
                }
            );
        }
    };
    let client = message(mac, "s".into(), "r".into(), "hello".into());
    let ((), result) = timeout(Duration::from_secs(5), async { tokio::join!(host, client) })
        .await
        .unwrap();
    if block_return {
        assert!(result.unwrap_err().root_cause().to_string().contains("verify the pasted message"));
    } else {
        result.unwrap();
    }
}

#[tokio::test]
async fn send_checks_the_live_prompt_and_stops_on_a_question() {
    exercise(false, false).await;
    exercise(true, false).await;
    exercise(true, true).await;
}

#[cfg(target_vendor = "apple")]
#[tokio::test]
async fn long_paste_and_reply_work_with_new_and_legacy_hosts() {
    for packed in [true, false] {
        let identity = identity::Identity::generate(None).unwrap();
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
        let paste = chat_paste(&"hello\nこんにちは\t".repeat(500));
        let host = async {
            let mut socket = request(&listener, &tls, "GET /api/terminal ", None).await;
            socket.get_mut().write_all(b"HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: cascade-pty\r\n\r\n").await.unwrap();
            assert_eq!(
                socket.fill_buf().await.unwrap()[0],
                if packed { b'b' } else { b'{' }
            );
            let mut records = FramedRead::new(socket, Records::new(packed, LINE));
            let payload = records.next().await.unwrap().unwrap();
            let write: Value = serde_json::from_slice(&payload).unwrap();
            assert_eq!(write["data"], paste);
            send_record(
                records.get_mut().get_mut(),
                json!({"id":7,"ok":paste}),
                packed,
            )
            .await
            .unwrap();
        };
        let client = async {
            let socket = open(&mac).await.unwrap();
            assert_eq!(socket.packed, packed);
            let mut records = FramedRead::new(socket.io, Records::new(socket.packed, LINE));
            let reply = ask(&mut records, json!({"op":"write","id":7,"data":paste}))
                .await
                .unwrap();
            assert_eq!(reply["ok"], paste);
        };
        timeout(Duration::from_secs(5), async { tokio::join!(host, client) })
            .await
            .unwrap();
    }
}

#[cfg(target_vendor = "apple")]
#[tokio::test]
async fn commands_use_gzip_only_on_a_negotiated_connection() {
    for packed in [true, false] {
        let identity = identity::Identity::generate(None).unwrap();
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
        let body = json!({"op":"agent-prompt","task":"s","args":{"runId":"r","pasted":"line\n".repeat(1000)}});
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
