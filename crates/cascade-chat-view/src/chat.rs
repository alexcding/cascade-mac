//! The conversation: its messages in a list, laid out as Synara's timeline is and moving as Alma's
//! iPhone app does (`motion.rs`). The Mac scrolls it itself (`Scroll::Own`); on the iPhone the app's
//! scroll view does, for a finger's own physics, and tells it where it stands (`Scroll::Host`).
use crate::{output::SENDING, Act, Acts, Item, bar::{Knob, bar}, Kind, Metrics, Palette, item::{Look, act, sheen}, motion::{self, Follow, Glide, Reveal, unfinished}, rail::{self, Jump, Mark, Rail, Touch}, view, view_user};
use gpui_kit::component::text::TextViewState;
use gpui_kit::{prelude::FluentBuilder as _, *};
use std::{cell::{Cell, RefCell}, collections::{HashMap, HashSet}, rc::Rc, time::{Duration, Instant, SystemTime, UNIX_EPOCH}};

/// A conversation of words alone: a bubble for the person, prose for the agent.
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
    /// What is over the first of `items` and not laid out yet: a host opens a chat at its end, and asks for `more` of it.
    above: Vec<Rc<Item>>,
    items: Vec<Rc<Item>>,
    /// The Markdown of those that have some, by their ids.
    states: HashMap<String, Entity<TextViewState>>,
    list: ListState,
    live: Option<Live>,
    follow: Follow,
    glide: Glide,
    rail: Rail,
    /// Something of the rail is still moving.
    rail_moves: bool,
    /// A message the rail is taking the page to.
    jump: Option<Jump>,
    /// The last beat, while there are beats.
    beat: Option<Instant>,
    /// Text came since the last beat, so there is one more to see what it asks for.
    woken: bool,
    /// The messages just sent that are still coming in, by how long ago they did.
    entering: HashMap<String, f64>,
    /// The scroll bar moved the page since the last frame.
    dragged: Rc<Cell<bool>>,
    /// A row was pressed to open or close, and whether the end was followed then.
    held: Option<bool>,
    /// When it was last put on screen: what comes right after is gone to at once, not glided to.
    landed: Option<Instant>,
    /// Its knob, the row that was at the top when it was last placed, and whether more was written since.
    knob: Rc<RefCell<Knob>>,
    knob_row: Option<(Rc<Item>, ListOffset)>,
    knob_grew: bool,
    /// Past an end, as the host's scroll view has it.
    over: f32,
    /// What the host's own bars cover of the page, at its top and its foot.
    covered: (f32, f32),
    /// The steps of the sheen gone by, and what steps them while a row moves by itself.
    step: u32,
    spoken: Option<(String, bool)>,
    ticking: Option<Task<()>>,
    paints: Rc<Cell<u32>>,
    /// The first row there is, while the page is within two windows of it: a host that has more before it reads that.
    near_top: Option<String>,
    /// It has been drawn as it stays: laid out, its text read, at the end if it opened there.
    settled: bool,
    /// Told when text it was given has been read and wants drawing, for a host that runs the frames.
    pub on_change: Option<Rc<dyn Fn()>>,
    /// Told when a clock or a sheen has moved on: one frame is enough.
    pub on_tick: Option<Rc<dyn Fn()>>,
}

impl Chat {
    pub fn new(palette: Palette, metrics: Metrics, scroll: Scroll) -> Self {
        Self { palette, metrics, folder: None, scroll, above: vec![], items: vec![], states: HashMap::new(), list: ListState::new(0, ListAlignment::Top, px(400.)), live: None,
            follow: Follow::default(), glide: Glide::default(), rail: Rail::new(&metrics), rail_moves: false, jump: None, beat: None, woken: false, entering: HashMap::new(), dragged: Default::default(), held: None, landed: None, knob: Default::default(), knob_row: None, knob_grew: false, over: 0., covered: (0., 0.), step: 0, spoken: None, ticking: None, paints: Default::default(), near_top: None, settled: false, on_change: None, on_tick: None }
    }

