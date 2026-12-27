//! How a chat moves, as Alma's iPhone app does: a reply coming out letter by
//! letter, the page gliding after it, and when the page follows at all.
//!
//! Time and sizes in, values out: nothing here knows a platform, a view or a
//! clock. The glue for GPUI is at the end. Distances are points, times seconds,
//! offsets grow downward. "Alma" is `src/ios-native/Alma`.

/// Every constant, and where in Alma it is from.
pub mod k {
    // Markdown/ProseFlow.swift, ProsePace
    /// Seconds between arrivals, before two are seen (`gap`).
    pub const GAP: f64 = 0.25;
    /// How much of a new gap the average takes (`arrived`).
    pub const GAP_SHARE: f64 = 0.25;
    /// The next text is taken to be due in this long, at least and most (`arrived`).
    pub const DUE: (f64, f64) = (0.15, 0.6);
    /// Letters a second, at least (`least`).
    pub const LEAST: f64 = 30.;
    /// How fast the speed itself changes (`ease`).
    pub const EASE: f64 = 0.08;
    /// The end of a reply is out within this (`catchUp`).
    pub const CATCH_UP: f64 = 0.35;
    // Markdown/ProseFlow.swift, ProseFlow
    /// With nothing new for this long the tail comes up (`tick`, `idleFor`).
    pub const IDLE: f64 = 0.2;
    /// The reveal's frames, however fast the screen (`run`, preferred 60).
    pub const REVEAL_HZ: f64 = 60.;
    // Markdown/ProseLayout.swift, ProseInk
    /// Letters still coming up behind the front (`tail`).
    pub const TAIL: f64 = 25.;
    /// How long the tail takes once nothing follows (`settle`).
    pub const SETTLE: f64 = 0.3;
    // Chat/ChatCollectionView.swift
    /// The glide's spring, critically damped (`glideOmega`).
    pub const GLIDE: f64 = 25.;
    /// Growth past this share of the window jumps (`glideMaxShare`).
    pub const GLIDE_SHARE: f64 = 0.5;
    /// The longest step a late frame takes (`glideTick`).
    pub const GLIDE_STEP: f64 = 0.05;
    /// The "to the end" button shows further off than this (`bottomSlack`).
    pub const NEAR_END: f64 = 48.;
    /// A scroll that ends this near follows again (`atVeryEndSlack`).
    pub const AT_END: f64 = 4.;
    /// The spring that lets it go: UIKit's 0.28 s one with damping 1
    /// (`syncBottomContentInset`), as this rate measured from the screen.
    pub const RELEASE: f64 = 35.;
    /// The entrance of a message sent: Alma's `Motion.snappy`, a spring of 0.28 seconds with no bounce, and when it is over.
    pub const ENTER: f64 = std::f64::consts::TAU / 0.28;
    pub const ENTER_TIME: f64 = 0.4;
    /// Ours: for this long after it is put on screen a chat goes to its end at once, while what was written meanwhile is read.
    pub const LANDING: f64 = 2.;
}

/// Where a critically damped spring is `dt` on from `y` going at `v`: exact, so
/// any frame time holds, and never past `to`.
pub fn spring(y: f64, v: f64, to: f64, omega: f64, dt: f64) -> (f64, f64) {
    let x0 = y - to;
    if x0.abs() < 0.5 && v.abs() < 8. { return (to, 0.) }
    let t = dt.max(0.);
    let e = (-omega * t).exp();
    let c = v + omega * x0;
    let x = (x0 + c * t) * e;
    if x * x0 < 0. { return (to, 0.) }
    (to + x, (v - omega * c * t) * e)
}

/// How far in a message is, from 0 to 1, that long after it came.
pub fn entrance(at: f64) -> f64 { 1. - (1. + k::ENTER * at) * (-k::ENTER * at).exp() }

/// The page on its way to `to`: starts from rest, and a line arriving while it
/// moves only steepens it.
#[derive(Clone, Copy, Debug, Default)]
pub struct Glide { v: f64, pub on: bool }
impl Glide {
    /// Whether to glide; if not, the page goes there at once.
    pub fn fits(y: f64, to: f64, viewport: f64, reduce_motion: bool) -> bool {
        let d = to - y;
        !reduce_motion && d > 0.5 && d <= viewport * k::GLIDE_SHARE
    }
    pub fn start(&mut self) { if !self.on { *self = Glide { v: 0., on: true } } }
    pub fn stop(&mut self) { self.on = false }
    /// The next place. The target may move between steps, but never back up.
    pub fn step(&mut self, y: f64, to: f64, dt: f64) -> f64 { self.go(y, to, k::GLIDE, dt) }
    /// The same, letting a held exchange down into its place.
    pub fn release(&mut self, y: f64, to: f64, dt: f64) -> f64 {
        let (y, v) = spring(y, self.v, to, k::RELEASE, dt.min(k::GLIDE_STEP));
        self.v = v;
        self.on = y != to;
        y
    }
    fn go(&mut self, y: f64, to: f64, omega: f64, dt: f64) -> f64 {
        if to <= y { self.on = false; return y }
        let (y, v) = spring(y, self.v, to, omega, dt.min(k::GLIDE_STEP));
        self.v = v;
        self.on = y < to;
        y
    }
}

