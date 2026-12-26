//! A direct connection between two devices on different networks (docs/remote/08-anywhere.md).
//!
//! Each side opens one UDP socket and gathers the addresses it may be reached at: its own, and the
//! one its router shows the world, learned from a STUN server over that same socket. They swap
//! them through iCloud, both send to each other's, which is what makes two routers let the other
//! in, and the first address that answers carries a QUIC connection. The QUIC handshake pins the
//! Mac's certificate exactly as the TLS one does, and each request on it still needs the token, so
//! neither iCloud nor a STUN server is trusted with anything.
//!
//! Compiled into the iPhone app too (`ios/Transport`), which dials; the Mac answers (`tunnels`).

use std::{
    net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr, UdpSocket},
    sync::Arc,
    time::{Duration, SystemTime, UNIX_EPOCH},
};

use anyhow::{Context, Result};
use futures_util::{future::join_all, stream::FuturesUnordered, StreamExt};
use ring::{hmac, rand::SecureRandom};
use serde::{Deserialize, Serialize};

use super::identity;

/// Asked only what address a packet came from. Two operators, so one being down is no outage.
pub(crate) const STUN: &[&str] = &["stun.cloudflare.com:3478", "stun.l.google.com:19302"];
const STUN_WAIT: Duration = Duration::from_millis(1500);
/// The most addresses one side offers or tries.
pub(crate) const CANDIDATES: usize = 12;
/// How long both sides try each other's addresses.
pub(crate) const TRY: Duration = Duration::from_secs(12);
/// How long an offer stands: iCloud may take most of a minute to bring it and its answer back.
pub(crate) const OFFER: Duration = Duration::from_secs(90);
/// A tunnel that heard nothing for this long is gone: the phone changed network, or slept.
const IDLE: Duration = Duration::from_secs(15);
const KEEP_ALIVE: Duration = Duration::from_secs(5);
/// Streams a client may hold at once, each what a TLS connection is on the listener.
const STREAMS: u32 = 16;

/// What a paired device asks its Mac to meet it with. `proof` shows it holds a token the Mac gave
/// it, without carrying the token: another writer to the same iCloud zone cannot make one.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Offer {
    pub id: String,
    /// The Mac's certificate fingerprint, what the pairing knows it by.
    pub host: String,
    pub candidates: Vec<SocketAddr>,
    /// Unix seconds.
    pub expires: u64,
    pub proof: String,
}

impl Offer {
    // Made by the phone, taken by the Mac.
    #[cfg_attr(feature = "host", allow(dead_code))]
    pub(crate) fn new(host: &str, token: &str, candidates: Vec<SocketAddr>) -> Result<Self> {
        let mut id = [0u8; 16];
        ring::rand::SystemRandom::new().fill(&mut id).map_err(|_| anyhow::anyhow!("no randomness for an offer"))?;
        let mut offer = Self {
            id: identity::hex(&id),
            host: host.to_owned(),
            candidates,
            expires: (unix() + OFFER).as_secs(),
            proof: String::new(),
        };
        offer.proof = identity::hex(hmac::sign(&key(&identity::digest(token)), offer.signed().as_bytes()).as_ref());
        Ok(offer)
    }

    /// Whether the holder of the token hashed as `digest` made this offer.
    #[cfg_attr(not(feature = "host"), allow(dead_code))]
    pub(crate) fn made_with(&self, digest: &str) -> bool {
        identity::unhex(&self.proof).is_some_and(|proof| hmac::verify(&key(digest), self.signed().as_bytes(), &proof).is_ok())
    }

    /// Still standing, and not dated further ahead than an offer lasts (with a minute for clocks
    /// that differ), so one kept back cannot be used later.
    #[cfg_attr(not(feature = "host"), allow(dead_code))]
    pub(crate) fn current(&self) -> bool {
        let now = unix().as_secs();
        self.expires + 60 > now && self.expires <= now + OFFER.as_secs() + 60
    }

    fn signed(&self) -> String {
        let candidates: Vec<String> = self.candidates.iter().map(ToString::to_string).collect();
        format!("cascade-offer-v1\n{}\n{}\n{}\n{}", self.id, self.host, self.expires, candidates.join(","))
    }
}

fn key(digest: &str) -> hmac::Key {
    hmac::Key::new(hmac::HMAC_SHA256, digest.as_bytes())
}

fn unix() -> Duration {
    SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default()
}

