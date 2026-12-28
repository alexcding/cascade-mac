//! Small, read-only Darwin queries for Settings. Application ownership, group
//! classification and process sampling stay in the portable app.
use std::sync::OnceLock;
type Responsible = unsafe extern "C" fn(libc::pid_t) -> libc::pid_t;

pub fn responsible_process(pid: u32) -> Option<i32> {
    static LOOKUP: OnceLock<Option<Responsible>> = OnceLock::new();
    let lookup = (*LOOKUP.get_or_init(|| {
        // SAFETY: optional system function with the pid_t -> pid_t C signature.
        // RTLD_DEFAULT performs a lookup in the already loaded images only.
        unsafe {
            let symbol = libc::dlsym(
                libc::RTLD_DEFAULT,
                c"responsibility_get_pid_responsible_for_pid".as_ptr(),
            );
            if symbol.is_null() {
                return None;
            }
            Some(std::mem::transmute::<*mut libc::c_void, Responsible>(
                symbol,
            ))
        }
    }))?;
    // SAFETY: a read-only lookup, including when a PID has gone away.
    Some(unsafe { lookup(i32::try_from(pid).ok()?) })
}

#[allow(deprecated)] // libc still exposes the system timebase on our macOS target.
pub fn nanoseconds_per_tick() -> Option<f64> {
    let mut timebase = libc::mach_timebase_info { numer: 0, denom: 0 };
    // SAFETY: mach_timebase_info fills a caller-owned, correctly sized struct.
    if unsafe { libc::mach_timebase_info(&mut timebase) } != 0 || timebase.denom == 0 {
        return None;
    }
    Some(f64::from(timebase.numer) / f64::from(timebase.denom))
}
