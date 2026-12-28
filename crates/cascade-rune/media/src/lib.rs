//! Platform media and Accessibility services. No windows or application state.
pub mod aac;
pub mod control;
pub mod display;
pub mod listen;
pub mod nearby;
pub mod outside;
pub mod process;
pub mod voice;
use std::{
    ffi::{CString, c_char, c_void},
    path::Path,
    ptr::NonNull,
};
unsafe extern "C" {
    fn cascade_mic_access() -> i32;
    fn cascade_mic_request(ctx: *mut c_void, reply: extern "C" fn(*mut c_void, bool));
    fn cascade_review_audio(ctx: *mut c_void, reply: extern "C" fn(*mut c_void, bool));
    fn cascade_mic_status() -> i32;
    fn cascade_mic_begin(path: *const c_char) -> *mut c_void;
    fn cascade_mic_stop(ptr: *mut c_void);
}
pub fn microphone_access() -> i32 {
    // SAFETY: a synchronous read with no pointers.
    unsafe { cascade_mic_access() }
}

fn access_reply<F: FnOnce(bool) + Send + 'static>(
    callback: F,
    request: unsafe extern "C" fn(*mut c_void, extern "C" fn(*mut c_void, bool)),
) {
    extern "C" fn finish<F: FnOnce(bool)>(context: *mut c_void, allowed: bool) {
        // SAFETY: each request transfers exactly one allocation to its completion.
        let callback = unsafe { Box::from_raw(context.cast::<F>()) };
        let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| callback(allowed)));
    }
    // SAFETY: both native functions call finish once, possibly on a background queue.
    unsafe { request(Box::into_raw(Box::new(callback)).cast(), finish::<F>) }
}
pub fn request_microphone(callback: impl FnOnce(bool) + Send + 'static) {
    access_reply(callback, cascade_mic_request)
}
pub fn review_audio_allowed(callback: impl FnOnce(bool) + Send + 'static) {
    access_reply(callback, cascade_review_audio)
}
pub struct Recorder(NonNull<c_void>);
impl Recorder {
    pub fn start(path: &Path) -> Result<Self, String> {
        let path = CString::new(path.as_os_str().as_encoded_bytes()).map_err(|e| e.to_string())?;
        // SAFETY: The C string is copied synchronously. Only a retained recorder can be non-null.
        unsafe {
            match cascade_mic_status() {
                1 => NonNull::new(cascade_mic_begin(path.as_ptr()))
                    .map(Self)
                    .ok_or_else(|| "Could not start the microphone.".into()),
                0 => Err("After allowing microphone access, press Record again.".into()),
                -2 => Err("Open the bundled Cascade Rune app to record audio.".into()),
                _ => Err("Allow microphone access in System Settings → Privacy & Security.".into()),
            }
        }
    }
}
impl Drop for Recorder {
    fn drop(&mut self) {
        // SAFETY: This is the only owner of the retained recorder.
        unsafe { cascade_mic_stop(self.0.as_ptr()) }
    }
}