    /// A conversation of words alone, as `set` takes one of everything.
    pub fn load(&mut self, msgs: Vec<Message>, live: bool, fresh: bool, cx: &mut Context<Self>) {
        // Under the bubble Synara keeps room for its buttons, 23 points or 33 where a finger presses them, and 16 more.
        let under = if self.metrics.touch { 49.5 } else { 39.5 };
        let last = msgs.len().saturating_sub(1);
        self.set(msgs.into_iter().enumerate().map(|(i, m)| Item { id: i.to_string(), gap: if m.user { under } else { 24. }, kind:
            if m.user { Kind::User { text: m.text, files: vec![], extras: 0, copy: None, time: None } } else { Kind::Text { text: m.text, live: live && i == last, muted: false, inset: 0 } } }).collect(), fresh, cx);
    }
    /// The conversation as it now is: `fresh` opens it at its end, else only what changed is drawn again, and what a reply
    /// being written has more of comes out as it does when appended.
    pub fn set(&mut self, items: Vec<Item>, fresh: bool, cx: &mut Context<Self>) {
        let mut items: Vec<Rc<Item>> = items.into_iter().map(Rc::new).collect();
        if self.scroll == Scroll::Host {
            // Laid out from the same one on as before.
            let at: HashMap<&str, usize> = items.iter().enumerate().map(|(ix, i)| (i.id.as_str(), ix)).collect();
            let from = if fresh { None } else { self.items.iter().find_map(|i| at.get(i.id.as_str()).copied()) };
            let from = from.unwrap_or_else(|| self.last_screens(&items, 2.5));
            let rest = items.split_off(from);
            self.above = std::mem::replace(&mut items, rest);
        }
        let old = std::mem::replace(&mut self.items, items);
        let new = &self.items;
        // A message on its way that the thread now has is the same one, under another name.
        let mut renamed = HashSet::new();
        if fresh { self.entering.clear() } else {
            let words = |i: &Item| i.markdown().map(|t| t.split_whitespace().map(String::from).collect::<Vec<_>>());
            for was in old.iter().filter(|i| i.id.starts_with(SENDING) && new.iter().all(|n| n.id != i.id)) {
                let Some(now) = new.iter().rev().find(|n| matches!(n.kind, Kind::User { .. }) && words(n) == words(was) && old.iter().all(|o| o.id != n.id)) else { continue };
                if now.markdown() == was.markdown() && let Some(s) = self.states.remove(&was.id) { self.states.insert(now.id.clone(), s); renamed.insert(now.id.clone()); }
                if let Some(at) = self.entering.remove(&was.id) { self.entering.insert(now.id.clone(), at); }
            }
            if !cx.reduce_motion() { for i in new.iter().filter(|i| i.id.starts_with(SENDING) && old.iter().all(|o| o.id != i.id)) { self.entering.insert(i.id.clone(), 0.); } }
        }
        let same = if fresh { 0 } else { old.iter().zip(new).take_while(|(a, b)| Rc::ptr_eq(a, b) || a == b).count() };
        let tail = if fresh { 0 } else { old[same..].iter().rev().zip(new[same..].iter().rev()).take_while(|(a, b)| Rc::ptr_eq(a, b) || a == b).count() };
        let (was, now) = (same..old.len() - tail, same..new.len() - tail);
        // The words: kept where they are the same, added to where there are more, read again where they are others.
        let before: HashMap<&str, &Item> = if fresh { HashMap::new() } else { old[was.clone()].iter().map(|i| (i.id.as_str(), &**i)).collect() };
        let (mut more, mut rewritten) = (Vec::<(usize, usize)>::new(), HashSet::new());
        if fresh { self.states.clear() }
        for ix in now.clone() {
            let Some(text) = new[ix].markdown() else { continue };
            match before.get(new[ix].id.as_str()).and_then(|i| i.markdown()) {
                Some(had) if had == text => {}
                Some(had) if text.starts_with(had) => more.push((ix, had.len())),
                None if renamed.contains(&new[ix].id) => {}
                _ => { rewritten.insert(ix); self.states.remove(&new[ix].id); }
            }
        }
        let ids: HashSet<&str> = new.iter().map(|i| i.id.as_str()).collect();
        self.states.retain(|id, _| ids.contains(id.as_str()));
        let writing = new.iter().rposition(|i| i.live());
        // A message sent is gone to; a host that scrolls the page sees to that itself.
        let asks = |items: &[Rc<Item>]| items.iter().filter(|i| matches!(i.kind, Kind::User { .. })).count();
        let sent = self.scroll == Scroll::Own && !fresh && asks(&new) > asks(&old)
            && new.iter().rev().find(|i| matches!(i.kind, Kind::User { .. })).is_some_and(|i| old.iter().all(|o| o.id != i.id));
        let known = writing.is_some_and(|ix| fresh || before.contains_key(new[ix].id.as_str()));
        // The rows: laid out again in place while they are the same ones, else changed for the new.
        let still = was.len() == now.len() && old[was.clone()].iter().zip(&new[now.clone()]).all(|(a, b)| a.id == b.id);
        let top = self.list.logical_scroll_top();
        let stood = (!fresh).then(|| old.get(top.item_ix)).flatten().and_then(|i| new.iter().position(|n| n.id == i.id));
        let count = new.len();
        self.knob_grew = true;
        if fresh {
            self.knob.borrow_mut().forget();
            self.over = 0.;
            self.follow = Follow::default();
            self.glide.stop();
            // Opened from its end, so only what shows is laid out; a host's scroll view asks how tall all of it is.
            let list = ListState::new(count, ListAlignment::Top, px(400.));
            self.list = if self.scroll == Scroll::Host { list.measure_all() } else { list };
            self.list.scroll_to_end();
            self.landed = Some(Instant::now());
            // Its size is told anew once laid out, for `reckon`.
            if self.scroll == Scroll::Own { self.watch_wheel(cx); self.rail.resize(0., 0.); }
        } else if still {
            self.list.remeasure_items(now);
        } else {
            self.list.splice(was, now.len());
            if let Some(item_ix) = stood { self.list.scroll_to(ListOffset { item_ix, ..top }) }
            self.measure();
        }
        // The reply being written: the one that was goes on, or has all come, or gives way to the next.
        if let Some(mut live) = self.live.take() {
            let at = old.get(live.ix).filter(|_| !fresh).and_then(|i| self.items.iter().position(|n| n.id == i.id)).filter(|ix| !rewritten.contains(ix));
            if let Some(ix) = at { live.ix = ix; self.live = Some(live) }
        }
        if let Some(ix) = writing && self.live.as_ref().is_none_or(|l| l.ix != ix) {
            self.hurry(cx);
            let whole = known && !self.items[ix].markdown().unwrap_or("").is_empty();
            if !whole { self.states.remove(&self.items[ix].id); }
            let mut live = self.live_at(ix, whole);
            live.reveal.arrived();
            self.live = Some(live);
            more.retain(|(i, _)| *i != ix || whole);
        }
        for (ix, from) in more {
            let text = self.items[ix].markdown().unwrap_or("")[from..].to_string();
            self.add(ix, &text, cx);
        }
        if writing.is_none() { self.finish(cx) }
        // On to the same message, wherever it is now: older ones may have come before it.
        self.jump = self.jump.filter(|_| !sent && !fresh).and_then(|mut jump| {
            let id = &old.get(jump.row)?.id;
            jump.row = self.items.iter().position(|i| i.id == *id)?;
            Some(jump)
        });
        if (self.held.take() == Some(true) && count < old.len()) || sent { self.follow.to_end() }
        if sent { self.landed = None }
        self.mark();
        self.woken = true;
        self.tick(cx);
        cx.notify();
    }
    /// A host's scroll view asks how tall all of it is, so rows that came are laid out though they are out of sight.
    fn measure(&self) { if self.scroll == Scroll::Host { _ = self.list.clone().measure_all() } }
    /// Where the last `screens` of `items` start, about.
    fn last_screens(&self, items: &[Rc<Item>], screens: f32) -> usize {
        let (view, line) = (self.list.viewport_bounds().size, self.metrics.line());
        let (wide, tall) = if view.height > px(0.) { (f32::from(view.width), f32::from(view.height)) } else { (390., 850.) };
        let letters = (wide - 32. * self.metrics.unit).max(100.) / (self.metrics.body * 0.5);
        let mut left = screens * tall;
        let mut at = items.len();
        while at > 0 && left > 0. {
            at -= 1;
            let words = items[at].markdown().map_or(1., |t| t.lines().map(|l| (l.len() as f32 / letters).ceil().max(0.5)).sum());
            left -= words * line + items[at].gap;
        }
        at
    }
    /// Lays out about `screens` more over the first row, or all there is; what is on screen stays where it is. False when there is no more.
    pub fn more(&mut self, screens: Option<f32>, cx: &mut Context<Self>) -> bool {
        if self.above.is_empty() { return false }
        let from = screens.map_or(0, |s| self.last_screens(&self.above, s));
        let come = self.above.split_off(from);
        let n = come.len();
        let top = self.list.logical_scroll_top();
        self.items.splice(0..0, come);
        if let Some(live) = &mut self.live { live.ix += n }
        self.list.splice(0..0, n);
        self.list.scroll_to(ListOffset { item_ix: top.item_ix + n, ..top });
        self.measure();
        cx.notify();
        true
    }
    /// A reply still coming out is shown whole, for the next one to start.
    fn hurry(&mut self, cx: &mut Context<Self>) {
        let Some(live) = self.live.take() else { return };
        let s = self.state(live.ix, cx);
        s.update(cx, |s, cx| { if !live.held.is_empty() { s.push_str(&live.held, cx) } s.set_reveal(None) });
        self.list.remeasure_items(live.ix..live.ix + 1);
    }
    fn live_at(&self, ix: usize, whole: bool) -> Live { Live { ix, reveal: Reveal::new(whole), held: String::new(), height: self.metrics.line() } }

