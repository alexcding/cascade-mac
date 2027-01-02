//! Conversation shared by the two native hosts. UIKit owns the phone's scroll
//! physics. On a Mac Rune owns scrolling and keeps the tail pinned.
use crate::{
    Item, Kind, Metrics,
    rail::{self, Mark, Rail},
};
use rune::{AppSpec, Color, Cx, El, GrowthSpec, ScrollSpec, TextStyle, col, el, text};
use rune_kit::{ScrollBar, ScrollBarStyle};
use std::sync::{
    Arc,
    atomic::{AtomicBool, Ordering},
};
use std::{borrow::Cow, collections::HashSet, rc::Rc};
mod host;
pub(crate) mod rows;
pub use host::Surface;

pub struct Chat {
    items: Vec<Item>,
    keys: Vec<String>,
    revisions: Vec<u64>,
    revision: u64,
    next: usize,
    // User turns in the part of the conversation that has not been fetched.
    earlier: usize,
    older: Older,
    // There was more to come since the chat was opened: its room stays, or closing it would move what is read.
    roomy: bool,
    before: usize,
    // First visible index in the loaded slice, excluding the phone's bars.
    first_visible: usize,
    wrapped: HashSet<(String, usize)>,
    metrics: Metrics,
    dark: bool,
    surface: u32,
    folder: String,
    size: (f32, f32),
    covered: (f32, f32),
    // UIKit can change covered before the next Rune layout. Presented
    // rectangles and scroll offsets still belong to the previous tree.
    layout_insets: std::cell::Cell<(f32, f32)>,
    bounce: rune::Live<[f32; 2]>,
    rail_shape: rune::LiveShape,
    rail: Rail,
    rail_changed: bool,
    copied: Option<(String, std::time::Instant)>,
    step: u32,
    moving: bool,
    /// The message the person just sent, which rises out of the message box as it comes, as ChatGPT's and Claude's do (`sent`),
    /// and when: only for a moment, so the row drawn again later, scrolled back to, comes without it.
    arriving: Option<(String, std::time::Instant)>,
    tell: Rc<dyn Fn(u8, &str)>,
    images: Rc<rune::ImageCache>,
    // ImageCache stores weak references. Retain each row's handles across the
    // placeholder frame and release them when the row leaves the conversation.
    pictures: std::cell::RefCell<std::collections::HashMap<String, Vec<rune::Image>>>,
    math: rune_kit::math::Client,
    images_ready: Arc<AtomicBool>,
    math_ready: Arc<AtomicBool>,
}
impl Chat {
    pub fn new(metrics: Metrics, tell: impl Fn(u8, &str) + 'static) -> Self {
        Self {
            items: vec![],
            keys: vec![],
            revisions: vec![],
            revision: 0,
            next: 0,
            earlier: 0,
            older: Older::None,
            roomy: false,
            before: 0,
            first_visible: 0,
            wrapped: HashSet::new(),
            metrics,
            folder: String::new(),
            dark: false,
            surface: 0xffffff,
            size: if metrics.touch {
                (390., 850.)
            } else {
                (780., 780.)
            },
            covered: (0., 0.),
            layout_insets: Default::default(),
            bounce: rune::Live::new([0., 0.]),
            rail_shape: rune::LiveShape::default(),
            rail: Rail::new(&metrics),
            rail_changed: false,
            copied: None,
            step: 0,
            moving: false,
            arriving: None,
            tell: Rc::new(tell),
            pictures: Default::default(),
            math: rune_kit::math::Client::default(),
            images_ready: Arc::default(),
            math_ready: Arc::default(),
            images: Rc::new(rune::ImageCache::new(std::sync::Arc::new(|| {}))),
        }
    }
    fn setup_media(&mut self, wake: rune::Waker) {
        let notify = |ready: Arc<AtomicBool>| -> rune::Waker {
            let wake = wake.clone();
            Arc::new(move || {
                ready.store(true, Ordering::Release);
                wake();
            })
        };
        self.math.set_waker(notify(self.math_ready.clone()));
        self.images = Rc::new(rune::ImageCache::new(notify(self.images_ready.clone())));
    }
    fn poll_media(&mut self) -> bool {
        let math = self.math_ready.swap(false, Ordering::Acquire) && self.math.changed();
        let images = self.images_ready.swap(false, Ordering::Acquire);
        if !math && !images {
            return false;
        }
        // The virtual list must revisit its mounted rows. Rune tracks math
        // completions per message, so only images need explicit invalidation.
        self.revision += 1;
        if images {
            for (item, rev) in self.items.iter().zip(&mut self.revisions) {
                if item.markdown().is_some_and(|s| s.contains("![")) {
                    *rev = self.revision;
                }
            }
        }
        true
    }
    fn more_start(&self, mut end: usize, screens: f32) -> usize {
        let initial = end;
        let mut left = self.size.1 * screens;
        let letters = (self.size.0 - 32. * self.metrics.unit).max(100.) / (self.metrics.body * 0.5);
        while end > 0 && left > 0. {
            end -= 1;
            let item = &self.items[end];
            let lines = item.markdown().map_or(1., |t| {
                t.lines()
                    .map(|l| (l.len() as f32 / letters).ceil().max(0.5))
                    .sum()
            });
            let height = lines * self.metrics.line() + item.gap;
            // A large reply deserves a pass of its own. On open, always
            // include the last reply even when a small footer follows it.
            if initial < self.items.len() && end + 1 < initial && height > left {
                return end + 1;
            }
            left -= height;
        }
        end
    }
    fn set_page(&mut self, page: crate::thread::Page, fresh: bool) {
        self.earlier = page.earlier;
        self.set(page.items, fresh);
    }
    pub fn set(&mut self, items: Vec<Item>, fresh: bool) {
        self.revision += 1;
        // Only unique, surviving IDs keep a mount and its measurements.
        let mut old = std::collections::HashMap::new();
        if !fresh {
            for (i, item) in self.items.iter().enumerate() {
                old.insert(&item.id, i);
            }
        } else {
            self.wrapped.clear();
            self.copied = None;
            self.roomy = self.older != Older::None;
        }
        let mut keys = Vec::with_capacity(items.len());
        let mut revisions = Vec::with_capacity(items.len());
        let mut marks: Vec<Mark> = vec![];
        for (row, item) in items.iter().enumerate() {
            // A message shown as sending and now in the thread is the same message under another id: it keeps its mount, and
            // does not come again.
            let mut i = old.remove(&item.id);
            if i.is_none()
                && let Some(text) = item.user_text()
                && let Some((id, j)) = old
                    .iter()
                    .find(|(id, j)| id.starts_with(crate::output::SENDING) && self.items[**j].user_text() == Some(text))
                    .map(|(id, j)| (id.to_string(), *j))
            {
                old.remove(&id);
                i = Some(j);
            }
            keys.push(match i {
                Some(i) => self.keys[i].clone(),
                None => {
                    self.next += 1;
                    format!("m{}", self.next)
                }
            });
            revisions.push(
                i.filter(|&i| self.items[i] == *item && (i == 0) == (row == 0))
                    .map_or(self.revision, |i| self.revisions[i]),
            );
            if matches!(item.kind, Kind::Text { muted: true, .. }) {
                continue;
            }
            let Some(t) = item.markdown().map(rail::preview) else {
                continue;
            };
            if item.is_user() {
                marks.push(Mark {
                    row,
                    text: if t.is_empty() { "Attachment".into() } else { t },
                    reply: "".into(),
                })
            } else if !t.is_empty()
                && let Some(last) = marks.last_mut()
            {
                last.reply = t
            }
        }
        self.rail.set(marks);
        // Snapshot renderers have no host clock to supply the first frame.
        if self.metrics.touch && self.rail.shown() {
            self.paint_rail();
        }
        // Leave newly fetched history above the measured slice until UIKit
        // requests it. It then accounts for the entire height in one pass,
        // including the top padding and the loading indicator.
        if !fresh
            && self.metrics.touch
            && let Some(first) = self.keys.get(self.before)
            && let Some(at) = keys.iter().position(|key| key == first)
        {
            self.before = at;
        }
        if !self.pictures.get_mut().is_empty() {
            let keep: HashSet<_> = keys
                .iter()
                .zip(&items)
                .filter(|(_, item)| item.markdown().is_some_and(|s| s.contains("![")))
                .map(|(key, _)| key)
                .collect();
            self.pictures.get_mut().retain(|key, _| keep.contains(key));
        }
        self.items = items;
        self.keys = keys;
        self.revisions = revisions;
        self.before = if fresh && self.metrics.touch {
            self.more_start(self.items.len(), 2.5)
        } else {
            self.before.min(self.items.len().saturating_sub(1))
        };
        self.move_on();
    }
    /// Something in it moves by itself.
    fn move_on(&mut self) { self.moving = self.older == Older::Loading || self.items.iter().any(Item::moves) }
    fn paint_rail(&self) {
        let fg = self.ink().fg;
        let thickness = rail::k::THICK;
        self.rail_shape.update(|mut shape| {
            for (y, width, alpha) in self.rail.bars() {
                let radius = thickness / 2.;
                shape = shape.rounded_rect([0., y - radius, width, thickness], radius, fg.alpha(alpha));
            }
            shape
        });
    }
    fn side(&self) -> f32 {
        if self.metrics.touch {
            (16. * self.metrics.unit).max((self.size.0 - 736. * self.metrics.unit) / 2.)
        } else {
            24f32.max((self.size.0 - rail::k::COLUMN) / 2.)
        }
    }
    // Reserve the earlier turns' share of the track.
    // Rune still scrolls and hit-tests only the real rows. Once the thumb
    // reaches its minimum size, split the remaining travel between turns.
    fn history_track(&self) -> f32 {
        let loaded = self.rail.marks().len();
        if self.earlier == 0 || loaded == 0 {
            return 0.;
        }
        let track = (self.size.1 - 2. * BAR_INSET).max(0.);
        let earlier = self.earlier as f32;
        let total = earlier + loaded as f32;
        let per_turn = ROW_ESTIMATE * self.items.len() as f32 / loaded as f32;
        let visible = (self.size.1 / per_turn).min((loaded - 1) as f32);
        (track * earlier / total)
            .min((track - MIN_THUMB).max(0.) * earlier / (total - visible))
    }
    fn invalidate(&mut self) {
        self.revision += 1;
        self.revisions.fill(self.revision);
    }
    pub fn configure(&mut self, size: (f32, f32), dark: bool, surface: u32, body: f32) {
        if self.rail.placed() && (self.size, self.dark, self.surface, self.metrics.body) == (size, dark, surface, body) {
            return;
        }
        if self.metrics.body != body {
            self.metrics = self.metrics.at(body);
            let mut rail = Rail::new(&self.metrics);
            rail.set(std::mem::take(&mut self.rail.marks));
            rail.cover(self.covered.0, self.covered.1);
            self.rail = rail;
        }
        self.size = size;
        self.rail.resize(size.0, size.1);
        self.dark = dark;
        self.surface = surface;
        self.invalidate();
    }
    fn message(&self, i: usize) -> El {
        let i = i + self.before;
        let item = &self.items[i];
        let u = self.metrics.unit;
        let tick = if item.moves() { self.step } else { 0 };
        let key = self.keys[i].as_str();
        let math = item.markdown().is_some_and(rune_kit::math::may_have_math);
        let version = math.then(|| rune_kit::math::version(key));
        let arriving = self.arriving.as_ref().is_some_and(|(sent, at)| sent == key && at.elapsed() < Self::ARRIVAL);
        rune::memo(key, (self.revisions[i], tick, version, arriving), || {
            let body = if math {
                rune_kit::math::collect(key, || self.body(i))
            } else {
                self.body(i)
            };
            let row = col()
                .w_full()
                // On the Mac that room is the list's, over its first message whichever that is (`Chat::top`).
                .pt(if i == 0 && self.metrics.touch { 12. * u } else { 0. })
                .pb(item.gap * u)
                .child(body);
            // From behind the message box, where it was written, fading in as it rises; only as it is first drawn.
            if arriving { row.transition(rune::Transition::offset(0., self.rise()).combined(rune::Transition::opacity())) } else { row }
        })
    }
    /// How far a message sent rises: from the message box's top, under it, to its place over the box.
    fn rise(&self) -> f32 {
        (self.covered.1 * 0.5).clamp(24. * self.metrics.unit, 96. * self.metrics.unit)
    }
    /// The person's message just sent, the last of theirs, to rise as it comes.
    pub(crate) fn sent(&mut self) {
        self.arriving = self.items.iter().rposition(|row| row.is_user()).map(|i| (self.keys[i].clone(), std::time::Instant::now()));
    }
    /// How long a message sent is one arriving: long enough for the thread to bring its own row in its place.
    const ARRIVAL: std::time::Duration = std::time::Duration::from_secs(2);
}
/// What is before the first message there is here, on the Mac: the iPhone says it in its scroll view.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Older { #[default] None, More, Loading, Failed }
impl Older {
    pub fn of(n: u8) -> Self { match n { 1 => Self::More, 2 => Self::Loading, 3 => Self::Failed, _ => Self::None } }
}
impl Chat {
    fn say(&mut self, older: Older) {
        self.older = older;
        self.roomy |= older != Older::None;
        self.move_on()
    }
    /// The room over the first message. There is as much of it whatever it says, so that saying it moves nothing; and it is no part
    /// of a message, which would be shorter once another comes over it.
    fn top(&self) -> El {
        let (u, p) = (self.metrics.unit, self.ink());
        let top = col().key("older").w_full().center().pt(12. * u).h(if self.roomy { 48. } else { 12. } * u);
        let font = TextStyle::new(self.metrics.body * 0.875, 400.);
        match self.older {
            Older::None | Older::More => top,
            Older::Loading => top.child(
                rows::glyph("tool-spinner", 16. * u, p.dim).rotate(std::f32::consts::TAU * self.step as f32 / crate::item::sheen::STEPS as f32),
            ),
            Older::Failed => top.child(
                text("Couldn’t load older messages. Try again").font(font).color(p.dim).on_press(|s: &mut Chat, _: &mut rune::Tx| (s.tell)(8, "")),
            ),
        }
    }
}
pub fn spec() -> AppSpec<Chat> {
    let mut spec = AppSpec::new(
        "Cascade Chat",
        (780., 780.),
        || Chat::new(Metrics::MAC, |_, _| {}),
        view,
    );
    spec.setup = Some(Chat::setup_media);
    spec.poll = Some(|s, _, _| s.poll_media());
    spec
}
const ROW_ESTIMATE: f32 = 80.;
const FOOT_HEIGHT: f32 = 23.;
const BAR_INSET: f32 = 4.;
const MIN_THUMB: f32 = 32.;

