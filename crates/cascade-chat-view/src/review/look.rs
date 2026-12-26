//! GitHub's look for the Changes tab: its published colours (Primer's light and dark themes), its icons (Octicons), and its
//! buttons and menus. The kit's own parts are drawn in a second theme made of the same (`theme`), as the app's chats have the first.
use crate::{MONO, Palette};
use gpui_kit::component::diff::{DiffSheetLook, DiffTint};
use gpui_kit::component::highlighter::HighlightTheme;
use gpui_kit::component::{OtherTheme, Theme, other_theme};
use gpui_kit::prelude::FluentBuilder;
use gpui_kit::*;
use std::sync::Arc;

pub const UI: &str = ".SystemUIFont";
/// The side of a card and of the page.
pub const MARGIN: f32 = 16.;

macro_rules! octicons { ($($name:literal),* $(,)?) => { pub(crate) const OCTICONS: &[(&str, &[u8])] = &[$(($name, include_bytes!(concat!("../../icons/octicons/", $name, ".svg")))),*]; } }
octicons!("paperclip", "chevron-down", "chevron-right", "copy", "check", "unfold", "fold", "kebab-horizontal", "gear", "sidebar-expand", "sidebar-collapse", "filter", "search", "x", "x-circle-fill", "comment",
    "comment-discussion", "smiley", "pencil", "diff-added", "diff-removed", "diff-modified", "diff-renamed", "file-directory-fill", "file-directory-open-fill", "git-commit", "plus", "fold-down", "fold-up",
    "triangle-down", "no-entry", "bold", "italic", "heading", "quote", "code", "link", "list-unordered", "list-ordered", "tasklist", "reply", "trash", "alert", "file-diff", "link-external", "file-added", "file-removed", "file-moved", "versions", "sync", "eye", "mention",
    "git-pull-request", "git-pull-request-closed", "git-pull-request-draft", "git-merge", "git-branch", "tag", "person", "people", "milestone", "lock", "unlock", "cross-reference", "rocket", "repo-push", "issue-opened", "issue-closed",
    "dot-fill", "skip", "stop", "clock", "bell", "bell-slash");
pub fn oct(name: &str, size: f32, color: Hsla) -> Svg { svg().path(format!("octicons/{name}.svg")).size(px(size)).flex_shrink_0().text_color(color) }

/// `0xrrggbbaa`.
fn hex(value: u32) -> Hsla { rgba(value).into() }