    /// More of the reply, which is the last item.
    pub fn append(&mut self, text: &str, cx: &mut Context<Self>) {
        let Some(ix) = self.items.len().checked_sub(1) else { return };
        let Kind::Text { text: all, live, .. } = &mut Rc::make_mut(&mut self.items[ix]).kind else { return };
        all.push_str(text);
        *live = true;
        if self.live.as_ref().is_none_or(|l| l.ix != ix) { self.hurry(cx); self.live = Some(self.live_at(ix, true)) }
        self.add(ix, text, cx);
        self.woken = true;
        cx.notify();
    }
    /// `text` more of item `ix`: through the reveal where that is the reply being written.
    fn add(&mut self, ix: usize, text: &str, cx: &mut Context<Self>) {
        let Some(live) = self.live.as_mut().filter(|l| l.ix == ix) else {
            // Not read yet, it is read whole when it is drawn.
            if let Some(s) = self.states.get(&self.items[ix].id) { s.update(cx, |s, cx| s.push_str(text, cx)) }
            return;
        };
        live.reveal.arrived();
        let mut new = std::mem::take(&mut live.held) + text;
        live.held = new.split_off(unfinished(&new));
        if !new.is_empty() && let Some(s) = self.states.get(&self.items[ix].id) { s.update(cx, |s, cx| s.push_str(&new, cx)) }
        else if !new.is_empty() { self.live.as_mut().unwrap().held.clear() }
    }
    /// The reply is all here.
    pub fn finish(&mut self, cx: &mut Context<Self>) {
        let Some(live) = self.live.as_mut() else { return };
        live.reveal.finish();
        if let Kind::Text { live, .. } = &mut Rc::make_mut(&mut self.items[live.ix]).kind { *live = false }
        self.mark();
        let live = self.live.as_mut().unwrap();
        self.woken = true;
        let (ix, rest) = (live.ix, std::mem::take(&mut live.held));
        if !rest.is_empty() { self.state(ix, cx).update(cx, |s, cx| s.push_str(&rest, cx)) }
        cx.notify();
    }
    /// The "to the end" button.
    /// A row is pressed to open or close: the page stays with it, whatever comes under it. One that closes takes the end up again.
    pub fn hold(&mut self) {
        self.held = Some(self.follow.on || self.held == Some(true));
        self.follow.on = false;
        self.glide.stop();
        self.jump = None;
    }
    /// It is put on screen at its end, from the first frame.
    pub fn land(&mut self, cx: &mut Context<Self>) {
        self.held = None;
        self.jump = None;
        self.glide.stop();
        self.follow = Follow::default();
        self.landed = Some(Instant::now());
        self.list.scroll_to_end();
        self.woken = true;
        cx.notify();
    }
    pub fn to_end(&mut self, cx: &mut Context<Self>) { self.landed = None; self.held = None; self.jump = None; self.follow.to_end(); cx.notify() }
    pub fn to_top(&mut self, past: f32, cx: &mut Context<Self>) { self.jump = None; self.follow.on = false; self.glide.stop(); self.list.scroll_to(ListOffset { item_ix: 0, offset_in_item: px(past) }); cx.notify() }
    pub fn following(&self) -> bool { self.follow.on }
    pub fn near_end(&self) -> bool { self.follow.near_end }
    pub fn near_top(&self) -> Option<&str> { self.near_top.as_deref() }
    pub fn settled(&self) -> bool { self.settled }
    /// Just opened, or gone back to, at its end: it is on its way there, though what it is laid out in still changes.
    fn lands(&self) -> bool { self.follow.moves() && self.landed.is_some_and(|at| at.elapsed().as_secs_f64() < motion::k::LANDING) }

