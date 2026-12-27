//! Main-thread C ABI shared by Rune chat, diffs and pull requests. All
//! callbacks enqueue work in Swift, including wakes from decoder threads.
use cascade_chat_view::{
    thread::Page, Metrics,
    diff::{self, DiffPage},
    native::Mounted,
    review::Review,
    rune_chat::Surface,
};
use std::{
    cell::{Cell, RefCell},
    collections::HashMap,
    ffi::c_void,
    sync::Arc,
};

/// `what`: 0 opened or closed the row of that key, 1 clicked a link, 2 copied something, 3 left the end ("0") or is back at it ("1"),
/// 4 the text to copy, 5 what a diff says, as JSON (`diff.rs`), 6 what a review says or asks for, as JSON (`review/mod.rs`),
/// 7 wake the canvas (can come from an image decoder thread), 8 near the first row,
/// 9 first settled chat frame, 10 delayed review wake.
type Told = extern "C" fn(u32, u8, *const u8, usize);

enum Shown {
    Chat(Surface),
    Diff(Mounted<DiffPage>),
    Review(Mounted<Review>),
}
thread_local! {
    static LAST: Cell<u32> = const { Cell::new(0) };
    // Close drops the surface. At exit the thread-local GPU caches may already be gone.
    static VIEWS: RefCell<std::mem::ManuallyDrop<HashMap<u32, Shown>>> = RefCell::default();
    static TOLD: Cell<Option<Told>> = const {Cell::new(None)};
}
type Wake = Arc<dyn Fn() + Send + Sync>;
fn tell(told: Told, id: u32, what: u8, said: &str) {
    told(id, what, said.as_ptr(), said.len())
}
fn open(make: impl FnOnce(u32, Told, Wake) -> Shown) -> u32 {
    let Some(told) = TOLD.get() else { return 0 };
    let id = LAST.get() + 1;
    LAST.set(id);
    let view = make(id, told, Arc::new(move || tell(told, id, 7, "")));
    VIEWS.with_borrow_mut(|v| v.insert(id, view));
    id
}
fn view<R: Default>(id: u32, f: impl FnOnce(&mut Shown) -> R) -> R {
    VIEWS.with_borrow_mut(|v| v.get_mut(&id).map(f).unwrap_or_default())
}
fn chat(id: u32, f: impl FnOnce(&mut Surface)) {
    view(id, |v| {
        if let Shown::Chat(s) = v {
            f(s)
        }
    })
}
fn changes(id: u32, f: impl FnOnce(&mut DiffPage)) {
    view(id, |v| {
        if let Shown::Diff(s) = v {
            s.edit(f)
        }
    })
}
fn review(id: u32, f: impl FnOnce(&mut Review)) {
    view(id, |v| {
        if let Shown::Review(s) = v {
            s.edit(f)
        }
    })
}
unsafe fn text<'a>(p: *const u8, n: usize) -> &'a str {
    if n == 0 { "" } else { unsafe { std::str::from_utf8(std::slice::from_raw_parts(p, n)).unwrap_or("") } }
}

#[unsafe(no_mangle)]
pub extern "C" fn cascade_chat_start(told: Told) {
    TOLD.set(Some(told))
}

