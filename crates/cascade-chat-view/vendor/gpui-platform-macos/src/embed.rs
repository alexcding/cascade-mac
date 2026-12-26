//! GPUI inside another Mac app: its windows are never shown. The app takes a window's view (its raw window handle's
//! `ns_view`), puts it among its own, and tells it when the window it is in changes.

use objc2::runtime::AnyObject;
use std::sync::atomic::{AtomicBool, Ordering};

static EMBEDDED: AtomicBool = AtomicBool::new(false);

/// Before the application is made.
pub fn embed() {
    EMBEDDED.store(true, Ordering::Relaxed);
}

pub(crate) fn embedded() -> bool {
    EMBEDDED.load(Ordering::Relaxed)
}

/// The view takes files dropped on it. One that does not leaves them to the app's views around it.
///
/// # Safety
/// `view` is a live view of a window of GPUI's, on the main thread.
pub unsafe fn take_files(view: *mut AnyObject) {
    if let Some(view) = unsafe { view.as_ref() } {
        crate::window::take_files(view);
    }
}

/// The view was put in a window or taken out of one, or that window was covered, shown, made key or moved to another
/// screen.
///
/// # Safety
/// `view` is a live view of a window of GPUI's, on the main thread.
pub unsafe fn host_changed(view: *mut AnyObject) {
    if let Some(view) = unsafe { view.as_ref() } {
        crate::window::host_changed(view);
    }
}