    fn state(&mut self, ix: usize, cx: &mut Context<Self>) -> Entity<TextViewState> {
        if let Some(s) = self.states.get(&self.items[ix].id) { return s.clone() }
        let text = self.items[ix].markdown().unwrap_or("").to_string();
        let id = self.items[ix].id.clone();
        let ink = self.live.as_ref().filter(|l| l.ix == ix).map(|l| l.reveal.ink.into());
        let s = cx.new(|cx| { let mut s = TextViewState::markdown(&text, cx); s.set_reveal(ink); s });
        let seen = Cell::new(usize::MAX);
        cx.observe(&s, move |this, s, cx| {
            let now = s.read(cx).shown_revision();
            if seen.replace(now) != now && let Some(ix) = this.items.iter().rposition(|i| this.states.get(&i.id) == Some(&s)) { this.list.remeasure_items(ix..ix + 1) }
            this.woken = true;
            if let Some(told) = &this.on_change { told() }
            cx.notify();
        }).detach();
        self.states.insert(id, s.clone());
        s
    }

    /// One beat of the messages coming in.
    pub fn enter(&mut self, dt: f64, cx: &mut Context<Self>) {
        if self.entering.is_empty() { return }
        self.entering.retain(|_, at| { *at += dt; *at < motion::k::ENTER_TIME });
        cx.notify();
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
        let Some(s) = self.states.get(&self.items[ix].id) else { return false };
        let h = f32::from(s.read(cx).reveal_height()).max(self.metrics.line());
        let live = self.live.as_mut().unwrap();
        if (h - live.height).abs() < 0.1 { return false }
        live.height = h;
        self.knob_grew = true;
        self.list.remeasure_items(ix..ix + 1);
        cx.notify();
        true
    }
    pub fn busy(&self) -> bool { self.glide.on || !self.entering.is_empty() || self.rail_moves || self.jump.is_some() || self.live.as_ref().is_some_and(|l| l.reveal.busy()) }

    // MARK: Its own scrolling (the Mac)