/// One UDP socket for both IP versions, or IPv4 alone where the system has no IPv6.
pub(crate) fn bind() -> Result<UdpSocket> {
    use socket2::{Domain, Protocol, Socket, Type};
    let both = || -> std::io::Result<Socket> {
        let socket = Socket::new(Domain::IPV6, Type::DGRAM, Some(Protocol::UDP))?;
        socket.set_only_v6(false)?;
        socket.bind(&SocketAddr::from((Ipv6Addr::UNSPECIFIED, 0)).into())?;
        Ok(socket)
    };
    let socket = both().or_else(|_| {
        let socket = Socket::new(Domain::IPV4, Type::DGRAM, Some(Protocol::UDP))?;
        socket.bind(&SocketAddr::from((Ipv4Addr::UNSPECIFIED, 0)).into())?;
        Ok::<_, std::io::Error>(socket)
    })
    .context("open a UDP socket")?;
    socket.set_nonblocking(true)?;
    Ok(socket.into())
}

/// `address` as `socket` sends to it: an IPv6 socket reaches IPv4 through mapped addresses.
fn through(socket: &UdpSocket, address: SocketAddr) -> SocketAddr {
    match (socket.local_addr(), address.ip()) {
        (Ok(SocketAddr::V6(_)), IpAddr::V4(v4)) => SocketAddr::new(v4.to_ipv6_mapped().into(), address.port()),
        _ => address,
    }
}

/// What `gather` learned of a socket.
pub(crate) struct Gathered {
    /// Where the other side may reach it, the likeliest from outside first.
    pub candidates: Vec<SocketAddr>,
    /// The STUN servers that were asked, to keep the router's mapping open with (`hold`): the phone's while it
    /// waits for an answer. The Mac dials out at once, which does the same.
    #[cfg_attr(feature = "host", allow(dead_code))]
    pub servers: Vec<SocketAddr>,
}

/// The addresses `socket` may be reached at: what each STUN server saw, then the device's own.
pub(crate) async fn gather(socket: &UdpSocket, servers: &[&str]) -> Result<Gathered> {
    let port = socket.local_addr()?.port();
    let servers = resolve(servers).await;
    let mut candidates = reflexive(socket, &servers).await;
    for address in own_addresses() {
        candidates.push(SocketAddr::new(address, port));
    }
    Ok(Gathered { candidates: usable(candidates), servers })
}

/// At most `CANDIDATES`, each once, none a packet could not go to or should not.
pub(crate) fn usable(candidates: Vec<SocketAddr>) -> Vec<SocketAddr> {
    let mut kept = Vec::new();
    for candidate in candidates {
        let candidate = SocketAddr::new(candidate.ip().to_canonical(), candidate.port());
        let sendable = candidate.port() != 0
            && match candidate.ip() {
                IpAddr::V4(ip) => !(ip.is_unspecified() || ip.is_broadcast() || ip.is_multicast() || ip.is_link_local() || ip.is_loopback() && !cfg!(test)),
                IpAddr::V6(ip) => !(ip.is_unspecified() || ip.is_multicast() || ip.is_unicast_link_local() || ip.is_loopback()),
            };
        if sendable && !kept.contains(&candidate) && kept.len() < CANDIDATES {
            kept.push(candidate);
        }
    }
    kept
}

/// The device's addresses, those reachable from anywhere (global IPv6) first.
pub(crate) fn own_addresses() -> Vec<IpAddr> {
    let mut addresses: Vec<IpAddr> = if_addrs::get_if_addrs()
        .unwrap_or_default()
        .into_iter()
        .filter(|interface| !interface.is_loopback() || cfg!(test))
        .map(|interface| interface.ip())
        .collect();
    addresses.sort_by_key(|address| !matches!(address, IpAddr::V6(ip) if (ip.segments()[0] & 0xe000) == 0x2000));
    addresses
}

/// One IPv4 and one IPv6 address for each server, since each version has a mapping of its own.
async fn resolve(servers: &[&str]) -> Vec<SocketAddr> {
    let found = join_all(servers.iter().map(|server| async move {
        let Ok(Ok(addresses)) = tokio::time::timeout(STUN_WAIT, tokio::net::lookup_host(*server)).await else { return Vec::new() };
        let addresses: Vec<SocketAddr> = addresses.collect();
        [addresses.iter().find(|a| a.is_ipv4()), addresses.iter().find(|a| a.is_ipv6())].into_iter().flatten().copied().collect()
    }))
    .await;
    found.into_iter().flatten().collect()
}