fn view(s: &Chat, cx: &mut Cx<Chat>) -> El {
    let m = s.metrics;
    // A Mac drag may begin in the whitespace between two messages.
    // Let the list own the selection, including unmounted virtual rows.
    let mut rows = col()
        .key("rows")
        .w_full()
        .px(s.side())
        .selection_group(!m.touch);
    if !m.touch {
        let bottom = if s.covered.1 > 0. {
            s.covered.1 + 64. * m.body / Metrics::MAC.body
        } else {
            0.
        };
        rows = rows.pt(s.covered.0).pb(bottom);
    } else {
        // A small slice can fit one row per line on the phone. Mount it
        // together so short back-and-forth scrolls don't repeatedly lay
        // out horizontal code viewports. Longer lists stay windowed.
        let lines = (s.size.1 / m.line()).ceil() as usize;
        rows = rows.virtual_keep_mounted_up_to(lines).visible_rows_inset(s.covered.0, s.covered.1);
    }
    let rows = rows
        .growth(GrowthSpec::default())
        .virtual_rows(
            s.items.len() - s.before,
            ROW_ESTIMATE,
            |s: &Chat, i| Cow::Borrowed(&s.keys[i + s.before]),
            Chat::message,
        )
        .virtual_rows_version((s.revision, s.before))
        .virtual_row_estimates(|s: &Chat, i| {
            let row = &s.items[i + s.before];
            // Match the bubble, reply and footer in rows.rs. Keep estimates
            // constant-time per row, leaving actual wrapping to Rune.
            match &row.kind {
                Kind::Foot { .. } => Some((row.gap + FOOT_HEIGHT) * s.metrics.unit),
                Kind::Text { text, .. } => {
                    let width = (s.size.0 - 2. * s.side()).max(100.);
                    let letters = width / (s.metrics.body * 0.5);
                    let lines = (text.len() as f32 / letters).ceil().max(1.);
                    let estimate = (row.gap + 4.) * s.metrics.unit + s.metrics.line() * lines;
                    // Code can scroll horizontally. Don't turn a long source
                    // line into thousands of unseen screens in UIScrollView.
                    Some(if s.metrics.touch { estimate.min(s.size.1) } else { estimate })
                }
                Kind::User { files, time, copy, extras: 0, .. } if files.is_empty() => {
                    let foot = if time.is_some() || copy.is_some() { FOOT_HEIGHT } else { 0. };
                    Some((row.gap + 20. + foot) * s.metrics.unit + s.metrics.line())
                }
                _ => None,
            }
        })
        .virtual_row_estimates_version((s.revision, s.before));
    // Include the space under UIKit's bars in the scroll range. The rows
    // themselves still measure just the document, as UIScrollView expects.
    let rows = if m.touch {
        s.layout_insets.set(s.covered);
        let rows = rows.on_visible_rows_detail(|s: &mut Chat, r| {
            s.first_visible = r.overlapping.start;
            // The phone rail is a LiveShape. Ask for its next animation
            // step without rebuilding the visible Markdown on every tick.
            s.rail_changed |= s.rail.read(s.before + s.first_visible..s.before + r.overlapping.end);
            false
        });
        col().w_full().pt(s.covered.0).pb(s.covered.1).child(rows)
    } else {
        rows.on_visible_rows(|s: &mut Chat, r| s.rail.read(r))
    };
    let mut viewport = col()
        .key("chat")
        .w_full()
        .h_full()
        .scroll(ScrollSpec {
            stick_bottom: !m.touch,
        });
    // Beside the list, not round it: Rune grows a reply at the end only in a list that is the viewport's own.
    if !m.touch {
        viewport = viewport.child(s.top());
    }
    viewport = viewport.child(rows);
    if m.touch {
        // UIKit animates the bounce. Move paint and hit tests together
        // without laying out the transcript again.
        viewport = viewport.live_offset(&s.bounce);
    } else {
        let ink = s.ink();
        viewport = viewport.scroll_bar_styled(overlay(
            ScrollBarStyle::native(ink.dim, ink.muted)
                .track_inset(BAR_INSET)
                .min_thumb(MIN_THUMB)
                .track_offset(s.history_track(), 0.)
                .width(7.)
                .hover_width(11.)
                .inside(),
        ));
    }
    let mut page = col()
        .w_full()
        .h_full()
        .fill(Color::srgb(s.surface))
        .child(viewport);
    if s.rail.shown() {
        let ink = s.ink();
        if m.touch {
            page = page.child(
                rune::canvas_live(&s.rail_shape)
                    .absolute(s.rail.edge(), 0.)
                    .size(rail::k::WIDEST, s.size.1)
                    .a11y_hidden(),
            );
        } else {
            for (y, w, a) in s.rail.bars() {
                page = page.child(
                    el().absolute(s.rail.edge(), y - 1.)
                        .size(w, 2.)
                        .radius(1.)
                        .fill(ink.fg.alpha(a)),
                )
            }
        }
        if let Some(i) = s.rail.pick() {
            let mark = &s.rail.marks[i];
            let y = s.rail.room().0 + s.rail.y(i) - s.rail.goal();
            page = page.child(
                col()
                    .absolute(s.rail.edge() + 38., (y - 40.).min(s.size.1 - 130.).max(0.))
                    .w(256.)
                    .px(12.)
                    .py(12.)
                    .gap(6.)
                    .fill(Color::srgb(s.surface))
                    .border(1., ink.border)
                    .radius(12.)
                    .child(
                        text(mark.text.as_ref())
                            .font(TextStyle::new(m.body, 500.))
                            .color(ink.fg)
                            .wrap(),
                    )
                    .child(
                        text(mark.reply.as_ref())
                            .font(TextStyle::new(m.body * 0.875, 400.))
                            .color(ink.muted)
                            .wrap(),
                    ),
            );
        }
    }
    if m.touch
        && let Some(sel) = cx.touch_selection_snapshot()
    {
        for (anchor, start) in [(Some(sel.start), true), (sel.end, false)] {
            if let Some(a) = anchor.filter(|a| a.visible) {
                let blue = Color::srgb(0x007aff);
                page = page
                    .child(
                        el().absolute(a.x - 1., a.top)
                            .size(2., a.bottom - a.top)
                            .fill(blue),
                    )
                    .child(
                        el().absolute(a.x - 5., if start { a.top - 9. } else { a.bottom - 1. })
                            .size(10., 10.)
                            .radius(5.)
                            .fill(blue),
                    );
            }
        }
    }
    page
}

