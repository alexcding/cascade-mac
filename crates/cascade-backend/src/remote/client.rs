//! Requests to another Mac's listener over TLS with the client
//! configuration the caller chose (`identity`): observing for pairing's first step, pinned after.

use std::{sync::Arc, time::Duration};

use anyhow::{Context, Result};
use hyper::{body::Bytes, header, Method, Request, Response, StatusCode};
use http_body_util::{BodyExt, Full};
use hyper::body::Incoming;
use hyper_util::rt::TokioIo;
use rustls::pki_types::ServerName;
use serde_json::Value;
use tokio::{net::TcpStream, task::JoinHandle};
use tokio_rustls::TlsConnector;

use super::{compression, delta, identity, punch, quic};

/// Connecting and the TLS handshake; then the answer's headers, and each piece of its body after
/// them. A large answer that keeps coming is not cut off; pairing bounds its whole exchange itself.
const CONNECT: Duration = Duration::from_secs(5);
const EXCHANGE: Duration = Duration::from_secs(15);

/// A pinned connection met another certificate: the Mac at that address is not the one paired
/// (its data was reset, or another Mac took the address). Only pairing again helps.
#[derive(Debug)]
pub(crate) struct CertificateChanged;

impl std::fmt::Display for CertificateChanged {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str("the other Mac's certificate is not the one paired; pair it again")
    }
}

impl std::error::Error for CertificateChanged {}

/// The request went out and no whole answer came: the other Mac may have done what it asked.
#[derive(Debug)]
pub(crate) struct Unanswered;

impl std::fmt::Display for Unanswered {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str("the other Mac's answer did not come")
    }
}

impl std::error::Error for Unanswered {}

/// Nothing of the request left this device: the connection had closed. It can go over another, whatever it asks.
#[derive(Debug)]
pub(crate) struct Unsent;

impl std::fmt::Display for Unsent {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str("the connection to the other Mac had closed")
    }
}

impl std::error::Error for Unsent {}

fn not_pinned(error: &std::io::Error) -> bool {
    matches!(
        error.get_ref().and_then(|inner| inner.downcast_ref::<rustls::Error>()),
        Some(rustls::Error::General(message)) if message == identity::NOT_PINNED
    )
}

/// The most an answer may hold. Before pairing the other end is anyone who answered the address,
/// and its answers are small; a paired Mac's can be a long chat's whole thread.
pub(crate) const PAIRING_BODY: usize = 64 * 1024;
pub(crate) const PAIRED_BODY: usize = 64 * 1024 * 1024;

/// An answer whose body is still to be read, with the connection serving it.
pub(crate) struct Open {
    pub response: Response<Incoming>,
    pub connection: Connection,
    pub packed: bool,
}

/// The task driving a connection; dropping it closes the connection.
pub(crate) struct Connection(JoinHandle<()>);

impl Drop for Connection {
    fn drop(&mut self) {
        self.0.abort();
    }
}

/// A connection's bytes, whichever way it was made.
pub(crate) trait Io: tokio::io::AsyncRead + tokio::io::AsyncWrite + Send + Unpin {}
impl<T: tokio::io::AsyncRead + tokio::io::AsyncWrite + Send + Unpin> Io for T {}

/// How the other Mac is reached: TLS to an address (`host:port`), or a stream of a tunnel already open to it (`punch`), which pinned its certificate when it was made.
/// One on the same network is `quic`'s; from another, the phone's alone (`ios/Transport`, `roads`).
#[derive(Clone)]
pub(crate) enum Route<'a> {
    Address(&'a str),
    Tunnel(quinn::Connection),
}

impl<'a> From<&'a str> for Route<'a> {
    fn from(address: &'a str) -> Self {
        Route::Address(address)
    }
}

impl<'a> From<&'a String> for Route<'a> {
    fn from(address: &'a String) -> Self {
        Route::Address(address)
    }
}

