//! The chat's conversation, drawn by GPUI: one view for the Mac and the iPhone; and the Mac's Changes diff (`diff.rs`).
//! A host gives it a [`Metrics`] and a [`Palette`]; everything else is the same on both.
extern crate gpui_kit as gpui;
mod bar;
mod chat;
mod diagram;
pub mod diff;
mod icons;
mod item;
mod markdown;
mod math;
pub mod motion;
pub mod output;
pub use output::{Output, Sent};
pub mod rail;
pub mod review;
pub mod thread;
#[doc(hidden)]
pub use serde_json;
pub use chat::*;
pub use item::{Act, Acts, Changed, Item, Kind, Part, State, clock};
pub use markdown::*;

/// What differs between the platforms' type.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Metrics {
    /// The text's size.
    pub body: f32,
    /// A code block's size. Code among words is a little smaller than they are (the kit's `CODE_SCALE`).
    pub code: f32,
    /// One rem over 16: what paddings, gaps and icons scale by.
    pub unit: f32,
    /// A finger works it: nothing waits for a pointer to be over it, and the host's scroll view has the drags.
    pub touch: bool,
}
impl Metrics {
    /// ChatGPT's app on a Mac has text of 14 points on lines of 22.75, and everything else in proportion. Code stays at 12,
    /// which in proportion would be too small to read.
    pub const MAC: Self = Self::of(14., false);
    /// An iPhone's own text size.
    pub const PHONE: Self = Self::of(17., true);
    const fn of(body: f32, touch: bool) -> Self { Self { body, code: body * if touch { 0.75 } else { 12. / 14. }, unit: body / 16., touch } }
    /// The same with text of `body` points.
    pub fn at(&self, body: f32) -> Self { Self::of(body, self.touch) }
    pub fn line(&self) -> f32 { self.body * 1.625 }
    pub fn rem(&self) -> gpui_kit::Pixels { gpui_kit::px(16. * self.unit) }
}

/// Synara's rules live in the kit's parser; their tests run with this package's.
#[cfg(test)]
#[allow(dead_code)]
#[path = "../vendor/gpui-kit/crates/base/src/text/format/dollars.rs"]
mod dollars;
#[cfg(test)]
#[allow(dead_code)]
#[path = "../vendor/gpui-kit/crates/base/src/text/format/synara.rs"]
mod synara;
