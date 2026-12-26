//! The scroll bar at the page's right, where the page scrolls itself: AppKit's overlay one. It shows as the person scrolls and
//! goes when they stop, is wider with a track of its own under the pointer, and can be dragged; a page that moves by itself
//! after a reply does not bring it up. With "Show scroll bars: Always" in System Settings it stays. On the iPhone the host's
//! scroll view has the system's own.
use crate::Palette;
use gpui_kit::{base::{Scrollbar, ScrollbarHandle, ScrollbarMode}, *};
use std::{cell::{Cell, RefCell}, rc::Rc};

/// AppKit's overlay scroller, in points.
mod k {
    pub const TRACK: f32 = 15.;
    pub const KNOB: f32 = 7.;
    pub const WIDE: f32 = 11.;
    pub const INSET: f32 = 2.;
    pub const SHORTEST: f32 = 26.;
}

/// Where the knob is. The page is as tall as its rows are thought to be until each is laid out, so going up through ones never
/// seen makes it taller at every one, and a knob set by that alone jumps. This one goes as far as the page was moved, in
/// proportion to what is left that way: it never goes back, and is at the end when the page is. What was learned of the page's
/// height comes in as it moves.
#[derive(Default)]
pub(crate) struct Knob {
    /// From 0 at the top to 1 at the end, and how far down the end is held to be.
    at: f32,
    end: f32,
    /// How much of the page was under the last place, to tell what it grew by.
    under: f32,
    placed: bool,
    /// The person has it: the page went where it is, not it after the page.
    held: bool,
}
impl Knob {
    /// Set by the page alone at the next step: another conversation, or one laid out anew.
    pub fn forget(&mut self) { self.placed = false }
    /// The page is at `y` of `end`, `by` further down than it was; `grew` when more was written since.
    pub fn step(&mut self, y: f32, end: f32, by: f32, view: f32, grew: bool) {
        let left = (end - y).max(0.);
        if std::mem::take(&mut self.held) && self.placed { self.under = left; return }
        if !self.placed || end <= 0. {
            (self.at, self.end, self.placed) = (if end > 0. { (y / end).clamp(0., 1.) } else { 0. }, end.max(0.), end > 0.);
        } else {
            if grew && left != self.under {
                let y = self.at * self.end;
                self.end = (self.end + left - self.under).max(1.);
                self.at = (y / self.end).clamp(0., 1.);
            }
            if by < 0. { self.at *= y.max(0.) / (y.max(0.) - by) } else if by > 0. { self.at = 1. - (1. - self.at) * left / (left + by) }
            if by != 0. { self.end += (end - self.end) * (by.abs() / view.max(1.)).min(1.) }
        }
        if self.placed { if left <= 0.5 { self.at = 1. } else if y <= 0.5 { self.at = 0. } }
        self.under = left;
    }
    /// Taken to `y` of its own end; how far down the page that is, from 0 to 1.
    fn take(&mut self, y: f32) -> f32 {
        if self.end > 0. { self.at = (y / self.end).clamp(0., 1.) }
        self.held = true;
        self.at
    }
    pub fn at(&self) -> f32 { self.at }
}

/// The list, telling when the bar moved it: that is the person's doing, as the wheel is.
#[derive(Clone)]
struct Grip { list: ListState, end: f32, knob: Rc<RefCell<Knob>>, moved: Rc<Cell<bool>> }
impl ScrollbarHandle for Grip {
    fn viewport_bounds(&self) -> Bounds<Pixels> { self.list.viewport_bounds() }
    fn offset(&self) -> Point<Pixels> { let k = self.knob.borrow(); point(px(0.), px(-k.at * k.end)) }
    fn set_offset(&self, to: Point<Pixels>) {
        let at = self.knob.borrow_mut().take(-f32::from(to.y));
        self.list.set_offset_from_scrollbar(point(px(0.), px(-at * self.end)));
        self.moved.set(true)
    }
    fn content_size(&self) -> Size<Pixels> { self.viewport_bounds().size + size(px(0.), px(self.knob.borrow().end)) }
    fn start_drag(&self) { self.list.scrollbar_drag_started() }
    fn end_drag(&self) { self.list.scrollbar_drag_ended() }
}