/// When the page follows the end of a reply. A person's scroll lets go at once;
/// one that ends at the very end takes it up again.
#[derive(Clone, Copy, Debug)]
pub struct Follow { pub on: bool, pub near_end: bool, scrolling: bool, last: f64 }
impl Default for Follow { fn default() -> Self { Follow { on: true, near_end: true, scrolling: false, last: 0. } } }
impl Follow {
    pub fn began(&mut self) { self.scrolling = true; self.on = false }
    /// The page moved, by a person or by us (`ours`: a glide, a pin, a resize).
    pub fn moved(&mut self, y: f64, end: f64, ours: bool, gliding: bool) {
        self.near_end = end - y <= k::NEAR_END || gliding;
        if !ours && y < self.last - 1. && end - y > k::AT_END { self.on = false }
        self.last = y;
    }
    /// The finger is up and the page is still.
    pub fn ended(&mut self, y: f64, end: f64) { self.scrolling = false; if end - y <= k::AT_END { self.on = true } }
    /// The "to the end" button, or a message sent.
    pub fn to_end(&mut self) { self.on = true }
    /// Whether the page may be moved for the reply now.
    pub fn moves(&self) -> bool { self.on && !self.scrolling }
}

/// How fast a reply comes out: what waits is spread over the time until the
/// next text is due, so it neither stops between two arrivals nor falls behind.
#[derive(Clone, Copy, Debug)]
pub struct Pace { gap: f64, rate: f64, last: Option<f64>, due: f64 }
impl Default for Pace { fn default() -> Self { Pace { gap: k::GAP, rate: 0., last: None, due: 0. } } }
impl Pace {
    pub fn arrived(&mut self, now: f64) {
        if let Some(last) = self.last { self.gap += ((now - last).min(k::DUE.1) - self.gap) * k::GAP_SHARE }
        self.last = Some(now);
        self.due = now + self.gap.clamp(k::DUE.0, k::DUE.1);
    }
    pub fn finish(&mut self, now: f64) { self.due = self.due.min(now + k::CATCH_UP) }
    pub fn step(&mut self, dt: f64, now: f64, waiting: f64) -> f64 {
        let ease = (-dt / k::EASE).exp();
        if waiting <= 0. { self.rate *= ease; return 0. }
        let target = (waiting / (self.due - now).max(k::EASE)).max(k::LEAST);
        self.rate += (target - self.rate) * (1. - ease);
        waiting.min(self.rate * dt)
    }
}

/// How each letter shows. The front moves over text already laid out, between
/// two letters too, so the fade behind it sweeps rather than steps.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Ink {
    pub front: f64,
    /// Everything before this is whole.
    pub solid: f64,
    /// The tail up to here comes up on its own, `lift` of 0…1.
    pub closing: Option<f64>,
    pub lift: f64,
}
impl Ink {
    pub fn alpha(&self, letter: f64) -> f64 {
        if letter < self.solid { return 1. }
        let d = ((self.front - letter) / k::TAIL).clamp(0., 1.);
        match self.closing { Some(to) if letter < to => (d * d).max(self.lift), _ => d * d }
    }
    fn close(&mut self, dt: f64) {
        if self.closing.is_none() {
            if self.solid >= self.front { return }
            self.closing = Some(self.front);
            self.lift = 0.;
        }
        self.lift = (self.lift + dt / k::SETTLE).min(1.);
        if self.lift >= 1. && let Some(to) = self.closing.take() { self.solid = self.solid.max(to); self.lift = 0. }
    }
    fn place(&mut self, at: f64) {
        self.front = at;
        self.solid = self.solid.min(at);
        self.closing = self.closing.map(|c| c.min(at));
    }
}

