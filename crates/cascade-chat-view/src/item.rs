//! What a chat is made of, each thing in a row of its own: here is how each looks. `output.rs` makes them from a thread, as
//! Alma lays out an agent's work; the Mac's page gives its own as JSON (`macos/web/chat/src/transcriptItems.ts`).
//! Sizes are Synara's CSS pixels, scaled as everything is (`Metrics::unit`).
use crate::{Metrics, Palette, markdown::{MONO, copy_button, icon}};
use gpui_kit::{prelude::FluentBuilder as _, *};
use serde::Deserialize;
use std::{ops::Range, rc::Rc};

#[derive(Clone, Debug, PartialEq, Deserialize)]
pub struct Item {
    pub id: String,
    /// The room under it.
    #[serde(default)]
    pub gap: f32,
    #[serde(flatten)]
    pub kind: Kind,
}

#[derive(Clone, Debug, PartialEq, Deserialize)]
#[serde(tag = "kind", rename_all = "lowercase")]
pub enum Kind {
    /// What the person sent; `extras` is how much more went with it that has no picture here.
    User { text: String, #[serde(default)] files: Vec<String>, #[serde(default)] extras: usize, copy: Option<String>, time: Option<String> },
    /// The agent's words; `live` while it writes them, `muted` when it said them on the way.
    Text { text: String, #[serde(default)] live: bool, #[serde(default)] muted: bool, #[serde(default)] inset: u8 },
    /// A tool call, or a run of them.
    Line {
        parts: Vec<Part>, icon: Option<String>, #[serde(default)] inset: u8, toggle: Option<String>, #[serde(default)] open: bool, #[serde(default)] chevron: bool,
        #[serde(default)] shimmer: bool, #[serde(default)] added: u32, #[serde(default)] removed: u32, #[serde(skip)] state: State,
    },
    /// What the agent thought, under its line.
    Thought { text: String, #[serde(default)] inset: u8 },
    /// The conversation's last line while the agent works; with `since` it counts from then and has the sheen.
    Working { text: String, since: Option<f64> },
    /// Over a turn: how long it worked. `since` is when it began, in milliseconds, while it still does.
    Header { text: String, since: Option<f64>, toggle: Option<String>, #[serde(default)] open: bool, #[serde(default)] rule: bool },
    Rule,
    Divider { text: String },
    Banner { title: String, text: String },
    /// What a tool call was given or gave back.
    Detail { title: Option<String>, text: String, note: Option<String>, #[serde(default)] failed: bool, #[serde(default)] inset: u8 },
    /// The files a turn changed. With `review`, the app shows the changes: `[what it says, the key told]`, and a file's is `key:path`.
    Files { title: String, #[serde(default)] added: u32, #[serde(default)] removed: u32, files: Vec<File>, more: Option<String>, toggle: Option<String>, review: Option<[String; 2]> },
    Plan { text: String },
    Note { text: String },
    /// Under a finished reply.
    Foot { copy: Option<String>, time: Option<String>, worked: Option<String>, #[serde(skip)] changed: Option<Changed> },
}
#[derive(Clone, Debug, PartialEq, Deserialize)]
pub struct Part { pub text: String, #[serde(default)] pub failed: bool, #[serde(default)] pub strong: bool, #[serde(default)] pub faint: bool }
impl Part { pub fn of(text: impl Into<String>) -> Self { Self { text: text.into(), failed: false, strong: false, faint: false } } }
/// How a tool call stands, at its line's end.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum State { #[default] None, Runs, Done, Failed }
/// What a turn changed; with `review` a press shows it, told as that key.
#[derive(Clone, Debug, PartialEq)]
pub struct Changed { pub files: u32, pub added: u32, pub removed: u32, pub review: Option<String> }
#[derive(Clone, Debug, PartialEq, Deserialize)]
pub struct File { pub path: String, #[serde(default)] pub added: u32, #[serde(default)] pub removed: u32 }

/// What the reader did that is the app's to answer.
#[derive(Clone, Debug, PartialEq)]
pub enum Act { Toggle(String), Link(String), Copied }
/// Who hears of it. Without one, links open and nothing toggles.
pub struct Acts(pub Rc<dyn Fn(Act)>);
impl Global for Acts {}
pub(crate) fn act(what: Act, cx: &App) { if let Some(acts) = cx.try_global::<Acts>() { (acts.0.clone())(what) } }

impl Item {
    /// The items of a JSON list. One this does not know shows nothing and keeps its place, as what comes later is told by it.
    pub fn list(json: &str) -> Vec<Item> {
        let all: Vec<serde_json::Value> = serde_json::from_str(json).unwrap_or_default();
        all.into_iter().map(|v| {
            let id = v["id"].as_str().unwrap_or_default().to_string();
            serde_json::from_value(v).unwrap_or(Item { id, gap: 0., kind: Kind::Note { text: String::new() } })
        }).collect()
    }
    /// Its Markdown, for the kinds that are.
    pub fn markdown(&self) -> Option<&str> {
        match &self.kind { Kind::User { text, .. } | Kind::Text { text, .. } | Kind::Plan { text } => Some(text), _ => None }
    }
    pub fn is_user(&self) -> bool { matches!(self.kind, Kind::User { .. }) }
    pub(crate) fn live(&self) -> bool { matches!(self.kind, Kind::Text { live: true, .. }) }
    /// It moves by itself: a clock, or a sheen.
    pub(crate) fn ticks(&self) -> Option<Tick> {
        match self.kind { Kind::Line { shimmer: true, .. } | Kind::Line { state: State::Runs, .. } | Kind::Working { since: Some(_), .. } => Some(Tick::Sheen), Kind::Header { since: Some(_), .. } => Some(Tick::Clock), _ => None }
    }
}
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub(crate) enum Tick { Clock, Sheen }

/// Synara's `formatClockDuration`.
pub fn clock(ms: f64) -> String {
    let s = (ms.max(0.) / 1000.) as u64;
    let two = |a: u64, x: &str, b: u64, y: &str| if b > 0 { format!("{a}{x} {b}{y}") } else { format!("{a}{x}") };
    match s {
        0..60 => format!("{s}s"),
        60..3_600 => two(s / 60, "m", s % 60, "s"),
        3_600..86_400 => two(s / 3_600, "h", s % 3_600 / 60, "m"),
        _ => two(s / 86_400, "d", s % 86_400 / 3_600, "h"),
    }
}

/// Synara's `shimmer`: a band goes over the words from the left every two seconds, in 40 steps, where they are a fifth as dark.
pub(crate) mod sheen {
    pub const STEPS: u32 = 40;
    pub const STEP: std::time::Duration = std::time::Duration::from_millis(50);
    /// How much of the ink is gone in the band's middle.
    pub const FADE: f32 = 0.8;
    /// Where the band's middle is at `step`, and how far it goes to each side of it (8 letters), as parts of the width of `letters`.
    pub fn band(letters: usize, step: u32) -> (f32, f32) {
        let (n, spread) = (letters.max(1) as f32, 8.);
        ((-spread + (n + 2. * spread) * step as f32 / STEPS as f32) / n, spread / n)
    }
}

/// What a row is drawn with.
pub(crate) struct Look<'a> { pub p: &'a Palette, pub m: &'a Metrics, pub step: Option<u32>, pub now: f64 }
impl Look<'_> {
    fn u(&self, v: f32) -> Pixels { px(v * self.m.unit) }
    /// Synara's tertiary text.
    fn dim(&self) -> Hsla { self.p.muted.opacity(0.8) }
    /// `color` as it looks on the page. GPUI lays a highlight's colour over the text's own, so a see-through one never makes it fainter.
    fn solid(&self, color: Hsla) -> Hsla { Hsla { a: 1., ..self.p.surface.blend(color) } }
    fn small(&self) -> Pixels { px(self.m.body - self.m.unit) }
    /// A line of a list, not of prose: `leading-5`.
    fn tight(&self) -> Pixels { px((self.m.body * 1.45).round()) }
    fn icon(&self, name: &str, size: f32, color: Hsla) -> Svg { icon(name, self.u(size), color) }
    fn counts(&self, added: u32, removed: u32) -> Option<Div> {
        (added + removed > 0).then(|| div().flex().flex_shrink_0().gap(self.u(4.)).child(div().text_color(self.p.success).child(format!("+{added}"))).child(div().text_color(self.p.destructive).child(format!("-{removed}"))))
    }
    /// The room at the left of what a run of tool calls holds.
    fn inset(&self, inset: u8) -> Pixels { self.u(20. * inset as f32) }
    fn press(&self, id: &str, key: &Option<String>, row: Div) -> Stateful<Div> {
        let row = row.id(SharedString::from(format!("press:{id}")));
        match key.clone() {
            Some(key) => { let fg = self.p.fg; row.cursor_pointer().hover(move |s| s.text_color(fg)).on_click(move |_, _, cx| act(Act::Toggle(key.clone()), cx)) }
            None => row,
        }
    }
    /// The sheen is the page's own colour laid over the words, not a colour for each letter: letters of two colours are
    /// set apart from each other without their kerning, and a word moved as the band went over it.
    fn words(&self, parts: &[Part], sheen: Option<u32>) -> Div {
        let text: String = parts.iter().map(|p| p.text.as_str()).collect();
        let mut marks: Vec<(Range<usize>, HighlightStyle)> = vec![];
        let line = div().relative().overflow_hidden();
        if let Some(step) = sheen {
            let (middle, spread) = sheen::band(text.chars().count(), step);
            let (none, most) = (self.p.surface.opacity(0.), self.p.surface.opacity(sheen::FADE));
            let half = |at: f32, from: Hsla, to: Hsla| div().absolute().top_0().bottom_0().left(relative(at)).w(relative(spread)).bg(linear_gradient(90., linear_color_stop(from, 0.), linear_color_stop(to, 1.)));
            return line.child(text).child(half(middle - spread, none, most)).child(half(middle, most, none));
        }
        let mut at = 0;
        for p in parts {
            let color = if p.failed { Some(self.p.destructive) } else if p.strong { Some(self.p.fg.opacity(0.85)) } else if p.faint { Some(self.p.muted.opacity(0.55)) } else { None };
            let color = color.map(|c| self.solid(c));
            if color.is_some() { marks.push((at..at + p.text.len(), HighlightStyle { color, font_weight: p.strong.then_some(FontWeight::MEDIUM), ..Default::default() })) }
            at += p.text.len();
        }
        line.child(StyledText::new(text).with_highlights(marks))
    }

    /// Under a finished turn, as Alma's: how long it worked, when it ended, its copy button, and at the end what it changed.
    pub fn end(&self, item: &Item, cx: &App) -> Stateful<Div> {
        let Kind::Foot { copy, time, worked, changed } = &item.kind else { return div().id("end") };
        let dim = |text: String| div().flex_shrink_0().text_size(self.small()).text_color(self.dim()).child(text);
        let worked = worked.clone().map(|w| dim(if time.is_some() { format!("· Worked for {w}") } else { format!("Worked for {w}") }));
        let changed = changed.as_ref().map(|c| {
            let row = div().ml_auto().flex().flex_shrink_0().gap(self.u(6.)).text_size(self.small()).text_color(self.dim())
                .child(if c.files == 1 { "1 file".to_string() } else { format!("{} files", c.files) }).children(self.counts(c.added, c.removed));
            self.press(&format!("{}:changed", item.id), &c.review, row)
        });
        self.foot(&item.id, copy, time, false, cx).w_full().children(worked).children(changed)
    }

    /// Under a message: Synara's copy button and its time.
    pub fn foot(&self, id: &str, copy: &Option<String>, time: &Option<String>, right: bool, cx: &App) -> Stateful<Div> {
        let copy = copy.clone().filter(|c| !c.is_empty()).map(|c| div().ml(self.u(if right { 0. } else { -8. })).child(copy_button("copy", c.into(), self.p, cx)));
        let time = time.clone().map(|t| div().text_size(self.small()).text_color(self.dim()).child(t));
        let row = div().id(SharedString::from(format!("foot:{id}"))).h(self.u(if self.m.touch { 33. } else { 23. })).flex().items_center().gap(self.u(4.));
        if right { row.justify_end().children(time).children(copy) } else { row.children(copy).children(time) }
    }
    /// What went with the person's words, over their bubble.
    pub fn files_sent(&self, files: &[String], extras: usize) -> Option<Div> {
        let more = (extras > 0).then(|| if extras == 1 { "1 more attachment".to_string() } else { format!("{extras} more attachments") });
        (!files.is_empty() || more.is_some()).then(|| div().flex().flex_wrap().justify_end().gap(self.u(6.)).pb(self.u(6.)).children(files.iter().cloned().chain(more).map(|name| {
            div().flex().items_center().gap(self.u(6.)).max_w_full().px(self.u(10.)).py(self.u(6.)).rounded(self.u(10.)).border_1().border_color(self.p.border).text_size(self.small()).line_height(self.tight())
                .child(self.icon("tool-paperclip", 13., self.dim())).child(div().min_w_0().truncate().child(name))
        })))
    }

    /// Everything but Markdown.
    pub fn draw(&self, item: &Item) -> AnyElement {
        let (p, id) = (self.p, item.id.as_str());
        match &item.kind {
            Kind::Line { parts, icon, inset, toggle, open, chevron, shimmer, added, removed, state } => {
                let sheen = self.step.filter(|_| *shimmer);
                let row = div().flex().items_center().gap(self.u(6.)).py(self.u(2.)).max_w_full().text_color(self.dim()).line_height(self.tight())
                    .children(icon.as_deref().map(|name| div().size(self.u(16.)).flex().flex_shrink_0().items_center().justify_center().child(self.icon(name, if self.m.touch { 16. } else { 14. }, self.dim()))))
                    .child(div().min_w_0().truncate().child(self.words(parts, sheen)))
                    .children(self.counts(*added, *removed))
                    .children(self.standing(*state, *inset == 0))
                    .when(*chevron, |d| d.child(self.turning(*open)));
                self.within(item, *inset).flex().child(self.press(id, toggle, row)).into_any_element()
            }
            Kind::Thought { text, inset } => self.within(item, *inset).child(div().w_full().italic().text_size(self.small()).line_height(self.tight()).text_color(p.muted).child(text.clone())).into_any_element(),
            Kind::Working { text, since } => {
                let part = Part::of(match since { Some(at) => format!("{text}{}", clock(self.now - at)), None => text.clone() });
                div().w_full().flex().text_color(self.dim()).line_height(self.tight()).child(self.words(&[part], self.step.filter(|_| since.is_some()))).into_any_element()
            }
            Kind::Header { text, since, toggle, open, rule } => {
                let text = match since { Some(at) => format!("{text}{}", clock(self.now - at)), None => text.clone() };
                let row = div().flex().items_center().gap(self.u(4.)).text_color(self.dim()).line_height(self.tight()).child(div().min_w_0().truncate().child(text))
                    .when(toggle.is_some(), |d| d.child(self.turning(*open)));
                div().w_full().flex().flex_col().items_start().child(self.press(id, toggle, row)).when(*rule, |d| d.child(self.rule().mt(self.u(8.)))).into_any_element()
            }
            Kind::Rule => self.rule().into_any_element(),
            Kind::Divider { text } => div().w_full().flex().items_center().gap(self.u(16.)).py(self.u(12.)).text_size(self.small()).text_color(self.dim())
                .child(self.rule().flex_1()).child(div().min_w_0().truncate().child(text.clone())).child(self.rule().flex_1()).into_any_element(),
            Kind::Banner { title, text } => div().w_full().px(self.u(14.)).py(self.u(10.)).rounded(self.u(12.)).border_1().border_color(p.destructive.opacity(0.25)).bg(p.destructive.opacity(0.06))
                .child(div().flex().items_center().gap(self.u(6.)).font_weight(FontWeight::MEDIUM).text_color(p.destructive).child(self.icon("tool-circle-alert", 14., p.destructive)).child(title.clone()))
                .child(div().text_color(p.muted).child(text.clone())).into_any_element(),
            Kind::Detail { title, text, note, failed, inset } => self.within(item, *inset).child(
                div().w_full().overflow_hidden().rounded(self.u(10.)).bg(p.code).px(self.u(12.)).py(self.u(8.))
                    .children(title.clone().map(|t| div().pb(self.u(4.)).text_size(self.small()).line_height(self.tight()).text_color(self.dim()).child(t)))
                    .child(div().font_family(MONO).text_size(px(self.m.code - self.m.unit)).line_height(px(self.m.code * 1.5)).text_color(if *failed { p.destructive } else { p.muted }).child(text.clone()))
                    .children(note.clone().map(|t| div().pt(self.u(4.)).text_size(self.small()).text_color(self.dim()).child(t))),
            ).into_any_element(),
            Kind::Files { title, added, removed, files, more, toggle, review } => {
                let row = |d: Div| d.flex().items_center().gap(self.u(8.)).px(self.u(10.)).py(self.u(6.)).line_height(self.tight());
                div().w_full().overflow_hidden().rounded(self.u(12.)).border_1().border_color(p.border)
                    .child(div().flex().items_center().gap(self.u(10.)).px(self.u(10.)).py(self.u(8.)).border_b_1().border_color(p.border).line_height(self.tight())
                        .child(div().size(self.u(32.)).flex().flex_shrink_0().items_center().justify_center().rounded(self.u(6.)).bg(p.fg.opacity(0.04)).child(self.icon("tool-changes", 16., p.muted)))
                        .child(div().flex_1().min_w_0().child(div().truncate().font_weight(FontWeight::MEDIUM).child(title.clone())).children(self.counts(*added, *removed)))
                        .children(review.as_ref().map(|[says, key]| self.press(&format!("{id}:review"), &Some(key.clone()), div().flex_shrink_0().text_color(p.muted).child(says.clone())))))
                    .children(files.iter().map(|f| {
                        let name = f.path.rsplit('/').next().unwrap_or(&f.path).to_string();
                        let key = review.as_ref().map(|[_, key]| format!("{key}:{}", f.path));
                        self.press(&format!("{id}:{}", f.path), &key, row(div())).child(self.icon(crate::file_icon(&f.path), 14., p.muted)).child(div().flex_1().min_w_0().truncate().child(name)).children(self.counts(f.added, f.removed))
                    }))
                    .children(more.clone().map(|text| self.press(id, toggle, row(div()).child(text))))
                    .into_any_element()
            }
            Kind::Note { text } => div().w_full().text_size(self.small()).text_color(self.dim()).child(text.clone()).into_any_element(),
            _ => div().into_any_element(),
        }
    }
    /// What belongs to a run of steps stands in from it, along a line at its left that goes on to the next of them.
    fn within(&self, item: &Item, inset: u8) -> Div {
        let more = if item.gap < 10. { -item.gap } else { 0. };
        div().relative().w_full().pl(self.inset(inset)).when(inset > 0 && item.id.starts_with(crate::output::OURS), |d| {
            d.child(div().absolute().left(self.u(6.)).top_0().bottom(self.u(more)).w(self.u(2.)).bg(self.p.fg.opacity(0.1)))
        })
    }
    /// How a call stands: it runs, failed, or is done. A run of them that is done says nothing of it.
    fn standing(&self, state: State, run: bool) -> Option<Svg> {
        match state {
            State::Runs => Some(self.icon("tool-spinner", 12., self.dim()).with_transformation(Transformation::rotate(percentage(self.step.unwrap_or(0) as f32 / sheen::STEPS as f32)))),
            State::Failed => Some(self.icon("tool-circle-alert", 13., if run { self.dim() } else { self.p.destructive })),
            State::Done if !run => Some(self.icon("tool-check", 12., self.dim())),
            _ => None,
        }
    }
    fn rule(&self) -> Div { div().h(px(1.)).w_full().bg(self.p.border) }
    fn turning(&self, open: bool) -> Svg {
        self.icon("tool-chevron-right", 12., self.dim()).when(open, |s| s.with_transformation(Transformation::rotate(percentage(0.25))))
    }
}

#[cfg(test)]
mod tests {
    use super::{Item, Kind, Tick, clock, sheen};
    #[test]
    fn reads_what_the_script_writes() {
        let items = Item::list(r#"[{"id":"a","kind":"user","gap":16,"text":"hi","copy":"hi","time":"9:41"},{"id":"b","kind":"line","gap":14,"inset":0,"icon":"tool-terminal","parts":[{"text":"Ran ls"},{"text":" · failed","failed":true}],"toggle":"b","open":false},
            {"id":"c","kind":"header","gap":8,"text":"Working for ","since":1791222517343,"rule":true},{"id":"d","kind":"from-later"},{"id":"e","kind":"rule","gap":12},{"id":"f","kind":"text","gap":14,"text":"Done.","live":true}]"#);
        assert_eq!(items.iter().map(|i| i.id.as_str()).collect::<Vec<_>>(), ["a", "b", "c", "d", "e", "f"]);
        assert!(items[0].is_user() && items[5].live());
        assert!(matches!(&items[3].kind, Kind::Note { text } if text.is_empty()) && items[3].gap == 0.);
        assert_eq!(items[2].ticks(), Some(Tick::Clock));
        assert!(matches!(&items[1].kind, Kind::Line { parts, toggle: Some(_), .. } if parts[1].failed));
    }
    #[test]
    fn tells_time_as_synara_does() {
        for (ms, text) in [(900., "0s"), (59_999., "59s"), (60_000., "1m"), (83_000., "1m 23s"), (3_600_000., "1h"), (3_720_000., "1h 2m"), (90_000_000., "1d 1h")] { assert_eq!(clock(ms), text) }
    }
    #[test]
    fn the_sheen_passes_from_end_to_end() {
        let (first, spread) = sheen::band(10, 0);
        let (last, _) = sheen::band(10, sheen::STEPS);
        assert!((first + spread).abs() < 1e-4 && (last - spread - 1.).abs() < 1e-4, "off both ends: {first} {last}");
        assert!((sheen::band(10, sheen::STEPS / 2).0 - 0.5).abs() < 1e-4);
    }
}
