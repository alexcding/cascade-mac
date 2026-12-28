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
