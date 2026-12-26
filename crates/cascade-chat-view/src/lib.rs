//! The chat's conversation, drawn by GPUI: one view for the Mac and the iPhone.
//! A host gives it a [`Metrics`] and a [`Palette`]; everything else is the same on both.
extern crate gpui_kit as gpui;
mod bar;
mod chat;
mod diagram;
mod icons;
mod item;
mod markdown;
mod math;
pub mod motion;
pub mod output;
pub use output::{Output, Sent};
pub mod rail;
pub mod thread;
#[doc(hidden)]
pub use serde_json;
pub use chat::*;
pub use item::{Act, Acts, Changed, File, Item, Kind, Part, State, clock};
pub use markdown::*;

/// What differs between the platforms' type.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Metrics {
    /// The text's size.
    pub body: f32,
    /// Code's size, inline and in blocks.
    pub code: f32,
    /// One rem over 16: what paddings, gaps and icons scale by.
    pub unit: f32,
    /// A finger works it: nothing waits for a pointer to be over it, and the host's scroll view has the drags.
    pub touch: bool,
}
impl Metrics {
    pub const MAC: Self = Self { body: 13., code: 12., unit: 1., touch: false };
    /// The page's 18 and 17 points at its 402-wide layout, drawn at 1.111.
    pub const PHONE: Self = Self { body: 20., code: 18.89, unit: 1.111, touch: true };
    /// The same with text of `body` points.
    pub fn at(&self, body: f32) -> Self { let by = body / self.body; Self { body, code: self.code * by, unit: self.unit * (1. + (by - 1.) * 0.6), touch: self.touch } }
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