/// The addresses `servers` see `socket` at. Asked again while one is silent, since UDP loses
/// packets; done as soon as every one answered.
async fn reflexive(socket: &UdpSocket, servers: &[SocketAddr]) -> Vec<SocketAddr> {
    let Ok(listening) = socket.try_clone().and_then(tokio::net::UdpSocket::from_std) else { return Vec::new() };
    let mut transaction = [0u8; 12];
    if ring::rand::SystemRandom::new().fill(&mut transaction).is_err() {
        return Vec::new();
    }
    let mut waiting: Vec<SocketAddr> = servers.to_vec();
    let mut seen = Vec::new();
    let mut again = tokio::time::interval(Duration::from_millis(400));
    let deadline = tokio::time::sleep(STUN_WAIT);
    tokio::pin!(deadline);
    let mut buffer = [0u8; 576];
    while !waiting.is_empty() {
        tokio::select! {
            _ = &mut deadline => break,
            _ = again.tick() => {
                for server in &waiting {
                    let _ = listening.send_to(&stun_request(&transaction), through(socket, *server)).await;
                }
            }
            received = listening.recv_from(&mut buffer) => {
                let Ok((length, from)) = received else { continue };
                let from = SocketAddr::new(from.ip().to_canonical(), from.port());
                let Some(at) = waiting.iter().position(|server| *server == from) else { continue };
                if let Some(address) = stun_answer(&buffer[..length], &transaction) {
                    waiting.swap_remove(at);
                    seen.push(address);
                }
            }
        }
    }
    seen
}

const STUN_COOKIE: [u8; 4] = [0x21, 0x12, 0xa4, 0x42];

/// A STUN binding request (RFC 8489): no attributes.
fn stun_request(transaction: &[u8; 12]) -> [u8; 20] {
    let mut request = [0u8; 20];
    request[1] = 0x01;
    request[4..8].copy_from_slice(&STUN_COOKIE);
    request[8..].copy_from_slice(transaction);
    request
}

/// The XOR-MAPPED-ADDRESS of the answer to `transaction`.
fn stun_answer(packet: &[u8], transaction: &[u8; 12]) -> Option<SocketAddr> {
    if packet.get(..2)? != [0x01, 0x01] || packet.get(4..8)? != STUN_COOKIE || packet.get(8..20)? != transaction {
        return None;
    }
    let mut attributes = packet.get(20..)?;
    while attributes.len() >= 4 {
        let kind = u16::from_be_bytes([attributes[0], attributes[1]]);
        let length = usize::from(u16::from_be_bytes([attributes[2], attributes[3]]));
        let value = attributes.get(4..4 + length)?;
        if kind == 0x0020 {
            let port = u16::from_be_bytes([*value.get(2)?, *value.get(3)?]) ^ 0x2112;
            let mut mask = [0u8; 16];
            mask[..4].copy_from_slice(&STUN_COOKIE);
            mask[4..].copy_from_slice(transaction);
            let plain: Vec<u8> = value.get(4..)?.iter().zip(mask).map(|(byte, mask)| byte ^ mask).collect();
            let ip: IpAddr = match value.get(1)? {
                1 => <[u8; 4]>::try_from(plain.get(..4)?).ok()?.into(),
                2 => <[u8; 16]>::try_from(plain.get(..16)?).ok()?.into(),
                _ => return None,
            };
            return Some(SocketAddr::new(ip, port));
        }
        attributes = attributes.get(4 + length.next_multiple_of(4)..)?;
    }
    None
}

/// Sends a byte to each of `to` until dropped by its caller: outgoing packets are what makes this
/// side's router let the other's in, and keeps the address it was seen at its own. QUIC drops them.
pub(crate) async fn hold(socket: UdpSocket, to: Vec<SocketAddr>, every: Duration) {
    loop {
        for address in &to {
            let _ = socket.send_to(&[0], through(&socket, *address));
        }
        tokio::time::sleep(every).await;
    }
}

fn transport() -> Arc<quinn::TransportConfig> {
    let mut config = quinn::TransportConfig::default();
    config
        .max_idle_timeout(Some(IDLE.try_into().expect("a short idle timeout")))
        .keep_alive_interval(Some(KEEP_ALIVE))
        // The first packets often find the other router still shut: try again soon.
        .initial_rtt(Duration::from_millis(100))
        .max_concurrent_bidi_streams(STREAMS.into())
        .max_concurrent_uni_streams(0u32.into());
    Arc::new(config)
}

