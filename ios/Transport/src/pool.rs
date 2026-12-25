//! A short idle cache for authenticated reads and ordered input exchanges. The Mac closes idle HTTP
//! connections after ten seconds. Never store a bearer token with a socket.
use super::{client, identity, Mac};
use anyhow::Result;
use hyper::{Method, StatusCode};
use serde_json::Value;
use std::{
    sync::Mutex,
    time::{Duration, Instant},
};

struct Idle {
    address: String,
    fingerprint: String,
    since: Instant,
    channel: client::Channel,
}

impl Idle {
    fn matches(&self, mac: &Mac) -> bool {
        self.fingerprint == mac.id && self.address == mac.address
    }
}

static IDLE: Mutex<Vec<Idle>> = Mutex::new(Vec::new());

pub(super) async fn exchange(
    mac: &Mac,
    method: Method,
    path: &str,
    body: Option<&Value>,
    retry: bool,
) -> Result<(StatusCode, Value)> {
    let cached = {
        let mut idle = IDLE.lock().unwrap();
        idle.retain(|c| c.since.elapsed() < Duration::from_secs(8));
        idle.iter()
            .rposition(|c| c.matches(mac))
            .map(|i| idle.swap_remove(i).channel)
    };
    let mut channel = match cached {
        Some(mut channel) => match channel
            .send(method.clone(), path, Some(&mac.token), body)
            .await
        {
            Ok(response) => return finish(mac, channel, response).await,
            Err(_) if retry => connect(mac).await?,
            Err(error) => return Err(error),
        },
        None => connect(mac).await?,
    };
    let response = channel.send(method, path, Some(&mac.token), body).await?;
    finish(mac, channel, response).await
}

async fn connect(mac: &Mac) -> Result<client::Channel> {
    client::connect(&mac.address, identity::pinned_client_config(&mac.id)?).await
}

async fn finish(
    mac: &Mac,
    channel: client::Channel,
    response: hyper::Response<hyper::body::Incoming>,
) -> Result<(StatusCode, Value)> {
    let result = client::read_json(response, client::PAIRED_BODY).await?;
    if result.0.is_success() {
        let mut idle = IDLE.lock().unwrap();
        if idle.iter().filter(|c| c.matches(mac)).count() < 2 {
            if idle.len() >= 12 {
                idle.remove(0);
            }
            idle.push(Idle {
                address: mac.address.clone(),
                fingerprint: mac.id.clone(),
                since: Instant::now(),
                channel,
            });
        }
    }
    Ok(result)
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
    use tokio::net::TcpListener;
    use tokio_rustls::TlsAcceptor;

    #[tokio::test]
    async fn reused_socket_sends_current_token_and_reconnects_when_closed() {
        let host = identity::Identity::generate(None).unwrap();
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let mut mac = Mac {
            address: listener.local_addr().unwrap().to_string(),
            id: host.fingerprint(),
            token: "first".into(),
        };
        let acceptor = TlsAcceptor::from(std::sync::Arc::new(host.server_config().unwrap()));
        let server = async {
            for count in [2, 1] {
                let (tcp, _) = listener.accept().await.unwrap();
                let mut stream = BufReader::new(acceptor.accept(tcp).await.unwrap());
                for i in 0..count {
                    let mut headers = String::new();
                    while !headers.ends_with("\r\n\r\n") {
                        assert!(stream.read_line(&mut headers).await.unwrap() > 0);
                    }
                    let token = if i == 0 && count == 2 {
                        "first"
                    } else {
                        "second"
                    };
                    assert!(headers
                        .to_lowercase()
                        .contains(&format!("authorization: bearer {token}\r\n")));
                    let close = if i + 1 == count {
                        "Connection: close\r\n"
                    } else {
                        ""
                    };
                    stream
                        .get_mut()
                        .write_all(
                            format!("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n{close}\r\n{{}}")
                                .as_bytes(),
                        )
                        .await
                        .unwrap();
                }
            }
        };
        let client = async {
            mac.get("/api/projects").await.unwrap();
            mac.token = "second".into();
            mac.get("/api/tasks").await.unwrap();
            mac.get("/api/session-status").await.unwrap();
            let idle = IDLE.lock().unwrap();
            let cached = idle.iter().find(|c| c.matches(&mac)).unwrap();
            mac.id = "different".into();
            assert!(!cached.matches(&mac));
        };
        tokio::time::timeout(Duration::from_secs(5), async {
            tokio::join!(server, client)
        })
        .await
        .unwrap();
    }
}
