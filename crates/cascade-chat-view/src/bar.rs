//! The scroll bar at the page's right, where the page scrolls itself: AppKit's overlay one. It shows as the person scrolls and
//! goes when they stop, is wider with a track of its own under the pointer, and can be dragged; a page that moves by itself
//! after a reply does not bring it up. With "Show scroll bars: Always" in System Settings it stays. On the iPhone the host's
//! scroll view has the system's own.
use crate::Palette;
use gpui_kit::{base::{Scrollbar, ScrollbarHandle, ScrollbarMode}, *};
use std::{cell::Cell, rc::Rc};

/// AppKit's overlay scroller, in points.
mod k {
    pub const TRACK: f32 = 15.;
    pub const KNOB: f32 = 7.;
    pub const WIDE: f32 = 11.;
    pub const INSET: f32 = 2.;
    pub const SHORTEST: f32 = 26.;
}

/// The list, telling when the bar moved it: that is the person's doing, as the wheel is.
#[derive(Clone)]
struct Grip { list: ListState, end: f32, moved: Rc<Cell<bool>> }
impl ScrollbarHandle for Grip {
    fn viewport_bounds(&self) -> Bounds<Pixels> { self.list.viewport_bounds() }
    fn offset(&self) -> Point<Pixels> { self.list.scroll_px_offset_for_scrollbar() }
    fn set_offset(&self, to: Point<Pixels>) { self.list.set_offset_from_scrollbar(to); self.moved.set(true) }
    fn content_size(&self) -> Size<Pixels> { self.viewport_bounds().size + size(px(0.), px(self.end)) }
    fn start_drag(&self) { self.list.scrollbar_drag_started() }
    fn end_drag(&self) { self.list.scrollbar_drag_ended() }
}

pub(crate) fn bar(list: &ListState, end: f32, moved: &Rc<Cell<bool>>, p: &Palette, cx: &App) -> Scrollbar {
    let ink = |a: f32| if p.dark { white().opacity(a) } else { black().opacity(a) };
    let (track, edge) = if p.dark { (rgba(0x2b2b2bcc), white().opacity(0.12)) } else { (rgba(0xfafafacc), black().opacity(0.08)) };
    let track: Hsla = track.into();
    Scrollbar::vertical(&Grip { list: list.clone(), end, moved: moved.clone() }).id("page-scroll-bar")
        .mode(if cx.should_auto_hide_scrollbars() { ScrollbarMode::Scrolling } else { ScrollbarMode::Always })
        .styles(|s| s
            .track(|t| t.width(px(k::TRACK)).bg(transparent_black()).border_color(transparent_black()))
            .track_hover(|t| t.bg(track).border_color(edge)).track_active(|t| t.bg(track).border_color(edge))
            .thumb(|t| t.bg(ink(0.5)).width(px(k::KNOB)).inset(px(k::INSET)).radius(px(k::KNOB / 2.)).min_length(px(k::SHORTEST)))
            .thumb_hover(|t| t.bg(ink(0.6)).width(px(k::WIDE)).radius(px(k::WIDE / 2.)))
            .thumb_active(|t| t.bg(ink(0.6)).width(px(k::WIDE)).radius(px(k::WIDE / 2.))))
}