/// An overlay scroller as the Mac's: shown while the view scrolls and while the pointer holds or is over its thumb, kept up
/// three quarters of a second after, then faded (Rune's kit timings, which copy `NSScroller`'s). `native` alone shows it the
/// whole time the pointer is over the view.
pub(crate) fn overlay(style: rune_kit::ScrollBarStyle) -> rune_kit::ScrollBarStyle {
    use rune::{Anim, Curve, Spring};
    style
        .scroll_only()
        .hold(std::time::Duration::from_millis(750))
        .fade(Anim::new(Curve::Spring(Spring::new(0.14, 0.))), Anim::new(Curve::Spring(Spring::new(0.28, 0.))))
}

#[cfg(test)]
mod tests {
    use super::*;

    pub(super) fn question(n: usize) -> Item {
        Item {
            id: format!("turn-{n}"),
            gap: 14.,
            kind: Kind::User {
                text: n.to_string(),
                files: vec![],
                extras: 0,
                copy: None,
                time: None,
                queued: false,
                lost: false,
            },
        }
    }
    #[test]
    fn cached_numbered_lists_keep_marker_weight_and_body_ink() {
        fn check(chat: &Chat, _: &mut Cx<Chat>) -> El {
            fn read(el: &El, ink: Color) -> usize {
                let marker = el.role_name() == "list-marker";
                if let Some(t) = &el.text {
                    assert_eq!(t.style.weight, if marker { 600. } else { 400. });
                    assert_eq!(t.color, ink);
                }
                usize::from(marker)
                    + el.all_children()
                        .map(|child| read(child, ink))
                        .sum::<usize>()
            }
            let body = chat.body(0);
            assert_eq!(read(&body, chat.ink().fg), 3);
            body
        }
        let mut chat = Chat::new(Metrics::MAC, |_, _| {});
        chat.set(
            Item::list(r#"[{"id":"1","kind":"text","text":"9. One\n10. Two\n    1. Nested"}]"#),
            true,
        );
        let mut rt = rune::Runtime::new(chat, check, (700., 400.), rune::Env::default());
        rt.frame(1. / 60.);
        rt.update(|chat, _| chat.dark = true);
        rt.frame(1. / 60.);
    }

    #[test]
    fn a_media_wake_rebuilds_the_image_row_and_releases_removed_handles() {
        let mut chat = Chat::new(Metrics::MAC, |_, _| {});
        chat.set(
            Item::list(
                r#"[{"id":"1","kind":"text","text":"Plain"},
            {"id":"2","kind":"text","text":"![icon](data:image/png;base64,iVBORw0KGgo=)"}]"#,
            ),
            true,
        );
        let before = chat.revisions.clone();
        let _ = chat.body(1);
        assert_eq!(chat.pictures.borrow().len(), 1);
        chat.images_ready.store(true, Ordering::Release);
        assert!(chat.poll_media());
        assert_eq!(before[0], chat.revisions[0]);
        assert_ne!(before[1], chat.revisions[1]);
        assert!(!chat.poll_media());
        chat.set(vec![chat.items[0].clone()], false);
        assert!(chat.pictures.borrow().is_empty());
    }

