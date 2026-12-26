//! What a chat is made of, as Synara's page draws it: each thing in a row of its own. The app is given them as JSON by
//! `macos/web/chat/src/transcriptRows.ts`, which decides with Synara's own code what there is; here is how each looks.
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
        #[serde(default)] shimmer: bool, #[serde(default)] added: u32, #[serde(default)] removed: u32,
    },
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
    Foot { copy: Option<String>, time: Option<String> },
}
#[derive(Clone, Debug, PartialEq, Deserialize)]
pub struct Part { pub text: String, #[serde(default)] pub failed: bool }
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
        match self.kind { Kind::Line { shimmer: true, .. } => Some(Tick::Sheen), Kind::Header { since: Some(_), .. } => Some(Tick::Clock), _ => None }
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
    /// How much of its ink a letter `at` of the way along `letters` has, with the band at `step`.
    pub fn ink(at: usize, letters: usize, step: u32) -> f32 {
        let spread = 8.;
        let head = -spread + (letters as f32 + 2. * spread) * step as f32 / STEPS as f32;
        let near = 1. - ((at as f32 - head).abs() / spread).min(1.);
        1. - 0.8 * near
    }
}

/// What a row is drawn with.
pub(crate) struct Look<'a> { pub p: &'a Palette, pub m: &'a Metrics, pub step: Option<u32>, pub now: f64 }
impl Look<'_> {
    fn u(&self, v: f32) -> Pixels { px(v * self.m.unit) }
    /// Synara's tertiary text.
    fn dim(&self) -> Hsla { self.p.muted.opacity(0.8) }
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
    fn words(&self, parts: &[Part], sheen: Option<u32>) -> StyledText {
        let text: String = parts.iter().map(|p| p.text.as_str()).collect();
        let mut marks: Vec<(Range<usize>, HighlightStyle)> = vec![];
        if let Some(step) = sheen {
            let (dim, n) = (self.dim(), text.chars().count());
            marks.extend(text.char_indices().enumerate().map(|(i, (at, c))| (at..at + c.len_utf8(), HighlightStyle { color: Some(dim.opacity(sheen::ink(i, n, step))), ..Default::default() })));
        } else {
            let mut at = 0;
            for p in parts {
                if p.failed { marks.push((at..at + p.text.len(), HighlightStyle { color: Some(self.p.destructive), ..Default::default() })) }
                at += p.text.len();
            }
        }
        StyledText::new(text).with_highlights(marks)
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
            Kind::Line { parts, icon, inset, toggle, open, chevron, shimmer, added, removed } => {
                let sheen = self.step.filter(|_| *shimmer);
                let row = div().flex().items_center().gap(self.u(6.)).py(self.u(2.)).max_w_full().text_color(self.dim()).line_height(self.tight())
                    .children(icon.as_deref().map(|name| div().size(self.u(16.)).flex().flex_shrink_0().items_center().justify_center().child(self.icon(name, if self.m.touch { 16. } else { 14. }, self.dim()))))
                    .child(div().min_w_0().truncate().child(self.words(parts, sheen)))
                    .children(self.counts(*added, *removed))
                    .when(*chevron, |d| d.child(self.turning(*open)));
                div().w_full().pl(self.inset(*inset)).flex().child(self.press(id, toggle, row)).into_any_element()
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
            Kind::Detail { title, text, note, failed, inset } => div().w_full().pl(self.inset(*inset)).child(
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
        assert_eq!(sheen::ink(0, 10, 0), 1.);
        assert_eq!(sheen::ink(9, 10, sheen::STEPS), 1.);
        assert!((0..sheen::STEPS).any(|s| sheen::ink(5, 10, s) < 0.35));
    }
}
