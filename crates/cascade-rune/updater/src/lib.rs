//! Optional release-only integration with the Mac project's Sparkle framework.
use block2::{DynBlock, RcBlock};

unsafe extern "C" {
    fn cascade_updates_start(changed: &DynBlock<dyn Fn(i32)>);
    fn cascade_updates_check();
}

pub fn start(changed: impl Fn(bool) + Send + Sync + 'static) {
    if cfg!(debug_assertions) {
        return;
    }
    let block = RcBlock::new(move |available: i32| {
        let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| changed(available != 0)));
    });
    // SAFETY: the bridge copies the block before returning, on the main thread.
    unsafe { cascade_updates_start(&block) }
}

pub fn check() {
    // SAFETY: the bridge checks the main thread and availability again.
    unsafe { cascade_updates_check() }
}
