//! A port on the router forwarded to a UDP port here, for as long as it is held, asked of macOS's
//! own Bonjour service (NAT-PMP, PCP or UPnP, whichever the router speaks). It lets a phone in
//! whose carrier gives it another port for every address, which hole punching alone cannot.

use std::{
    ffi::c_void,
    net::{IpAddr, Ipv4Addr, SocketAddr},
    sync::Mutex,
    time::{Duration, Instant},
};

/// How long the router may take; most answer in well under a second, and one that cannot never does.
const WAIT: Duration = Duration::from_millis(2500);
/// And one that did not at the last try on this network, asked all the same: the device is waiting.
const BRIEFLY: Duration = Duration::from_millis(300);
/// For how long that try counts.
const REMEMBERED: Duration = Duration::from_secs(3600);
/// Asked for this long, and renewed by the system while held.
const LEASE: u32 = 120;
const UDP: u32 = 0x10;

type Service = *mut c_void;
type Reply = extern "C" fn(Service, u32, u32, i32, u32, u32, u16, u16, u32, *mut c_void);

extern "C" {
    fn DNSServiceNATPortMappingCreate(service: *mut Service, flags: u32, interface: u32, protocol: u32, internal: u16, external: u16, ttl: u32, reply: Reply, context: *mut c_void) -> i32;
    fn DNSServiceRefSockFD(service: Service) -> i32;
    fn DNSServiceProcessResult(service: Service) -> i32;
    fn DNSServiceRefDeallocate(service: Service);
}

/// The forwarded port; dropping it gives it back.
pub(super) struct Mapping {
    service: Service,
    pub address: SocketAddr,
}

// Used by one thread at a time: made on a blocking one, then only dropped.
unsafe impl Send for Mapping {}

impl Drop for Mapping {
    fn drop(&mut self) {
        unsafe { DNSServiceRefDeallocate(self.service) }
    }
}

extern "C" fn replied(_: Service, _: u32, _: u32, error: i32, address: u32, _: u32, _: u16, port: u16, _: u32, context: *mut c_void) {
    // `context` is `open`'s local, which outlives every call made from its `DNSServiceProcessResult`.
    let found = unsafe { &mut *context.cast::<Option<SocketAddr>>() };
    // Both come in network order. No address is a router that cannot, or has not answered yet.
    let (address, port) = (Ipv4Addr::from(u32::from_be(address)), u16::from_be(port));
    if error == 0 && port != 0 && reachable(address) {
        *found = Some(SocketAddr::from((address, port)));
    }
}

/// A router behind another one forwards an address nobody outside can reach.
fn reachable(address: Ipv4Addr) -> bool {
    let shared = address.octets()[0] == 100 && address.octets()[1] & 0xc0 == 64;
    !(address.is_unspecified() || address.is_private() || address.is_loopback() || address.is_link_local() || shared)
}

/// The network whose router forwarded nothing, as this Mac's addresses on it, and when it was asked.
static REFUSED: Mutex<Option<(Vec<IpAddr>, Instant)>> = Mutex::new(None);

/// Forwards a port to `port`, or None when the router does not.
pub(super) async fn open(port: u16) -> Option<Mapping> {
    let mut network = super::punch::own_addresses();
    network.retain(IpAddr::is_ipv4);
    let refused = REFUSED.lock().unwrap_or_else(|poisoned| poisoned.into_inner()).as_ref()
        .is_some_and(|(on, at)| *on == network && at.elapsed() < REMEMBERED);
    let mapping = ask(port, if refused { BRIEFLY } else { WAIT }).await;
    if mapping.is_some() || !refused {
        *REFUSED.lock().unwrap_or_else(|poisoned| poisoned.into_inner()) = mapping.is_none().then(|| (network, Instant::now()));
    }
    mapping
}

async fn ask(port: u16, wait: Duration) -> Option<Mapping> {
    tokio::task::spawn_blocking(move || {
        let mut found: Option<SocketAddr> = None;
        let mut service: Service = std::ptr::null_mut();
        let started = unsafe { DNSServiceNATPortMappingCreate(&mut service, 0, 0, UDP, port.to_be(), 0, LEASE, replied, (&raw mut found).cast()) };
        if started != 0 {
            return None;
        }
        // From here `service` is given back whichever way this ends.
        let mut mapping = Mapping { service, address: SocketAddr::from((Ipv4Addr::UNSPECIFIED, 0)) };
        let until = Instant::now() + wait;
        while let Some(left) = until.checked_duration_since(Instant::now()) {
            let mut ready = libc::pollfd { fd: unsafe { DNSServiceRefSockFD(service) }, events: libc::POLLIN, revents: 0 };
            if unsafe { libc::poll(&mut ready, 1, left.as_millis() as i32) } <= 0 || unsafe { DNSServiceProcessResult(service) } != 0 {
                break;
            }
            // SAFETY of the read: written only inside the call above.
            if let Some(address) = unsafe { std::ptr::read_volatile(&found) } {
                mapping.address = address;
                return Some(mapping);
            }
        }
        None
    })
    .await
    .ok()
    .flatten()
}

#[test]
fn a_router_behind_another_is_no_way_in() {
    for address in ["0.0.0.0", "10.0.0.1", "192.168.1.1", "100.64.0.1", "169.254.1.1"] {
        assert!(!reachable(address.parse().unwrap()), "{address}");
    }
    assert!(reachable("203.0.113.9".parse().unwrap()) && reachable("100.128.0.1".parse().unwrap()));
}
