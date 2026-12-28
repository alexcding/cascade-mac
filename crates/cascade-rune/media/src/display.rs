//! A user-selected ScreenCaptureKit filter. Only an explicit still request reads pixels.
use super::*;
use block2::{DynBlock, RcBlock};
/// Read the persistent permission without showing a prompt or capturing pixels.
/// A picker selection is separate and takes priority in the calling view.
pub fn preflight() -> bool {
    // SAFETY: CoreGraphics returns the current process's access, without pointers.
    unsafe { CGPreflightScreenCaptureAccess() }
}
unsafe extern "C" {
    fn CGPreflightScreenCaptureAccess() -> bool;
    fn cascade_display_choose(reply: &DynBlock<dyn Fn(i32)>) -> *mut c_void;
    fn cascade_display_close(handle: *mut c_void);
    fn cascade_display_still(
        handle: *mut c_void,
        reply: &DynBlock<dyn Fn(*const u8, usize, u32, u32)>,
    );
}

#[derive(Clone, Copy)]
pub enum Choice {
    Selected,
    Cancelled,
    Failed,
}
pub struct Selection(NonNull<c_void>);
impl Selection {
    pub fn choose(callback: impl Fn(Choice) + Send + Sync + 'static) -> Option<Self> {
        if !main_thread() {
            return None;
        }
        let reply = RcBlock::new(move |status: i32| {
            let choice = match status {
                0 => Choice::Cancelled,
                1 => Choice::Selected,
                _ => Choice::Failed,
            };
            let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| callback(choice)));
        });
        // SAFETY: The observer copies the block and returns a retained main-thread owner.
        NonNull::new(unsafe { cascade_display_choose(&reply) }).map(Self)
    }
    pub fn still(&self, callback: impl Fn(&[u8], u32, u32) + Send + Sync + 'static) {
        let reply = RcBlock::new(move |bytes: *const u8, len: usize, w: u32, h: u32| {
            let jpeg = if bytes.is_null() || len > 16 * 1024 * 1024 {
                &[]
            } else {
                // SAFETY: ImageIO keeps its encoded data alive until this callback returns.
                unsafe { std::slice::from_raw_parts(bytes, len) }
            };
            let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| callback(jpeg, w, h)));
        });
        // SAFETY: The selection is live and the asynchronous completion copies the block.
        unsafe { cascade_display_still(self.0.as_ptr(), &reply) }
    }
}
impl Drop for Selection {
    fn drop(&mut self) {
        // SAFETY: The main-thread selection has exactly one Rust owner.
        unsafe { cascade_display_close(self.0.as_ptr()) }
    }
}
pub(crate) fn main_thread() -> bool {
    unsafe extern "C" {
        fn pthread_main_np() -> i32;
    }
    // SAFETY: Returns whether this is the process's main thread.
    unsafe { pthread_main_np() != 0 }
}
