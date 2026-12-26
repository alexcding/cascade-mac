//! The shared chat view (`chat-view`) for an iPhone app: what its Swift calls, over a C ABI. The app's
//! scroll view has the fingers and runs the frames; this draws where it is told.
extern crate gpui_kit as gpui;
use cascade_chat_view::{Act, Acts, Assets, Chat, Item, Message, Metrics, Palette, Scroll, install, motion, rail::Touch};
use gpui_kit::component::Root;
use gpui_kit::*;
use std::{cell::{Cell, RefCell}, ffi::c_void};

const M: Metrics = Metrics::PHONE;
struct Host { app: ApplicationHandle, view: Option<(Entity<Chat>, AnyWindowHandle)> }
thread_local! {
    static HOST: RefCell<Option<Host>> = const { RefCell::new(None) };
    static OPENED: RefCell<Option<(Entity<Chat>, AnyWindowHandle)>> = const { RefCell::new(None) };
    /// The page's own colour in a light and a dark app, over the palette's.
    static PAGE: Cell<Option<(u32, u32)>> = const { Cell::new(None) };
    /// Who starts the display link again when something of the view's own wants drawing.
    static WAKER: Cell<Option<extern "C" fn()>> = const { Cell::new(None) };
    static SHOWN: Cell<u32> = const { Cell::new(0) };
    /// Beats left before the host's display link may rest.
    static AWAKE: Cell<u32> = const { Cell::new(0) };
}
fn palette_for(look: WindowAppearance) -> Palette {
    let dark = matches!(look, WindowAppearance::Dark | WindowAppearance::VibrantDark);
    let p = Palette::new(dark);
    match PAGE.get() { Some(page) => Palette { surface: rgb(if dark { page.1 } else { page.0 }).into(), ..p }, None => p }
}
fn wake() { AWAKE.set(30) }
/// Something of the view's own moved, for `beats` beats.
fn stirred(beats: u32) { AWAKE.set(AWAKE.get().max(beats)); if let Some(told) = WAKER.get() { told() } }
fn chat<R: Default>(f: impl FnOnce(&mut Chat, &mut Context<Chat>) -> R) -> R {
    HOST.with_borrow(|h| h.as_ref().and_then(|h| h.view.as_ref().map(|v| h.app.update(|cx| v.0.update(cx, f)))).unwrap_or_default())
}
unsafe fn text<'a>(p: *const u8, n: usize) -> &'a str { if n == 0 { "" } else { unsafe { std::str::from_utf8(std::slice::from_raw_parts(p, n)).unwrap_or("") } } }

