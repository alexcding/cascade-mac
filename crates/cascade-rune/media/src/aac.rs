//! Fixed-rate AAC on one worker thread. Never opens an input device.
use super::*;
unsafe extern "C" {
    fn cascade_aac_start() -> *mut c_void;
    fn cascade_aac_end(decoder: *mut c_void);
    fn cascade_aac_rms(decoder: *mut c_void, data: *const u8, len: u32) -> f32;
    fn cascade_aac_file(
        path: *const c_char,
        data: *const *const u8,
        sizes: *const u32,
        len: u32,
    ) -> bool;
}
pub struct Decoder(NonNull<c_void>);
impl Decoder {
    pub fn new() -> Option<Self> {
        // SAFETY: returns a retained AVAudioConverter or null.
        NonNull::new(unsafe { cascade_aac_start() }).map(Self)
    }
    pub fn level(&mut self, packet: &[u8]) -> Option<f32> {
        if !(1..=768).contains(&packet.len()) {
            return None;
        }
        // SAFETY: exclusively owned decoder. The packet is copied before decoding.
        let rms = unsafe { cascade_aac_rms(self.0.as_ptr(), packet.as_ptr(), packet.len() as u32) };
        (rms.is_finite() && rms >= 0.).then_some(rms)
    }
}
impl Drop for Decoder {
    fn drop(&mut self) {
        // SAFETY: matches the single retain in new.
        unsafe { cascade_aac_end(self.0.as_ptr()) }
    }
}
pub fn recording(path: &Path, packets: &[Vec<u8>]) -> Result<(), &'static str> {
    const ERROR: &str = "Could not package the AAC recording.";
    if packets.is_empty()
        || packets.len() > 320
        || packets.iter().any(|a| !(1..=768).contains(&a.len()))
    {
        return Err(ERROR);
    }
    let path = CString::new(path.as_os_str().as_encoded_bytes()).map_err(|_| ERROR)?;
    let ptrs: Vec<_> = packets.iter().map(|p| p.as_ptr()).collect();
    let sizes: Vec<_> = packets.iter().map(|p| p.len() as u32).collect();
    // SAFETY: both arrays and each packet live until the synchronous file close.
    unsafe {
        cascade_aac_file(
            path.as_ptr(),
            ptrs.as_ptr(),
            sizes.as_ptr(),
            sizes.len() as u32,
        )
    }
    .then_some(())
    .ok_or(ERROR)
}
