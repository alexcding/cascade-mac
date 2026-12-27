//! UIKit owns the layer, gestures and display link. Every entry point except
//! the shared thread reader is called on the main thread.
use cascade_chat_view::{thread::Page, Metrics, motion, rail::Touch, rune_chat::Surface};
use std::{
    cell::{Cell, RefCell},
    ffi::c_void,
    mem::ManuallyDrop,
};
type Told = extern "C" fn(u8, *const u8, usize);
static TOLD: std::sync::OnceLock<Told> = std::sync::OnceLock::new();
thread_local! {
    static BODY:Cell<f32>=const{Cell::new(Metrics::PHONE.body)};
    // The phone has one process-lifetime canvas. A thread-local destructor
    // would release its renderer after Rune's thread-local caches are gone.
    static CHAT:RefCell<ManuallyDrop<Surface>>=RefCell::new(ManuallyDrop::new(Surface::new(Metrics::PHONE,|what,s|{
        if let Some(tell)=TOLD.get(){tell(what,s.as_ptr(),s.len())}
    })));
}
cascade_chat_view::thread_functions!();
#[unsafe(no_mangle)]
pub extern "C" fn cascade_chat_on_act(told: Told) {
    let _ = TOLD.set(told);
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cascade_chat_items(items: *mut Page, fresh: bool) {
    let items = *unsafe { Box::from_raw(items) };
    CHAT.with_borrow_mut(|s| s.set(items, fresh))
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cascade_chat_frame(
    layer: *mut c_void,
    w: f32,
    h: f32,
    scale: f32,
    dark: bool,
    dt: f32,
) -> bool {
    CHAT.with_borrow_mut(|s| {
        s.look(dark, if dark { 0 } else { 0xffffff }, BODY.get());
        unsafe { s.frame(layer, (w, h), scale, dt) }
    })
}
#[unsafe(no_mangle)]
pub extern "C" fn cascade_chat_size(body: f32) {
    BODY.set(body)
}
#[unsafe(no_mangle)]
pub extern "C" fn cascade_chat_scroll(y: f32, over: f32) {
    CHAT.with_borrow_mut(|s| s.scroll(y, over))
}
#[unsafe(no_mangle)]
pub extern "C" fn cascade_chat_content() -> f32 {
    CHAT.with_borrow(|s| s.content())
}
#[unsafe(no_mangle)]
pub extern "C" fn cascade_chat_offset() -> f32 {
    CHAT.with_borrow(|s| s.offset())
}
#[unsafe(no_mangle)]
pub extern "C" fn cascade_chat_more(all: bool) -> f32 {
    CHAT.with_borrow_mut(|s| s.more(all))
}
#[unsafe(no_mangle)]
pub extern "C" fn cascade_chat_cover(top: f32, bottom: f32) {
    CHAT.with_borrow_mut(|s| s.cover(top, bottom))
}
#[unsafe(no_mangle)]
pub extern "C" fn cascade_chat_pan(x: f32, y: f32, dx: f32) {
    CHAT.with_borrow_mut(|s| s.pointer(4, x, y, dx, 0.))
}
#[unsafe(no_mangle)]
pub extern "C" fn cascade_chat_tap(x: f32, y: f32) {
    CHAT.with_borrow_mut(|s| {
        for phase in [1, 0, 2] {
            s.pointer(phase, x, y, 0., 0.)
        }
    })
}
#[unsafe(no_mangle)]
pub extern "C" fn cascade_chat_select(phase: u8, x: f32, y: f32) -> bool {
    CHAT.with_borrow_mut(|s| s.select(phase, x, y))
}
#[unsafe(no_mangle)]
pub extern "C" fn cascade_chat_select_handle(x: f32, y: f32) -> i32 {
    CHAT.with_borrow(|s| s.handle(x, y))
}
#[unsafe(no_mangle)]
pub extern "C" fn cascade_chat_select_drag(phase: u8, end: bool, x: f32, y: f32) {
    CHAT.with_borrow_mut(|s| s.drag(phase, end, x, y))
}
#[unsafe(no_mangle)]
pub extern "C" fn cascade_chat_select_all(all: bool) {
    CHAT.with_borrow_mut(|s| s.select_all(all))
}
#[unsafe(no_mangle)]
pub extern "C" fn cascade_chat_selected(told: extern "C" fn(*const u8, usize)) {
    let text = CHAT.with_borrow(|s| s.selected()).unwrap_or_default();
    told(text.as_ptr(), text.len())
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cascade_chat_selection(at: *mut [f32; 4]) -> bool {
    let Some(rect) = CHAT.with_borrow(|s| s.selection()) else {
        return false;
    };
    unsafe { *at = rect };
    true
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cascade_chat_rail(at: *mut [f32; 4]) -> bool {
    let Some(rect) = CHAT.with_borrow(|s| s.strip()) else {
        return false;
    };
    unsafe { *at = rect };
    true
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cascade_chat_rail_touch(phase: u8, x: f32, y: f32, pick: *mut i32) -> f32 {
    let phase = match phase {
        0 => Touch::Began,
        1 => Touch::Moved,
        2 => Touch::Ended,
        _ => Touch::Cancelled,
    };
    let (y, index) = CHAT.with_borrow_mut(|s| s.rail_touch(phase, x, y));
    unsafe { *pick = index.map_or(-1, |i| i as i32) };
    y
}
#[unsafe(no_mangle)]
pub extern "C" fn cascade_chat_finish_rail() -> f32 {
    CHAT.with_borrow_mut(|s| s.finish_rail())
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cascade_chat_spring(y: f64, v: *mut f64, to: f64, release: bool, dt: f64) -> f64 {
    let omega = if release { motion::k::RELEASE } else { motion::k::GLIDE };
    let (y, now) = motion::spring(y, unsafe { *v }, to, omega, dt.min(motion::k::GLIDE_STEP));
    unsafe { *v = now };
    y
}