/// A connection just made: its bytes, and whether both ends know the compressed records.
pub(crate) struct Dialled {
    pub io: Box<dyn Io>,
    pub packed: bool,
    /// Of a tunnel's stream: its place among the others.
    pub level: Option<quic::Level>,
    /// Told when nothing comes on the connection it is a stream of.
    pub doubts: Option<tokio::sync::watch::Receiver<bool>>,
}

pub(crate) async fn dial(route: Route<'_>, tls: rustls::ClientConfig) -> Result<Dialled> {
    tokio::time::timeout(CONNECT, async {
        let stream: Box<dyn Io> = match route {
            Route::Address(address) => {
                let tcp = TcpStream::connect(address).await.with_context(|| format!("connect to {address}"))?;
                // A stream or terminal stays open for as long as it is looked at: a Mac gone
                // without a word is found.
                keep_alive(&tcp);
                Box::new(tcp)
            }
            Route::Tunnel(tunnel) => {
                let doubts = quic::doubts(&tunnel);
                let (send, receive) = tunnel.open_bi().await.context("the direct connection ended")?;
                let (send, level) = quic::Lane::new(send, doubts.clone());
                return Ok(Dialled { io: Box::new(tokio::io::join(receive, send)), packed: punch::packed(&tunnel), level: Some(level), doubts });
            }
        };
        // The name is never checked: the certificate is taken or pinned by fingerprint.
        let name = ServerName::try_from("cascade")?;
        match TlsConnector::from(Arc::new(tls)).connect(name, stream).await {
            Ok(stream) => {
                let packed = stream.get_ref().1.alpn_protocol() == Some(compression::PROTOCOL);
                Ok(Dialled { io: Box::new(stream), packed, level: None, doubts: None })
            }
            Err(error) if not_pinned(&error) => Err(anyhow::Error::new(CertificateChanged)),
            Err(error) => Err(anyhow::Error::new(error).context("TLS with the other Mac")),
        }
    })
    .await
    .context("the other Mac did not answer")?
}

/// Sends one request and answers as soon as the headers come; the body is the caller's to read.
pub(crate) async fn open(
    route: impl Into<Route<'_>>,
    tls: rustls::ClientConfig,
    method: Method,
    path: &str,
    token: Option<&str>,
    body: Option<&Value>,
) -> Result<Open> {
    connect(route, tls).await?.open(method, path, token, body).await
}

/// One HTTP/1 connection. Reuse only after consuming the whole response body.
pub(crate) struct Channel {
    sender: hyper::client::conn::http1::SendRequest<Full<Bytes>>,
    connection: Connection,
    packed: bool,
    level: Option<quic::Level>,
    doubts: Option<tokio::sync::watch::Receiver<bool>>,
}

pub(crate) async fn connect(route: impl Into<Route<'_>>, tls: rustls::ClientConfig) -> Result<Channel> {
    converse(dial(route.into(), tls).await?).await
}

/// HTTP on a connection just made.
pub(crate) async fn converse(Dialled { io, packed, level, doubts }: Dialled) -> Result<Channel> {
    tokio::time::timeout(EXCHANGE, async {
        let (sender, connection) = hyper::client::conn::http1::handshake(TokioIo::new(io)).await?;
        let connection = tokio::spawn(async move {
            let _ = connection.await;
        });
        Ok::<_, anyhow::Error>(Channel { sender, connection: Connection(connection), packed, level, doubts })
    })
    .await
    .context("the other Mac stopped answering")
    .and_then(|opened| opened)
    .context(Unanswered)
}

impl Channel {
    /// Resolves once nothing comes on the connection this is a stream of; None for one that is not told of.
    pub(crate) fn doubted(&self) -> Option<impl std::future::Future<Output = ()> + use<>> {
        let mut doubts = self.doubts.clone()?;
        Some(async move {
            // One that closed says so itself.
            if doubts.wait_for(|doubtful| *doubtful).await.is_err() {
                std::future::pending::<()>().await;
            }
        })
    }

    /// `send`, for an answer read as it comes: the connection is that answer's from now on.
    pub(crate) async fn open(mut self, method: Method, path: &str, token: Option<&str>, body: Option<&Value>) -> Result<Open> {
        let response = self.send(method, path, token, body).await?;
        Ok(Open { response, connection: self.connection, packed: self.packed })
    }

