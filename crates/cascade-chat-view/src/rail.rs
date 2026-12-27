//! The rail at the conversation's left edge: a bar for each message the person sent. It stands, looks and moves as Synara's
//! does (`components/chat/MessageTrail.tsx`, `messageTrail.logic.ts`), and a finger works it as it works Alma's
//! (`src/ios-native/Alma/Chat/TurnRail.swift`, at the right there): held a moment, slid along, let go on a message.
//!
//! What it does is worked out here from times and places alone; `view` draws it.
use crate::{Metrics, Palette, motion::spring};
use gpui_kit::{FontWeight, prelude::FluentBuilder as _, *};
use std::{cell::Cell, ops::Range, rc::Rc};

pub mod k {
    // Synara, in points and seconds.
    /// The rail's room, where the column leaves it, and the bars' way from the edge there.
    pub const RAIL: f32 = 56.;
    pub const EDGE: f32 = 14.;
    pub const CLEAR: f32 = 16.;
    pub const TICK: f32 = 6.;
    pub const WIDEST: f32 = 30.;
    pub const THICK: f32 = 2.;
    pub const GAP: f32 = 10.;
    pub const PAD: f32 = 12.;
    pub const TALLEST: f32 = 0.8;
    /// How dark: at rest, in view, being read, under the pointer.
    pub const REST: f32 = 0.2;
    pub const SEEN: f32 = 0.52;
    pub const READ: f32 = 0.9;
    pub const PICKED: f32 = 1.;
    /// `transition-[width,opacity] duration-[90ms] ease-out`.
    pub const TURN: f64 = 0.09;
    pub const CARD: f32 = 256.;
    pub const CARD_GAP: f32 = 8.;
    /// A message gone to stands this far down the page.
    pub const LANDS: f32 = 0.2;
    // Alma.
    /// The bars' way from the edge where there is no room beside the text, and the strip a finger takes them in.
    pub const NEAR_EDGE: f32 = 4.;
    pub const TOUCH: f32 = 30.;
    /// A finger rests this long, moving no further than this, to take the rail.
    pub const HOLD: f64 = 0.22;
    /// This far to the right, and twice as far as along it, is a swipe and not the rail's.
    pub const SIDEWAYS: f32 = 14.;
    // Ours.
    /// The conversation's width on a Mac, its message box's: the app's `ComposerMetrics.width`.
    pub const COLUMN: f32 = 810.;
    /// A rail taller than its room moves within it, as a spring of 0.2 s does.
    pub const GLIDE: f64 = std::f64::consts::TAU / 0.2;
    pub const JUMP: f64 = 0.3;
}

/// CSS's `cubic-bezier(0, 0, 0.2, 1)`, Tailwind's `ease-out`.
fn ease(t: f32) -> f32 {
    if t <= 0. { return 0. } else if t >= 1. { return 1. }
    let (mut lo, mut hi) = (0f32, 1f32);
    for _ in 0..20 { let s = (lo + hi) / 2.; if 0.6 * s * s * (1. - s) + s * s * s < t { lo = s } else { hi = s } }
    3. * lo * lo * (1. - lo) + lo * lo * lo
}

/// A CSS transition: a new end starts it again from where it is.
#[derive(Clone, Copy, Debug, PartialEq)]
struct Turn { from: f32, to: f32, t: f32 }
impl Turn {
    fn new(at: f32) -> Self { Self { from: at, to: at, t: 1. } }
    fn at(&self) -> f32 { self.from + (self.to - self.from) * ease(self.t) }
    fn go(&mut self, to: f32) { if (to - self.to).abs() > 0.001 { *self = Self { from: self.at(), to, t: 0. } } }
    fn step(&mut self, dt: f64) -> bool { self.t = (self.t + (dt / k::TURN) as f32).min(1.); self.t < 1. }
}

/// A message the person sent, and how the reply to it starts.
#[derive(Clone, Debug, PartialEq)]
pub struct Mark { pub row: usize, pub text: SharedString, pub reply: SharedString }

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Touch { Began, Moved, Ended, Cancelled }

#[derive(Default)]
pub struct Rail {
    marks: Vec<Mark>,
    /// The message being read, and those in view.
    current: Option<usize>,
    seen: Range<usize>,
    size: (f32, f32),
    /// What the host's bars cover of the page, at its top and its foot.
    covered: (f32, f32),
    unit: f32,
    touch: bool,
    /// The pointer or finger, down the page.
    at: Option<f32>,
    finger: bool,
    pick: Option<usize>,
    grabbed: (f32, f32),
    /// A finger or a pressed pointer has it.
    pub dragged: bool,
    dropped: bool,
    /// Each bar's width and darkness.
    ticks: Vec<(Turn, Turn)>,
    /// How far down its own length a rail taller than its room is.
    scroll: f32,
    speed: f64,
    card: Rc<Cell<f32>>,
    pub still: bool,
}