/// A reply on its way out. The view lays out all the text it has; `ink` says
/// what shows of it.
#[derive(Clone, Debug)]
pub struct Reveal { pub ink: Ink, pace: Pace, now: f64, idle: f64, wait: f64, whole: bool, streaming: bool }
impl Reveal {
    /// `whole`: what is there on the first look stands at once.
    pub fn new(whole: bool) -> Self { Reveal { ink: Ink::default(), pace: Pace::default(), now: 0., idle: 0., wait: 0., whole, streaming: true } }
    /// More text came.
    pub fn arrived(&mut self) { self.streaming = true; self.pace.arrived(self.now) }
    /// Nothing more comes.
    pub fn finish(&mut self) { self.streaming = false; self.pace.finish(self.now) }
    /// `dt` on, with `letters` laid out. True when `ink` changed.
    pub fn tick(&mut self, dt: f64, letters: f64) -> bool {
        self.now += dt;
        self.wait += dt;
        if self.wait < 0.96 / k::REVEAL_HZ { return false }
        let dt = std::mem::take(&mut self.wait);
        let before = self.ink;
        if self.whole {
            if letters == 0. { return false }
            self.whole = false;
            self.ink = Ink { front: letters, solid: letters, ..Default::default() };
        }
        // The text changed under it: marks became bold, a row a table.
        if self.ink.front > letters { self.ink.place(letters) }
        self.ink.front += self.pace.step(dt, self.now, letters - self.ink.front);
        let caught = self.ink.front >= letters;
        self.idle = if caught { self.idle + dt } else { 0. };
        if (caught && (!self.streaming || self.idle > k::IDLE)) || self.ink.closing.is_some() { self.ink.close(dt) }
        self.ink != before
    }
    /// All of it is out and stands.
    pub fn ended(&self) -> bool { !self.streaming && self.idle > 0.1 && self.ink.solid >= self.ink.front }
    /// Whether it wants another frame.
    pub fn busy(&self) -> bool { !self.streaming || self.idle < 0.6 || self.ink.closing.is_some() }
}

/// Where a link still being written starts, or the text's end: what is past it
/// is kept back until the rest comes (WebLinks.unfinished).
pub fn unfinished(text: &str) -> usize {
    let line = text.rfind('\n').map_or(0, |at| at + 1);
    let Some(at) = text[line..].rfind('[') else { return text.len() };
    let rest = &text[line + at..];
    let open = match rest.find(']') { None => true, Some(end) => rest[end..].starts_with("](") && !rest[end..].contains(')') };
    if open && rest.len() < 400 { line + at } else { text.len() }
}

// MARK: GPUI

/// What the text view takes (`TextViewState::set_reveal`, added to the kit).
impl From<Ink> for gpui_kit::component::text::StreamReveal {
    fn from(i: Ink) -> Self { Self { front: i.front, solid: i.solid, closing: i.closing, lift: i.lift, tail: k::TAIL } }
}
/// A reply cut to the lines the front has reached: `text` keeps its own height
/// and `height` of it shows.
pub fn cut(text: impl gpui_kit::IntoElement, height: f32) -> gpui_kit::Div {
    use gpui_kit::*;
    div().relative().w_full().h(px(height)).overflow_hidden().child(div().absolute().top_0().left_0().w_full().child(text))
}

#[cfg(test)]
mod tests {
    use super::*;
    /// The first beats of a line gliding in, as logged from Alma's own list.
    #[test]
    fn glides_as_alma_does() {
        let (mut g, mut y, to) = (Glide::default(), 0., 23.67);
        g.start();
        let mut at = vec![];
        for i in 0..8 { y = g.step(y, to, if i == 0 { 0.0145 } else { 1. / 60. }); at.push(y) }
        for (y, seen) in at.iter().zip([1.0, 4.0, 7.67, 11.0, 14.0, 16.33, 18.33, 19.67]) { assert!((y - seen).abs() < 0.6, "{at:?}") }
    }
    /// The same for a held question let go, over 561.7 points.
    #[test]
    fn lets_go_as_alma_does() {
        let (mut g, mut y) = (Glide::default(), 561.7);
        for (i, seen) in [525.3, 421.1, 311.2, 218.9, 149.1, 99.1, 64.8].iter().enumerate() {
            y = g.release(y, 0., if i == 0 { 0.0105 } else { 1. / 60. });
            assert!((y - seen).abs() < 12., "beat {i}: {y} {seen}");
        }
    }
    #[test]
    fn all_of_it_comes_out_and_stands() {
        let mut r = Reveal::new(false);
        let mut n = 0.;
        for i in 0..240 {
            if i % 6 == 0 && n < 300. { n += 12.; r.arrived() }
            if n == 300. && i == 160 { r.finish() }
            let front = r.ink.front;
            r.tick(1. / 60., n);
            assert!(r.ink.front >= front && r.ink.front <= n);
        }
        assert!(r.ended() && r.ink.front == 300. && r.ink.alpha(299.) == 1.);
    }
    #[test]
    fn follows_by_the_rules() {
        let mut f = Follow::default();
        f.moved(100., 100., true, false);
        f.began();
        assert!(!f.moves());
        f.moved(60., 100., false, false);
        assert!(f.near_end);
        f.ended(60., 100.);
        assert!(!f.on);
        f.ended(97., 100.);
        assert!(f.moves());
    }
}