    pub(crate) async fn send(&mut self, method: Method, path: &str, token: Option<&str>, body: Option<&Value>) -> Result<Response<Incoming>> {
        self.ask(method, path, token, body, None).await
    }

    /// `send`; with `have`, what the caller already has of the answer (`delta::HAVE`).
    pub(crate) async fn ask(&mut self, method: Method, path: &str, token: Option<&str>, body: Option<&Value>, have: Option<&str>) -> Result<Response<Incoming>> {
        if let Some(level) = &self.level {
            level.store(quic::urgency(path), std::sync::atomic::Ordering::Relaxed);
        }
        let mut builder = Request::builder()
            .method(method)
            .uri(path)
            .header(header::HOST, "cascade")
            .header(header::CONTENT_TYPE, "application/json");
        if let Some(token) = token {
            builder = builder.header(header::AUTHORIZATION, format!("Bearer {token}"));
            if !matches!(path.split('?').next(), Some("/api/stream" | "/api/terminal")) {
                builder = builder.header(header::ACCEPT_ENCODING, "gzip");
            }
        }
        if let Some(have) = have {
            builder = builder.header(delta::HAVE, have);
        }
        // Of dictation only its end waits for a model turn. Audio chunks stay short.
        let timeout = if path == "/api/dictation" && body.is_some_and(|frame| frame["action"] == "finish") {
            Duration::from_secs(70)
        } else if path == "/api/session-input/send" {
            // The Mac waits for an agent that is starting, then types the message: given up on, it would still be sent. Its app has 65 seconds.
            Duration::from_secs(70)
        } else if path == "/api/handover/adopt" {
            // Taking a session in may fetch from origin and check out a large worktree.
            Duration::from_secs(15 * 60)
        } else { EXCHANGE };
        let mut body = body.map(Value::to_string).unwrap_or_default().into_bytes();
        if self.packed && token.is_some() && (compression::MINIMUM..=compression::REQUEST_LIMIT).contains(&body.len()) {
            let (plain, compressed) = tokio::task::spawn_blocking(move || {
                let compressed = compression::gzip(&body);
                (body, compressed)
            }).await?;
            body = match compressed {
                Some(bytes) => {
                    builder = builder.header(header::CONTENT_ENCODING, "gzip");
                    bytes
                }
                None => plain,
            };
        }
        let request = builder.body(Full::new(Bytes::from(body)))?;
        tokio::time::timeout(timeout, async {
            self.sender.ready().await.context(Unsent)?;
            self.sender.try_send_request(request).await.map_err(|mut failed| {
                let unsent = failed.take_message().is_some();
                let error = anyhow::Error::from(failed.into_error());
                if unsent { error.context(Unsent) } else { error }
            })
        })
        .await
        .context("the other Mac stopped answering")
        .and_then(|sent| sent)
        .context(Unanswered)
    }
}

/// One request, read whole: the status and the body as JSON (`Null` when it is not). The
/// body may hold at most `limit` bytes.
pub(crate) async fn request(
    route: impl Into<Route<'_>>,
    tls: rustls::ClientConfig,
    method: Method,
    path: &str,
    token: Option<&str>,
    body: Option<&Value>,
    limit: usize,
) -> Result<(StatusCode, Value)> {
    let Open { response, connection: _connection, .. } = open(route, tls, method, path, token, body).await?;
    read_json(response, limit).await
}

pub(crate) async fn read_json(response: Response<Incoming>, limit: usize) -> Result<(StatusCode, Value)> {
    let answer = read(response, limit).await?;
    Ok((answer.status, serde_json::from_slice(&answer.bytes).unwrap_or(Value::Null)))
}

/// An answer read whole.
pub(crate) struct Answer {
    pub status: StatusCode,
    pub bytes: Vec<u8>,
    /// The hash of all of it, from a host that tells what changed.
    pub whole: Option<String>,
    /// `bytes` is what changed.
    pub delta: bool,
}