    fn place(&self) -> (f64, f64) {
        (-f64::from(f32::from(self.list.scroll_px_offset_for_scrollbar().y)), f64::from(self.end()))
    }
    /// The room its own list keeps at its foot: what is covered, and Synara's space after the last row (`BOTTOM_CONTENT_INSET_PX`).
    fn foot(&self) -> f32 { if self.covered.1 > 0. { self.covered.1 + 64. * self.metrics.body / Metrics::MAC.body } else { 0. } }
    /// How far down its last end is. The list leaves the room at its head and foot out of what it says.
    fn end(&self) -> f32 {
        let view = f32::from(self.list.viewport_bounds().size.height);
        let room = if self.scroll == Scroll::Own { self.covered.0 + self.foot() } else { 0. };
        (self.content() + room - view).max(0.)
    }
    /// The wheel or trackpad lets go of the end at once, and takes it up again there.
    fn watch_wheel(&self, cx: &mut Context<Self>) {
        let this = cx.weak_entity();
        self.list.set_scroll_handler(move |_, _, cx| {
            // After the list is done with the wheel: it cannot be asked where it stands before.
            let this = this.clone();
            cx.defer(move |cx| _ = this.update(cx, |this, cx| this.by_hand(cx)));
        });
    }
    /// The scroll bar counts a row not laid out yet as about as tall as the average one. The list forgets it with a new width.
    fn reckon(&self) {
        if self.scroll == Scroll::Host || self.items.is_empty() { return }
        let line = self.metrics.line();
        let all: f32 = self.items.iter().map(|i| i.gap + i.markdown().map_or(line, |t| t.lines().map(|l| (l.chars().count() as f32 / 95.).ceil().max(0.5)).sum::<f32>() * line * 1.15)).sum();
        let _ = self.list.clone().with_uniform_item_height(px(all / self.items.len() as f32));
    }
    /// The scroll bar's knob goes as far as the page has moved since, by where the row that was at the top is now.
    fn knob(&mut self) {
        let (y, end) = (-f32::from(self.list.scroll_px_offset_for_scrollbar().y), self.end());
        let top = self.list.logical_scroll_top();
        let was = self.knob_row.take().and_then(|(row, at)| {
            let ix = if self.items.get(at.item_ix).is_some_and(|i| i.id == row.id) { at.item_ix } else { self.items.iter().position(|i| i.id == row.id)? };
            Some(self.top(ix) + f32::from(at.offset_in_item))
        });
        let by = was.map_or(0., |was| y - was);
        let view = f32::from(self.list.viewport_bounds().size.height);
        self.knob.borrow_mut().step(y, end, if by.abs() < 0.05 { 0. } else { by }, view, std::mem::take(&mut self.knob_grew));
        self.knob_row = self.items.get(top.item_ix).map(|i| (i.clone(), top));
    }
    /// Where the scroll bar's knob is, from 0 at the top to 1 at the end, and where the page's rows alone would have it; for a benchmark.
    pub fn knob_at(&self) -> (f32, f32) { let (y, end) = self.place(); (self.knob.borrow().at(), if end > 0. { (y / end) as f32 } else { 0. }) }
    /// The person moved the page.
    fn by_hand(&mut self, cx: &mut Context<Self>) {
        let (y, end) = self.place();
        self.glide.stop();
        self.jump = None;
        self.follow.began();
        self.follow.moved(y, end, false, false);
        self.follow.ended(y, end);
        cx.notify();
    }
    /// After the end as the reply grows: a glide for a line or two, a jump for more than half the window.
    fn keep_up(&mut self, dt: f64, cx: &mut Context<Self>) {
        let (y, end) = self.place();
        if !self.follow.moves() || end - y <= 0.5 { self.glide.stop(); return }
        let height = f64::from(f32::from(self.list.viewport_bounds().size.height));
        let landing = self.lands();
        if !landing && (self.glide.on || Glide::fits(y, end, height, cx.reduce_motion())) {
            self.glide.start();
            let to = self.glide.step(y, end, dt);
            self.list.scroll_by(px((to - y) as f32));
        } else {
            self.list.scroll_to_end();
        }
        cx.notify();
    }
    /// Whether the end is as good as in view, for the button that goes there, and whether the top nearly is.
    fn near(&mut self, y: f64, end: f64, cx: &mut Context<Self>) {
        let near = end - y <= crate::motion::k::NEAR_END || self.glide.on || self.lands();
        // Not before it is laid out: nothing says where it stands then.
        let view = f64::from(f32::from(self.list.viewport_bounds().size.height));
        let top = self.items.first().filter(|_| view > 0. && y < 2. * view).map(|i| i.id.clone());
        let settles = !self.settled && !self.items.is_empty() && view > 0. && self.rail.placed() && !(self.follow.moves() && end - y > 0.5) && !self.reading(cx);
        self.settled |= settles;
        let moved = top != self.near_top || settles;
        self.near_top = top;
        if std::mem::replace(&mut self.follow.near_end, near) != near || moved {
            // Told once this frame is made.
            let this = cx.weak_entity();
            cx.defer(move |cx| _ = this.update(cx, |_, cx| cx.notify()));
        }
    }
    /// Asks for the next frame while something moves, and for none when nothing does.
    fn run(&mut self, window: &Window, cx: &mut Context<Self>) {
        if self.scroll == Scroll::Host || self.beat.is_some() { return }
        let (y, end) = self.place();
        self.near(y, end, cx);
        if !std::mem::take(&mut self.woken) && !self.busy() && !(self.follow.moves() && end - y > 0.5) { return }
        self.beat = Some(Instant::now());
        beat(cx.entity(), window);
    }

    // MARK: The rail