    #[test]
    fn earlier_turns_reserve_track_only_until_the_full_thread_arrives() {
        let mut output = crate::Output::default();
        let mut chat = Chat::new(Metrics::MAC, |_, _| {});
        for (earlier, reserved) in [(r#"[{"id":"old","text":"hi"}]"#, true), ("[]", false)] {
            let json = format!(r#"{{"earlierSaid":{earlier},"thread":{{"id":"t","messages":[{{"id":"q","role":"user","text":"hello"}}]}}}}"#);
            assert!(output.read(&json));
            chat.set_page(output.page(|_| String::new()), false);
            assert_eq!(chat.history_track() > 0., reserved);
        }
    }

    #[test]
    fn scrollbar_represents_the_whole_conversation_while_paging() {
        for total in [100, 500] {
            let mut chat = Chat::new(Metrics::MAC, |_, _| {});
            chat.configure((800., 600.), false, 0xffffff, 14.);
            let page = move |loaded| crate::thread::Page {
                earlier: total - loaded,
                items: (total - loaded..total).map(question).collect(),
            };
            chat.set_page(page(20), true);
            let mut rt = rune::Runtime::new(chat, view, (800., 600.), rune::Env::default());
            rt.update(|_, tx| tx.scroll_to_bottom_instant("chat"));
            rt.pointer_move(400., 300.);
            for _ in 0..15 { rt.frame(1. / 60.); }
            rt.update(|_, tx| tx.scroll_to_y("chat", 240.));
            for _ in 0..15 { rt.frame(1. / 60.); }
            let before = rt.presented("thumb").unwrap().0;
            rt.update(|chat, _| chat.set_page(page(30), false));
            for _ in 0..15 {
                rt.frame(1. / 60.);
                let after = rt.presented("thumb").unwrap().0;
                assert!(before[3] > 0. && (before[3] - after[3]).abs() < 1., "{before:?} -> {after:?}");
                assert!((before[1] - after[1]).abs() < 2., "{before:?} -> {after:?}");
            }
            let [x, y, w, h] = rt.presented("thumb").unwrap().0;
            let (x, y) = (x + w / 2., y + h / 2.);
            rt.pointer_move(x, y);
            rt.frame(1. / 60.);
            rt.pointer_down(x, y);
            rt.pointer_move(x, 10.);
            rt.pointer_up(x, 10.);
            rt.frame(1. / 60.);
            assert!(rt.scroll_offset_f64("chat").unwrap().1 < 1.);
        }
    }

    /// The reader waits at the very top: what it says there, and the messages that come, leave the message read where it is.
    #[test]
    fn older_messages_and_what_is_said_of_them_move_nothing() {
        let size = (800., 600.);
        let mut chat = Chat::new(Metrics::MAC, |_, _| {});
        chat.configure(size, false, 0xffffff, 14.);
        chat.say(Older::More);
        chat.set((40..80).map(question).collect(), true);
        let mut rt = rune::Runtime::new(chat, view, size, rune::Env::default());
        rt.update(|_, tx| tx.scroll_to_bottom_instant("chat"));
        for _ in 0..5 { rt.frame(1. / 60.); }
        for (y, from, left) in [(0., 20, Older::More), (3., 10, Older::More), (0., 0, Older::None)] {
            rt.update(|_, tx| tx.scroll_to_y("chat", y));
            for _ in 0..5 { rt.frame(1. / 60.); }
            let first = rt.state.keys[0].clone();
            let at = |rt: &rune::Runtime<Chat>| rt.presented(&first).unwrap().0[1];
            let was = at(&rt);
            assert!(was > 40. - y as f32, "{was}");
            for older in [Older::Loading, Older::Failed, Older::Loading] {
                rt.update(|s, _| s.say(older));
                for _ in 0..5 { rt.frame(1. / 60.); assert_eq!(at(&rt), was, "{older:?}"); }
            }
            assert!(rt.state.moving);
            rt.update(|s, _| { s.set((from..80).map(question).collect(), false); s.say(left) });
            for n in 0..20 { rt.frame(1. / 60.); assert!((at(&rt) - was).abs() < 1., "frame {n}: {was} -> {}", at(&rt)); }
            assert!(rt.scroll_offset_f64("chat").unwrap().1 > 200. && !rt.state.moving);
        }
    }

    /// What is written while the reader is at the end glides in, with the room over the first message or without it.
    #[test]
    fn a_reply_at_the_end_glides_in() {
        for older in [Older::None, Older::More] {
            let size = (800., 600.);
            let mut chat = Chat::new(Metrics::MAC, |_, _| {});
            chat.configure(size, false, 0xffffff, 14.);
            chat.say(older);
            chat.set((0..40).map(question).collect(), true);
            let mut rt = rune::Runtime::new(chat, view, size, rune::Env::default());
            rt.update(|_, tx| tx.scroll_to_bottom_instant("chat"));
            for _ in 0..60 { rt.frame(1. / 60.); }
            let last = rt.state.keys[39].clone();
            let at = |rt: &rune::Runtime<Chat>| rt.presented(&last).unwrap().0[1];
            let was = at(&rt);
            rt.update(|s, tx| { s.set((0..41).map(question).collect(), false); tx.grow_visible_tail("rows") });
            let mut places = vec![was];
            for _ in 0..90 {
                rt.frame(1. / 60.);
                if (at(&rt) - places[places.len() - 1]).abs() > 0.1 { places.push(at(&rt)); }
            }
            assert!(places.len() > 6 && was - at(&rt) > 40., "{older:?}: {places:?}");
        }
    }

    /// A message sent rises out of the message box, fading in, as the conversation glides up under it; and once the thread has it,
    /// it is the same row, not drawn again.
    #[test]
    fn a_sent_message_rises_from_the_box_and_stays_when_the_thread_has_it() {
        let size = (800., 600.);
        let run = |rises: bool| {
            let mut chat = Chat::new(Metrics::MAC, |_, _| {});
            chat.configure(size, false, 0xffffff, 14.);
            chat.set((0..40).map(question).collect(), true);
            let mut rt = rune::Runtime::new(chat, view, size, rune::Env::default());
            rt.update(|_, tx| tx.scroll_to_bottom_instant("chat"));
            for _ in 0..60 { rt.frame(1. / 60.); }
            let sending = Item { id: format!("{}x", crate::output::SENDING), ..question(40) };
            rt.update(|s, tx| {
                s.set((0..40).map(question).chain([sending.clone()]).collect(), false);
                if rises { s.sent() }
                tx.scroll_to_bottom("chat")
            });
            let key = rt.state.keys[40].clone();
            let mut places = vec![];
            for _ in 0..60 {
                rt.frame(1. / 60.);
                places.push(rt.presented(&key).unwrap().0[1]);
            }
            (rt, key, places)
        };
        let (_, _, still) = run(false);
        let (mut rt, key, places) = run(true);
        assert!(places[0] > still[0] + rt.state.rise() * 0.5, "{places:?} against {still:?}");
        assert!((places[places.len() - 1] - still[still.len() - 1]).abs() < 0.5, "lands where it would: {places:?}");
        assert!(places.windows(2).all(|w| w[1] <= w[0] + 0.5), "{places:?}");
        rt.update(|s, _| s.set((0..41).map(question).collect(), false));
        assert_eq!(rt.state.keys[40], key);
    }
    #[test]
    fn a_rail_jump_keeps_its_message_key_when_older_messages_arrive() {
        let mut chat = Chat::new(Metrics::MAC, |_, _| {});
        chat.set((10..30).map(question).collect(), true);
        // Rune targets the key, even for a row outside the viewport.
        let target = chat.keys[chat.rail.marks[2].row].clone();
        chat.set((0..30).map(question).collect(), false);
        assert_eq!(chat.keys[chat.rail.marks[12].row], target);
        chat.set((20..30).map(question).collect(), false);
        assert!(!chat.keys.contains(&target));
    }

    #[test]
    fn older_history_waits_for_the_scroll_views_next_batch() {
        let mut chat = Chat::new(Metrics::PHONE, |_, _| {});
        chat.set((40..60).map(question).collect(), true);
        let visible = chat.keys[chat.before..].to_vec();
        chat.set((20..60).map(question).collect(), false);
        assert_eq!(&chat.keys[chat.before..], &visible);
        assert_eq!(chat.rail.marks.len(), 40);
        assert!(chat.more_start(chat.before, 4.) < chat.before);
    }
    #[test]
    fn a_stream_update_preserves_other_mounts_and_invalidates_the_changed_row() {
        let mut chat = Chat::new(Metrics::MAC, |_, _| {});
        chat.set(vec![question(0), question(1)], true);
        let keys = chat.keys.clone();
        let versions = chat.revisions.clone();
        let mut next = chat.items.clone();
        next[1].gap = 22.;
        chat.set(next, false);
        assert_eq!(chat.keys, keys);
        assert_eq!(chat.revisions[0], versions[0]);
        assert_ne!(chat.revisions[1], versions[1]);
        chat.set(vec![question(0), question(0)], true);
        assert_ne!(chat.keys[0], keys[0]);
        assert_ne!(chat.keys[0], chat.keys[1]);
    }
}