/// The Mac's end: accepts on `socket` as the listener's certificate.
#[cfg_attr(not(feature = "host"), allow(dead_code))]
pub(crate) fn serve(socket: UdpSocket, tls: rustls::ServerConfig) -> Result<quinn::Endpoint> {
    let mut config = quinn::ServerConfig::with_crypto(Arc::new(quinn::crypto::rustls::QuicServerConfig::try_from(tls)?));
    config.transport_config(transport());
    Ok(quinn::Endpoint::new(quinn::EndpointConfig::default(), Some(config), socket, Arc::new(quinn::TokioRuntime))?)
}

/// The phone's end: tries every candidate at once and keeps the first that proves to be the Mac
/// with `fingerprint`.
#[cfg_attr(feature = "host", allow(dead_code))]
pub(crate) async fn dial(socket: UdpSocket, fingerprint: &str, candidates: &[SocketAddr]) -> Result<quinn::Connection> {
    let mut endpoint = quinn::Endpoint::new(quinn::EndpointConfig::default(), None, socket, Arc::new(quinn::TokioRuntime))?;
    let tls = quinn::crypto::rustls::QuicClientConfig::try_from(identity::pinned_client_config(fingerprint)?)?;
    let mut config = quinn::ClientConfig::new(Arc::new(tls));
    config.transport_config(transport());
    endpoint.set_default_client_config(config);
    let mut attempts: FuturesUnordered<_> =
        candidates.iter().filter_map(|candidate| endpoint.connect(*candidate, "cascade").ok()).collect();
    tokio::time::timeout(TRY, async {
        while let Some(attempt) = attempts.next().await {
            if let Ok(connection) = attempt {
                return Some(connection);
            }
        }
        None
    })
    .await
    .ok()
    .flatten()
    .context("These networks didn’t allow a direct connection.")
}

/// Whether the two ends agreed on the compressed records, as the TLS connection's ALPN says.
pub(crate) fn packed(connection: &quinn::Connection) -> bool {
    connection
        .handshake_data()
        .and_then(|data| data.downcast::<quinn::crypto::rustls::HandshakeData>().ok())
        .is_some_and(|data| data.protocol.as_deref() == Some(super::compression::PROTOCOL))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_stun_answer_gives_the_address_seen() {
        let transaction = [7u8; 12];
        let mut answer = vec![0x01, 0x01, 0, 20, 0x21, 0x12, 0xa4, 0x42];
        answer.extend(transaction);
        // An attribute to skip, its three bytes padded to four; then 203.0.113.9:4242.
        answer.extend([0x80, 0x22, 0, 3, b'a', b'b', b'c', 0]);
        answer.extend([0, 0x20, 0, 8, 0, 1]);
        answer.extend((4242u16 ^ 0x2112).to_be_bytes());
        answer.extend([203 ^ 0x21, 0x12, 113 ^ 0xa4, 9 ^ 0x42]);
        assert_eq!(stun_answer(&answer, &transaction), Some("203.0.113.9:4242".parse().unwrap()));
        assert_eq!(stun_answer(&answer, &[8; 12]), None, "another request's answer");
        for length in 0..answer.len() {
            assert_eq!(stun_answer(&answer[..length], &transaction), None);
        }
    }

    #[test]
    fn an_offer_is_the_token_holders_and_for_a_while() {
        let offer = Offer::new("host", "token", vec!["203.0.113.9:1".parse().unwrap()]).unwrap();
        assert!(offer.current() && offer.made_with(&identity::digest("token")));
        assert!(!offer.made_with(&identity::digest("another")));
        let mut moved = offer.clone();
        moved.candidates = vec!["198.51.100.1:1".parse().unwrap()];
        assert!(!moved.made_with(&identity::digest("token")), "its addresses are part of the proof");
        assert!(!Offer { expires: offer.expires - 200, ..offer.clone() }.current());
        assert!(!Offer { expires: offer.expires + 600, ..offer }.current());
    }

    #[test]
    fn only_addresses_worth_a_packet_are_tried() {
        let given = ["0.0.0.0:1", "255.255.255.255:9", "224.0.0.1:9", "[fe80::1]:9", "203.0.113.9:0", "203.0.113.9:9", "[::ffff:203.0.113.9]:9", "[2001:db8::1]:9"];
        let kept = usable(given.iter().map(|a| a.parse().unwrap()).collect());
        assert_eq!(kept, ["203.0.113.9:9".parse().unwrap(), "[2001:db8::1]:9".parse::<SocketAddr>().unwrap()]);
    }
}