    /// A bar for each message the person sent, with how the last answer to it starts.
    fn mark(&mut self) {
        let mut marks: Vec<Mark> = vec![];
        // Counted from the chat's own first row, laid out or not.
        for (row, m) in self.above.iter().chain(&self.items).enumerate() {
            if matches!(m.kind, Kind::Text { muted: true, .. }) { continue }
            let Some(text) = m.markdown().map(rail::preview) else { continue };
            if m.is_user() { marks.push(Mark { row, text: if text.is_empty() { "Attachment".into() } else { text }, reply: "".into() }) }
            else if !text.is_empty() && let Some(last) = marks.last_mut() { last.reply = text }
        }
        self.rail.set(marks);
    }
    /// Lights the tick of the message being read.
    fn read_rail(&mut self, cx: &App) {
        self.rail.still = cx.reduce_motion();
        let view = self.list.viewport_bounds();
        if !self.rail.shown() || view.size.height <= px(0.) { return }
        let (above, below) = (view.top() + px(self.covered.0), view.bottom() - px(self.covered.1));
        let mut first = self.list.logical_scroll_top().item_ix;
        while first + 1 < self.items.len() && self.list.bounds_for_item(first).is_some_and(|b| b.bottom() <= above) { first += 1 }
        let shown = (first..self.items.len()).take_while(|row| self.list.bounds_for_item(*row).is_some_and(|b| b.top() < below)).count();
        let first = first + self.above.len();
        if self.rail.read(first..first + shown.max(1)) { self.rail_moves = true; self.wake() }
    }
    /// The rail and a jump, `dt` on.
    pub fn slide(&mut self, dt: f64, cx: &mut Context<Self>) {
        if self.rail_moves { self.rail_moves = self.rail.step(dt); cx.notify() }
        let Some(mut jump) = self.jump else { return };
        let done = jump.step(dt);
        self.stand(jump.row, (jump.from * (1. - done)) as f32 - self.rests(jump.row) * done as f32);
        self.jump = (!jump.done()).then_some(jump);
        let (y, end) = self.place();
        self.follow.moved(y, end, true, false);
        if self.jump.is_none() { self.follow.ended(y, end) }
        cx.notify();
    }
    /// How far down the page a message gone to rests: Synara's `viewPosition: 0.2`.
    fn rests(&self, row: usize) -> f32 {
        let tall = self.heights(row..row + 1)[0].unwrap_or(0.);
        let open = f32::from(self.list.viewport_bounds().size.height) - self.covered.0 - self.covered.1;
        self.covered.0 + ((open - tall) * rail::k::LANDS).max(0.)
    }
    /// How tall rows are, where that is known.
    fn heights(&self, rows: std::ops::Range<usize>) -> Vec<Option<f32>> {
        let was = self.list.logical_scroll_top();
        self.list.scroll_to(ListOffset { item_ix: 0, offset_in_item: px(0.) });
        let tall = rows.map(|row| self.list.bounds_for_item(row).map(|b| f32::from(b.size.height))).collect();
        self.list.scroll_to(was);
        tall
    }
    /// Puts the page's top `off` past the top of row `row`. Before it, it goes no further than the rows it knows the height of:
    /// the list counts the others as nothing.
    fn stand(&self, row: usize, off: f32) {
        self.list.scroll_to(ListOffset { item_ix: row, offset_in_item: px(0.) });
        if off >= 0. { self.list.scroll_by(px(off)); return }
        let (mut at, mut left) = (row, -off);
        for tall in self.heights(0..row).into_iter().rev() {
            let Some(tall) = tall else { left = 0.; break };
            at -= 1;
            left -= tall;
            if left <= 0. { break }
        }
        self.list.scroll_to(ListOffset { item_ix: at, offset_in_item: px((-left).max(0.)) });
    }
    /// What the host's own bars cover of the page, at its top and its foot: the rail stands between them.
    pub fn cover(&mut self, top: f32, bottom: f32, cx: &mut Context<Self>) {
        if std::mem::replace(&mut self.covered, (top, bottom)) == (top, bottom) { return }
        self.rail.cover(top, bottom);
        // Its own list has that much room at its foot; one at its end stays there.
        if self.scroll == Scroll::Own && self.follow.on { self.list.scroll_to_end() }
        self.stir(cx);
        cx.notify();
    }
    /// Where the page's top is once row `row` is gone to, for a host that scrolls it.
    pub fn landing(&self, row: usize) -> f32 {
        let row = row.saturating_sub(self.above.len());
        (self.top(row) - self.rests(row)).clamp(0., self.end())
    }
    /// Takes the page to row `row`; from far off, over the last few windows of the way.
    pub fn jump(&mut self, row: usize, cx: &mut Context<Self>) {
        self.glide.stop();
        self.follow.on = false;
        let far = 3. * f64::from(f32::from(self.list.viewport_bounds().size.height));
        let mut jump = Jump::new(row, (self.place().0 - f64::from(self.top(row))).clamp(-far, far));
        if cx.reduce_motion() { jump.step(1.); }
        self.jump = Some(jump);
        self.wake();
        cx.notify();
    }
    /// Where a finger takes the rail, and what one that has does: the row to go to when it lets go on one.
    pub fn rail_strip(&self) -> Option<Bounds<Pixels>> { self.rail.strip() }
    pub fn rail_touch(&mut self, phase: Touch, x: f32, y: f32, cx: &mut Context<Self>) -> Option<usize> {
        let to = self.rail.touch(phase, x, y).map(|i| self.rail.marks()[i].row);
        self.stir(cx);
        to
    }
    /// Which message the finger is on, counted from 0, for the tick a phone's hand feels.
    pub fn rail_pick(&self) -> Option<usize> { self.rail.pick() }
    /// A pointer is over the rail at `y`, or has left it.
    pub fn rail_hover(&mut self, y: Option<f32>, cx: &mut Context<Self>) {
        match y { Some(y) => self.rail.hover(y), None => self.rail.let_go() }
        self.stir(cx);
    }
    fn stir(&mut self, cx: &mut Context<Self>) { self.rail_moves = true; self.wake(); cx.notify() }
    fn wake(&mut self) { self.woken = true; if let Some(told) = &self.on_change { told() } }

