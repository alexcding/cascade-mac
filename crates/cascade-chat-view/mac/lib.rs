//! The shared chat view (`cascade-chat-view`) for the Mac app: what its Swift calls, over a C ABI. Each chat on screen has a
//! view of its own, by a number; it scrolls itself, runs its own frames and stands under the app's message box.
//! Everything here is for the main thread, and what is called back is called while the view is at work, so it answers later.
extern crate gpui_kit as gpui;
use cascade_chat_view::{Act, Acts, Assets, Chat, Item, Metrics, Palette, Scroll, install};
use gpui_kit::{base::TextSelection, component::Root};
use gpui_kit::*;
use raw_window_handle::RawWindowHandle;
use std::{cell::{Cell, RefCell}, collections::{HashMap, HashSet}, ffi::c_void, rc::Rc};

const M: Metrics = Metrics::MAC;
/// `what`: 0 opened or closed the row of that key, 1 clicked a link, 2 copied something, 3 left the end ("0") or is back at it ("1"),
/// 4 copied that text, 5 wants a reply read aloud, or no more: its id, a line break, its Markdown.
type Told = extern "C" fn(u32, u8, *const u8, usize);
struct Host { app: ApplicationHandle, views: HashMap<u32, (Entity<Chat>, AnyWindowHandle)>, told: Told }
thread_local! {
    static HOST: RefCell<Option<Host>> = const { RefCell::new(None) };
    static LAST: Cell<u32> = const { Cell::new(0) };
    /// The view whose row was last pressed: what a row does names no view.
    static PRESSED: Cell<u32> = const { Cell::new(0) };
    /// Views closed before they were made.
    static CLOSED: RefCell<HashSet<u32>> = RefCell::default();
}

/// The chat in the app's window: it knows which of them was pressed.
struct Page { id: u32, chat: Entity<Chat> }
impl Render for Page {
    fn render(&mut self, _: &mut Window, _: &mut Context<Self>) -> impl IntoElement {
        let id = self.id;
        div().size_full().capture_any_mouse_down(move |_, _, _| PRESSED.set(id)).child(self.chat.clone())
    }
}

fn palette(dark: bool, surface: u32) -> Palette { Palette { surface: rgb(surface).into(), ..Palette::new(dark) } }
fn tell(told: Told, id: u32, what: u8, said: &str) { told(id, what, said.as_ptr(), said.len()) }
fn chat<R: Default>(id: u32, f: impl FnOnce(&mut Chat, &mut Context<Chat>) -> R) -> R {
    HOST.with_borrow(|h| h.as_ref().and_then(|h| h.views.get(&id).map(|v| h.app.update(|cx| v.0.update(cx, f)))).unwrap_or_default())
}
unsafe fn text<'a>(p: *const u8, n: usize) -> &'a str { if n == 0 { "" } else { unsafe { std::str::from_utf8(std::slice::from_raw_parts(p, n)).unwrap_or("") } } }