pub(crate) async fn read(response: Response<Incoming>, limit: usize) -> Result<Answer> {
    read_within(response, limit, EXCHANGE).await
}

/// `read`, given up once nothing more of it came for `quiet`.
pub(crate) async fn read_within(response: Response<Incoming>, limit: usize, quiet: Duration) -> Result<Answer> {
    let status = response.status();
    let whole = response.headers().get(delta::WHOLE).and_then(|hash| hash.to_str().ok()).map(str::to_owned);
    let delta = response.headers().contains_key(delta::DELTA);
    let gzip = response.headers().get(header::CONTENT_ENCODING).is_some_and(|v| v == "gzip");
    let mut body = response.into_body();
    let mut bytes = Vec::new();
    loop {
        let frame = match tokio::time::timeout(quiet.min(EXCHANGE), body.frame()).await {
            Err(_) => return Err(anyhow::anyhow!("the other Mac stopped answering").context(Unanswered)),
            Ok(None) => break,
            Ok(Some(frame)) => frame.context("the other Mac's answer").context(Unanswered)?,
        };
        if let Ok(data) = frame.into_data() {
            if bytes.len() + data.len() > limit {
                anyhow::bail!("the other Mac's answer is too large");
            }
            bytes.extend_from_slice(&data);
        }
    }
    if gzip {
        bytes = tokio::task::spawn_blocking(move || compression::inflate(&bytes, limit)).await.context(Unanswered)?.context(Unanswered)?;
    }
    Ok(Answer { status, bytes, whole, delta })
}

/// A connection that left HTTP, upgraded from `GET path`: another Mac's terminal daemon through its filter
/// (`terminal`), or a phone's line for moving pictures (`live`).
pub(crate) type Socket = TokioIo<hyper::upgrade::Upgraded>;

pub(crate) struct Upgraded {
    pub io: Socket,
    #[cfg_attr(not(feature = "host"), allow(dead_code))]
    pub packed: bool,
}

/// Opens `path` with `Upgrade: <protocol>` on a connection just made, and answers the upgraded connection; an
/// answer other than `101` is the status it came with, for the caller to read.
pub(crate) async fn upgraded(Dialled { io, packed, level, .. }: Dialled, path: &str, protocol: &str, token: &str) -> Result<std::result::Result<Upgraded, StatusCode>> {
    // This end sends keys and touches on it, whatever comes back.
    if let Some(level) = level {
        level.store(2, std::sync::atomic::Ordering::Relaxed);
    }
    tokio::time::timeout(EXCHANGE, async {
        let (mut sender, connection) = hyper::client::conn::http1::handshake(TokioIo::new(io)).await?;
        // Runs until the upgrade hands the connection over, then ends by itself.
        tokio::spawn(async move {
            let _ = connection.with_upgrades().await;
        });
        let request = Request::builder()
            .method(Method::GET)
            .uri(path)
            .header(header::HOST, "cascade")
            .header(header::CONNECTION, "upgrade")
            .header(header::UPGRADE, protocol)
            .header(header::AUTHORIZATION, format!("Bearer {token}"))
            .body(Full::new(Bytes::new()))?;
        let response = sender.send_request(request).await?;
        if response.status() != StatusCode::SWITCHING_PROTOCOLS {
            return Ok(Err(response.status()));
        }
        let io = TokioIo::new(hyper::upgrade::on(response).await.context("the other Mac closed the line")?);
        Ok(Ok(Upgraded { io, packed }))
    })
    .await
    .context("the other Mac stopped answering")?
}

/// TCP keepalive: a Mac that slept or left the network without closing its connection is found
/// gone within about a minute, so an open terminal does not hold its slot for ever. And no Nagle: the
/// end of a frame or a key press would wait for the other end's delayed acknowledgement.
pub(crate) fn keep_alive(stream: &tokio::net::TcpStream) {
    let probes = socket2::TcpKeepalive::new()
        .with_time(Duration::from_secs(30))
        .with_interval(Duration::from_secs(10))
        .with_retries(3);
    let _ = socket2::SockRef::from(stream).set_tcp_keepalive(&probes);
    let _ = stream.set_nodelay(true);
}

