//! The conversation: its messages in a list, laid out as Synara's timeline is and moving as Alma's
//! iPhone app does (`motion.rs`). The Mac scrolls it itself (`Scroll::Own`); on the iPhone the app's
//! scroll view does, for a finger's own physics, and tells it where it stands (`Scroll::Host`).
use crate::{Metrics, Palette, motion::{self, Follow, Glide, Reveal, unfinished}, view, view_user};
use gpui_kit::component::text::TextViewState;
use gpui_kit::{prelude::FluentBuilder as _, *};
use std::{cell::Cell, collections::HashMap, rc::Rc, time::Instant};

#[derive(Clone, Debug, PartialEq)]
pub struct Message { pub user: bool, pub text: String }

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Scroll { Own, Host }

/// The reply being written: which row it is, and how tall what shows of it is.
struct Live { ix: usize, reveal: Reveal, held: String, height: f32 }

pub struct Chat {
    pub palette: Palette,
    pub metrics: Metrics,
    /// Where the chat works, for the files an agent names by `[[note]]`.
    pub folder: Option<SharedString>,
    scroll: Scroll,
    msgs: Vec<Message>,
    states: HashMap<usize, Entity<TextViewState>>,
    list: ListState,
    live: Option<Live>,
    follow: Follow,
    glide: Glide,
    /// The last beat, while there are beats.
    beat: Option<Instant>,
    /// Text came since the last beat, so there is one more to see what it asks for.
    woken: bool,
    /// Past an end, as the host's scroll view has it.
    over: f32,
    paints: Rc<Cell<u32>>,
    /// Told when text it was given has been read and wants drawing, for a host that runs the frames.
    pub on_change: Option<Rc<dyn Fn()>>,
}

impl Chat {
    pub fn new(palette: Palette, metrics: Metrics, scroll: Scroll) -> Self {
        Self { palette, metrics, folder: None, scroll, msgs: vec![], states: HashMap::new(), list: ListState::new(0, ListAlignment::Top, px(400.)), live: None,
            follow: Follow::default(), glide: Glide::default(), beat: None, woken: false, over: 0., paints: Default::default(), on_change: None }
    }

    /// The conversation as it now is: `fresh` opens it at its end, else only what changed is swapped.
    pub fn load(&mut self, msgs: Vec<Message>, live: bool, fresh: bool, cx: &mut Context<Self>) {
        let same = if fresh { 0 } else { self.msgs.iter().zip(&msgs).take_while(|(a, b)| a == b).count() };
        self.states.retain(|ix, _| *ix < same);
        let old = self.msgs.len();
        self.msgs = msgs;
        let last = self.msgs.len().saturating_sub(1);
        if self.live.as_ref().is_some_and(|l| l.ix >= same) { self.live = None }
        if live && self.live.is_none() && self.msgs.last().is_some_and(|m| !m.user) {
            self.states.remove(&last);
            self.live = Some(self.live_at(last, !self.msgs[last].text.is_empty()));
        }
        if fresh {
            self.over = 0.;
            self.follow = Follow::default();
            self.glide.stop();
            // Opened from its end, so only what shows is laid out; a host's scroll view asks how tall all of it is.
            let list = ListState::new(self.msgs.len(), ListAlignment::Top, px(400.));
            self.list = if self.scroll == Scroll::Host { list.measure_all() } else { list };
            self.list.scroll_to_end();
            if self.scroll == Scroll::Own { self.watch_wheel(cx) }
        } else {
            self.list.splice(same..old, self.msgs.len() - same);
        }
        cx.notify();
    }
    fn live_at(&self, ix: usize, whole: bool) -> Live { Live { ix, reveal: Reveal::new(whole), held: String::new(), height: self.metrics.line() } }

    /// More of the reply.
    pub fn append(&mut self, text: &str, cx: &mut Context<Self>) {
        let Some(ix) = self.msgs.len().checked_sub(1) else { return };
        self.msgs[ix].text.push_str(text);
        if self.live.as_ref().is_none_or(|l| l.ix != ix) { self.live = Some(self.live_at(ix, true)) }
        let live = self.live.as_mut().unwrap();
        live.reveal.arrived();
        self.woken = true;
        let mut new = std::mem::take(&mut live.held) + text;
        live.held = new.split_off(unfinished(&new));
        if !new.is_empty() { self.state(ix, cx).update(cx, |s, cx| s.push_str(&new, cx)) }
        cx.notify();
    }
    /// The reply is all here.
    pub fn finish(&mut self, cx: &mut Context<Self>) {
        let Some(live) = self.live.as_mut() else { return };
        live.reveal.finish();
        self.woken = true;
        let (ix, rest) = (live.ix, std::mem::take(&mut live.held));
        if !rest.is_empty() { self.state(ix, cx).update(cx, |s, cx| s.push_str(&rest, cx)) }
        cx.notify();
    }
    /// The "to the end" button.
    pub fn to_end(&mut self, cx: &mut Context<Self>) { self.follow.to_end(); cx.notify() }
    pub fn to_top(&mut self, past: f32, cx: &mut Context<Self>) { self.follow.on = false; self.glide.stop(); self.list.scroll_to(ListOffset { item_ix: 0, offset_in_item: px(past) }); cx.notify() }
    pub fn following(&self) -> bool { self.follow.on }
    pub fn near_end(&self) -> bool { self.follow.near_end }