impl Rail {
    pub fn new(m: &Metrics) -> Self { Self { unit: m.unit, touch: m.touch, ..Default::default() } }
    pub fn set(&mut self, marks: Vec<Mark>) {
        if marks == self.marks { return }
        let same = marks.len() == self.marks.len();
        self.marks = marks;
        if same { return }
        if self.pick.is_some_and(|p| p >= self.marks.len()) { self.let_go() }
        self.current = self.current.filter(|c| *c < self.marks.len());
        self.ticks.resize(self.marks.len(), (Turn::new(k::TICK), Turn::new(k::REST)));
    }
    pub fn marks(&self) -> &[Mark] { &self.marks }
    pub fn shown(&self) -> bool { self.marks.len() > 1 && self.size.1 > 0. }
    /// It knows the page it stands in.
    pub fn placed(&self) -> bool { self.size.1 > 0. }
    pub fn pick(&self) -> Option<usize> { self.pick }
    pub fn current(&self) -> Option<usize> { self.current }
    /// The page's size. True when it is another.
    pub fn resize(&mut self, width: f32, height: f32) -> bool { std::mem::replace(&mut self.size, (width, height)) != (width, height) }

    pub fn cover(&mut self, top: f32, bottom: f32) { self.covered = (top, bottom) }

    /// The page shows the rows `rows`: the last message sent at or before its first is being read.
    pub fn read(&mut self, rows: Range<usize>) -> bool {
        let from = self.marks.partition_point(|m| m.row < rows.start);
        let to = self.marks.partition_point(|m| m.row < rows.end);
        let current = (!self.marks.is_empty()).then(|| self.marks.partition_point(|m| m.row <= rows.start).saturating_sub(1));
        let changed = (current, &(from..to)) != (self.current, &self.seen);
        (self.current, self.seen) = (current, from..to);
        changed
    }

    /// Whether the column leaves the rail room of its own.
    fn roomy(&self) -> bool { !self.touch && (self.size.0 - k::COLUMN) / 2. - k::CLEAR >= k::RAIL }
    fn edge(&self) -> f32 { if self.roomy() { k::EDGE } else { k::NEAR_EDGE } }
    fn gap(&self) -> f32 { k::GAP * self.unit }
    fn length(&self) -> f32 { 2. * k::PAD + self.marks.len().saturating_sub(1) as f32 * self.gap() }
    /// What of the page the rail has: from, and how tall.
    fn room(&self) -> (f32, f32) { let (top, open) = (self.covered.0, (self.size.1 - self.covered.0 - self.covered.1).max(0.)); let tall = self.length().min(open * k::TALLEST); (top + (open - tall) / 2., tall) }
    fn end(&self) -> f32 { self.length() - self.room().1 }
    /// Down its own length.
    fn y(&self, i: usize) -> f32 { k::PAD + i as f32 * self.gap() }
    /// Where a rail taller than its room is on its way to: round the message being read, or, under a finger, so that all of
    /// it is within the finger's reach. A pointer has the wheel for that.
    fn goal(&self) -> f32 {
        let (top, tall) = self.room();
        match self.at {
            Some(at) if self.finger => self.end() * ((at - top) / tall).clamp(0., 1.),
            // Dragged past an end, the pointer takes the rail with it.
            Some(_) => match self.pick.filter(|_| self.dragged) { Some(i) => self.scroll.clamp((self.y(i) + k::PAD - tall).max(0.), (self.y(i) - k::PAD).max(0.)), None => self.scroll },
            None => self.current.map_or(0., |i| self.y(i) - tall / 2.),
        }.clamp(0., self.end().max(0.))
    }
    /// The wheel over it. True when it is taller than its room and so takes it, rather than the page.
    pub fn wheel(&mut self, by: f32) -> bool {
        if self.at.is_none() || self.finger || self.end() <= 0. { return false }
        self.scroll = (self.scroll - by).clamp(0., self.end());
        self.point();
        true
    }

