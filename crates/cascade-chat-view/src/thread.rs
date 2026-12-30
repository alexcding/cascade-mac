//! A chat read into the view's rows, as the apps' Swift calls it (`macos/Services/Chat/ChatRowsBridge.swift`, which both compile): the
//! same C functions in the Mac's library and the iPhone's, each of which has them from here by `thread_functions!()`.

/// What Swift gave, `n` bytes of UTF-8 from `p`; nothing when it is none.
///
/// # Safety
/// `p` is good for `n` bytes for as long as the answer is used.
pub unsafe fn text<'a>(p: *const u8, n: usize) -> &'a str {
    if n == 0 { "" } else { unsafe { std::str::from_utf8(std::slice::from_raw_parts(p, n)).unwrap_or("") } }
}

/// Swift keeps this opaque until the renderer takes it. Earlier turns have
/// a place on the scrollbar but need no rows, layout or message bodies.
pub struct Page {
    pub items: Vec<crate::Item>,
    pub earlier: usize,
}

impl crate::Output {
    pub fn page(&self, day: impl Fn(f64) -> String) -> Page {
        Page { items: self.items(day), earlier: self.earlier }
    }
}

#[macro_export]
macro_rules! thread_functions {
    () => {
        /// A conversation to read threads into. It and its functions may be used on any thread, by one at a time.
        #[unsafe(no_mangle)]
        pub extern "C" fn chat_thread_new() -> *mut $crate::Output { Box::into_raw(Box::default()) }
        #[unsafe(no_mangle)]
        pub unsafe extern "C" fn chat_thread_free(thread: *mut $crate::Output) { drop(unsafe { Box::from_raw(thread) }) }
        /// Reads a thread snapshot; false for what is none.
        #[unsafe(no_mangle)]
        pub unsafe extern "C" fn chat_thread_read(thread: *mut $crate::Output, p: *const u8, n: usize) -> bool { unsafe { (*thread).read($crate::thread::text(p, n)) } }
        /// The messages on their way, as JSON: `[{"id":…,"text":…}]`.
        #[unsafe(no_mangle)]
        pub unsafe extern "C" fn chat_thread_sending(thread: *mut $crate::Output, p: *const u8, n: usize) {
            unsafe { (*thread).sending($crate::serde_json::from_str::<Vec<$crate::Sent>>($crate::thread::text(p, n)).unwrap_or_default()) }
        }
        /// Opens the row of that key, or closes it.
        #[unsafe(no_mangle)]
        pub unsafe extern "C" fn chat_thread_toggle(thread: *mut $crate::Output, p: *const u8, n: usize) { unsafe { (*thread).toggle($crate::thread::text(p, n)) } }
        /// The next call that was opened and is to be asked for, its id written into `room`: how long it is, or 0 for none.
        #[unsafe(no_mangle)]
        pub unsafe extern "C" fn chat_thread_wants(thread: *mut $crate::Output, room: *mut u8, size: usize) -> usize {
            let Some(call) = (unsafe { (*thread).wants() }).filter(|call| call.len() <= size) else { return 0 };
            unsafe { std::ptr::copy_nonoverlapping(call.as_ptr(), room, call.len()) };
            call.len()
        }
        /// That call takes a while; whether its row shows that now.
        #[unsafe(no_mangle)]
        pub unsafe extern "C" fn chat_thread_late(thread: *mut $crate::Output, p: *const u8, n: usize) -> bool { unsafe { (*thread).late($crate::thread::text(p, n)) } }
        /// What is in it, as JSON, or nothing when it could not be had; whether its row shows something else now.
        #[unsafe(no_mangle)]
        pub unsafe extern "C" fn chat_thread_told(thread: *mut $crate::Output, p: *const u8, n: usize, json: *const u8, size: usize) -> bool {
            unsafe { (*thread).told($crate::thread::text(p, n), $crate::thread::text(json, size)) }
        }
        /// What it shows, for the host's own function that shows them, or `chat_items_free`. `day` writes the time of day of milliseconds since 1970
        /// into the room it is given, and says how much it wrote.
        #[unsafe(no_mangle)]
        pub unsafe extern "C" fn chat_thread_items(thread: *const $crate::Output, day: extern "C" fn(f64, *mut u8, usize) -> usize) -> *mut $crate::thread::Page {
            let day = |at: f64| { let mut room = [0u8; 64]; let n = day(at, room.as_mut_ptr(), room.len()).min(room.len()); String::from_utf8_lossy(&room[..n]).into_owned() };
            Box::into_raw(Box::new(unsafe { (*thread).page(day) }))
        }
        #[unsafe(no_mangle)]
        pub unsafe extern "C" fn chat_items_free(items: *mut $crate::thread::Page) { drop(unsafe { Box::from_raw(items) }) }
    };
}