#[unsafe(no_mangle)]
pub extern "C" fn cascade_chat_create() -> u32 {
    open(|id, told, _| Shown::Chat(Surface::new(Metrics::MAC, move |what, said| tell(told, id, what, said))))
}
#[unsafe(no_mangle)]
pub extern "C" fn cascade_chat_diff_open(dark: bool, surface: u32) -> u32 {
    open(|id, told, wake| {
        Shown::Diff(Mounted::new(DiffPage::new(dark, surface, move |said| tell(told, id, 5, &said.to_string())), wake))
    })
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cascade_chat_review_open(dark: bool, p: *const u8, n: usize) -> u32 {
    let prefs = unsafe { text(p, n) };
    open(|id, told, wake| {
        Shown::Review(Mounted::new(
            Review::new(
                dark,
                prefs,
                move |said| {
                    if said["type"] == "copy" {
                        tell(told, id, 4, said["text"].as_str().unwrap_or_default())
                    } else if said["type"] == "wake" {
                        tell(told, id, 10, &said["delay"].to_string())
                    } else {
                        tell(told, id, 6, &said.to_string())
                    }
                },
                wake.clone(),
            ),
            wake,
        ))
    })
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cascade_chat_frame(id: u32, layer: *mut c_void, w: f32, h: f32, scale: f32, dt: f32) -> bool {
    view(id, |v| unsafe {
        match v {
            Shown::Chat(s) => s.frame(layer, (w, h), scale, dt),
            Shown::Diff(s) => s.frame(layer, (w, h), scale),
            Shown::Review(s) => s.frame(layer, (w, h), scale),
        }
    })
}
#[unsafe(no_mangle)]
pub extern "C" fn cascade_chat_detach(id: u32) {
    view(id, |v| match v {
        Shown::Chat(s) => s.detach(),
        Shown::Diff(s) => s.detach(),
        Shown::Review(s) => s.detach(),
    })
}
#[unsafe(no_mangle)]
pub extern "C" fn cascade_chat_pointer(id: u32, phase: u8, x: f32, y: f32, dx: f32, dy: f32) {
    view(id, |v| match v {
        Shown::Chat(s) => s.pointer(phase, x, y, dx, dy),
        Shown::Diff(s) => s.pointer(phase, x, y, dx, dy),
        Shown::Review(s) => s.pointer(phase, x, y, dx, dy),
    })
}
#[unsafe(no_mangle)]
pub extern "C" fn cascade_chat_close(id: u32) {
    VIEWS.with_borrow_mut(|v| v.remove(&id));
}
// A conversation read into rows by the crate's own code (`thread.rs`), as in the iPhone's library.
cascade_chat_view::thread_functions!();
/// Shows the rows `chat_thread_items` made, and takes them; `fresh` opens the chat at its end, else what changed is drawn again.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cascade_chat_show(id: u32, items: *mut Page, fresh: bool) {
    let items = *unsafe { Box::from_raw(items) };
    chat(id, |s| s.set(items, fresh))
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cascade_chat_folder(id: u32, p: *const u8, n: usize) {
    chat(id, |s| s.folder(unsafe { text(p, n) }))
}
#[unsafe(no_mangle)]
pub extern "C" fn cascade_chat_look(id: u32, dark: bool, surface: u32, body: f32) {
    chat(id, |s| s.look(dark, surface, body))
}
#[unsafe(no_mangle)]
pub extern "C" fn cascade_chat_cover(id: u32, top: f32, bottom: f32) {
    chat(id, |s| s.cover(top, bottom))
}
#[unsafe(no_mangle)]
pub extern "C" fn cascade_chat_end(id: u32) {
    chat(id, |s| s.end(false))
}
#[unsafe(no_mangle)]
pub extern "C" fn cascade_chat_land(id: u32) {
    chat(id, |s| s.end(true))
}
#[unsafe(no_mangle)]
pub extern "C" fn cascade_chat_hold(id: u32) {
    chat(id, Surface::hold)
}
/// Whether text is selected in it; with `take` it is told to the app, which copies it.
#[unsafe(no_mangle)]
pub extern "C" fn cascade_chat_copy(id: u32, take: bool) -> bool {
    view(id, |v| {
        let value = match v {
            Shown::Chat(s) => return s.copy(take),
            Shown::Review(s) => s.selected(),
            Shown::Diff(s) => s.selected(),
        };
        let Some(value) = value else { return false };
        if take && let Some(told) = TOLD.get() {
            tell(told, id, 4, &value)
        }
        true
    })
}
/// Reads a diff's snapshot (`diff.rs`), on any thread; null when it is none.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cascade_chat_diff_read(p: *const u8, n: usize) -> *mut diff::Read {
    if n == 0 {
        return std::ptr::null_mut();
    }
    diff::read(unsafe { std::slice::from_raw_parts(p, n) }).map_or(std::ptr::null_mut(), |read| Box::into_raw(Box::new(read)))
}
/// Lets go of one that is not shown after all.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cascade_chat_diff_free(read: *mut diff::Read) {
    drop(unsafe { Box::from_raw(read) })
}
/// Shows it, and takes it.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cascade_chat_diff_show(id: u32, read: *mut diff::Read) {
    let read = *unsafe { Box::from_raw(read) };
    changes(id, |d| d.show(read))
}
/// Its colours and its code's font.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cascade_chat_diff_look(id: u32, dark: bool, surface: u32, size: f32, p: *const u8, n: usize) {
    let family = unsafe { text(p, n) };
    changes(id, |d| d.look(dark, surface, family, size))
}
/// Goes to one of its files, or of the untracked ones, by its place among them.
#[unsafe(no_mangle)]
pub extern "C" fn cascade_chat_diff_reveal(id: u32, untracked: bool, index: u32) {
    changes(id, |d| d.reveal(untracked, index as usize))
}
/// Reads the pull request, or reads it again.
#[unsafe(no_mangle)]
pub extern "C" fn cascade_chat_review_load(id: u32) {
    review(id, |r| r.refresh())
}
/// The tab shown: the Summary, or the changes. It is read again at each `visit`, and told again while it stays shown, once it is old.
#[unsafe(no_mangle)]
pub extern "C" fn cascade_chat_review_tab(id: u32, summary: bool, visit: bool) {
    review(id, |r| if visit { r.visit(summary) } else { r.show(summary) })
}
/// Goes to a file, a line or a comment, by the end of its address at GitHub.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cascade_chat_review_go(id: u32, p: *const u8, n: usize) {
    let end = unsafe { text(p, n) };
    review(id, |r| r.go(end))
}
/// The app's Edit menu, as the keys it stands for ("cmd-v").
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cascade_chat_review_key(id: u32, p: *const u8, n: usize) {
    let key = unsafe { text(p, n) };
    view(id, |v| {
        if let Shown::Review(s) = v
            && let Some(rt) = s.runtime()
        {
            Review::keyboard(rt, key)
        }
    });
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cascade_chat_review_files(id: u32, x: f32, y: f32, p: *const u8, n: usize) -> bool {
    let Ok(paths) = serde_json::from_str(unsafe { text(p, n) }) else { return false };
    view(id, |v| {
        if let Shown::Review(s) = v
            && let Some(rt) = s.runtime()
        {
            Review::files(rt, x, y, paths)
        } else {
            false
        }
    })
}
/// The answer to a call it made: JSON, or what went wrong.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cascade_chat_review_reply(id: u32, call: u64, good: bool, p: *const u8, n: usize) {
    let said = unsafe { text(p, n) };
    review(id, |r| r.reply(call, good, said))
}
/// A picture it asked for, or no bytes when there is none.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cascade_chat_review_picture(id: u32, key: *const u8, k: usize, p: *const u8, n: usize) {
    let (key, bytes) = unsafe { (text(key, k), if n == 0 { &[] } else { std::slice::from_raw_parts(p, n) }) };
    review(id, |r| r.picture(key, bytes))
}
/// Its colours and its code's font.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cascade_chat_review_look(id: u32, dark: bool, p: *const u8, n: usize) {
    let family = unsafe { text(p, n) };
    review(id, |r| r.look(dark, family))
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cascade_chat_caret(id: u32, out: *mut f32) {
    view(id, |v| {
        if let Shown::Review(s) = v
            && let Some(rt) = s.runtime()
            && let Some(area) = rt.ime_area()
        {
            unsafe { std::ptr::copy_nonoverlapping(area.as_ptr(), out, 4) }
        }
    })
}
