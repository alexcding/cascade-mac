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
const STUN_WAIT: Duration = Duration::from_secs(3);
/// The most addresses one side offers or tries.
pub(crate) const CANDIDATES: usize = 12;
/// How long both sides try each other's addresses.
pub(crate) const TRY: Duration = Duration::from_secs(12);
/// And where the phone's network changes ports, which takes finding one that both let through.
const SEARCH: Duration = Duration::from_secs(25);
/// How long the Mac has to say it has a connection too, while others are tried.
const CONFIRM: Duration = if cfg!(test) { Duration::from_millis(700) } else { Duration::from_secs(4) };
/// Ports the phone opens at once then. With the Mac's packets to `PROBES` ports every tenth of a second, whose
/// answers its router lets in for half a minute, a pair is as good as certain (one in a hundred misses).
const DOORS: usize = 256;
const PROBES: usize = 10;
/// How long an offer stands: iCloud may take most of a minute to bring it and its answer back.
pub(crate) const OFFER: Duration = Duration::from_secs(90);
/// A tunnel that heard nothing for this long is gone. iOS stops the phone's app soon after the person leaves
/// it, and one looked at again within this goes on at once, without iCloud. The phone finds a Mac that is
/// gone much sooner by itself (`ios/Transport`, `tunnel::watch`).
const IDLE: Duration = Duration::from_secs(300);
const KEEP_ALIVE: Duration = Duration::from_secs(5);
/// Streams a client may hold at once, each what a TLS connection is on the listener: another Mac has one for each
/// terminal it shows.
const STREAMS: u32 = 64;
/// What the Mac holds unread of a connection's streams together before a token was shown on it, and how many it may have: the
/// port is open to anyone. More than a device opens before it asks anything (`pool::warm`), or it would wait on itself.
const UNPROVEN: u32 = 64 * 1024;
const UNPROVEN_STREAMS: u32 = 16;
/// Sent before the first answer: a list goes in one trip.
const FIRST: u64 = 32 * 1200;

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

