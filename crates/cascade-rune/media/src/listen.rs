//! Main-thread microphone owner. Classification is a separate worker operation.
use super::display::main_thread;
use super::*;
use block2::{DynBlock, RcBlock};
unsafe extern "C" {
    fn cascade_listener_start(audio: &DynBlock<dyn Fn(*const f32, u32, f64)>) -> *mut c_void;
    fn cascade_listener_stop(target: *mut c_void);
    fn cascade_is_speech(path: *const c_char) -> i32;
}
pub struct Listener(NonNull<c_void>);
impl Listener {
    pub fn start(samples: impl Fn(&[f32], u32) + Send + Sync + 'static) -> Result<Self, String> {
        if !main_thread() {
            return Err("Start listening from the app window.".into());
        }
        match microphone_access() {
            1 => (),
            0 => {
                request_microphone(|_| {});
                return Err("After allowing microphone access, press Listen again.".into());
            }
            _ => {
                return Err(
                    "Allow the bundled app to use the microphone in System Settings.".into(),
                );
            }
        }
        let tap = RcBlock::new(move |ptr: *const f32, n: u32, rate: f64| {
            if !ptr.is_null() && n > 0 && n <= 65536 && (8000.0..=192000.0).contains(&rate) {
                // SAFETY: the tap lends channel zero for this callback only.
                let data = unsafe { std::slice::from_raw_parts(ptr, n as usize) };
                let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                    samples(data, rate as u32)
                }));
            }
        });
        // SAFETY: AVAudioEngine copies its tap block. The returned owner is retained.
        NonNull::new(unsafe { cascade_listener_start(&tap) })
            .map(Self)
            .ok_or_else(|| "Could not start the microphone.".into())
    }
}
impl Drop for Listener {
    fn drop(&mut self) {
        // SAFETY: there is a single owner and stopping removes the tap.
        unsafe { cascade_listener_stop(self.0.as_ptr()) }
    }
}
pub fn speech(path: &Path) -> Result<bool, &'static str> {
    let path =
        CString::new(path.as_os_str().as_encoded_bytes()).map_err(|_| "Invalid phrase path.")?;
    // SAFETY: SoundAnalysis reads the file before the function returns.
    match unsafe { cascade_is_speech(path.as_ptr()) } {
        1 => Ok(true),
        0 => Ok(false),
        _ => Err("Could not check for speech. Listening stopped."),
    }
}