pub(crate) fn bar(list: &ListState, end: f32, knob: &Rc<RefCell<Knob>>, moved: &Rc<Cell<bool>>, p: &Palette, cx: &App) -> Scrollbar {
    let ink = |a: f32| if p.dark { white().opacity(a) } else { black().opacity(a) };
    let (track, edge) = if p.dark { (rgba(0x2b2b2bcc), white().opacity(0.12)) } else { (rgba(0xfafafacc), black().opacity(0.08)) };
    let track: Hsla = track.into();
    Scrollbar::vertical(&Grip { list: list.clone(), end, knob: knob.clone(), moved: moved.clone() }).id("page-scroll-bar")
        .mode(if cx.should_auto_hide_scrollbars() { ScrollbarMode::Scrolling } else { ScrollbarMode::Always })
        .styles(|s| s
            .track(|t| t.width(px(k::TRACK)).bg(transparent_black()).border_color(transparent_black()))
            .track_hover(|t| t.bg(track).border_color(edge)).track_active(|t| t.bg(track).border_color(edge))
            .thumb(|t| t.bg(ink(0.5)).width(px(k::KNOB)).inset(px(k::INSET)).radius(px(k::KNOB / 2.)).min_length(px(k::SHORTEST)))
            .thumb_hover(|t| t.bg(ink(0.6)).width(px(k::WIDE)).radius(px(k::WIDE / 2.)))
            .thumb_active(|t| t.bg(ink(0.6)).width(px(k::WIDE)).radius(px(k::WIDE / 2.))))
}

#[cfg(test)]
mod tests {
    use super::Knob;

    /// Up through rows ten times as tall as they were thought to be: a step at a time, never back, and at the top with the page.
    #[test]
    fn it_goes_up_evenly_through_rows_never_seen() {
        let (guess, tall, view, wheel) = (60f32, 600f32, 700f32, 40f32);
        let mut unseen = 60;
        let (mut y, mut end) = (unseen as f32 * guess + 1500., unseen as f32 * guess + 1500.);
        let mut k = Knob::default();
        k.step(y, end, 0., view, false);
        assert_eq!(k.at(), 1.);
        let (mut last, mut steps, mut raw) = (1., vec![], vec![]);
        while y > 0. {
            let by = -wheel.min(y);
            y += by;
            let was = y / end;
            // A row is laid out once it is near.
            while unseen > 0 && y - unseen as f32 * guess < 400. { unseen -= 1; y += tall - guess; end += tall - guess }
            raw.push(y / end - was);
            k.step(y, end, by, view, false);
            assert!(k.at() < last, "it went back at {y}");
            steps.push(last - k.at());
            last = k.at();
        }
        assert_eq!(k.at(), 0.);
        assert!(raw.iter().any(|r| *r > 0.02), "it would have jumped");
        assert!(steps.windows(2).all(|w| (w[0] - w[1]).abs() < 0.004), "uneven: {:?}", steps.iter().copied().fold(0., f32::max));
    }

    #[test]
    fn it_stands_where_the_page_does_and_makes_room_for_what_is_written() {
        let mut k = Knob::default();
        k.step(500., 1000., 0., 700., false);
        assert_eq!(k.at(), 0.5);
        for (y, by) in [(600., 100.), (900., 300.), (400., -500.)] { k.step(y, 1000., by, 700., false); assert!((k.at() - y / 1000.).abs() < 1e-4) }
        // Learned with nobody moving: it stays. Written: the page is longer.
        k.step(900., 1500., 0., 700., false);
        assert!((k.at() - 0.4).abs() < 1e-4);
        k.step(900., 2500., 0., 700., true);
        assert!((k.at() - 0.2).abs() < 1e-4);
        k.step(2500., 2500., 1600., 700., false);
        assert_eq!(k.at(), 1.);
        // Dragged, it is where the pointer has it, whatever the page's rows turn out to be.
        k.step(2500., 2500., 0., 700., false);
        let half = k.end / 2.;
        assert_eq!(k.take(half), 0.5);
        k.step(1300., 2600., -1200., 700., false);
        assert_eq!(k.at(), 0.5);
        k.step(1170., 2600., -130., 700., false);
        assert!((k.at() - 0.45).abs() < 1e-4);
        k.forget();
        k.step(0., 0., 0., 700., false);
        assert_eq!(k.at(), 0.);
    }
}