/// The host sends a keep-alive every 15 seconds; a stream silent for longer than this is dead.
const SILENT: Duration = if cfg!(test) { Duration::from_secs(2) } else { Duration::from_secs(45) };

/// The events a Mac tells (`/api/stream`), one after another, for the iPhone and for another Mac.
pub(crate) struct Events {
    body: Incoming,
    _connection: Connection,
    packed: bool,
    parser: Sse,
    ready: std::collections::VecDeque<String>,
    heard: tokio::time::Instant,
}

impl Events {
    pub(crate) fn new(Open { response, connection, packed }: Open) -> Self {
        Self { body: response.into_body(), _connection: connection, packed, parser: Sse::default(), ready: Default::default(), heard: tokio::time::Instant::now() }
    }

    /// The next event, `Null` for one that is not JSON; or why there are no more. Nothing is lost when it is dropped
    /// before it answers.
    pub(crate) async fn next(&mut self) -> Result<Value> {
        loop {
            if let Some(event) = self.ready.pop_front() {
                return Ok(serde_json::from_str(&event).unwrap_or(Value::Null));
            }
            let frame = tokio::time::timeout_at(self.heard + SILENT, self.body.frame()).await.context("the Mac stopped answering")?;
            let Ok(data) = frame.context("the Mac closed the connection")?.context("the connection broke")?.into_data() else { continue };
            self.heard = tokio::time::Instant::now();
            for event in self.parser.events(&data, self.packed) {
                self.ready.push_back(event?);
            }
            anyhow::ensure!(!self.parser.oversized(), "the Mac sent an oversized event");
        }
    }
}

/// Server-sent events as they arrive in pieces: lines end in LF, CRLF or CR, and a blank line
/// ends an event, whose `data:` lines are joined by newlines.
#[derive(Default)]
pub(super) struct Sse {
    /// Bytes past the last whole event, with line ends made LF.
    pending: Vec<u8>,
    /// How far `pending` holds no event end, so each piece is searched once.
    searched: usize,
    /// The last byte was a CR, whose LF, if one comes next, is part of the same line end.
    after_cr: bool,
}

impl Sse {
    pub(super) fn oversized(&self) -> bool {
        self.pending.len() > compression::EVENT_LIMIT
    }

    // Decode one event at a time so many compressed events in a single HTTP chunk
    // cannot allocate their combined expanded size.
    pub(super) fn events(&mut self, piece: &[u8], packed: bool) -> impl Iterator<Item = Result<String>> + use<> {
        self.push(piece).into_iter().map(move |event| {
            if packed {
                if let Some(bytes) = compression::unpack_event(&event)? {
                    return Ok(String::from_utf8(bytes)?);
                }
            }
            Ok(event)
        })
    }


    /// Takes the next piece; answers the data of each event it completes.
    pub(super) fn push(&mut self, piece: &[u8]) -> Vec<String> {
        for &byte in piece {
            match byte {
                b'\r' => {
                    self.pending.push(b'\n');
                    self.after_cr = true;
                }
                b'\n' if self.after_cr => self.after_cr = false,
                _ => {
                    self.pending.push(byte);
                    self.after_cr = false;
                }
            }
        }
        let mut events = Vec::new();
        while let Some(at) = self.pending[self.searched.saturating_sub(1)..].windows(2).position(|pair| pair == b"\n\n") {
            let end = self.searched.saturating_sub(1) + at + 2;
            let block: Vec<u8> = self.pending.drain(..end).collect();
            self.searched = 0;
            let text = String::from_utf8_lossy(&block);
            let data: Vec<&str> = text
                .split('\n')
                .filter_map(|line| line.strip_prefix("data:"))
                .map(|value| value.strip_prefix(' ').unwrap_or(value))
                .collect();
            if !data.is_empty() {
                events.push(data.join("\n"));
            }
        }
        self.searched = self.pending.len();
        events
    }
}
