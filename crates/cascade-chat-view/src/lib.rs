//! The chat's conversation, drawn by Rune: one view for the Mac and the iPhone; and the Mac's Rune review surfaces and file editor.
//! Both hosts feed the same conversation rows, theme and [`Metrics`] to Rune.
#[cfg(feature = "rune")]
pub mod rune_chat;
pub use item::Act;
#[cfg(feature = "review")]
pub mod diff;
#[cfg(feature = "review")]
pub mod sheet;
#[cfg(feature = "review")]
pub mod native;
#[cfg(feature = "editor")]
pub mod editor;
#[cfg(feature = "editor")]
pub mod changes;
mod icons;
mod item;
mod markup;
pub mod motion;
pub mod output;
pub use output::{Output, Sent};
pub mod rail;
#[cfg(feature = "review")]
pub mod review;
pub mod thread;
#[doc(hidden)]
pub use serde_json;
#[cfg(feature = "editor")]
#[doc(hidden)]
pub use rune::Cursor;
pub use item::{Changed, Item, Kind, Part, State, clock};

/// Match the original Mac view. Rune's Off keeps grayscale anti-aliasing
/// and skips the extra outline dilation that thickens every glyph on macOS.
#[cfg(feature = "rune")]
pub const MAC_FONT_SMOOTHING: rune::FontSmoothing = rune::FontSmoothing::Off;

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
}

/// Synara Markdown normalization and parser fixtures.
#[cfg(test)]
#[allow(dead_code)]
mod dollars;
#[cfg(any(test, feature = "rune"))]
type SharedString=std::sync::Arc<str>;
#[cfg(any(test, feature = "rune"))]
#[allow(dead_code)]
mod synara;
