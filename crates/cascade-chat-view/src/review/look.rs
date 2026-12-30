use super::*;
use rune::{Icon, icon};
#[derive(Clone, Copy)]
pub struct DiffTint {
    pub line: Color,
    pub number: Color,
    pub word: Color,
}
pub fn rgb(c: u32) -> Color {
    Color::srgb(c)
}
pub fn white() -> Color {
    Color::WHITE
}
pub fn transparent_black() -> Color {
    Color::BLACK.alpha(0.)
}
pub const UI: &str = ".SystemUIFont";
/// The side of a card and of the page.
pub const MARGIN: f32 = 16.;

macro_rules! octicons { ($($name:literal),* $(,)?) => { pub(crate) const OCTICONS: &[(&str, &[u8])] = &[$(($name, include_bytes!(concat!("../../icons/octicons/", $name, ".svg")))),*]; } }
octicons!(
    "paperclip",
    "chevron-down",
    "chevron-right",
    "copy",
    "check",
    "unfold",
    "fold",
    "kebab-horizontal",
    "gear",
    "sidebar-expand",
    "sidebar-collapse",
    "filter",
    "search",
    "x",
    "x-circle-fill",
    "comment",
    "comment-discussion",
    "smiley",
    "pencil",
    "diff-added",
    "diff-removed",
    "diff-modified",
    "diff-renamed",
    "file-directory-fill",
    "file-directory-open-fill",
    "git-commit",
    "plus",
    "fold-down",
    "fold-up",
    "triangle-down",
    "no-entry",
    "bold",
    "italic",
    "heading",
    "quote",
    "code",
    "link",
    "list-unordered",
    "list-ordered",
    "tasklist",
    "reply",
    "trash",
    "alert",
    "file-diff",
    "link-external",
    "file-added",
    "file-removed",
    "file-moved",
    "versions",
    "sync",
    "eye",
    "mention",
    "git-pull-request",
    "git-pull-request-closed",
    "git-pull-request-draft",
    "git-merge",
    "git-branch",
    "tag",
    "person",
    "people",
    "milestone",
    "lock",
    "unlock",
    "cross-reference",
    "rocket",
    "repo-push",
    "issue-opened",
    "issue-closed",
    "dot-fill",
    "skip",
    "stop",
    "clock",
    "bell",
    "bell-slash"
);

pub fn oct(name: &str, size: f32, color: Color) -> Card {
    static ALL: std::sync::OnceLock<HashMap<&str, Icon>> = std::sync::OnceLock::new();
    let icons = ALL.get_or_init(|| {
        OCTICONS.iter().filter_map(|&(name, b)| Some((name, Icon::svg(name, std::str::from_utf8(b).ok()?)))).collect()
    });
    Card::raw(icons.get(name).map_or_else(rune::el, |i| icon(i, size).color(color)))
}
fn hex(v: u32) -> Color {
    Color::srgb(v >> 8).alpha((v & 255) as f32 / 255.)
}

