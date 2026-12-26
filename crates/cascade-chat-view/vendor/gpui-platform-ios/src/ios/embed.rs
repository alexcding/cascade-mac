//! GPUI as a view inside an app that already runs.
//!
//! Call [`embed`] before the platform is made, start the application with
//! `Application::run_embedded`, open one window, and put [`controller`] in the
//! host's view tree. The host calls [`frame`] on its own display link.

use super::window::IosWindowState;
use objc2::rc::Retained;
use objc2_ui_kit::UIViewController;
use std::cell::{Cell, RefCell};

thread_local! {
    static EMBEDDED: Cell<bool> = const { Cell::new(false) };
    static CONTROLLER: RefCell<Option<Retained<UIViewController>>> = const { RefCell::new(None) };
}

pub fn embed() {
    EMBEDDED.set(true);
}
pub(super) fn is_embedded() -> bool {
    EMBEDDED.get()
}
pub(super) fn set_controller(controller: Retained<UIViewController>) {
    CONTROLLER.set(Some(controller));
}
/// The last opened window's view controller, owned by GPUI.
pub fn controller() -> *mut std::ffi::c_void {
    CONTROLLER.with_borrow(|c| c.as_ref().map_or(std::ptr::null_mut(), |c| Retained::as_ptr(c) as *mut _))
}
pub fn frame() {
    if let Some(platform) = super::application::current_platform() {
        platform.application.with_windows(IosWindowState::request_frame);
    }
}