/// A UDP socket at `address`, for both IP versions where that is every IPv6 one.
#[cfg_attr(not(feature = "host"), allow(dead_code))]
pub(crate) fn bind_at(address: SocketAddr) -> std::io::Result<UdpSocket> {
    use socket2::{Domain, Protocol, Socket, Type};
    let socket = Socket::new(Domain::for_address(address), Type::DGRAM, Some(Protocol::UDP))?;
    if address.is_ipv6() {
        socket.set_only_v6(false)?;
    }
    socket.bind(&address.into())?;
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

/// The public IPv4 addresses among `candidates`: where NAT is, and so where ports are changed.
fn public(candidates: &[SocketAddr]) -> Vec<SocketAddr> {
    let shared = |ip: Ipv4Addr| ip.octets()[0] == 100 && ip.octets()[1] & 0xc0 == 64 || ip.octets()[..3] == [192, 0, 0];
    candidates.iter().filter(|one| matches!(one.ip(), IpAddr::V4(ip) if !(ip.is_private() || ip.is_loopback() || ip.is_link_local() || shared(ip)))).copied().collect()
}

/// Whether the network behind `candidates` gives a socket another port for each address it sends to: the STUN
/// servers saw one public IPv4 address at several. None of them is then the one the other end would be let in at,
/// and both ends search for one (`search`, `probe`).
pub(crate) fn port_varies(candidates: &[SocketAddr]) -> bool {
    let public = public(candidates);
    public.iter().enumerate().any(|(at, one)| public[..at].iter().any(|other| other.ip() == one.ip() && other.port() != one.port()))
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

/// How long the other servers have once two told the IPv4 port, which is what `port_varies` needs: from one alone a
/// network that changes ports looks like one that does not, and nothing is searched for.
const STUN_REST: Duration = Duration::from_millis(500);

/// The addresses `servers` see `socket` at. Asked again while one is silent, since UDP loses
/// packets; done as soon as every one answered that this network has a way to. Just after it changed there may be
/// a way to none yet, so with nothing told they are all asked again.
async fn reflexive(socket: &UdpSocket, servers: &[SocketAddr]) -> Vec<SocketAddr> {
    let Ok(listening) = socket.try_clone().and_then(tokio::net::UdpSocket::from_std) else { return Vec::new() };
    let mut transaction = [0u8; 12];
    if ring::rand::SystemRandom::new().fill(&mut transaction).is_err() {
        return Vec::new();
    }
    let mut waiting: Vec<SocketAddr> = servers.to_vec();
    let mut refused: Vec<SocketAddr> = Vec::new();
    let mut seen: Vec<SocketAddr> = Vec::new();
    let mut again = tokio::time::interval(Duration::from_millis(400));
    let deadline = tokio::time::sleep(STUN_WAIT);
    tokio::pin!(deadline);
    let mut buffer = [0u8; 576];
    while waiting.iter().any(|server| seen.is_empty() || !refused.contains(server)) {
        tokio::select! {
            _ = &mut deadline => break,
            _ = again.tick() => {
                refused.clear();
                for server in &waiting {
                    // Refused here is a server of an IP version this network has not.
                    if listening.send_to(&stun_request(&transaction), through(socket, *server)).await.is_err() {
                        refused.push(*server);
                    }
                }
            }
            received = listening.recv_from(&mut buffer) => {
                let Ok((length, from)) = received else { continue };
                let from = SocketAddr::new(from.ip().to_canonical(), from.port());
                let Some(at) = waiting.iter().position(|server| *server == from) else { continue };
                if let Some(address) = stun_answer(&buffer[..length], &transaction) {
                    waiting.swap_remove(at);
                    seen.push(address);
                    let rest = tokio::time::Instant::now() + STUN_REST;
                    let told = seen.iter().filter(|one| one.is_ipv4()).count() > 1 || !waiting.iter().any(|one| one.is_ipv4() && !refused.contains(one));
                    if told && rest < deadline.deadline() {
                        deadline.as_mut().reset(rest);
                    }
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

/// The Mac's part when the phone's network changes ports: a byte to one port after another of the phone's public
/// address, until dropped by its caller. Each opens this side's router to that port, and one that meets a port the
/// phone opened (`search`) arrives. Most of them anywhere, as the ports of a carrier measured were, and some near
/// those the phone was seen at, since others give a phone its ports from one block. Never to an address that is
/// not public.
#[cfg_attr(not(feature = "host"), allow(dead_code))]
pub(crate) async fn probe(socket: UdpSocket, seen: Vec<SocketAddr>) {
    let seen = public(&seen);
    let Some(address) = seen.first().map(SocketAddr::ip).filter(|_| port_varies(&seen)) else { return std::future::pending().await };
    let ports: Vec<u16> = seen.iter().filter(|one| one.ip() == address).map(SocketAddr::port).collect();
    let (mut near, mut far) = (nearby(&ports).into_iter().cycle(), anywhere().into_iter().cycle());
    let mut every = tokio::time::interval(Duration::from_millis(100));
    loop {
        every.tick().await;
        for port in near.by_ref().take(PROBES / 5).chain(far.by_ref().take(PROBES - PROBES / 5)) {
            let _ = socket.send_to(&[0], through(&socket, SocketAddr::new(address, port)));
        }
    }
}

/// The ports beside those seen, the closest first.
fn nearby(seen: &[u16]) -> Vec<u16> {
    let mut ports = Vec::new();
    let mut taken = std::collections::HashSet::new();
    for distance in 0..=512i32 {
        for port in seen {
            for near in [i32::from(*port) + distance, i32::from(*port) - distance] {
                if (1024..=65535).contains(&near) && taken.insert(near) {
                    ports.push(near as u16);
                }
            }
        }
    }
    ports
}

/// Every port a network gives out, in no order.
fn anywhere() -> Vec<u16> {
    let mut ports: Vec<u16> = (1024..=65535).collect();
    let mut random = vec![0u8; ports.len() * 4];
    if ring::rand::SystemRandom::new().fill(&mut random).is_ok() {
        for (at, bytes) in random.chunks_exact(4).enumerate().skip(1) {
            let other = u32::from_be_bytes(bytes.try_into().expect("four bytes")) as usize % (at + 1);
            ports.swap(at, other);
        }
    }
    ports
}

/// A packet the Mac's end answers by itself: QUIC of a version nobody has (RFC 9000, 6.3), full sized as it must
/// be. An answer says this socket gets through both routers.
fn knock() -> Vec<u8> {
    let mut packet = vec![0u8; 1200];
    packet[0] = 0xc0;
    packet[1..5].copy_from_slice(&[0x1a, 0x2a, 0x3a, 0x4a]);
    packet[5] = 8;
    let _ = ring::rand::SystemRandom::new().fill(&mut packet[6..14]);
    packet
}

/// One of the phone's ports: the socket and the Mac's address it heard from, once it did.
async fn door(mac: Vec<SocketAddr>) -> Option<(UdpSocket, SocketAddr)> {
    let socket = tokio::net::UdpSocket::from_std(bind().ok()?).ok()?;
    let plain = socket.local_addr().ok()?.is_ipv4();
    let to = |address: SocketAddr| match address.ip() {
        IpAddr::V4(v4) if !plain => SocketAddr::new(v4.to_ipv6_mapped().into(), address.port()),
        _ => address,
    };
    let knock = knock();
    let mut every = tokio::time::interval(Duration::from_secs(1));
    let (mut sent, mut buffer) = (0, [0u8; 1500]);
    loop {
        tokio::select! {
            _ = every.tick() => {
                // Two that ask for an answer, and then only what keeps the port open: a phone pays for its data.
                let packet = if sent < 2 { &knock[..] } else { &[0] };
                sent += 1;
                for address in &mac {
                    let _ = socket.send_to(packet, to(*address)).await;
                }
            }
            received = socket.recv_from(&mut buffer) => {
                let Ok((_, from)) = received else { continue };
                let from = SocketAddr::new(from.ip().to_canonical(), from.port());
                if mac.contains(&from) {
                    return Some((socket.into_std().ok()?, from));
                }
            }
        }
    }
}

/// The connection once the Mac has it too. This end calls it made as soon as the Mac's part came, and where the way
/// back is shut by then nothing more is ever heard on it: the Mac says when it has this end's part.
async fn confirmed(attempt: quinn::Connecting) -> Option<quinn::Connection> {
    let connection = attempt.await.ok()?;
    let told = async {
        while connection.stats().frame_rx.handshake_done == 0 {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    };
    tokio::time::timeout(CONFIRM, told).await.ok()?;
    Some(connection)
}

/// Lets this process hold the search's sockets beside its own files: an app may start with 256 in all.
fn make_room() {
    let mut limit = libc::rlimit { rlim_cur: 0, rlim_max: 0 };
    let wanted = 4 * DOORS as libc::rlim_t;
    // SAFETY: both calls only read or write the struct they are given.
    unsafe {
        if libc::getrlimit(libc::RLIMIT_NOFILE, &mut limit) == 0 && limit.rlim_cur < wanted {
            limit.rlim_cur = wanted.min(limit.rlim_max);
            libc::setrlimit(libc::RLIMIT_NOFILE, &limit);
        }
    }
}

/// The phone's part when its network changes ports: many sockets to the Mac's public address, each with a port of
/// its own out there, and a connection by the first the Mac is heard at.
async fn search(fingerprint: &str, mac: Vec<SocketAddr>) -> Option<quinn::Connection> {
    if mac.is_empty() {
        return None;
    }
    make_room();
    let mut doors = tokio::task::JoinSet::new();
    for _ in 0..DOORS {
        doors.spawn(door(mac.clone()));
    }
    let mut attempts = FuturesUnordered::new();
    loop {
        tokio::select! {
            Some(open) = doors.join_next() => {
                let Ok(Some((socket, address))) = open else { continue };
                let Ok(endpoint) = client(socket, fingerprint, IDLE, KEEP_ALIVE) else { continue };
                if let Ok(attempt) = endpoint.connect(address, "cascade") {
                    attempts.push(confirmed(attempt));
                }
            }
            Some(attempt) = attempts.next() => {
                if attempt.is_some() {
                    return attempt;
                }
            }
            else => return None,
        }
    }
}

fn transport(idle: Duration, word: Duration) -> quinn::TransportConfig {
    let mut config = quinn::TransportConfig::default();
    let mut pace = quinn::congestion::CubicConfig::default();
    pace.initial_window(FIRST);
    config
        .congestion_controller_factory(Arc::new(pace))
        .max_idle_timeout(Some(idle.try_into().expect("a short idle timeout")))
        .keep_alive_interval(Some(word))
        // The first packets often find the other router still shut: try again soon.
        .initial_rtt(Duration::from_millis(100))
        .max_concurrent_bidi_streams(STREAMS.into())
        .max_concurrent_uni_streams(0u32.into());
    config
}

/// A token was shown on `connection`: it has its streams from now on, each with a window of its own.
#[cfg_attr(not(feature = "host"), allow(dead_code))]
pub(crate) fn proven(connection: &quinn::Connection) {
    connection.set_receive_window(quinn::VarInt::MAX);
    connection.set_max_concurrent_bi_streams(STREAMS.into());
}

/// The Mac's end: accepts on `socket` as the listener's certificate.
#[cfg_attr(not(feature = "host"), allow(dead_code))]
pub(crate) fn serve(socket: UdpSocket, tls: rustls::ServerConfig) -> Result<quinn::Endpoint> {
    let mut config = quinn::ServerConfig::with_crypto(Arc::new(quinn::crypto::rustls::QuicServerConfig::try_from(tls)?));
    let mut limits = transport(IDLE, KEEP_ALIVE);
    limits.receive_window(UNPROVEN.into()).max_concurrent_bidi_streams(UNPROVEN_STREAMS.into());
    config.transport_config(Arc::new(limits));
    Ok(quinn::Endpoint::new(quinn::EndpointConfig::default(), Some(config), socket, Arc::new(quinn::TokioRuntime))?)
}

/// This end of connections that are closed once nothing was heard on them for `idle`, and are never quiet for longer than `word`.
pub(crate) fn client(socket: UdpSocket, fingerprint: &str, idle: Duration, word: Duration) -> Result<quinn::Endpoint> {
    let mut endpoint = quinn::Endpoint::new(quinn::EndpointConfig::default(), None, socket, Arc::new(quinn::TokioRuntime))?;
    let tls = quinn::crypto::rustls::QuicClientConfig::try_from(identity::pinned_client_config(fingerprint)?)?;
    let mut config = quinn::ClientConfig::new(Arc::new(tls));
    config.transport_config(Arc::new(transport(idle, word)));
    endpoint.set_default_client_config(config);
    Ok(endpoint)
}

/// The phone's end: tries every candidate at once and keeps the first that proves to be the Mac
/// with `fingerprint`. With `port_varies` (this network's), it searches for a port as well.
#[cfg_attr(feature = "host", allow(dead_code))]
pub(crate) async fn dial(socket: UdpSocket, fingerprint: &str, candidates: &[SocketAddr], port_varies: bool) -> Result<quinn::Connection> {
    let endpoint = client(socket, fingerprint, IDLE, KEEP_ALIVE)?;
    let mut attempts: FuturesUnordered<_> =
        candidates.iter().filter_map(|candidate| endpoint.connect(*candidate, "cascade").ok()).map(confirmed).collect();
    let straight = async {
        while let Some(attempt) = attempts.next().await {
            if attempt.is_some() {
                return attempt;
            }
        }
        None
    };
    let searched = async { if port_varies { search(fingerprint, public(candidates)).await } else { None } };
    tokio::time::timeout(if port_varies { SEARCH } else { TRY }, async {
        tokio::select! {
            Some(connection) = straight => Some(connection),
            Some(connection) = searched => Some(connection),
            else => None,
        }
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
    fn a_carrier_that_changes_ports_is_told_from_one_that_does_not() {
        let varies = |given: &[&str]| port_varies(&given.iter().map(|a| a.parse().unwrap()).collect::<Vec<_>>());
        assert!(varies(&["203.0.113.9:1", "10.0.0.2:9", "203.0.113.9:2"]));
        assert!(!varies(&["203.0.113.9:9", "10.0.0.2:9", "10.0.0.2:8", "[2001:db8::1]:9"]));
    }

    #[test]
    fn every_port_is_tried_once_and_the_seen_ones_first() {
        let near = nearby(&[2000, 65530]);
        assert_eq!(near[..2], [2000, 65530]);
        assert!(near.contains(&1488) && near.contains(&65535) && !near.contains(&3000));
        let mut all = anywhere();
        assert_ne!(all[..8], [1024, 1025, 1026, 1027, 1028, 1029, 1030, 1031]);
        all.sort_unstable();
        assert_eq!(all, (1024..=65535).collect::<Vec<u16>>());
    }

    #[tokio::test]
    async fn a_searched_port_that_the_mac_answers_at_carries_the_connection() {
        let host = identity::Identity::generate(None).unwrap();
        let socket = bind().unwrap();
        let mac = SocketAddr::from((Ipv4Addr::LOCALHOST, socket.local_addr().unwrap().port()));
        let endpoint = serve(socket, host.server_config().unwrap()).unwrap();
        let server = tokio::spawn(async move {
            while let Some(incoming) = endpoint.accept().await {
                tokio::spawn(async move { if let Ok(connection) = incoming.await { connection.closed().await; } });
            }
        });
        let found = tokio::time::timeout(Duration::from_secs(10), search(&host.fingerprint(), vec![mac])).await.unwrap().unwrap();
        assert!(found.close_reason().is_none());
        server.abort();
    }

    #[tokio::test]
    async fn a_connection_only_this_end_has_is_not_taken() {
        let host = identity::Identity::generate(None).unwrap();
        let socket = bind().unwrap();
        let mac = SocketAddr::from((Ipv4Addr::LOCALHOST, socket.local_addr().unwrap().port()));
        let endpoint = serve(socket, host.server_config().unwrap()).unwrap();
        tokio::spawn(async move {
            while let Some(incoming) = endpoint.accept().await {
                tokio::spawn(async move { if let Ok(connection) = incoming.await { connection.closed().await; } });
            }
        });
        // A way whose first packet gets there and is answered, and that then shuts.
        let way = tokio::net::UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let shut = way.local_addr().unwrap();
        tokio::spawn(async move {
            let (mut phones, mut buffer) = (Vec::new(), [0u8; 2000]);
            while let Ok((length, from)) = way.recv_from(&mut buffer).await {
                if from == mac {
                    let _ = way.send_to(&buffer[..length], *phones.last().unwrap()).await;
                } else if !phones.contains(&from) {
                    phones.push(from);
                    let _ = way.send_to(&buffer[..length], mac).await;
                }
            }
        });
        let phone = client(bind().unwrap(), &host.fingerprint(), IDLE, KEEP_ALIVE).unwrap();
        assert!(phone.connect(shut, "cascade").unwrap().await.is_ok(), "this end takes it for made");
        let phone = client(bind().unwrap(), &host.fingerprint(), IDLE, KEEP_ALIVE).unwrap();
        assert!(confirmed(phone.connect(shut, "cascade").unwrap()).await.is_none());
        assert!(confirmed(phone.connect(mac, "cascade").unwrap()).await.is_some());
    }

    #[tokio::test]
    async fn a_slow_servers_word_on_the_port_is_waited_for() {
        let server = |port: u16, late: u64| {
            let socket = UdpSocket::bind("127.0.0.1:0").unwrap();
            let address = socket.local_addr().unwrap();
            std::thread::spawn(move || {
                let mut buffer = [0u8; 100];
                let (_, from) = socket.recv_from(&mut buffer).unwrap();
                std::thread::sleep(Duration::from_millis(late));
                let mut answer = vec![0x01, 0x01, 0, 12];
                answer.extend(&buffer[4..20]);
                answer.extend([0, 0x20, 0, 8, 0, 1]);
                answer.extend((port ^ 0x2112).to_be_bytes());
                answer.extend([203 ^ 0x21, 0x12, 113 ^ 0xa4, 9 ^ 0x42]);
                socket.send_to(&answer, from).unwrap();
            });
            address
        };
        let seen = reflexive(&bind().unwrap(), &[server(1111, 0), server(2222, 1200)]).await;
        assert!(port_varies(&seen), "{seen:?}");
    }

    #[tokio::test]
    async fn a_byte_from_the_mac_opens_a_door_and_a_strangers_does_not() {
        let (mac, stranger) = (UdpSocket::bind("127.0.0.1:0").unwrap(), UdpSocket::bind("127.0.0.1:0").unwrap());
        mac.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
        let address = mac.local_addr().unwrap();
        let mut opening = tokio::spawn(door(vec![address]));
        let (mac, at) = tokio::task::spawn_blocking(move || {
            let mut buffer = [0u8; 1500];
            let (length, at) = mac.recv_from(&mut buffer).unwrap();
            assert_eq!(length, 1200);
            (mac, at)
        }).await.unwrap();
        stranger.send_to(&[0], at).unwrap();
        assert!(tokio::time::timeout(Duration::from_millis(200), &mut opening).await.is_err());
        mac.send_to(&[0], at).unwrap();
        assert_eq!(opening.await.unwrap().unwrap().1, address);
    }

    #[test]
    fn only_addresses_worth_a_packet_are_tried() {
        let given = ["0.0.0.0:1", "255.255.255.255:9", "224.0.0.1:9", "[fe80::1]:9", "203.0.113.9:0", "203.0.113.9:9", "[::ffff:203.0.113.9]:9", "[2001:db8::1]:9"];
        let kept = usable(given.iter().map(|a| a.parse().unwrap()).collect());
        assert_eq!(kept, ["203.0.113.9:9".parse().unwrap(), "[2001:db8::1]:9".parse::<SocketAddr>().unwrap()]);
    }
}