#[derive(Clone, Copy)]
pub struct Hub {
    pub dark: bool, pub page: Hsla, pub ground: Hsla, pub line: Hsla, pub line_soft: Hsla, pub fg: Hsla, pub muted: Hsla, pub accent: Hsla, pub accent_strong: Hsla, pub accent_soft: Hsla,
    pub good: Hsla, pub bad: Hsla, pub warn: Hsla, pub warn_soft: Hsla, pub done: Hsla, pub primary: Hsla, pub primary_over: Hsla, pub control: Hsla, pub control_over: Hsla, pub panel: Hsla, pub panel_line: Hsla,
    pub hover: Hsla, pub added: DiffTint, pub removed: DiffTint, pub hunk: Hsla, pub hunk_number: Hsla,
}
impl Hub {
    pub fn new(dark: bool) -> Self {
        let tint = |line, number, word| DiffTint { line: hex(line), number: hex(number), word: hex(word) };
        if dark {
            Self { dark, page: hex(0x0d1117ff), ground: hex(0x151b23ff), line: hex(0x3d444dff), line_soft: hex(0x3d444db3), fg: hex(0xf0f6fcff), muted: hex(0x9198a1ff), accent: hex(0x4493f8ff),
                accent_strong: hex(0x1f6febff), accent_soft: hex(0x388bfd1a), good: hex(0x3fb950ff), bad: hex(0xf85149ff), warn: hex(0xd29922ff), warn_soft: hex(0xbb800926), done: hex(0xab7df8ff),
                primary: hex(0x238636ff), primary_over: hex(0x29903bff), control: hex(0x212830ff), control_over: hex(0x262c36ff), panel: hex(0x010409ff), panel_line: hex(0x3d444db3), hover: hex(0x656c7633),
                added: tint(0x2ea04326, 0x3fb9504d, 0x2ea04366), removed: tint(0xf851491a, 0xf851494d, 0xf8514966), hunk: hex(0x388bfd1a), hunk_number: hex(0x0c2d6bff) }
        } else {
            Self { dark, page: hex(0xffffffff), ground: hex(0xf6f8faff), line: hex(0xd1d9e0ff), line_soft: hex(0xd1d9e0b3), fg: hex(0x1f2328ff), muted: hex(0x59636eff), accent: hex(0x0969daff),
                accent_strong: hex(0x0969daff), accent_soft: hex(0xddf4ffff), good: hex(0x1a7f37ff), bad: hex(0xd1242fff), warn: hex(0x9a6700ff), warn_soft: hex(0xfff8c5ff), done: hex(0x8250dfff),
                primary: hex(0x1f883dff), primary_over: hex(0x1c8139ff), control: hex(0xf6f8faff), control_over: hex(0xeff2f5ff), panel: hex(0xffffffff), panel_line: hex(0xd1d9e080), hover: hex(0x818b981f),
                added: tint(0xdafbe1ff, 0xaceebbff, 0xaceebbff), removed: tint(0xffebe9ff, 0xffcecbff, 0xffcecbff), hunk: hex(0xddf4ffff), hunk_number: hex(0xb6e3ffff) }
        }
    }
    /// The Markdown's colours.
    pub fn palette(&self) -> Palette {
        Palette { surface: self.page, fg: self.fg, muted: self.muted, border: self.line_soft, line: self.line, info: self.accent, success: self.good, warning: self.warn, destructive: self.bad, merged: self.done,
            code: self.ground, chip: self.hover, block: self.ground, bubble: self.ground, hover: self.hover, dark: self.dark }
    }
    pub fn sheet(&self, compact: bool) -> DiffSheetLook {
        DiffSheetLook { margin: px(MARGIN), row_height: px(if compact { 20. } else { 24. }), gutter: px(40.), inset: px(24.), border: self.line, background: self.page, added: self.added, removed: self.removed,
            empty: self.ground, number: self.muted, number_hover: self.fg, marker: self.fg, selected: self.warn_soft, selected_edge: self.accent_strong, button: self.accent_strong }
    }
    pub fn syntax(&self) -> Arc<HighlightTheme> {
        let [comment, constant, entity, tag, keyword, string, regex, heading, plain] = if self.dark {
            ["#9198a1", "#79c0ff", "#d2a8ff", "#7ee787", "#ff7b72", "#a5d6ff", "#7ee787", "#1f6feb", "#f0f6fc"]
        } else {
            ["#59636e", "#0550ae", "#6639ba", "#0550ae", "#cf222e", "#0a3069", "#116329", "#0550ae", "#1f2328"]
        };
        let mut syntax = serde_json::Map::new();
        for (color, names) in [
            (comment, &["comment", "comment_doc"][..]), (constant, &["number", "boolean", "constant", "variable.special", "attribute", "property", "string.special.symbol", "operator"][..]),
            (entity, &["function", "constructor"][..]), (tag, &["tag", "label"][..]), (keyword, &["keyword", "preproc"][..]), (string, &["string", "link_uri", "link_text"][..]),
            (regex, &["string.regex", "string.escape", "string.special"][..]), (heading, &["title"][..]),
            (plain, &["type", "enum", "variant", "variable", "punctuation", "punctuation.bracket", "punctuation.delimiter", "punctuation.special", "embedded", "primary", "text.literal", "hint"][..]),
        ] { for name in names { syntax.insert((*name).into(), serde_json::json!({ "color": color })); } }
        Arc::new(serde_json::from_value(serde_json::json!({ "name": "github", "appearance": if self.dark { "dark" } else { "light" }, "style": { "syntax": syntax } })).unwrap())
    }
    /// The kit's theme in these colours.
    pub fn theme(&self, cx: &mut App) {
        let mut t = Theme::global(cx).clone();
        t.highlight_theme = self.syntax();
        t.mono_font_family = MONO.into();
        t.mono_font_size = px(12.);
        t.font_size = px(14.);
        t.radius = px(6.);
        let c = &mut t.colors;
        (c.foreground, c.background, c.border, c.muted, c.muted_foreground) = (self.fg, self.page, self.line, self.ground, self.muted);
        (c.success, c.danger, c.list_hover, c.accent, c.accent_foreground, c.secondary_foreground) = (self.good, self.bad, self.hover, self.hover, self.fg, self.muted);
        c.selection = self.accent_strong.opacity(0.25);
        c.caret = self.fg;
        c.input = self.line;
        c.ring = self.accent_strong;
        cx.set_global(OtherTheme(t));
    }
}