type Allocate = unsafe extern "C" fn(*mut c_void, usize, usize) -> *mut u8;
unsafe extern "C" {
    fn cascade_decoder_new(count: usize, ptrs: *const *const u8, lens: *const usize)
    -> *mut c_void;
    fn cascade_decoder_free(ptr: *mut c_void);
    fn cascade_decode(
        ptr: *mut c_void,
        bytes: *const u8,
        len: usize,
        alloc: Allocate,
        out: *mut c_void,
    ) -> bool;
    fn cascade_png(
        bytes: *const u8,
        len: usize,
        alloc: Allocate,
        out: *mut c_void,
        thumbnail: bool,
    ) -> bool;
}
#[derive(Default)]
pub struct Frame {
    pub width: u32,
    pub height: u32,
    pub pixels: Vec<u8>,
}
unsafe extern "C" fn allocate(out: *mut c_void, w: usize, h: usize) -> *mut u8 {
    if !(1..=4096).contains(&w) || !(1..=4096).contains(&h) {
        return std::ptr::null_mut();
    }
    // SAFETY: called only during decode with an exclusively borrowed frame.
    let frame = unsafe { &mut *out.cast::<Frame>() };
    frame.width = w as u32;
    frame.height = h as u32;
    frame.pixels = vec![0; w * h * 4];
    frame.pixels.as_mut_ptr()
}
pub fn png(bytes: &[u8]) -> Option<Frame> {
    if !bytes.starts_with(b"\x89PNG\r\n\x1a\n") {
        return None;
    }
    decode_image(bytes, false)
}
pub fn thumbnail(bytes: &[u8]) -> Option<Frame> {
    decode_image(bytes, true)
}
fn decode_image(bytes: &[u8], thumb: bool) -> Option<Frame> {
    let mut out = Frame::default();
    // SAFETY: ImageIO consumes the input and writes the output before returning.
    unsafe {
        cascade_png(
            bytes.as_ptr(),
            bytes.len(),
            allocate,
            (&raw mut out).cast(),
            thumb,
        )
    }
    .then_some(out)
}
#[derive(Default)]
pub struct Decoder {
    session: Option<NonNull<c_void>>,
    params: Vec<Vec<u8>>,
}
// SAFETY: VideoToolbox sessions are thread-independent. Decode requires exclusive access.
unsafe impl Send for Decoder {}
impl Drop for Decoder {
    fn drop(&mut self) {
        if let Some(s) = self.session.take() {
            // SAFETY: We own the sole retained reference to the session pair.
            unsafe { cascade_decoder_free(s.as_ptr()) }
        }
    }
}
impl Decoder {
    pub fn decode(&mut self, params: Vec<Vec<u8>>, bytes: &[u8]) -> Option<Frame> {
        if !(3..=8).contains(&params.len()) {
            return None;
        }
        self.sample(&params, bytes)
    }
    fn sample(&mut self, params: &[Vec<u8>], bytes: &[u8]) -> Option<Frame> {
        if !(2..=8).contains(&params.len())
            || params.iter().any(|p| !(1..65536).contains(&p.len()))
            || !(1..=4194304).contains(&bytes.len())
        {
            return None;
        }
        if self.params != params || self.session.is_none() {
            let lens: Vec<_> = params.iter().map(Vec::len).collect();
            let ptrs: Vec<_> = params.iter().map(Vec::as_ptr).collect();
            // SAFETY: matching slices are alive until CoreMedia copies the sets.
            let session = NonNull::new(unsafe {
                cascade_decoder_new(params.len(), ptrs.as_ptr(), lens.as_ptr())
            })?;
            *self = Self {
                session: Some(session),
                params: params.to_vec(),
            };
        }
        let mut out = Frame::default();
        // SAFETY: synchronous, single-frame decode, no references escape.
        unsafe {
            cascade_decode(
                self.session?.as_ptr(),
                bytes.as_ptr(),
                bytes.len(),
                allocate,
                (&raw mut out).cast(),
            )
        }
        .then_some(out)
    }
}

mod h264;
pub use h264::SimulatorDecoder;

pub struct Pictures(NonNull<c_void>);
unsafe extern "C" {
    fn cascade_pictures_new() -> *mut c_void;
    fn cascade_pictures_stop(ptr: *mut c_void);
    fn cascade_picture(
        ptr: *mut c_void,
        url: *const c_char,
        done: &block2::DynBlock<dyn Fn(*const u8, usize)>,
    );
}
impl Pictures {
    pub fn new() -> Option<Self> {
        // SAFETY: returns a retained ephemeral NSURLSession or null.
        NonNull::new(unsafe { cascade_pictures_new() }).map(Self)
    }
    pub fn load(&self, url: &str, done: impl Fn(Vec<u8>) + Send + Sync + 'static) {
        let Ok(url) = CString::new(url) else {
            return done(vec![]);
        };
        let callback = block2::RcBlock::new(move |data: *const u8, n: usize| {
            let bytes = if data.is_null() || n >= 20_000_000 {
                vec![]
            } else {
                // SAFETY: NSData owns this immutable slice until the callback returns.
                unsafe { std::slice::from_raw_parts(data, n) }.to_vec()
            };
            done(bytes)
        });
        // SAFETY: the adapter copies the URL and retains the completion block.
        unsafe { cascade_picture(self.0.as_ptr(), url.as_ptr(), &callback) }
    }
}
impl Drop for Pictures {
    fn drop(&mut self) {
        // SAFETY: consumes our retained session exactly once.
        unsafe { cascade_pictures_stop(self.0.as_ptr()) }
    }
}
