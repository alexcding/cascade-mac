use super::*;
use block2::{DynBlock, RcBlock};

unsafe extern "C" {
    fn cascade_peer_start(events: &DynBlock<dyn Fn(i32, *const u8, usize)>) -> *mut c_void;
    fn cascade_peer_answer(peer: *mut c_void, sdp: *const c_char);
    fn cascade_peer_quiet(peer: *mut c_void, quiet: bool);
    fn cascade_peer_mute(peer: *mut c_void, muted: bool);
    fn cascade_peer_send(peer: *mut c_void, data: *const u8, size: usize) -> bool;
    fn cascade_peer_stop(peer: *mut c_void);
}

pub enum Event {
    Offer(String),
    Open,
    Closed,
    Message(Vec<u8>),
}

/// Main-thread owner. Audio is disabled until the data channel opens.
pub struct Peer(NonNull<c_void>);
impl Peer {
    pub fn new(receive: impl Fn(Event) + Send + Sync + 'static) -> Option<Self> {
        let events = RcBlock::new(move |kind: i32, data: *const u8, size: usize| {
            let bytes = if data.is_null() || size > 65536 {
                &[]
            } else {
                // SAFETY: Native NSData owns these bytes for this callback.
                unsafe { std::slice::from_raw_parts(data, size) }
            };
            let event = match kind {
                0 => Event::Offer(String::from_utf8_lossy(bytes).into_owned()),
                1 => Event::Open,
                3 => Event::Message(bytes.to_vec()),
                _ => Event::Closed,
            };
            let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| receive(event)));
        });
        // SAFETY: The peer copies the escaping block and returns a retained object.
        NonNull::new(unsafe { cascade_peer_start(&events) }).map(Self)
    }
    pub fn answer(&self, sdp: &str) -> bool {
        let Ok(sdp) = CString::new(sdp) else {
            return false;
        };
        // SAFETY: The peer copies the SDP before scheduling negotiation.
        unsafe { cascade_peer_answer(self.0.as_ptr(), sdp.as_ptr()) }
        true
    }
    pub fn quiet(&self, quiet: bool) {
        // SAFETY: The live peer owns both the connection and remote receivers.
        unsafe { cascade_peer_quiet(self.0.as_ptr(), quiet) }
    }
    pub fn mute(&self, muted: bool) {
        // SAFETY: The peer lives until Drop.
        unsafe { cascade_peer_mute(self.0.as_ptr(), muted) }
    }
    pub fn send(&self, data: &[u8]) -> bool {
        // SAFETY: Native code copies all bytes before returning.
        unsafe { cascade_peer_send(self.0.as_ptr(), data.as_ptr(), data.len()) }
    }
}
impl Drop for Peer {
    fn drop(&mut self) {
        // SAFETY: Exactly one owner releases the retained peer and its microphone.
        unsafe { cascade_peer_stop(self.0.as_ptr()) }
    }
}
