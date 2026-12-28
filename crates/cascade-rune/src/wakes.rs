//! Only the latest deadline matters for these window-local timers. Keyed
//! Rune wakes replace the previous deadline even during continuous drawing.
use rune::WakeKey;

pub const SNAPSHOT: WakeKey = WakeKey::new(1);
pub const THREAD: WakeKey = WakeKey::new(2);
pub const WORKING: WakeKey = WakeKey::new(3);
pub const LATEST: WakeKey = WakeKey::new(4);
pub const SEARCH: WakeKey = WakeKey::new(5);
pub const PAIRING: WakeKey = WakeKey::new(6);
pub const DATABASE: WakeKey = WakeKey::new(7);
pub const RESOURCES: WakeKey = WakeKey::new(8);
pub const REMINDERS: WakeKey = WakeKey::new(9);
#[cfg(target_os = "macos")]
pub const TAB_SLEEP: WakeKey = WakeKey::new(10);
pub const REVIEW_NOTICE: WakeKey = WakeKey::new(11);
pub const PREFERENCES: WakeKey = WakeKey::new(12);
pub const TASK_PAGE: WakeKey = WakeKey::new(13);
pub const VIEWER: WakeKey = WakeKey::new(14);
#[cfg(target_os = "macos")]
pub const SHARED_FRAME: WakeKey = WakeKey::new(15);
pub const PAIRED_INPUT: WakeKey = WakeKey::new(16);
pub const DICTATION: WakeKey = WakeKey::new(17);
pub const FILE_FILTER: WakeKey = WakeKey::new(18);
