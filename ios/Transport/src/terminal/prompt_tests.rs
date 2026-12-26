//! Exercise paired Mac requests and terminal framing against a pinned loopback peer.
use super::*;
use tokio::io::{AsyncBufReadExt, AsyncReadExt, BufReader};
use tokio::net::{TcpListener, TcpStream};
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
    if route.starts_with("POST") {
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

#[cfg(target_vendor = "apple")]
async fn ask(
    stream: &mut FramedRead<client::Socket, Records>,
    request: Value,
) -> Result<Value> {
    let packed = stream.decoder().packed;
    send_record(stream.get_mut(), request.clone(), packed).await?;
    let mut answer: Value =
        serde_json::from_slice(&stream.next().await.context("Terminal disconnected.")??)?;
    ensure!(
        answer["id"] == request["id"] && answer.get("ok").is_some(),
        "The Mac refused this request."
    );
    Ok(answer.take())
}

#[tokio::test]
async fn shared_chat_send_calls_the_mac_without_opening_a_terminal() {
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
async fn long_paste_and_reply_work_with_new_and_legacy_hosts() {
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
        let paste = "hello\nこんにちは\t".repeat(500);
        let host = async {
            let mut socket = request(&listener, &tls, "GET /api/terminal ").await;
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