    fn state(&mut self, ix: usize, cx: &mut Context<Self>) -> Entity<TextViewState> {
        if let Some(s) = self.states.get(&ix) { return s.clone() }
        let text = self.msgs[ix].text.clone();
        let ink = self.live.as_ref().filter(|l| l.ix == ix).map(|l| l.reveal.ink.into());
        let s = cx.new(|cx| { let mut s = TextViewState::markdown(&text, cx); s.set_reveal(ink); s });
        let seen = Cell::new(usize::MAX);
        cx.observe(&s, move |this, s, cx| {
            let now = s.read(cx).shown_revision();
            if seen.replace(now) != now { this.list.remeasure_items(ix..ix + 1) }
            this.woken = true;
            if let Some(told) = &this.on_change { told() }
            cx.notify();
        }).detach();
        self.states.insert(ix, s.clone());
        s
    }

    /// One beat of the reveal (Alma's `ProseFlow.tick`).
    pub fn flow(&mut self, dt: f64, cx: &mut Context<Self>) {
        let Some(ix) = self.live.as_ref().map(|l| l.ix) else { return };
        let s = self.state(ix, cx);
        let units = s.update(cx, |s, _| s.reveal_units()) as f64;
        let live = self.live.as_mut().unwrap();
        let changed = live.reveal.tick(dt, units);
        let (ended, ink) = (live.reveal.ended(), live.reveal.ink);
        if ended { self.live = None; self.list.remeasure_items(ix..ix + 1) }
        if ended || changed {
            s.update(cx, |s, _| s.set_reveal((!ended).then(|| ink.into())));
            cx.notify();
        }
    }
    /// The row is as tall as what shows of it: a line more when the front gets to it.
    pub fn grew(&mut self, cx: &mut Context<Self>) -> bool {
        let Some(ix) = self.live.as_ref().map(|l| l.ix) else { return false };
        if self.list.bounds_for_item(ix).is_none() { return false }
        let Some(s) = self.states.get(&ix) else { return false };
        let h = f32::from(s.read(cx).reveal_height()).max(self.metrics.line());
        let live = self.live.as_mut().unwrap();
        if (h - live.height).abs() < 0.1 { return false }
        live.height = h;
        self.list.remeasure_items(ix..ix + 1);
        cx.notify();
        true
    }
    pub fn busy(&self) -> bool { self.glide.on || self.live.as_ref().is_some_and(|l| l.reveal.busy()) }

    // MARK: Its own scrolling (the Mac)

    fn place(&self) -> (f64, f64) {
        (-f64::from(f32::from(self.list.scroll_px_offset_for_scrollbar().y)), f64::from(f32::from(self.list.max_offset_for_scrollbar().y)))
    }
    /// The wheel or trackpad lets go of the end at once, and takes it up again there.
    fn watch_wheel(&self, cx: &mut Context<Self>) {
        let this = cx.weak_entity();
        self.list.set_scroll_handler(move |_, _, cx| {
            // After the list is done with the wheel: it cannot be asked where it stands before.
            let this = this.clone();
            cx.defer(move |cx| _ = this.update(cx, |this, cx| {
                let (y, end) = this.place();
                this.glide.stop();
                this.follow.began();
                this.follow.moved(y, end, false, false);
                this.follow.ended(y, end);
                cx.notify();
            }));
        });
    }
    /// After the end as the reply grows: a glide for a line or two, a jump for more than half the window.
    fn keep_up(&mut self, dt: f64, cx: &mut Context<Self>) {
        let (y, end) = self.place();
        if !self.follow.moves() || end - y <= 0.5 { self.glide.stop(); return }
        let height = f64::from(f32::from(self.list.viewport_bounds().size.height));
        if self.glide.on || Glide::fits(y, end, height, cx.reduce_motion()) {
            self.glide.start();
            let to = self.glide.step(y, end, dt);
            self.list.scroll_by(px((to - y) as f32));
        } else {
            self.list.scroll_to_end();
        }
        cx.notify();
    }
    /// Asks for the next frame while something moves, and for none when nothing does.
    fn run(&mut self, window: &Window, cx: &mut Context<Self>) {
        if self.scroll == Scroll::Host || self.beat.is_some() { return }
        let (y, end) = self.place();
        if !std::mem::take(&mut self.woken) && !self.busy() && !(self.follow.moves() && end - y > 0.5) { return }
        self.beat = Some(Instant::now());
        beat(cx.entity(), window);
    }

    // MARK: A host's scrolling (the iPhone)

