//! One foreground app at the start of a spoken request. Dropping the target
//! revokes any pending action, including one still walking an Accessibility tree.
use super::display::main_thread;
use super::*;
use block2::{DynBlock, RcBlock};
use std::sync::Arc;

#[derive(Debug, PartialEq)]
pub enum Action {
    Activate(String),
    Press(String),
    Focus(String),
    Insert(String),
    Down,
    Up,
    Here,
    Key(Key),
    Incomplete,
    DifferentApp,
}
#[derive(Debug, PartialEq)]
#[repr(i32)]
pub enum Key {
    Tab = 1,
    BackTab,
    Escape,
    Left,
    Right,
    Up,
    Down,
    All,
    Find,
    Location,
    Enter,
}

#[repr(C)]
#[derive(Default, Clone, Copy)]
struct Origin {
    pid: i32,
    x: f64,
    y: f64,
    started: f64,
}
unsafe extern "C" {
    fn cascade_ax_origin() -> Origin;
    fn cascade_ax_trusted(prompt: bool) -> bool;
    fn cascade_ax_matches(pid: i32, name: *const c_char) -> bool;
    fn cascade_ax_perform(
        origin: Origin,
        op: i32,
        value: *const c_char,
        pointer: bool,
        active: &DynBlock<dyn Fn() -> i32>,
        mark: &DynBlock<dyn Fn(f64, f64)>,
        reply: &DynBlock<dyn Fn(*const c_char)>,
    );
}
pub fn trusted(prompt: bool) -> bool {
    // SAFETY: OS permission access is restricted to the main thread.
    main_thread() && unsafe { cascade_ax_trusted(prompt) }
}
pub fn running(name: &str) -> bool {
    matches(0, name)
}
fn matches(pid: i32, name: &str) -> bool {
    let Ok(name) = CString::new(name) else {
        return false;
    };
    // SAFETY: the call reads the name synchronously.
    main_thread() && unsafe { cascade_ax_matches(pid, name.as_ptr()) }
}
pub struct Target {
    origin: Origin,
    lease: Arc<()>,
}
impl Target {
    pub fn capture() -> Self {
        // SAFETY: the origin is returned by value.
        let origin = if main_thread() {
            unsafe { cascade_ax_origin() }
        } else {
            Origin::default()
        };
        Self {
            origin,
            lease: Arc::new(()),
        }
    }
    pub fn matches(&self, name: &str) -> bool {
        self.origin.pid > 0 && matches(self.origin.pid, name)
    }
    pub fn perform(
        &self,
        action: Action,
        pointer: bool,
        mark: impl Fn(f32, f32) + Send + Sync + 'static,
        reply: impl Fn(&'static str) + Send + Sync + 'static,
    ) {
        if !main_thread() || self.origin.pid <= 0 {
            return reply("Choose a foreground app first.");
        }
        let (op, value) = match action {
            Action::Activate(name) => (-1, name),
            Action::Press(name) => (-2, name),
            Action::Focus(name) => (-3, name),
            Action::Insert(s)
                if !s.is_empty() && s.len() <= 16384 && !s.chars().any(char::is_control) =>
            {
                (-4, s)
            }
            Action::Down => (-5, String::new()),
            Action::Up => (-6, String::new()),
            Action::Here => (-7, String::new()),
            Action::Key(k) => (k as i32, String::new()),
            Action::DifferentApp => {
                return reply("That app was not in front when you started speaking.");
            }
            _ => return reply("Please give one complete desktop command."),
        };
        let Ok(value) = CString::new(value) else {
            return reply("Invalid command.");
        };
        let lease = Arc::downgrade(&self.lease);
        let active = RcBlock::new(move || i32::from(lease.strong_count() > 0));
        let point = RcBlock::new(move |x: f64, y: f64| {
            let _ =
                std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| mark(x as f32, y as f32)));
        });
        let done = RcBlock::new(move |s: *const c_char| {
            // SAFETY: the adapter supplies only process-lifetime string literals.
            let message = unsafe { std::ffi::CStr::from_ptr(s) }
                .to_str()
                .unwrap_or("No action taken.");
            let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| reply(message)));
        });
        // SAFETY: the adapter copies the blocks and the string before returning.
        unsafe {
            cascade_ax_perform(
                self.origin,
                op,
                value.as_ptr(),
                pointer,
                &active,
                &point,
                &done,
            )
        }
    }
}
