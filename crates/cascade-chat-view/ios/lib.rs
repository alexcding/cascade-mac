//! The shared chat view (`chat-view`) for an iPhone app: what its Swift calls, over a C ABI. The app's
//! scroll view has the fingers and runs the frames; this draws where it is told.
extern crate gpui_kit as gpui;
use cascade_chat_view::{Act, Acts, Assets, Chat, Item, Metrics, Output, Palette, Sent, Scroll, install, motion, rail::Touch};
use gpui_kit::{base::{SelectionEdge, TextSelection, TouchHandle}, component::Root};
use gpui_kit::*;
use std::{cell::{Cell, RefCell}, ffi::c_void, sync::atomic::{AtomicU32, Ordering::Relaxed}, time::Instant};

const M: Metrics = Metrics::PHONE;
struct Host { app: ApplicationHandle, view: Option<(Entity<Chat>, AnyWindowHandle)> }
thread_local! {
    static HOST: RefCell<Option<Host>> = const { RefCell::new(None) };
    static OPENED: RefCell<Option<(Entity<Chat>, AnyWindowHandle)>> = const { RefCell::new(None) };
    /// The page's own colour in a light and a dark app, over the palette's.
    static PAGE: Cell<Option<(u32, u32)>> = const { Cell::new(None) };
    /// Who starts the display link again when something of the view's own wants drawing.
    static WAKER: Cell<Option<extern "C" fn()>> = const { Cell::new(None) };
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
/// A conversation to read threads into. It and its functions may be used on any thread, by one at a time.
#[unsafe(no_mangle)]
pub extern "C" fn gpui_chat_thread_new() -> *mut Output { Box::into_raw(Box::default()) }
#[unsafe(no_mangle)]
pub unsafe extern "C" fn gpui_chat_thread_free(thread: *mut Output) { drop(unsafe { Box::from_raw(thread) }) }
/// Reads a thread snapshot; false for what is none.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn gpui_chat_thread_read(thread: *mut Output, p: *const u8, n: usize) -> bool { unsafe { (*thread).read(text(p, n)) } }
/// The messages on their way, as JSON: `[{"id":…,"text":…}]`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn gpui_chat_thread_sending(thread: *mut Output, p: *const u8, n: usize) {
    unsafe { (*thread).sending(serde_json::from_str::<Vec<Sent>>(text(p, n)).unwrap_or_default()) }
}
/// Opens the row of that key, or closes it.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn gpui_chat_thread_toggle(thread: *mut Output, p: *const u8, n: usize) { unsafe { (*thread).toggle(text(p, n)) } }
/// What it shows, for `gpui_chat_items` or `gpui_chat_items_free`. `day` writes the time of day of milliseconds since 1970
/// into the room it is given, and says how much it wrote.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn gpui_chat_thread_items(thread: *const Output, day: extern "C" fn(f64, *mut u8, usize) -> usize) -> *mut Vec<Item> {
    let day = |at: f64| { let mut room = [0u8; 64]; let n = day(at, room.as_mut_ptr(), room.len()).min(room.len()); String::from_utf8_lossy(&room[..n]).into_owned() };
    Box::into_raw(Box::new(unsafe { (*thread).items(day) }))
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn gpui_chat_items_free(items: *mut Vec<Item>) { drop(unsafe { Box::from_raw(items) }) }
/// Shows them, and takes them; `fresh` opens the chat at its end, else what changed is drawn again.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn gpui_chat_items(items: *mut Vec<Item>, fresh: bool) {
    let items = *unsafe { Box::from_raw(items) };
    wake();
    if fresh { in_window(TextSelection::clear) }
    chat(|c, cx| c.set(items, fresh, cx))
}

// MARK: Selecting text. The kit selects and draws the handles; the host has the fingers and the system's own menu.