/// Starts GPUI in the app, once.
#[unsafe(no_mangle)]
pub extern "C" fn cascade_chat_start(told: Told) {
    if HOST.with_borrow(|h| h.is_some()) { return }
    gpui_platform_macos::embed::embed();
    let app = gpui_platform::application().with_assets(Assets).run_embedded(move |cx| {
        gpui_kit::component::init(cx);
        cx.set_global(Acts(Rc::new(move |act| {
            let id = PRESSED.get();
            match act { Act::Toggle(key) => tell(told, id, 0, &key), Act::Link(url) => tell(told, id, 1, &url), Act::Copied => tell(told, id, 2, ""), Act::Speak(reply) => tell(told, id, 5, &reply) }
        })));
    });
    HOST.set(Some(Host { app, views: HashMap::new(), told }));
}
/// Makes a view and gives its number, 0 when it cannot be made; `ready` gets that number, `to` and its `NSView`, null when it
/// could not be made after all.
#[unsafe(no_mangle)]
pub extern "C" fn cascade_chat_open(dark: bool, surface: u32, to: *mut c_void, ready: extern "C" fn(u32, *mut c_void, *mut c_void)) -> u32 {
    let id = LAST.get() + 1;
    let started = HOST.with_borrow(|h| h.as_ref().map(|h| {
        let told = h.told;
        h.app.update(|cx| {
            let made: Rc<Cell<Option<(Entity<Chat>, AnyWindowHandle, *mut c_void)>>> = Default::default();
            let keep = made.clone();
            // Its own window is never seen. Left to itself it is as large as the display, and so are the frames it keeps.
            let small = Bounds::new(point(px(0.), px(0.)), size(px(64.), px(64.)));
            let options = WindowOptions { window_bounds: Some(WindowBounds::Windowed(small)), titlebar: None, focus: false, show: false, inactive_frame_interval: None, ..Default::default() };
            let window = cx.open_window(options, move |window, cx| {
                let palette = palette(dark, surface);
                install(&palette, &M, cx);
                let chat = cx.new(|_| Chat::new(palette, M, Scroll::Own));
                let near = Cell::new(true);
                cx.observe(&chat, move |chat, cx| {
                    let now = chat.read(cx).near_end();
                    if near.replace(now) != now { tell(told, id, 3, if now { "1" } else { "0" }) }
                }).detach();
                if let Some(view) = view_of(window) { keep.set(Some((chat.clone(), window.window_handle(), view))) }
                let page = cx.new(|_| Page { id, chat });
                cx.new(|cx| Root::new(page, window, cx))
            });
            cx.spawn(async move |cx| {
                if let Err(e) = window.await { eprintln!("chat view: {e:#}") }
                let made = made.take();
                if CLOSED.with_borrow_mut(|c| c.remove(&id)) {
                    if let Some((_, window, _)) = made { _ = window.update(cx, |_, window, _| window.remove_window()); }
                    return
                }
                let view = made.map_or(std::ptr::null_mut(), |(chat, window, view)| {
                    HOST.with_borrow_mut(|h| if let Some(h) = h { h.views.insert(id, (chat, window)); });
                    view
                });
                ready(id, to, view);
            }).detach();
        })
    }));
    if started.is_none() { return 0 }
    LAST.set(id);
    id
}
/// GPUI's own view in a window.
fn view_of(window: &Window) -> Option<*mut c_void> {
    match raw_window_handle::HasWindowHandle::window_handle(window).ok()?.as_raw() { RawWindowHandle::AppKit(h) => Some(h.ns_view.as_ptr()), _ => None }
}
/// The view is out of the app's window, and is not used again.
#[unsafe(no_mangle)]
pub extern "C" fn cascade_chat_close(id: u32) {
    let Some(view) = HOST.with_borrow_mut(|h| h.as_mut().and_then(|h| h.views.remove(&id))) else {
        // Not made yet: it goes once it is.
        CLOSED.with_borrow_mut(|c| c.insert(id));
        return
    };
    HOST.with_borrow(|h| if let Some(h) = h { h.app.update(|cx| { _ = view.1.update(cx, |_, window, _| window.remove_window()); }) });
}
/// The view was put in a window or taken out of one, or that window was covered, shown, made key or moved to another screen.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cascade_chat_moved(view: *mut c_void) { unsafe { gpui_platform_macos::embed::host_changed(view.cast()) } }
// A conversation read into rows by the crate's own code (`thread.rs`), as in the iPhone's library.
cascade_chat_view::thread_functions!();
/// Shows the rows `chat_thread_items` made, and takes them; `fresh` opens the chat at its end, else what changed is drawn again.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cascade_chat_show(id: u32, items: *mut Vec<Item>, fresh: bool) {
    let items = *unsafe { Box::from_raw(items) };
    chat(id, |c, cx| c.set(items, fresh, cx))
}
/// Where the chat works.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cascade_chat_folder(id: u32, p: *const u8, n: usize) {
    let folder = unsafe { text(p, n) };
    chat(id, |c, _| c.folder = (!folder.is_empty()).then(|| folder.to_string().into()))
}
/// Its colours, `surface` as 0xrrggbb, and its text's size, 13 at first.
#[unsafe(no_mangle)]
pub extern "C" fn cascade_chat_look(id: u32, dark: bool, surface: u32, body: f32) {
    chat(id, |c, cx| {
        let palette = palette(dark, surface);
        let metrics = M.at(body);
        install(&palette, &metrics, cx);
        c.paint_as(palette, cx);
        if c.metrics.body != body { c.resize(metrics, cx) }
    })
}
/// What the message box covers of the view, at its top and its foot.
#[unsafe(no_mangle)]
pub extern "C" fn cascade_chat_cover(id: u32, top: f32, bottom: f32) { chat(id, |c, cx| c.cover(top, bottom, cx)) }
/// The reply of it read aloud, by the id it was asked for with, none when empty; `waits` until its voice is heard.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cascade_chat_speaking(id: u32, p: *const u8, n: usize, waits: bool) {
    let reply = unsafe { text(p, n) };
    chat(id, |c, cx| c.speak((!reply.is_empty()).then(|| (reply.to_string(), waits)), cx))
}
/// Goes to the latest message.
#[unsafe(no_mangle)]
pub extern "C" fn cascade_chat_end(id: u32) { chat(id, |c, cx| c.to_end(cx)) }
/// A row of it is about to open or close: the page stays with it.
#[unsafe(no_mangle)]
pub extern "C" fn cascade_chat_hold(id: u32) { chat(id, |c, _| c.hold()) }
/// Whether text is selected in it; with `take` it is told to the app, which copies it.
#[unsafe(no_mangle)]
pub extern "C" fn cascade_chat_copy(id: u32, take: bool) -> bool {
    HOST.with_borrow(|h| h.as_ref().and_then(|h| {
        let (window, told) = (h.views.get(&id)?.1, h.told);
        h.app.update(|cx| window.update(cx, |_, window, cx| {
            if !take { return TextSelection::has_selection(window, cx) }
            let text = TextSelection::selected_text(window, cx);
            if text.trim().is_empty() { return false }
            tell(told, id, 4, text.trim());
            true
        })).ok()
    })).unwrap_or(false)
}
