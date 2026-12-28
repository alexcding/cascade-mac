//! macOS Bonjour handles. Drop on the same window thread that acquired them.
use super::display::main_thread;
use super::*;
use block2::{DynBlock, RcBlock};

unsafe extern "C" {
    fn cascade_nearby_start(changed: &DynBlock<dyn Fn(*const u8, usize)>) -> *mut c_void;
    fn cascade_nearby_stop(browser: *mut c_void);
    fn cascade_broadcast_start(identity: *const c_char, port: u16) -> *mut c_void;
    fn cascade_broadcast_stop(service: *mut c_void);
}

pub struct Browser(NonNull<c_void>);
impl Browser {
    pub fn start(changed: impl Fn(Option<&[u8]>) + Send + Sync + 'static) -> Option<Self> {
        if !main_thread() {
            return None;
        }
        let callback = RcBlock::new(move |bytes: *const u8, count: usize| {
            let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                if bytes.is_null() || count > 256 * 1024 {
                    changed(None)
                } else {
                    // SAFETY: the browser lends its bounded NSData buffer for this callback.
                    changed(Some(unsafe { std::slice::from_raw_parts(bytes, count) }))
                }
            }));
        });
        // SAFETY: Network.framework copies the handler. The owned handle is released on drop.
        NonNull::new(unsafe { cascade_nearby_start(&callback) }).map(Self)
    }
}
impl Drop for Browser {
    fn drop(&mut self) {
        // SAFETY: exactly one stop for this owned handle.
        unsafe { cascade_nearby_stop(self.0.as_ptr()) }
    }
}

pub struct Advertisement(NonNull<c_void>);
impl Advertisement {
    pub fn start(identity: &str, port: u16) -> Option<Self> {
        if !main_thread() || port == 0 {
            return None;
        }
        let id = CString::new(identity).ok()?;
        // SAFETY: registration copies the provided string and returns a unique owner.
        NonNull::new(unsafe { cascade_broadcast_start(id.as_ptr(), port) }).map(Self)
    }
}
impl Drop for Advertisement {
    fn drop(&mut self) {
        // SAFETY: exactly one deallocation per successful registration.
        unsafe { cascade_broadcast_stop(self.0.as_ptr()) }
    }
}