fn in_window<R: Default>(f: impl FnOnce(&mut Window, &mut App) -> R) -> R {
    HOST.with_borrow(|h| h.as_ref().and_then(|h| h.view.as_ref().and_then(|v| h.app.update(|cx| v.1.update(cx, |_, window, cx| f(window, cx)).ok()))).unwrap_or_default())
}
/// A finger that rested on the text and then moves: `phase` 0 rested, 1 moved, 2 let go. False when no text is under it.
#[unsafe(no_mangle)]
pub extern "C" fn gpui_chat_select(phase: u8, x: f32, y: f32) -> bool {
    wake();
    let position = point(px(x), px(y));
    let phase = match phase { 0 => TouchPhase::Started, 1 => TouchPhase::Moved, _ => TouchPhase::Ended };
    in_window(|window, cx| {
        window.dispatch_event(PlatformInput::LongPress(LongPressEvent { phase, start_position: position, position }), cx);
        TextSelection::close_edit_menu(window, cx);
        TextSelection::has_selection(window, cx)
    })
}
/// The handle under a finger: 0 the start's, 1 the end's, -1 none.
#[unsafe(no_mangle)]
pub extern "C" fn gpui_chat_select_handle(x: f32, y: f32) -> i32 {
    let at = point(px(x), px(y));
    in_window(|window, cx| TextSelection::touch_selection(window, cx).and_then(|s| {
        [SelectionEdge::Start, SelectionEdge::End].into_iter().filter(|e| s.is_edge_visible(*e) && TouchHandle::hit_bounds(*e, s.edge(*e)).contains(&at))
            .min_by(|a, b| { let far = |e: &SelectionEdge| f32::from((s.edge(*e).left() - at.x).abs()); far(a).total_cmp(&far(b)) })
    })).map_or(-1, |e| (e == SelectionEdge::End) as i32)
}
/// Drags that handle: `phase` 0 took it, 1 moved, 2 let go.
#[unsafe(no_mangle)]
pub extern "C" fn gpui_chat_select_drag(phase: u8, end: bool, x: f32, y: f32) {
    wake();
    let at = point(px(x), px(y));
    in_window(|window, cx| match phase {
        0 => TextSelection::begin_edge_drag(if end { SelectionEdge::End } else { SelectionEdge::Start }, at, window, cx),
        1 => TextSelection::update_edge_drag(at, window, cx),
        _ => { TextSelection::end_edge_drag(window, cx); TextSelection::close_edit_menu(window, cx) }
    })
}
/// Where the selection is in the view, as x, y, width and height, once drawn; false when there is none in sight.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn gpui_chat_selection(at: *mut f32) -> bool {
    let Some(b) = in_window(|window, cx| TextSelection::touch_selection(window, cx).and_then(|s| s.bounds())) else { return false };
    for (i, v) in [b.origin.x, b.origin.y, b.size.width, b.size.height].into_iter().enumerate() { unsafe { *at.add(i) = f32::from(v) } }
    true
}
/// Tells the words selected, at once.
#[unsafe(no_mangle)]
pub extern "C" fn gpui_chat_selected(told: extern "C" fn(*const u8, usize)) {
    let words = in_window(TextSelection::selected_text);
    told(words.as_ptr(), words.len())
}
/// Selects all of the message the selection is in, or nothing.
#[unsafe(no_mangle)]
pub extern "C" fn gpui_chat_select_all(all: bool) {
    wake();
    in_window(|window, cx| if all { TextSelection::select_all(window, cx); TextSelection::close_edit_menu(window, cx) } else { TextSelection::clear(window, cx) })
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
/// How tall the content is; 0 until it has been laid out.
#[unsafe(no_mangle)]
pub extern "C" fn gpui_chat_content() -> f32 { chat(|c, _| c.content()) }
#[unsafe(no_mangle)]
pub extern "C" fn gpui_chat_offset() -> f32 { chat(|c, _| c.offset()) }
/// Lays out more of the chat over what it has, since it opens with its last screens alone: some of it, or `all`. What is on
/// screen stays there. Gives how much taller the content is for it, all of that at its top; -1 when there is no more.
#[unsafe(no_mangle)]
pub extern "C" fn gpui_chat_more(all: bool) -> f32 {
    /// As much at a time as a beat has room for.
    static SCREENS: AtomicU32 = AtomicU32::new(1);
    let screens = SCREENS.load(Relaxed);
    let (began, was) = (Instant::now(), gpui_chat_content());
    if !chat(|c, cx| c.more((!all).then_some(screens as f32), cx)) { return -1. }
    gpui_platform_ios::ios::embed::frame();
    let took = began.elapsed().as_millis();
    if !all { SCREENS.store(if took < 3 { (screens * 2).min(16) } else if took > 6 { (screens / 2).max(1) } else { screens }, Relaxed) }
    gpui_chat_content() - was
}
/// One beat of the host's display link, `dt` seconds after the last; 0 draws
/// again within a beat. True while there is more to come.
#[unsafe(no_mangle)]
pub extern "C" fn gpui_chat_frame(dt: f32) -> bool {
    if dt > 0. {
        AWAKE.set(AWAKE.get().saturating_sub(1));
        chat(|c, cx| { c.slide(dt as f64, cx); c.flow(dt as f64, cx); c.enter(dt as f64, cx); });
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
