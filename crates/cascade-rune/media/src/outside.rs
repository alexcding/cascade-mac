//! What reaches the app from outside its window: links, and whether the person is using the Mac.
use std::{
    ffi::{CStr, CString, c_char, c_void},
    sync::OnceLock,
};
unsafe extern "C" {
    fn cascade_links(reply: extern "C" fn(*const c_char));
    fn cascade_idle() -> f64;
    fn cascade_language(offered: *const c_char) -> *mut c_char;
    fn free(ptr: *mut c_void);
}
type Heard = Box<dyn Fn(String) + Send + Sync>;
static HEARD: OnceLock<Heard> = OnceLock::new();
extern "C" fn heard(url: *const c_char) {
    // SAFETY: the adapter passes a live NUL-terminated string for this call.
    let url = unsafe { CStr::from_ptr(url) };
    if let (Ok(url), Some(f)) = (url.to_str(), HEARD.get()) {
        f(url.into())
    }
}
/// Hears links the system opens with this app. Call once, on the main thread.
pub fn links(f: impl Fn(String) + Send + Sync + 'static) {
    if HEARD.set(Box::new(f)).is_ok() {
        // SAFETY: installs a process-lifetime handler with a static callback.
        unsafe { cascade_links(heard) }
    }
}
/// Seconds since the person last used the mouse or keys, in any app.
pub fn idle() -> f64 {
    // SAFETY: reads event-source counters. It needs no permission.
    unsafe { cascade_idle() }
}
/// The person's language for this app, of those offered. None when English comes first.
pub fn language(offered: &[String]) -> Option<String> {
    let names = CString::new(offered.join(",")).ok()?;
    // SAFETY: the adapter copies its argument and returns an owned string or null.
    unsafe {
        let found = cascade_language(names.as_ptr());
        if found.is_null() {
            return None;
        }
        let name = CStr::from_ptr(found).to_str().ok().map(str::to_owned);
        free(found.cast());
        name
    }
}
unsafe extern "C" {
    fn cascade_elements() -> *mut c_char;
    fn cascade_work_element(index: usize, label: *const c_char, words: *const c_char) -> bool;
    fn cascade_on_main(context: *mut c_void, work: extern "C" fn(*mut c_void));
}
/// Runs `f` on the main thread between the window's own turns. Never call it from the main thread.
fn on_main<T>(f: impl FnOnce() -> T) -> T {
    struct Job<F, T>(Option<F>, Option<T>);
    extern "C" fn run<F: FnOnce() -> T, T>(ptr: *mut c_void) {
        // SAFETY: `ptr` is the job below, alive until this synchronous call returns.
        let job = unsafe { &mut *ptr.cast::<Job<F, T>>() };
        job.1 = job.0.take().map(|f| f());
    }
    fn send<F: FnOnce() -> T, T>(job: &mut Job<F, T>) {
        // SAFETY: the call returns only after `run` has finished with the job.
        unsafe { cascade_on_main((job as *mut Job<F, T>).cast(), run::<F, T>) }
    }
    let mut job = Job(Some(f), None);
    send(&mut job);
    job.1.expect("the main queue ran the job")
}
/// The window's controls as JSON, in the order `press` and `write` know them by.
pub fn elements() -> String {
    on_main(|| {
        // SAFETY: returns an owned string, read on the main thread where its nodes live.
        unsafe {
            let raw = cascade_elements();
            let text = CStr::from_ptr(raw).to_string_lossy().into_owned();
            free(raw.cast());
            text
        }
    })
}
/// Presses a listed control, or types into it. False when it is no longer the one named.
pub fn work(index: usize, label: &str, words: Option<&str>) -> bool {
    let Ok(label) = CString::new(label) else {
        return false;
    };
    let words = match words.map(CString::new) {
        Some(Ok(w)) => Some(w),
        Some(Err(_)) => return false,
        None => None,
    };
    let words = words.as_ref().map_or(std::ptr::null(), |w| w.as_ptr());
    // SAFETY: both strings outlive the synchronous call.
    on_main(|| unsafe { cascade_work_element(index, label.as_ptr(), words) })
}