    /// Where the pointer or a finger takes the rail.
    pub fn strip(&self) -> Option<Bounds<Pixels>> {
        if !self.shown() { return None }
        let (top, tall) = self.room();
        // On a phone past its ends too, as Alma's.
        let past = if self.touch { 44f32.min(top) } else { 0. };
        // With no room of its own it keeps to the text's margin.
        let wide = if self.touch { k::TOUCH } else if self.roomy() { k::RAIL } else { 26. };
        Some(Bounds::new(point(px(0.), px(top - past)), size(px(wide), px(tall + 2. * past))))
    }
    /// A finger that has taken the rail, or a pointer that pressed it, at a place in the page. Gives the message to go to when it is let go on one.
    pub fn touch(&mut self, phase: Touch, x: f32, y: f32) -> Option<usize> {
        match phase {
            Touch::Began => { self.dropped = false; self.dragged = true; self.grabbed = (x, y); self.finger = self.touch; self.hover(y); None }
            Touch::Moved => {
                if self.dropped { return None }
                let (dx, dy) = (x - self.grabbed.0, y - self.grabbed.1);
                if dx > k::SIDEWAYS && dx > 2. * dy.abs() { self.dropped = true; self.let_go() } else { self.hover(y) }
                None
            }
            Touch::Ended | Touch::Cancelled => {
                let to = self.pick.filter(|_| phase == Touch::Ended && !self.dropped);
                self.dropped = false;
                self.dragged = false;
                self.let_go();
                to
            }
        }
    }
    /// The pointer or finger is here, down the page.
    pub fn hover(&mut self, y: f32) { if self.shown() { self.at = Some(y); self.point() } }
    pub fn let_go(&mut self) { self.at = None; self.finger = false; self.pick = None }
    fn point(&mut self) {
        let Some(at) = self.at else { return };
        // By where the rail is going, so a finger's message does not change as the rail gets there.
        let y = at - self.room().0 + if self.finger { self.goal() } else { self.scroll };
        self.pick = Some((((y - k::PAD) / self.gap()).round().max(0.) as usize).min(self.marks.len().saturating_sub(1)));
    }

    /// `dt` on. True while something moves.
    pub fn step(&mut self, dt: f64) -> bool {
        let goal = self.goal();
        let mut busy = goal != self.scroll;
        if busy {
            let (at, v) = if self.still { (f64::from(goal), 0.) } else { spring(f64::from(self.scroll), self.speed, f64::from(goal), k::GLIDE, dt) };
            (self.scroll, self.speed) = (at as f32, v);
        }
        let sigma = (self.gap() * 1.5).clamp((self.gap() * 2.).min(8.), 22.);
        let at = self.at.map(|at| at - self.room().0 + self.scroll);
        for i in 0..self.ticks.len() {
            let picked = self.pick == Some(i);
            let near = match at {
                Some(_) if self.still => f32::from(u8::from(picked)),
                Some(at) => (-(self.y(i) - at).powi(2) / (2. * sigma * sigma)).exp(),
                None => 0.,
            };
            let dark = if picked { k::PICKED } else if self.current == Some(i) { k::READ } else if self.seen.contains(&i) { k::SEEN } else { k::REST };
            let (w, a) = &mut self.ticks[i];
            w.go(k::TICK + (k::WIDEST - k::TICK) * near);
            a.go(dark);
            if self.still { (w.t, a.t) = (1., 1.) }
            busy |= w.step(dt) | a.step(dt);
        }
        busy
    }

    /// The bars on the page: where each is, how wide, how dark.
    fn bars(&self) -> Vec<(f32, f32, f32)> {
        let (top, tall) = self.room();
        // Fades at an end it goes on past (`scroll-fade-y`).
        let fade = (tall * 0.12).min(40.);
        let (up, down) = (self.scroll.min(fade), (self.end() - self.scroll).min(fade));
        self.ticks.iter().enumerate().filter_map(|(i, (w, a))| {
            let y = self.y(i) - self.scroll;
            if y < 0. || y > tall { return None }
            let shows = (if up > 0. { (y / up).min(1.) } else { 1. }) * (if down > 0. { ((tall - y) / down).min(1.) } else { 1. });
            Some((top + y, w.at(), a.at() * shows))
        }).collect()
    }

    /// Everything it draws, over the whole page and taking no clicks.
    pub fn view(&self, p: &Palette, m: &Metrics) -> Option<AnyElement> {
        if !self.shown() { return None }
        let (bars, ink, left) = (self.bars(), p.fg, self.edge());
        let drawn = canvas(|_, _, _| (), move |b, _, window, _| for (y, w, dark) in &bars {
            let at = Bounds::new(b.origin + point(px(left), px(y - k::THICK / 2.)), size(px(*w), px(k::THICK)));
            window.paint_quad(fill(at, ink.opacity(*dark)).corner_radii(px(k::THICK / 2.)));
        }).absolute().size_full();
        Some(div().absolute().top_0().left_0().size_full().child(drawn).children(self.card(p, m)).into_any_element())
    }