    /// The rail over the page. A pointer is its finger on the Mac; on a phone the host tells of the finger.
    fn rail(&self, cx: &mut Context<Self>) -> Option<Div> {
        let drawn = self.rail.view(&self.palette, &self.metrics)?;
        let strip = self.rail.strip().filter(|_| !self.metrics.touch).map(|b| {
            div().id("rail").absolute().left(b.origin.x).top(b.origin.y).w(b.size.width).h(b.size.height).cursor_pointer().block_mouse_except_scroll()
                .on_mouse_move(cx.listener(|this, e: &MouseMoveEvent, _, cx| if !this.rail.dragged { let y = this.on_page(e.position).1; this.rail_hover(Some(y), cx) }))
                .on_hover(cx.listener(|this, over: &bool, _, cx| if !over && !this.rail.dragged { this.rail_hover(None, cx) }))
                .on_mouse_down(MouseButton::Left, cx.listener(|this, e: &MouseDownEvent, _, cx| { let (x, y) = this.on_page(e.position); this.rail_touch(Touch::Began, x, y, cx); }))
                .on_scroll_wheel(cx.listener(|this, e: &ScrollWheelEvent, window, cx| {
                    if this.rail.wheel(f32::from(e.delta.pixel_delta(window.line_height()).y)) { cx.stop_propagation(); this.stir(cx) }
                }))
        });
        // Pressed, it is dragged wherever the pointer goes; let go on a message, the page goes there.
        let this = cx.entity();
        let drag = self.rail.dragged.then(|| canvas(|_, _, _| (), move |_, _, window, _| {
            let moved = this.clone();
            window.on_mouse_event(move |e: &MouseMoveEvent, phase, _, cx| if phase == DispatchPhase::Capture {
                moved.update(cx, |this, cx| {
                    let (x, y) = this.on_page(e.position);
                    let held = e.pressed_button == Some(MouseButton::Left);
                    this.rail_touch(if held { Touch::Moved } else { Touch::Cancelled }, x, y, cx);
                });
                cx.stop_propagation();
            });
            window.on_mouse_event(move |e: &MouseUpEvent, phase, _, cx| if phase == DispatchPhase::Capture && e.button == MouseButton::Left {
                this.update(cx, |this, cx| {
                    let (x, y) = this.on_page(e.position);
                    if let Some(row) = this.rail_touch(Touch::Ended, x, y, cx) { this.jump(row, cx) }
                });
            });
        }).absolute().size_full());
        Some(div().absolute().top_0().left_0().size_full().child(drawn).children(strip).children(drag))
    }
    fn on_page(&self, at: Point<Pixels>) -> (f32, f32) { let page = self.list.viewport_bounds(); (f32::from(at.x - page.left()), f32::from(at.y - page.top())) }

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
        // All of it fits the window: the last row is near enough to be asked.
        let y = -f32::from(self.list.scroll_px_offset_for_scrollbar().y);
        match self.items.len().checked_sub(1).and_then(|last| self.list.bounds_for_item(last)) {
            Some(last) => y + f32::from(last.bottom() - self.list.viewport_bounds().top()),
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
    /// A long reply it lays out is still being read: it has no height yet.
    pub fn reading(&self, cx: &App) -> bool { self.states.values().any(|s| s.read(cx).is_parsing()) }
    /// A light or dark page.
    pub fn paint_as(&mut self, palette: Palette, cx: &mut Context<Self>) { self.palette = palette; cx.notify() }

    /// Text of another size: every row is as tall as that makes it, and the one at the top stays there.
    pub fn resize(&mut self, metrics: Metrics, cx: &mut Context<Self>) {
        if std::mem::replace(&mut self.metrics, metrics) == metrics { return }
        crate::install(&self.palette, &metrics, cx);
        self.knob.borrow_mut().forget();
        self.list.remeasure_items(0..self.items.len());
        self.stir(cx);
    }

    /// Frames drawn since it was last asked, for a benchmark.
    pub fn paints(&self) -> u32 { self.paints.replace(0) }
    /// The first row on screen, for a benchmark.
    pub fn first_row(&self) -> usize { self.list.logical_scroll_top().item_ix }

    // MARK: What moves by itself

    /// The reply read aloud, by its foot's id, and whether its voice is still waited for.
    pub fn speak(&mut self, reply: Option<(String, bool)>, cx: &mut Context<Self>) {
        self.spoken = reply;
        self.tick(cx);
        cx.notify()
    }
    /// A row that changes by itself: the turn at work's, or a reply's whose voice is waited for.
    fn moves(&self, item: &Item) -> bool { item.moves() || self.spoken.as_ref().is_some_and(|s| s.1 && s.0 == item.id) }

    /// Steps the clock of a turn at work and the sheen of what it is at, while there are any, and draws only when they show.
    fn tick(&mut self, cx: &mut Context<Self>) {
        if self.ticking.is_some() || !self.items.iter().any(|i| self.moves(i)) { return }
        self.ticking = Some(cx.spawn(async move |this, cx| {
            loop {
                let Ok(Some(wait)) = this.update(cx, |this, cx| this.ticked(cx)) else { break };
                cx.background_executor().timer(wait).await;
            }
        }));
    }
    fn ticked(&mut self, cx: &mut Context<Self>) -> Option<Duration> {
        if !self.items.iter().any(|i| self.moves(i)) { self.ticking = None; return None }
        let view = self.list.viewport_bounds();
        let seen = |ix: usize| self.list.bounds_for_item(ix).is_some_and(|b| b.bottom() > view.top() && b.top() < view.bottom());
        let on = self.items.iter().enumerate().any(|(ix, i)| self.moves(i) && seen(ix));
        if on {
            self.step = (self.step + 1) % sheen::STEPS;
            if let Some(told) = &self.on_tick { told() }
            cx.notify();
        }
        Some(if on && !cx.reduce_motion() { sheen::STEP } else { Duration::from_secs(1) })
    }

    /// Synara's rows (`MessagesTimeline.tsx`): a bubble at the right for the person, the page's width for the agent and its work.
    fn row(&mut self, ix: usize, cx: &mut Context<Self>) -> AnyElement {
        let (p, m) = (self.palette, self.metrics);
        let u = |v: f32| px(v * m.unit);
        let item = self.items[ix].clone();
        let first = ix == 0 && self.above.is_empty();
        let now = SystemTime::now().duration_since(UNIX_EPOCH).map_or(0., |d| d.as_secs_f64() * 1000.);
        let spoken = self.spoken.clone();
        let look = Look { p: &p, m: &m, step: (!cx.reduce_motion()).then_some(self.step), now, spoken: spoken.as_ref().map(|s| (s.0.as_str(), s.1)) };
        // On a Mac as wide as the message box and right over it, whatever the text's size, between the app's `composerColumn`'s margins,
        // which leave the scroll bar its room.
        let (wide, side) = if self.scroll == Scroll::Own { (px(rail::k::COLUMN + 2. * 24.), px(24.)) } else { (u(768.), u(16.)) };
        let column = div().w_full().max_w(wide).px(side).when(first, |d| d.pt(u(12.))).pb(u(item.gap));
        let said = |t: gpui_kit::base::text::TextView, cx: &App| if cx.has_global::<Acts>() { t.on_link_click(|url, _, _, cx| act(Act::Link(url.to_string()), cx)) } else { t };
        let body = match &item.kind {
            Kind::User { files, extras, copy, time, .. } => {
                let words = item.markdown().is_some_and(|t| !t.trim().is_empty());
                let bubble = words.then(|| { let s = self.state(ix, cx); div().max_w(relative(0.8)).bg(p.bubble).rounded(u(22.)).px(u(16.)).py(u(10.)).child(said(view_user(&s, &p), cx)) });
                let foot = (copy.is_some() || time.is_some()).then(|| look.foot(&item.id, copy, time, true, cx));
                div().w_full().children(look.files_sent(files, *extras)).child(div().flex().justify_end().children(bubble)).children(foot).into_any_element()
            }
            Kind::Text { muted, inset, .. } => {
                let s = self.state(ix, cx);
                let quiet = Palette { fg: p.muted, ..p };
                let text = said(view(&s, self.folder.clone(), self.live.as_ref().is_some_and(|l| l.ix == ix), if *muted { &quiet } else { &p }, &m), cx);
                let body = match self.live.as_ref().filter(|l| l.ix == ix) {
                    Some(live) => motion::cut(text, live.height),
                    None => div().w_full().child(text),
                };
                div().w_full().pt(u(if first { 14. } else { 2. })).pb(u(2.)).pl(u(20. * *inset as f32)).when(*muted, |d| d.text_color(p.muted)).child(body).into_any_element()
            }
            Kind::Plan { .. } => {
                let s = self.state(ix, cx);
                div().w_full().rounded(u(14.)).border_1().border_color(p.border).px(u(16.)).py(u(14.)).child(said(view(&s, self.folder.clone(), false, &p, &m), cx)).into_any_element()
            }
            Kind::Foot { .. } => look.end(&item, cx).into_any_element(),
            _ => look.draw(&item),
        };
        // A message sent fades in as it rises to its place (Alma's `AgentRowEntrance`).
        let come = self.entering.get(&item.id).map(|at| motion::entrance(*at) as f32);
        div().id(SharedString::from(item.id.clone())).w_full().flex().justify_center().child(column.child(body))
            .when_some(come, |d, come| d.relative().top(px(10. * (1. - come))).opacity(come)).into_any_element()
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
            c.slide(dt, cx);
            c.flow(dt, cx);
            c.enter(dt, cx);
            let (y, end) = c.place();
            c.near(y, end, cx);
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
        if self.dragged.take() { self.by_hand(cx) }
        self.read_rail(cx);
        self.run(window, cx);
        if self.scroll == Scroll::Own { self.knob() }
        let bar = (self.scroll == Scroll::Own).then(|| bar(&self.list, self.end(), &self.knob, &self.dragged, &self.palette, cx));
        let (paints, this, rail) = (self.paints.clone(), cx.weak_entity(), self.rail(cx));
        div().relative().size_full().overflow_hidden().bg(self.palette.surface).text_color(self.palette.fg)
            .font_family(".SystemUIFont").text_size(px(self.metrics.body)).line_height(px(self.metrics.line()))
            .child(div().absolute().left_0().top(px(-self.over)).size_full()
                .child(list(self.list.clone(), cx.processor(|this, ix, _, cx| this.row(ix, cx))).size_full().when(self.scroll == Scroll::Own, |l| l.pt(px(self.covered.0)).pb(px(self.foot())))))
            .children(rail)
            .children(bar)
            // The rail stands by the page's size, known once it is laid out.
            .child(canvas(move |b, _, cx| {
                let size = (f32::from(b.size.width), f32::from(b.size.height));
                cx.defer(move |cx| _ = this.update(cx, |this, cx| if this.rail.resize(size.0, size.1) { this.reckon(); this.knob.borrow_mut().forget(); this.stir(cx) }));
            }, move |_, _, _, _| paints.set(paints.get() + 1)).absolute().top_0().left_0().size_full())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use core::prelude::v1::test;

    /// Older messages that come while the page goes to one leave it going to that one.
    #[gpui::test]
    fn a_jump_goes_on_to_its_message_when_older_ones_come(cx: &mut gpui::TestAppContext) {
        cx.update(gpui_kit::component::init);
        let said = |ids: std::ops::Range<usize>| ids.map(|n| Item { id: format!("m{n}"), gap: 24., kind: Kind::Text { text: format!("Message {n}"), live: false, muted: false, inset: 0 } }).collect::<Vec<_>>();
        cx.update(|cx| {
            let chat = cx.new(|_| Chat::new(Palette::new(false), Metrics::MAC, Scroll::Own));
            chat.update(cx, |chat, cx| {
                chat.set(said(10..30), true, cx);
                chat.jump = Some(Jump::new(2, 100.));
                chat.set(said(0..30), false, cx);
                assert_eq!(chat.jump.map(|jump| jump.row), Some(12));
                // Gone from the chat, it is gone to no more.
                chat.set(said(20..30), false, cx);
                assert!(chat.jump.is_none());
            });
        });
    }
}