    /// Where the host's scroll view is: `y` into the content, `over` past an end of it.
    pub fn scrolled(&mut self, y: f32, over: f32, cx: &mut Context<Self>) {
        self.list.set_offset_from_scrollbar(point(px(0.), px(-y)));
        self.over = over;
        cx.notify();
    }
    /// How tall the content is; 0 until it has been laid out.
    pub fn content(&self) -> f32 {
        let view = f32::from(self.list.viewport_bounds().size.height);
        if view == 0. { return 0. }
        let past = f32::from(self.list.max_offset_for_scrollbar().y);
        if past > 0. { return past + view }
        let n = self.msgs.len();
        match (n > 0).then(|| self.list.bounds_for_item(0).zip(self.list.bounds_for_item(n - 1))).flatten() {
            Some((a, b)) => f32::from(b.bottom() - a.top()),
            None => view,
        }
    }
    /// How far down the content row `ix` starts.
    pub fn top(&self, ix: usize) -> f32 {
        let was = self.list.logical_scroll_top();
        self.list.scroll_to(ListOffset { item_ix: ix, offset_in_item: px(0.) });
        let y = -f32::from(self.list.scroll_px_offset_for_scrollbar().y);
        self.list.scroll_to(was);
        y
    }

    /// The host's scroll view, as this has it.
    pub fn offset(&self) -> f32 { self.place().0 as f32 }
    /// Letters of the reply showing.
    pub fn shown(&self) -> u32 { self.live.as_ref().map_or(0, |l| l.reveal.ink.front as u32) }
    /// A light or dark page.
    pub fn paint_as(&mut self, palette: Palette, cx: &mut Context<Self>) { self.palette = palette; cx.notify() }

    /// Frames drawn since it was last asked, for a benchmark.
    pub fn paints(&self) -> u32 { self.paints.replace(0) }
    /// The first row on screen, for a benchmark.
    pub fn first_row(&self) -> usize { self.list.logical_scroll_top().item_ix }

    /// Synara's rows (`MessagesTimeline.tsx`): a bubble at the right for the person, the page's width for the agent.
    fn row(&mut self, ix: usize, cx: &mut Context<Self>) -> AnyElement {
        let (p, m) = (self.palette, self.metrics);
        let u = |v: f32| px(v * m.unit);
        let side = u(16.);
        let row = div().w_full().flex().justify_center();
        // The Mac's page keeps ten points at the right for its scroll bar.
        let column = div().w_full().max_w(u(768.)).pl(side).pr(side + px(if self.scroll == Scroll::Own { 10. } else { 0. })).when(ix == 0, |d| d.pt(u(12.)));
        if self.msgs[ix].user {
            let s = self.state(ix, cx);
            // Under the bubble Synara keeps room for its buttons, 23 points or 33 where a finger presses them, and 16 more.
            let bubble = div().max_w(relative(0.8)).bg(p.bubble).rounded(u(21.5625)).px(u(15.)).py(u(11.)).child(view_user(&s, &p, &m));
            return row.child(column.pb(u(if m.touch { 49.5 } else { 39.5 })).child(div().flex().justify_end().child(bubble))).into_any_element()
        }
        let s = self.state(ix, cx);
        let text = view(&s, self.folder.clone(), self.live.as_ref().is_some_and(|l| l.ix == ix), &p, &m);
        let body = match self.live.as_ref().filter(|l| l.ix == ix) {
            Some(live) => motion::cut(text, live.height),
            None => div().w_full().child(text),
        };
        row.child(column.pt(u(if ix == 0 { 14. } else { 2. })).pb(u(26.)).child(body)).into_any_element()
    }
}

/// One frame: the row takes the height the last frame showed it needs, the page glides after it, and more ink shows.
fn beat(chat: Entity<Chat>, window: &Window) {
    window.on_next_frame(move |window, cx| {
        let more = chat.update(cx, |c, cx| {
            let now = Instant::now();
            let dt = now.duration_since(c.beat.replace(now).unwrap_or(now)).as_secs_f64();
            c.grew(cx);
            c.keep_up(dt, cx);
            c.flow(dt, cx);
            let (y, end) = c.place();
            let more = std::mem::take(&mut c.woken) || c.busy() || (c.follow.moves() && end - y > 0.5);
            if !more { c.beat = None }
            more
        });
        if more { beat(chat, window) }
    });
}

impl Render for Chat {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        window.set_rem_size(self.metrics.rem());
        self.run(window, cx);
        let paints = self.paints.clone();
        div().relative().size_full().overflow_hidden().bg(self.palette.surface).text_color(self.palette.fg)
            .font_family(".SystemUIFont").text_size(px(self.metrics.body)).line_height(px(self.metrics.line()))
            .child(div().absolute().left_0().top(px(-self.over)).size_full()
                .child(list(self.list.clone(), cx.processor(|this, ix, _, cx| this.row(ix, cx))).size_full()))
            .child(canvas(|_, _, _| (), move |_, _, _, _| paints.set(paints.get() + 1)).absolute().size(px(1.)))
    }
}