    /// The message under the pointer and how its reply starts, beside its bar.
    fn card(&self, p: &Palette, m: &Metrics) -> Option<Div> {
        let i = self.pick?;
        let mark = self.marks.get(i)?;
        let left = if self.roomy() { k::RAIL } else { k::NEAR_EDGE + k::WIDEST } + k::CARD_GAP;
        let wide = (k::CARD * m.unit).min(self.size.0 - left - 8.);
        if wide < 80. { return None }
        let (top, tall) = self.room();
        // As tall as it was last drawn, to keep it on the page. It is held by its middle, so only an end shows a change.
        let half = self.card.get().max(56.) / 2. + 4.;
        let y = (top + (self.y(i) - self.goal()).clamp(0., tall)).clamp(self.covered.0 + half, (self.covered.0 + half).max(self.size.1 - self.covered.1 - half));
        let (seen, u, line) = (self.card.clone(), |v: f32| px(v * m.unit), px(m.body * 1.375));
        let shadow = |y: f32, blur: f32, spread: f32| BoxShadow { color: black().opacity(0.1), offset: point(px(0.), px(y)), blur_radius: px(blur), spread_radius: px(spread), inset: false };
        let card = div().relative().w(px(wide)).rounded(u(14.)).border_1().border_color(p.border).p(u(8.))
            .bg(if p.dark { rgb(0x202020) } else { rgb(0xffffff) }).shadow(vec![shadow(20., 25., -5.), shadow(8., 10., -6.)])
            .text_size(px(m.body)).line_height(line)
            .child(div().w_full().line_clamp(2).text_ellipsis().font_weight(FontWeight::MEDIUM).text_color(p.fg).child(mark.text.clone()))
            .when(!mark.reply.is_empty(), |d| d.child(div().w_full().mt(u(4.)).line_clamp(3).text_ellipsis().text_color(p.muted).child(mark.reply.clone())))
            .child(canvas(move |b, window, _| {
                let tall = f32::from(b.size.height);
                if (seen.replace(tall) - tall).abs() > 0.5 { window.request_animation_frame() }
            }, |_, _, _, _| ()).absolute().top_0().left_0().size_full());
        Some(div().absolute().left(px(left)).top(px(y - 200.)).h(px(400.)).flex().items_center().child(card))
    }
}

/// The page on its way to a message.
#[derive(Clone, Copy, Debug)]
pub struct Jump { pub row: usize, pub from: f64, t: f64 }
impl Jump {
    /// From `from` points past the row's top.
    pub fn new(row: usize, from: f64) -> Self { Self { row, from, t: 0. } }
    /// How much of the way is done.
    pub fn step(&mut self, dt: f64) -> f64 {
        self.t += dt;
        let t = (self.t / k::JUMP).min(1.);
        t * t * (3. - 2. * t)
    }
    /// It stays a few frames: the rows over the message are only measured once it is there.
    pub fn done(&self) -> bool { self.t >= k::JUMP + 0.05 }
}

/// A message on one line, cut as Synara's `normalizePreview` cuts it.
pub fn preview(text: &str) -> SharedString {
    let mut out = String::new();
    let mut left = 280usize;
    for word in text.split_whitespace() {
        let gap = usize::from(!out.is_empty());
        let len = word.chars().count();
        if gap + len > left {
            if gap == 1 && left > 1 { out.push(' ') }
            out.extend(word.chars().take(left.saturating_sub(gap)));
            return format!("{}…", out.trim_end()).into()
        }
        if gap == 1 { out.push(' ') }
        out.push_str(word);
        left -= gap + len;
    }
    out.into()
}

#[cfg(test)]
mod tests {
    use super::{Jump, Mark, Rail, Touch, ease, k, preview};
    use crate::Metrics;
    fn rail(n: usize, width: f32, m: &Metrics) -> Rail {
        let mut r = Rail::new(m);
        r.set((0..n).map(|i| Mark { row: i * 2, text: format!("{i}").into(), reply: "".into() }).collect());
        r.resize(width, 700.);
        r
    }
    fn settle(r: &mut Rail) { for _ in 0..300 { if !r.step(1. / 60.) { return } } panic!("never still") }
    fn near(a: f32, b: f32) -> bool { (a - b).abs() < 0.02 }

