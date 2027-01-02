//! Main-thread C ABI shared by Rune chat, diffs, pull requests and the file editor. All
//! callbacks enqueue work in Swift, including wakes from decoder threads.
use cascade_chat_view::{
    thread::Page, Cursor, Metrics,
    diff::{self, DiffPage},
    editor::Editor,
    native::Mounted,
    review::Review,
    rune_chat::{Older, Surface},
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
/// 9 first settled chat frame, 10 a wake in so many seconds, 11 an editor's text changed, 12 preview a rendered image.
type Told = extern "C" fn(u32, u8, *const u8, usize);

enum Shown {
    Chat(Surface),
    Diff(Mounted<DiffPage>),
    Review(Mounted<Review>),
    Editor(Mounted<Editor>),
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
            // Where the diff is read, so that what comes in its place keeps it for when it is back.
            let y = s.runtime().and_then(|rt| rt.scroll_offset_f64("patch")).map(|o| o.1 as f32);
            s.edit(|r| {
                if let Some(y) = y {
                    r.scrolled(y)
                }
                f(r)
            })
        }
    })
}
fn editor<R: Default>(id: u32, f: impl FnOnce(&mut Mounted<Editor>) -> R) -> R {
    view(id, |v| if let Shown::Editor(s) = v { f(s) } else { R::default() })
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
            Shown::Editor(s) => {
                let more = s.frame(layer, (w, h), scale);
                let Some(nap) = s.nap() else { return more };
                if nap > 0. && let Some(told) = TOLD.get() {
                    tell(told, id, 10, &nap.to_string())
                }
                false
            }
        }
    })
}
#[unsafe(no_mangle)]
pub extern "C" fn cascade_chat_detach(id: u32) {
    view(id, |v| match v {
        Shown::Chat(s) => s.detach(),
        Shown::Diff(s) => s.detach(),
        Shown::Review(s) => s.detach(),
        Shown::Editor(s) => s.detach(),
    })
}
#[unsafe(no_mangle)]
pub extern "C" fn cascade_chat_pointer(id: u32, phase: u8, x: f32, y: f32, dx: f32, dy: f32) {
    view(id, |v| match v {
        Shown::Chat(s) => s.pointer(phase, x, y, dx, dy),
        Shown::Diff(s) => s.pointer(phase, x, y, dx, dy),
        Shown::Review(s) => s.pointer(phase, x, y, dx, dy),
        Shown::Editor(s) => s.pointer(phase, x, y, dx, dy),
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
/// What is before its first message: 0 nothing, 1 more, 2 on its way, 3 it could not be had, and a press asks for it again (8).
#[unsafe(no_mangle)]
pub extern "C" fn cascade_chat_older(id: u32, older: u8) {
    chat(id, |s| s.older(Older::of(older)))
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
            Shown::Editor(s) => s.selected(),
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
/// Where the input method's window goes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cascade_chat_caret(id: u32, out: *mut f32) {
    let area = view(id, |v| match v {
        Shown::Review(s) => s.runtime()?.ime_area(),
        Shown::Editor(s) => s.runtime()?.ime_area(),
        _ => None,
    });
    if let Some(area) = area {
        unsafe { std::ptr::copy_nonoverlapping(area.as_ptr(), out, 4) }
    }
}
/// The pointer's shape where it is: 0 an arrow, 1 a hand, 2 text's.
#[unsafe(no_mangle)]
pub extern "C" fn cascade_chat_cursor(id: u32) -> u8 {
    editor(id, |s| match s.runtime().map(|rt| rt.cursor()) {
        Some(Cursor::Text) => 2,
        Some(Cursor::Pointer) => 1,
        _ => 0,
    })
}

// The file editor (`editor.rs`). Ranges are in UTF-16 units, as AppKit counts, two numbers each: where, and how long.
#[derive(serde::Deserialize)]
struct Replacement {
    at: usize,
    length: usize,
    text: String,
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cascade_chat_editor_open(p: *const u8, n: usize, path: *const u8, k: usize, read_only: bool, look: *const u8, l: usize) -> u32 {
    let (words, path, look) = unsafe { (text(p, n), text(path, k), text(look, l)) };
    open(|id, told, wake| {
        let look = serde_json::from_str(look).unwrap_or_default();
        let editor = Editor::new(words, path, read_only, look, move || tell(told, id, 11, "")).saying(move |said| tell(told, id, 12, said));
        Shown::Editor(Mounted::new(editor, wake))
    })
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cascade_chat_editor_look(id: u32, p: *const u8, n: usize) {
    if let Ok(look) = serde_json::from_str(unsafe { text(p, n) }) {
        editor(id, |s| s.edit(|e| e.look(look)))
    }
}
/// Its text, given to `take` before this returns: as it is edited, or with `submit` as the file is to have it.
#[unsafe(no_mangle)]
pub extern "C" fn cascade_chat_editor_text(id: u32, submit: bool, to: *mut c_void, take: extern "C" fn(*mut c_void, *const u8, usize)) {
    editor(id, |s| {
        if submit {
            let mut text = String::new();
            s.edit(|e| text = e.submit());
            take(to, text.as_ptr(), text.len())
        } else {
            let text = s.state().text();
            take(to, text.as_ptr(), text.len())
        }
    })
}
#[unsafe(no_mangle)]
pub extern "C" fn cascade_chat_editor_version(id: u32) -> u64 {
    editor(id, |s| s.state().version())
}
#[unsafe(no_mangle)]
pub extern "C" fn cascade_chat_editor_dirty(id: u32) -> bool {
    editor(id, |s| s.state().dirty())
}
/// The text handed out at `version` is on disk; whether it has changed since.
#[unsafe(no_mangle)]
pub extern "C" fn cascade_chat_editor_saved(id: u32, version: u64) -> bool {
    editor(id, |s| {
        let mut dirty = false;
        s.edit(|e| dirty = e.acknowledge(version));
        dirty
    })
}
#[unsafe(no_mangle)]
pub extern "C" fn cascade_chat_editor_freeze(id: u32, on: bool) {
    editor(id, |s| s.edit(|e| e.freeze(on)))
}
#[unsafe(no_mangle)]
pub extern "C" fn cascade_chat_editor_writable(id: u32) -> bool {
    editor(id, |s| s.state().writable())
}
#[unsafe(no_mangle)]
pub extern "C" fn cascade_chat_editor_go(id: u32, line: u32, column: u32) {
    editor(id, |s| s.edit(|e| e.go(line as usize, column as usize)))
}
/// The keyboard is in it, or has left it; and whether its window is the one in front, without which its caret does not blink.
#[unsafe(no_mangle)]
pub extern "C" fn cascade_chat_editor_focus(id: u32, on: bool, front: bool) {
    editor(id, |s| {
        s.edit(|e| e.focus(on));
        if let Some(rt) = s.runtime() {
            rt.window_focus(front)
        }
    })
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cascade_chat_editor_key(id: u32, p: *const u8, n: usize) {
    let (key, told) = (unsafe { text(p, n) }, TOLD.get());
    editor(id, |s| {
        let Some(rt) = s.runtime() else { return };
        Editor::key(rt, key, |copied| {
            if let Some(told) = told {
                tell(told, id, 4, copied)
            }
        })
    })
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cascade_chat_editor_selection(id: u32, out: *mut usize) {
    let range = editor(id, |s| s.state().selection());
    unsafe { std::ptr::copy_nonoverlapping([range.start, range.len()].as_ptr(), out, 2) }
}
#[unsafe(no_mangle)]
pub extern "C" fn cascade_chat_editor_select(id: u32, at: usize, length: usize) {
    editor(id, |s| s.edit(|e| e.select(at..at + length)))
}
/// Scrolls there, unless it is in sight.
#[unsafe(no_mangle)]
pub extern "C" fn cascade_chat_editor_reveal(id: u32, at: usize, length: usize) {
    editor(id, |s| s.edit(|e| e.show(at..at + length)))
}
/// Marks a search's matches, `n` pairs of numbers in the text's order.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cascade_chat_editor_mark(id: u32, p: *const usize, n: usize) {
    let pairs = if n == 0 { &[] } else { unsafe { std::slice::from_raw_parts(p, n * 2) } };
    let ranges: Vec<_> = pairs.chunks_exact(2).map(|r| r[0]..r[0] + r[1]).collect();
    editor(id, |s| s.edit(|e| e.mark(&ranges)))
}
/// Replaces ranges in the text's order, as JSON, as one step to undo.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cascade_chat_editor_replace(id: u32, p: *const u8, n: usize) {
    let Ok(parts) = serde_json::from_str::<Vec<Replacement>>(unsafe { text(p, n) }) else { return };
    let parts: Vec<_> = parts.into_iter().map(|r| (r.at..r.at + r.length, r.text)).collect();
    editor(id, |s| s.edit(|e| e.replace(&parts)))
}
/// Compares the text with the file as committed: `p` is the file's part of the working changes; `untracked` a file new to git.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cascade_chat_editor_compare(id: u32, p: *const u8, n: usize, untracked: bool) {
    let patch = unsafe { text(p, n) };
    editor(id, |s| s.edit(|e| e.compare(patch, untracked)))
}
/// The caret to the next change, or the one before: its place among them, from 1; 0 with none.
#[unsafe(no_mangle)]
pub extern "C" fn cascade_chat_editor_step(id: u32, forward: bool) -> u32 {
    let mut at = 0;
    editor(id, |s| s.edit(|e| at = e.step(forward) as u32));
    at
}
/// Puts back what the change at `index` took away, while it starts at line `start`.
#[unsafe(no_mangle)]
pub extern "C" fn cascade_chat_editor_revert(id: u32, index: u32, start: u32) -> bool {
    let mut done = false;
    editor(id, |s| s.edit(|e| done = e.revert(index as usize, start as usize)));
    done
}
/// Where text is in the view: left, top, width and height; false when it is not laid out.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cascade_chat_editor_place(id: u32, at: usize, length: usize, out: *mut f32) -> bool {
    let place = editor(id, |s| s.state().place(at..at + length));
    if let Some(place) = place {
        unsafe { std::ptr::copy_nonoverlapping(place.as_ptr(), out, 4) }
    }
    place.is_some()
}