#[derive(Clone, Copy)]
pub struct Hub {
    pub dark: bool,
    pub page: Color,
    pub ground: Color,
    pub line: Color,
    pub line_soft: Color,
    pub fg: Color,
    pub muted: Color,
    pub accent: Color,
    pub accent_strong: Color,
    pub accent_soft: Color,
    pub good: Color,
    pub bad: Color,
    pub warn: Color,
    pub warn_soft: Color,
    pub done: Color,
    pub primary: Color,
    pub primary_over: Color,
    pub primary_line: Color,
    pub danger_over: Color,
    pub control: Color,
    pub control_over: Color,
    pub panel: Color,
    pub panel_line: Color,
    pub hover: Color,
    pub added: DiffTint,
    pub removed: DiffTint,
    pub hunk: Color,
    pub hunk_number: Color,
}
impl Hub {
    pub fn new(dark: bool) -> Self {
        let tint = |line, number, word| DiffTint { line: hex(line), number: hex(number), word: hex(word) };
        if dark {
            Self {
                dark,
                page: hex(0x0d1117ff),
                ground: hex(0x151b23ff),
                line: hex(0x3d444dff),
                line_soft: hex(0x3d444db3),
                fg: hex(0xf0f6fcff),
                muted: hex(0x9198a1ff),
                accent: hex(0x4493f8ff),
                accent_strong: hex(0x1f6febff),
                accent_soft: hex(0x388bfd1a),
                good: hex(0x3fb950ff),
                bad: hex(0xf85149ff),
                warn: hex(0xd29922ff),
                warn_soft: hex(0xbb800926),
                done: hex(0xab7df8ff),
                primary: hex(0x238636ff),
                primary_over: hex(0x29903bff),
                primary_line: hex(0xffffff1a),
                danger_over: hex(0xb62324ff),
                control: hex(0x212830ff),
                control_over: hex(0x262c36ff),
                panel: hex(0x010409ff),
                panel_line: hex(0x3d444db3),
                hover: hex(0x656c7633),
                added: tint(0x2ea04326, 0x3fb9504d, 0x2ea04366),
                removed: tint(0xf851491a, 0xf851494d, 0xf8514966),
                hunk: hex(0x388bfd1a),
                hunk_number: hex(0x0c2d6bff),
            }
        } else {
            Self {
                dark,
                page: hex(0xffffffff),
                ground: hex(0xf6f8faff),
                line: hex(0xd1d9e0ff),
                line_soft: hex(0xd1d9e0b3),
                fg: hex(0x1f2328ff),
                muted: hex(0x59636eff),
                accent: hex(0x0969daff),
                accent_strong: hex(0x0969daff),
                accent_soft: hex(0xddf4ffff),
                good: hex(0x1a7f37ff),
                bad: hex(0xd1242fff),
                warn: hex(0x9a6700ff),
                warn_soft: hex(0xfff8c5ff),
                done: hex(0x8250dfff),
                primary: hex(0x1f883dff),
                primary_over: hex(0x1c8139ff),
                primary_line: hex(0x1f232826),
                danger_over: hex(0xa40e26ff),
                control: hex(0xf6f8faff),
                control_over: hex(0xeff2f5ff),
                panel: hex(0xffffffff),
                panel_line: hex(0xd1d9e080),
                hover: hex(0x818b981f),
                added: tint(0xdafbe1ff, 0xaceebbff, 0xaceebbff),
                removed: tint(0xffebe9ff, 0xffcecbff, 0xffcecbff),
                hunk: hex(0xddf4ffff),
                hunk_number: hex(0xb6e3ffff),
            }
        }
    }
}
#[derive(Clone, Copy, PartialEq)]
pub enum Kind {
    Plain,
    Primary,
    Quiet,
    Danger,
}
/// A button of GitHub's (Primer's `Button`); `small` is 28 points high, else 32. One that is off is drawn faint, and hears nothing.
/// A danger button turns red under the pointer, as GitHub's does.
pub fn button(h: &Hub, id: impl Name, label: impl Into<Card>, kind: Kind, small: bool, off: bool) -> Card {
    let (bg, over, fg, line) = match kind {
        Kind::Plain => (h.control, h.control_over, h.fg, h.line),
        Kind::Danger => (h.control, h.danger_over, h.bad, h.line),
        Kind::Primary => (h.primary, h.primary_over, white(), h.primary_line),
        Kind::Quiet => (transparent_black(), h.hover, h.fg, transparent_black()),
    };
    let danger = kind == Kind::Danger;
    div()
        .called(id)
        .horizontal()
        .items_center()
        .justify_center()
        .gap(6.)
        .h(px(if small { 28. } else { 32. }))
        .px(px(if small { 8. } else { 12. }))
        .rounded(6.)
        .border_1()
        .border_color(line)
        .bg(bg)
        .text_color(fg)
        .text_size(px(if small { 12. } else { 14. }))
        .font_weight(500.)
        .whitespace_nowrap()
        .child(label)
        .map(|d| {
            if off {
                d.opacity(0.5).cursor_not_allowed()
            } else {
                d.cursor_pointer().hover(move |s| if danger { s.bg(over).text_color(white()) } else { s.bg(over) })
            }
        })
}
pub fn icon_button(h: &Hub, id: impl Name, name: &str, size: f32) -> Card {
    let over = h.hover;
    div()
        .called(id)
        .horizontal()
        .items_center()
        .justify_center()
        .size(px(size))
        .rounded(6.)
        .cursor_pointer()
        .hover(move |s| s.bg(over))
        .child(oct(name, 16., h.muted))
}
/// A panel that floats at a corner of what it stands in, over everything, until something else is pressed.

pub fn popup(h: &Hub, corner: Anchor, width: f32, content: Card, _close: impl Fn(&mut Review)) -> Card {
    div()
        .called("popup")
        .w(width)
        .max_h(560.)
        .overflow_y_scroll()
        .rounded(12.)
        .border_1()
        .border_color(h.panel_line)
        .bg(h.panel)
        .text_color(h.fg)
        .text_size(14.)
        .line_height(20.)
        .font_family(UI)
        .font_weight(400.)
        .child(content)
        .panel(corner)
}
/// Where a popup of the element it is in hangs: under it, from its left or right edge.
pub fn hung(right: bool, popup: Card) -> Card {
    div().absolute().bottom(-4.).when(right, |d| d.right_0()).when(!right, |d| d.left_0()).size_0().child(popup)
}
pub fn item(h: &Hub, id: impl Name, lead: Option<Card>, label: impl Into<Card>, off: bool) -> Card {
    let over = h.hover;
    div()
        .called(id)
        .horizontal()
        .items_center()
        .gap(8.)
        .min_h(32.)
        .mx(8.)
        .px(8.)
        .py(6.)
        .rounded(6.)
        .children(lead)
        .child(div().flex_1().min_w_0().child(label))
        .map(
            |d| {
                if off {
                    d.text_color(h.muted).opacity(0.7).cursor_not_allowed()
                } else {
                    d.cursor_pointer().hover(move |s| s.bg(over))
                }
            },
        )
}
/// The place of a tick, with or without one.
pub fn tick(h: &Hub, on: bool) -> Card {
    div().size(16.).when(on, |d| d.child(oct("check", 16., h.fg)))
}
pub fn checkbox(h: &Hub, on: bool) -> Card {
    div().size(13.).rounded(3.).border_1().horizontal().items_center().justify_center().map(|d| {
        if on {
            d.bg(h.accent_strong).border_color(h.accent_strong).child(oct("check", 11., white()))
        } else {
            d.bg(h.page).border_color(h.muted.alpha(0.7))
        }
    })
}
pub fn rule(h: &Hub) -> Card {
    div().h(1.).my(8.).w_full().bg(h.line_soft)
}
pub fn heading(h: &Hub, text: &'static str) -> Card {
    div().px(16.).py(6.).text_size(12.).font_weight(600.).text_color(h.muted).child(text)
}
pub fn count(h: &Hub, n: usize) -> Card {
    div()
        .px(6.)
        .min_w(20.)
        .h(18.)
        .horizontal()
        .items_center()
        .justify_center()
        .rounded_full()
        .bg(h.hover)
        .text_size(12.)
        .font_weight(500.)
        .text_color(h.fg)
        .child(n.to_string())
}