    #[test]
    fn stands_as_synaras_does() {
        let r = rail(5, 1000., &Metrics::MAC.at(16.));
        // 64 points in the middle, ten between two bars.
        assert_eq!((r.room(), r.edge()), ((318., 64.), 14.));
        assert!(!rail(1, 1000., &Metrics::MAC.at(16.)).shown());
        // Beside a narrow column it keeps to the margin, and where it would be too near the text.
        assert_eq!((rail(5, 953., &Metrics::MAC.at(16.)).edge(), rail(5, 954., &Metrics::MAC.at(16.)).edge()), (4., 14.));
        assert_eq!(rail(5, 600., &Metrics::MAC.at(16.)).edge(), 4.);
    }
    #[test]
    fn stands_between_the_hosts_bars() {
        let mut r = rail(200, 400., &Metrics::PHONE);
        r.cover(100., 200.);
        assert!(near(r.room().0, 140.) && near(r.room().1, 320.), "{:?}", r.room());
    }
    #[test]
    fn darkens_what_is_read_and_seen() {
        let mut r = rail(4, 1000., &Metrics::MAC.at(16.));
        r.read(3..7);
        settle(&mut r);
        let dark: Vec<_> = r.bars().iter().map(|b| b.2).collect();
        assert!(dark.iter().zip([0.2, 0.9, 0.52, 0.52]).all(|(a, b)| near(*a, b)), "{dark:?}");
    }
    #[test]
    fn swells_under_the_pointer() {
        let mut r = rail(5, 1000., &Metrics::MAC.at(16.));
        r.hover(350.);
        r.step(k::TURN / 2.);
        let half = r.bars()[2].1;
        assert!(half > 24. && half < 29., "ease-out is most of the way at half its time: {half}");
        settle(&mut r);
        let bars = r.bars();
        // A bell 15 points wide: exp(-100 / 450) of it at the next bar.
        assert!(near(bars[2].1, 30.) && near(bars[1].1, 6. + 24. * (-100f32 / 450.).exp()) && near(bars[2].2, 1.), "{bars:?}");
        r.let_go();
        settle(&mut r);
        assert!(r.bars().iter().all(|b| near(b.1, 6.)));
    }
    #[test]
    fn a_finger_picks_and_lets_go() {
        let mut r = rail(5, 400., &Metrics::PHONE);
        let y = |r: &Rail, i: usize| r.room().0 + r.y(i);
        assert_eq!(r.touch(Touch::Began, 10., y(&r, 1)), None);
        assert_eq!(r.pick(), Some(1));
        r.touch(Touch::Moved, 15., y(&r, 3));
        assert_eq!(r.touch(Touch::Ended, 15., y(&r, 3)), Some(3));
        assert_eq!(r.pick(), None);
        assert_eq!(r.strip().unwrap().origin.x, gpui_kit::px(0.));
        // Sideways it was a swipe, and goes nowhere.
        r.touch(Touch::Began, 10., 350.);
        r.touch(Touch::Moved, 30., 352.);
        assert_eq!((r.pick(), r.touch(Touch::Ended, 100., 352.)), (None, None));
    }
    #[test]
    fn a_long_rail_keeps_the_message_in_view_and_a_finger_reaches_all_of_it() {
        let mut r = rail(200, 400., &Metrics::PHONE);
        r.read(300..304);
        settle(&mut r);
        assert!(near(r.y(150) - r.scroll, r.room().1 / 2.));
        let (top, tall) = r.room();
        assert!(near(tall, 560.));
        for (y, i) in [(top, 0), (top + tall, 199)] { r.touch(Touch::Began, 10., y); assert_eq!(r.pick(), Some(i)); settle(&mut r); assert_eq!(r.pick(), Some(i)); r.let_go() }
    }
    #[test]
    fn a_drag_goes_on_past_the_rails_end() {
        let mut r = rail(200, 1000., &Metrics::MAC.at(16.));
        r.read(0..2);
        settle(&mut r);
        let (top, tall) = r.room();
        r.touch(Touch::Began, 10., top + 12.);
        assert_eq!(r.pick(), Some(0), "a press picks what is under it");
        r.touch(Touch::Moved, 60., top + tall + 60.);
        assert_eq!(r.pick(), Some(61));
        settle(&mut r);
        assert!(near(r.y(61) - r.scroll, tall - k::PAD));
        assert_eq!(r.touch(Touch::Ended, 60., top + tall + 60.), Some(61));
    }
    #[test]
    fn cuts_a_preview_as_synara_does() {
        assert_eq!(preview("  a \n b  ").as_ref(), "a b");
        assert_eq!(preview(&"x".repeat(300)).chars().count(), 281);
        assert_eq!(preview(&"ab ".repeat(200)).chars().count(), 281);
        assert!(ease(0.) == 0. && ease(1.) == 1.);
        let mut j = Jump::new(1, 10.);
        assert!(j.step(k::JUMP) == 1. && !j.done());
    }
}
