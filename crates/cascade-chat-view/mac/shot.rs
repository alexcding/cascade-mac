//! Pictures of this app's own window, for matching.
use gpui_kit::{App, Bounds, WindowBounds, WindowOptions, point, px, size};
use std::ffi::{CStr, c_char, c_void};
type P = *mut c_void;
#[repr(C)] #[derive(Clone, Copy)] struct Rect(f64, f64, f64, f64);
#[link(name = "ImageIO", kind = "framework")] unsafe extern "C" {
    fn CGImageDestinationCreateWithURL(url: P, kind: P, n: usize, o: P) -> P;
    fn CGImageDestinationAddImage(d: P, i: P, o: P); fn CGImageDestinationFinalize(d: P) -> bool;
}
#[link(name = "CoreFoundation", kind = "framework")] unsafe extern "C" {
    fn CFURLCreateFromFileSystemRepresentation(a: P, b: *const u8, n: isize, dir: bool) -> P;
    fn CFStringCreateWithCString(a: P, s: *const c_char, e: u32) -> P;
}
unsafe extern "C" { fn dlsym(h: P, s: *const c_char) -> P; fn objc_getClass(n: *const c_char) -> P; fn sel_registerName(n: *const c_char) -> P; fn objc_msgSend(); }
fn windows() -> Vec<u32> { unsafe {
    let send: extern "C" fn(P, P) -> P = std::mem::transmute(objc_msgSend as *const ());
    let at: extern "C" fn(P, P, usize) -> P = std::mem::transmute(objc_msgSend as *const ());
    let num: extern "C" fn(P, P) -> isize = std::mem::transmute(objc_msgSend as *const ());
    let s = |n: &CStr| sel_registerName(n.as_ptr());
    let app = send(objc_getClass(c"NSApplication".as_ptr()), s(c"sharedApplication"));
    let all = send(app, s(c"windows"));
    (0..num(all, s(c"count")) as usize).map(|i| num(at(all, s(c"objectAtIndex:"), i), s(c"windowNumber")) as u32).collect()
} }
/// A window of that size in the middle of a screen other than the main one, where there is one, taking no focus, so it does
/// not come up over what someone is working on.
pub fn aside(w: f32, h: f32, cx: &App) -> WindowOptions {
    let main = cx.primary_display().map(|d| d.id());
    let screen = cx.displays().into_iter().find(|d| Some(d.id()) != main).or_else(|| cx.primary_display());
    let room = screen.as_ref().map_or(size(px(w), px(h)), |d| d.bounds().size);
    let bounds = Bounds::new(point((room.width - px(w)) / 2., (room.height - px(h)).max(px(0.)) / 2.), size(px(w), px(h)));
    WindowOptions { display_id: screen.map(|d| d.id()), window_bounds: Some(WindowBounds::Windowed(bounds)), focus: false, show: true, inactive_frame_interval: None, ..Default::default() }
}
pub fn save(path: &str) -> bool { unsafe {
    let f = dlsym(-2isize as P, c"CGWindowListCreateImage".as_ptr());
    if f.is_null() { return false; }
    let f: extern "C" fn(Rect, u32, u32, u32) -> P = std::mem::transmute(f);
    let Some(id) = windows().into_iter().find(|n| *n > 0) else { return false };
    let img = f(Rect(f64::INFINITY, f64::INFINITY, 0., 0.), 8, id, 1 | 8);
    if img.is_null() { return false; }
    let url = CFURLCreateFromFileSystemRepresentation(std::ptr::null_mut(), path.as_ptr(), path.len() as isize, false);
    let kind = CFStringCreateWithCString(std::ptr::null_mut(), c"public.png".as_ptr(), 0x08000100);
    let d = CGImageDestinationCreateWithURL(url, kind, 1, std::ptr::null_mut());
    CGImageDestinationAddImage(d, img, std::ptr::null_mut()); CGImageDestinationFinalize(d)
} }