/// An id that the tests find an element by too.
pub trait Called: InteractiveElement + Sized {
    fn called(self, id: impl Into<ElementId>) -> Stateful<Self> { let id = id.into(); let name = id.clone(); self.debug_selector(move || name.to_string()).id(id) }
}
impl Called for Div {}
#[derive(Clone, Copy, PartialEq)]
pub enum Kind { Plain, Primary, Quiet, Danger }
/// A button of GitHub's; `small` is 28 points high, else 32. One that is off is drawn faint, and hears nothing.
pub fn button(h: &Hub, id: impl Into<ElementId>, label: impl IntoElement, kind: Kind, small: bool, off: bool) -> Stateful<Div> {
    let (bg, over, fg, line) = match kind {
        Kind::Plain => (h.control, h.control_over, h.fg, h.line), Kind::Danger => (h.control, h.control_over, h.bad, h.line),
        Kind::Primary => (h.primary, h.primary_over, white(), h.primary_over), Kind::Quiet => (transparent_black(), h.hover, h.muted, transparent_black()),
    };
    div().called(id).flex().flex_shrink_0().items_center().justify_center().gap(px(6.)).h(px(if small { 28. } else { 32. })).px(px(if small { 8. } else { 12. })).rounded(px(6.)).border_1().border_color(line).bg(bg)
        .text_color(fg).text_size(px(if small { 12. } else { 14. })).font_weight(FontWeight::MEDIUM).whitespace_nowrap().child(label)
        .map(|d| if off { d.opacity(0.5).cursor_not_allowed() } else { d.cursor_pointer().hover(move |s| s.bg(over)) })
}
pub fn icon_button(h: &Hub, id: impl Into<ElementId>, name: &str, size: f32) -> Stateful<Div> {
    let over = h.hover;
    div().called(id).flex().flex_shrink_0().items_center().justify_center().size(px(size)).rounded(px(6.)).cursor_pointer().hover(move |s| s.bg(over)).child(oct(name, 16., h.muted))
}
/// A panel that floats at a corner of what it stands in, over everything, until something else is pressed.
pub fn popup(h: &Hub, corner: Anchor, width: f32, content: impl IntoElement, shut: impl Fn(&mut Window, &mut App) + 'static) -> Deferred {
    let panel = div().called("popup").occlude().w(px(width)).max_h(px(560.)).overflow_y_scroll().rounded(px(12.)).border_1().border_color(h.panel_line).bg(h.panel).shadow_lg().text_color(h.fg).text_size(px(14.)).line_height(px(20.))
        .font_family(UI).font_weight(FontWeight::NORMAL).cursor_default().whitespace_normal().on_mouse_down_out(move |_, w, cx| shut(w, cx)).on_mouse_down(MouseButton::Left, |_, _, cx| cx.stop_propagation()).child(content);
    deferred(anchored().anchor(corner).snap_to_window_with_margin(px(8.)).child(other_theme(panel))).with_priority(2)
}
/// Where a popup of the element it is in hangs: under it, from its left or right edge.
pub fn hung(right: bool, popup: Deferred) -> Div { div().absolute().bottom(px(-4.)).when(right, |d| d.right_0()).when(!right, |d| d.left_0()).size_0().child(popup) }
pub fn item(h: &Hub, id: impl Into<ElementId>, lead: Option<AnyElement>, label: impl IntoElement, off: bool) -> Stateful<Div> {
    let over = h.hover;
    div().called(id).flex().items_center().gap(px(8.)).min_h(px(32.)).mx(px(8.)).px(px(8.)).py(px(6.)).rounded(px(6.)).children(lead).child(div().flex_1().min_w_0().child(label))
        .map(|d| if off { d.text_color(h.muted).opacity(0.7).cursor_not_allowed() } else { d.cursor_pointer().hover(move |s| s.bg(over)) })
}
/// The place of a tick, with or without one.
pub fn tick(h: &Hub, on: bool) -> AnyElement { div().flex_shrink_0().size(px(16.)).when(on, |d| d.child(oct("check", 16., h.fg))).into_any_element() }
pub fn checkbox(h: &Hub, on: bool) -> AnyElement {
    div().flex_shrink_0().size(px(13.)).rounded(px(3.)).border_1().flex().items_center().justify_center()
        .map(|d| if on { d.bg(h.accent_strong).border_color(h.accent_strong).child(oct("check", 11., white())) } else { d.bg(h.page).border_color(h.muted.opacity(0.7)) }).into_any_element()
}
pub fn rule(h: &Hub) -> Div { div().h(px(1.)).my(px(8.)).w_full().bg(h.line_soft) }
pub fn heading(h: &Hub, text: &'static str) -> Div { div().px(px(16.)).py(px(6.)).text_size(px(12.)).font_weight(FontWeight::SEMIBOLD).text_color(h.muted).child(text) }
pub fn count(h: &Hub, n: usize) -> Div { div().flex_shrink_0().px(px(6.)).min_w(px(20.)).h(px(18.)).flex().items_center().justify_center().rounded_full().bg(h.hover).text_size(px(12.)).font_weight(FontWeight::MEDIUM).text_color(h.fg).child(n.to_string()) }