/// The page's colour in a light and a dark app, as 0xrrggbb, for one that is not the palette's. Before `gpui_chat_start`.
#[unsafe(no_mangle)]
pub extern "C" fn gpui_chat_page(light: u32, dark: u32) { PAGE.set(Some((light, dark))) }
/// Starts GPUI, once. `ready` gets the view controller to show. Main thread only, as everything here.
#[unsafe(no_mangle)]
pub extern "C" fn gpui_chat_start(ready: extern "C" fn(*mut c_void)) {
    gpui_platform_ios::ios::embed::embed();
    let app = gpui_platform::application().with_assets(Assets).run_embedded(move |cx| {
        gpui_kit::component::init(cx);
        let window = cx.open_window(WindowOptions { inactive_frame_interval: None, low_power_frame_interval: None, ..Default::default() }, |window, cx| {
            let palette = palette_for(window.appearance());
            install(&palette, &M, cx);
            let e = cx.new(|_| { let mut c = Chat::new(palette, M, Scroll::Host); c.on_change = Some(std::rc::Rc::new(|| stirred(30))); c.on_tick = Some(std::rc::Rc::new(|| stirred(2))); c });
            let chat = e.clone();
            window.observe_window_appearance(move |window, cx| {
                let palette = palette_for(window.appearance());
                let metrics = chat.read(cx).metrics;
                install(&palette, &metrics, cx);
                chat.update(cx, |c, cx| c.paint_as(palette, cx));
                stirred(30);
            }).detach();
            OPENED.set(Some((e.clone(), window.window_handle())));
            cx.new(|cx| Root::new(e, window, cx))
        });
        cx.spawn(async move |_| {
            if let Err(e) = window.await { eprintln!("gpui chat: {e:#}") }
            if let Some((chat, window)) = OPENED.take() {
                HOST.with_borrow_mut(|h| if let Some(h) = h { h.view = Some((chat, window)) });
                ready(gpui_platform_ios::ios::embed::controller());
            }
        }).detach();
    });
    HOST.set(Some(Host { app, view: None }));
}
/// `[[isUser, "text"], …]`; `fresh` opens it at its end, else what changed is swapped in.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn gpui_chat_load(p: *const u8, n: usize, live: bool, fresh: bool) {
    let msgs: Vec<(bool, String)> = serde_json::from_str(unsafe { text(p, n) }).unwrap_or_default();
    wake();
    let msgs = msgs.into_iter().map(|(user, text)| Message { user, text }).collect();
    chat(|c, cx| c.load(msgs, live, fresh, cx))
}
/// Everything of a chat, as `macos/web/chat/src/transcriptRows.ts` writes it; `fresh` opens it at its end, else what changed is drawn again.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn gpui_chat_items(p: *const u8, n: usize, fresh: bool) {
    let items = Item::list(unsafe { text(p, n) });
    wake();
    chat(|c, cx| c.set(items, fresh, cx))
}
/// Who hears what the reader did in the view: `what` 0 opened or closed the row of that key, 1 tapped a link, 2 copied something.
/// Until this is called links open by themselves. It is called back while the view is at work, so it answers later.
#[unsafe(no_mangle)]
pub extern "C" fn gpui_chat_on_act(told: extern "C" fn(u8, *const u8, usize)) {
    HOST.with_borrow(|h| if let Some(h) = h {
        h.app.update(|cx| cx.set_global(Acts(std::rc::Rc::new(move |act| {
            let (what, said) = match act { Act::Toggle(key) => (0, key), Act::Link(url) => (1, url), Act::Copied => (2, String::new()) };
            told(what, said.as_ptr(), said.len())
        }))))
    })
}
/// Who is told that the view has something to draw though nobody asked: text that was read, a clock that went on.
#[unsafe(no_mangle)]
pub extern "C" fn gpui_chat_on_wake(told: extern "C" fn()) { WAKER.set(Some(told)) }
/// The text's size, 20 at first; everything else goes with it.
#[unsafe(no_mangle)]
pub extern "C" fn gpui_chat_size(body: f32) { wake(); chat(|c, cx| c.resize(M.at(body), cx)) }
#[unsafe(no_mangle)]
pub unsafe extern "C" fn gpui_chat_append(p: *const u8, n: usize) {
    let t = unsafe { text(p, n) };
    wake();
    chat(|c, cx| c.append(t, cx))
}
/// The reply is all here.
#[unsafe(no_mangle)]
pub extern "C" fn gpui_chat_finish() { wake(); chat(|c, cx| c.finish(cx)) }
/// Where the host's scroll view is: `y` into the content, `over` past an end of it.
#[unsafe(no_mangle)]
pub extern "C" fn gpui_chat_scroll(y: f32, over: f32) {
    wake();
    chat(|c, cx| c.scrolled(y, over, cx))
}
/// A finger's tap at `x`, `y` of the view: opens a link under it.
#[unsafe(no_mangle)]
pub extern "C" fn gpui_chat_tap(x: f32, y: f32) {
    wake();
    let position = point(px(x), px(y));
    HOST.with_borrow(|h| if let Some((h, v)) = h.as_ref().and_then(|h| h.view.as_ref().map(|v| (h, v))) {
        _ = h.app.update(|cx| v.1.update(cx, |_, window, cx| {
            for input in [
                PlatformInput::MouseMove(MouseMoveEvent { position, ..Default::default() }),
                PlatformInput::MouseDown(MouseDownEvent { position, button: MouseButton::Left, click_count: 1, ..Default::default() }),
                PlatformInput::MouseUp(MouseUpEvent { position, button: MouseButton::Left, click_count: 1, ..Default::default() }),
            ] { window.dispatch_event(input, cx); }
        }));
    })
}
/// One step of the page's spring (`motion::spring`): the glide, or `release`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn gpui_chat_spring(y: f64, v: *mut f64, to: f64, release: bool, dt: f64) -> f64 {
    let omega = if release { motion::k::RELEASE } else { motion::k::GLIDE };
    let (y, now) = motion::spring(y, unsafe { *v }, to, omega, dt.min(motion::k::GLIDE_STEP));
    unsafe { *v = now };
    y
}
#[unsafe(no_mangle)]
pub extern "C" fn gpui_chat_top(ix: usize) -> f32 { chat(|c, _| c.top(ix)) }
#[unsafe(no_mangle)]
pub extern "C" fn gpui_chat_shown() -> u32 { SHOWN.get() }
/// How tall the content is; 0 until it has been laid out.
#[unsafe(no_mangle)]
pub extern "C" fn gpui_chat_content() -> f32 { chat(|c, _| c.content()) }
#[unsafe(no_mangle)]
pub extern "C" fn gpui_chat_offset() -> f32 { chat(|c, _| c.offset()) }
/// One beat of the host's display link, `dt` seconds after the last; 0 draws
/// again within a beat. True while there is more to come.
#[unsafe(no_mangle)]
pub extern "C" fn gpui_chat_frame(dt: f32) -> bool {
    if dt > 0. {
        AWAKE.set(AWAKE.get().saturating_sub(1));
        chat(|c, cx| { c.slide(dt as f64, cx); c.flow(dt as f64, cx); if c.shown() > 0 { SHOWN.set(c.shown()) } });
    }
    gpui_platform_ios::ios::embed::frame();
    if chat(|c, cx| c.grew(cx)) { gpui_platform_ios::ios::embed::frame() }
    AWAKE.get() > 0 || chat(|c, _| c.busy())
}
/// What the app's own bars cover of the view, at its top and its foot: the message rail stands between them.
#[unsafe(no_mangle)]
pub extern "C" fn gpui_chat_cover(top: f32, bottom: f32) { chat(|c, cx| c.cover(top, bottom, cx)) }
/// Where a finger takes the message rail, as x, y, width and height in the view; false when there is none. The host
/// takes a finger on the bars from its scroll view at once, and one beside them once it has rested for `rail::k::HOLD`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn gpui_chat_rail(at: *mut f32) -> bool {
    let Some(b) = chat(|c, _| c.rail_strip()) else { return false };
    for (i, v) in [b.origin.x, b.origin.y, b.size.width, b.size.height].into_iter().enumerate() { unsafe { *at.add(i) = f32::from(v) } }
    true
}
/// The finger on the rail: `phase` 0 took it, 1 moved, 2 let go, 3 was called off. Gives where to scroll to when it let go
/// on a message, else -1. `pick` gets the message under it, counted from 0, or -1: a tick for the hand when it changes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn gpui_chat_rail_touch(phase: u8, x: f32, y: f32, pick: *mut i32) -> f32 {
    wake();
    let phase = match phase { 0 => Touch::Began, 1 => Touch::Moved, 2 => Touch::Ended, _ => Touch::Cancelled };
    let (row, on) = chat(|c, cx| (c.rail_touch(phase, x, y, cx).map(|row| c.landing(row)), c.rail_pick()));
    unsafe { *pick = on.map_or(-1, |i| i as i32) };
    row.unwrap_or(-1.)
}
#[unsafe(no_mangle)]
pub extern "C" fn gpui_chat_paints() -> u32 { chat(|c, _| c.paints()) }
