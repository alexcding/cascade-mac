//! Synara's chat markdown (`.chat-markdown`), drawn by GPUI.
use crate::{Metrics, diagram, icons::{BY_EXT, BY_NAME, ICONS}};
use gpui_kit::base::text::{CodeBlock, CodeWrap, InlineElement, InlineRenderContext, MarkdownExtensions, MarkdownNode, MarkdownParseContext, MarkdownPlugin, Rules, TableData, TextView, TextViewState, markdown_ast};
use gpui_kit::base::TextViewStyle;
use gpui_kit::component::highlighter::HighlightTheme;
use gpui_kit::component::Theme;
use gpui_kit::{prelude::FluentBuilder as _, *};
use std::{borrow::Cow, sync::Arc};

pub const MONO: &str = "SF Mono";
/// Synara's CSS pixels, in rems so that they scale with the platform's unit.
fn u(v: f32) -> Rems { rems(v / 16.) }

pub struct Assets;
impl AssetSource for Assets {
    fn load(&self, path: &str) -> Result<Option<Cow<'static, [u8]>>> {
        if let Some(name) = path.strip_prefix("synara/").and_then(|p| p.strip_suffix(".svg")) {
            return Ok(ICONS.iter().find(|(n, _)| *n == name).map(|(_, b)| Cow::Borrowed(*b)));
        }
        if path.starts_with("math/") { return Ok(crate::math::image(path).map(Cow::Owned)); }
        gpui_kit::assets::Assets.load(path)
    }
    fn list(&self, path: &str) -> Result<Vec<SharedString>> { gpui_kit::assets::Assets.list(path) }
}

#[derive(Clone, Copy)]
pub struct Palette {
    pub dark: bool, pub surface: Hsla, pub fg: Hsla, pub muted: Hsla, pub border: Hsla, pub link: Hsla, pub info: Hsla,
    pub success: Hsla, pub warning: Hsla, pub destructive: Hsla, pub merged: Hsla, pub code: Hsla, pub bubble: Hsla, pub hover: Hsla,
}
fn c(r: u8, g: u8, b: u8, a: f32) -> Hsla { Rgba { r: r as f32 / 255., g: g as f32 / 255., b: b as f32 / 255., a }.into() }
impl Palette {
    pub fn new(dark: bool) -> Self {
        if dark {
            Self { dark, surface: c(30, 30, 30, 1.), fg: c(252, 252, 252, 1.), muted: c(237, 244, 255, 0.65), border: c(252, 252, 252, 0.072), link: c(245, 128, 86, 1.),
                info: c(242, 97, 45, 1.), success: c(0, 162, 64, 1.), warning: c(245, 180, 74, 1.), destructive: c(224, 46, 42, 1.), merged: c(145, 141, 255, 1.),
                code: c(252, 252, 252, 0.026), bubble: c(120, 118, 128, 0.16), hover: c(252, 252, 252, 0.06) }
        } else {
            Self { dark, surface: c(255, 255, 255, 1.), fg: c(13, 13, 13, 1.), muted: c(9, 13, 20, 0.65), border: c(13, 13, 13, 0.069), link: c(199, 70, 20, 1.),
                info: c(199, 70, 20, 1.), success: c(0, 162, 64, 1.), warning: c(217, 119, 6, 1.), destructive: c(224, 46, 42, 1.), merged: c(97, 95, 255, 1.),
                code: c(13, 13, 13, 0.03), bubble: c(115, 115, 125, 0.08), hover: c(13, 13, 13, 0.05) }
        }
    }
}

/// CSS letter-spacing in ems, through the text system's `TRAK`.
fn tracking(em: f32) -> FontFeatures { FontFeatures(Arc::new(vec![("TRAK".into(), (10000. + em * 10000.).round() as u32)])) }

fn github_theme(dark: bool) -> Arc<HighlightTheme> {
    // Shiki's github-light / github-dark, by tree-sitter's names.
    let [kw, func, plain, num, string, comment, tag, param] = if dark {
        ["#f97583", "#b392f0", "#e1e4e8", "#79b8ff", "#9ecbff", "#6a737d", "#85e89d", "#ffab70"]
    } else {
        ["#d73a49", "#6f42c1", "#24292e", "#005cc5", "#032f62", "#6a737d", "#22863a", "#e36209"]
    };
    let mut syntax = serde_json::Map::new();
    for (color, names) in [
        (kw, &["keyword", "operator", "preproc", "label"][..]),
        (func, &["function", "type", "constructor", "enum", "attribute", "title"][..]),
        (plain, &["variable", "property", "punctuation", "punctuation.bracket", "punctuation.delimiter", "embedded", "primary", "text.literal"][..]),
        (num, &["number", "boolean", "constant", "variable.special", "variant", "string.escape", "punctuation.special"][..]),
        (string, &["string", "string.regex", "string.special", "string.special.symbol", "link_uri"][..]),
        (comment, &["comment", "comment_doc"][..]),
        (tag, &["tag"][..]),
        (param, &["hint"][..]),
    ] {
        for name in names { syntax.insert((*name).into(), serde_json::json!({ "color": color })); }
    }
    Arc::new(serde_json::from_value(serde_json::json!({ "name": "github", "appearance": if dark { "dark" } else { "light" }, "style": { "syntax": syntax } })).unwrap())
}

pub fn install(p: &Palette, m: &Metrics, cx: &mut App) {
    let m = *m;
    let p = *p;
    Theme::update(cx, |t| {
        t.highlight_theme = github_theme(p.dark);
        t.mono_font_family = MONO.into();
        t.mono_font_size = px(m.code);
        t.font_size = m.rem();
        t.colors.foreground = p.fg;
        t.colors.background = p.surface;
    });
    if !cx.has_global::<CodeWrap>() { cx.set_global(CodeWrap::default()); }
}

pub fn style(p: &Palette, m: &Metrics) -> TextViewStyle {
    let code = StyleRefinement::default().font_family(MONO).text_size(px(m.code)).text_color(p.fg).bg(p.code).rounded(u(6.4)).px(u(5.6)).py(u(1.6));
    let mut block = StyleRefinement::default().line_height(px(m.line())).text_color(if p.dark { rgb(0xe1e4e8) } else { rgb(0x24292e) });
    block.overflow.x = Some(Overflow::Scroll);
    let mut table = StyleRefinement::default();
    table.overflow.x = Some(Overflow::Scroll);
    TextViewStyle::default()
        .with_foreground(p.fg).with_muted_foreground(p.muted).with_link(p.link).with_link_hover(p.link).with_border(p.border)
        .with_selection(c(0, 122, 255, 0.25)).with_code_background(p.code).with_dark(p.dark)
        .with_paragraph_gap(u(10.390625))
        .with_strong(HighlightStyle { font_weight: Some(FontWeight::MEDIUM), ..Default::default() })
        .with_heading(|_| StyleRefinement::default().font_weight(FontWeight::SEMIBOLD).font_features(tracking(-0.01)))
        .with_inline_code(HighlightStyle { background_color: Some(p.code), ..Default::default() })
        .with_inline_code_style(code).with_code_block(block).with_table(table)
        .with_table_head(StyleRefinement::default().text_size(px(m.body * 0.86)).font_weight(FontWeight::MEDIUM).text_color(p.muted))
        .with_table_row_hover(transparent_black())
        .with_blockquote_style(StyleRefinement::default().border_l(px(2.)).border_color(p.border).pl(u(12.8)).py(u(0.)).text_color(p.muted))
}

pub fn file_icon(path: &str) -> &'static str {
    let name = path.rsplit(['/', '\\']).next().unwrap_or(path).to_lowercase();
    if let Some((_, icon)) = BY_NAME.iter().find(|(n, _)| *n == name) { return icon; }
    let mut rest = name.as_str();
    while let Some(dot) = rest.find('.') {
        rest = &rest[dot + 1..];
        if let Some((_, icon)) = BY_EXT.iter().find(|(n, _)| *n == rest) { return icon; }
    }
    "code-brackets"
}
pub(crate) fn icon(name: &str, size: impl Into<Length> + Clone, color: Hsla) -> Svg { svg().path(format!("synara/{name}.svg")).size(size).flex_shrink_0().text_color(color) }

/// The icon before a link's words, the space after a file link, and the one before a task's words.
struct Marks(&'static str);
impl MarkdownPlugin for Marks {
    fn name(&self) -> &str { self.0 }
    fn parse(&self, _: &markdown_ast::Node, _: &MarkdownParseContext<'_>) -> Option<MarkdownNode> { None }
    fn render_inline(&self, node: &MarkdownNode, cx: &InlineRenderContext, _: &mut Window, _: &mut App) -> Option<InlineElement> {
        let em = f32::from(cx.font_size());
        Some(match self.0 {
            "link-icon" => {
                let url = node.data::<String>()?;
                let file = gpui_kit::base::text::is_file_link(url);
                let path = url.split('#').next().unwrap_or(url);
                let path = path.trim_end_matches(|c: char| c.is_ascii_digit() || c == ':');
                let name = if file { file_icon(path) } else if url.contains("github.com") { "md-github" } else { "md-globe" };
                let glyph = icon(name, px(em), cx.text_style().color);
                InlineElement::new(div().h(px(em)).pl(px(if file { 2. } else { 0. })).pr(u(4.)).child(glyph)).with_baseline(px(em * 0.846))
            }
            "link-tail" => InlineElement::new(div().w(u(2.)).h(px(1.))).with_baseline(px(1.)),
            _ => InlineElement::new(div().w(u(3.05)).h(px(1.))).with_baseline(px(1.)),
        })
    }
}

fn alert(ext: MarkdownExtensions, name: &'static str, title: &'static str, color: Hsla, fg: Hsla, body: f32) -> MarkdownExtensions {
    ext.block_surface(name, move |_, _| {
        div().border_l(px(3.)).border_color(color).pl(u(12.8)).text_color(fg).child(
            div().flex().items_center().gap(px(body * 0.5)).h(px(body * 1.625)).mb(u(10.390625)).font_weight(FontWeight::MEDIUM).text_color(color)
                .child(icon(&format!("md-alert-{name}"), px(body * 1.1), color)).child(title))
    })
}

/// Shows a tick for a moment after a copy, by what was copied.
#[derive(Default)]
struct Copied(Option<SharedString>);
impl Global for Copied {}

fn button(id: impl Into<ElementId>, name: &str, p: &Palette, active: bool, on: impl Fn(&mut Window, &mut App) + 'static) -> impl IntoElement {
    let (fg, hover) = (p.fg, p.hover);
    div().id(id).group("b").size(u(28.)).flex_shrink_0().rounded(u(8.)).flex().items_center().justify_center().hover(move |s| s.bg(hover))
        .child(icon(name, u(12.), if active { fg } else { p.muted }).group_hover("b", move |s| s.text_color(fg)))
        .on_click(move |_, w, cx| on(w, cx))
}
pub(crate) fn copy_button(id: &'static str, text: SharedString, p: &Palette, cx: &App) -> impl IntoElement {
    let done = cx.try_global::<Copied>().is_some_and(|c| c.0.as_ref() == Some(&text));
    button(id, if done { "check" } else { "md-copy" }, p, false, move |_, cx| {
        cx.write_to_clipboard(ClipboardItem::new_string(text.to_string()));
        crate::item::act(crate::Act::Copied, cx);
        cx.set_global(Copied(Some(text.clone())));
        cx.refresh_windows();
        cx.spawn(async move |cx| {
            cx.background_executor().timer(std::time::Duration::from_millis(1200)).await;
            cx.update(|cx| { cx.set_global(Copied(None)); cx.refresh_windows(); });
        }).detach();
    })
}

struct Fence { file: Option<(String, String, Option<String>)>, language: String }
fn fence(info: &str) -> Fence {
    let info = info.trim();
    let split = |path: &str, lines: Option<String>| {
        let cut = path.rfind(['/', '\\']).map_or(0, |i| i + 1);
        Fence { file: Some((path[cut..].into(), path[..cut].trim_end_matches(['/', '\\']).into(), lines)), language: String::new() }
    };
    let mut parts = info.splitn(3, ':');
    if let (Some(a), Some(b), Some(path)) = (parts.next(), parts.next(), parts.next())
        && !a.is_empty() && !b.is_empty() && a.bytes().chain(b.bytes()).all(|b| b.is_ascii_digit()) {
        return split(path, Some(if a == b { a.into() } else { format!("{a}-{b}") }));
    }
    if info.contains(['/', '\\']) { return split(info, None); }
    Fence { file: None, language: if info.is_empty() { "text".into() } else if info == "gitignore" { "ini".into() } else { info.into() } }
}

fn code_header(block: &CodeBlock, diagrams: bool, p: &Palette, cx: &mut App) -> AnyElement {
    let info = fence(&block.lang().unwrap_or_default());
    let text = |s: String, color: Hsla| div().font_family(MONO).text_size(u(11.52)).line_height(u(16.128)).text_color(color).whitespace_nowrap().child(s);
    let title = match info.file {
        Some((name, dir, lines)) => div().flex().min_w_0().items_center().gap(u(6.)).child(icon(file_icon(&name), u(13.6), p.muted))
            .child(text(name, p.fg).font_weight(FontWeight::MEDIUM).flex_shrink_0())
            .when(!dir.is_empty(), |d| d.child(text(dir, p.muted).min_w_0().text_ellipsis().overflow_hidden()))
            .children(lines.map(|l| text(l, p.muted.opacity(0.8)).pl(u(2.)).flex_shrink_0())),
        None => div().min_w_0().overflow_hidden().font_features(tracking(0.01)).child(text(info.language, p.muted)),
    };
    let key = block.wrap_key();
    let wrapped = cx.global::<CodeWrap>().0.contains(&key);
    div().size_full().flex().items_center().justify_between().gap(u(8.)).pl(u(9.6)).pr(u(6.4)).child(title)
        .child(div().flex().flex_shrink_0().items_center().gap(u(2.))
            .when(!(diagrams && diagram::is_diagram(block.lang().as_deref())), |d| d.child(button("wrap", "md-wrap", p, wrapped, move |_, cx| {
                let wrap = &mut cx.global_mut::<CodeWrap>().0;
                if !wrap.remove(&key) { wrap.insert(key); }
                cx.refresh_windows();
            })))
            .child(copy_button("copy", block.code(), p, cx)))
        .into_any_element()
}

/// The person's own message: Synara's `.chat-markdown--user`, with closer paragraphs, darker code and no maths
/// (with no plugin to claim them, dollars stay as typed).
pub fn view_user(state: &Entity<TextViewState>, p: &Palette, m: &Metrics) -> TextView {
    let code = p.fg.opacity(0.09);
    let look = style(p, m).with_paragraph_gap(u(7.2)).with_code_background(p.fg.opacity(0.07))
        .with_inline_code(HighlightStyle { background_color: Some(code), ..Default::default() })
        .with_inline_code_style(StyleRefinement::default().font_family(MONO).text_size(px(m.code)).text_color(p.fg).bg(code).rounded(u(6.4)).px(u(5.6)).py(u(1.6)));
    let own = *p;
    TextView::new(state).selectable(!m.touch).style(look)
        .markdown_extensions(MarkdownExtensions::default().raw_html(false).rules(Rules::User).plugin(Marks("link-icon")).plugin(Marks("link-tail")).plugin(Marks("task-gap")))
        .code_block_actions(move |block, _, cx| code_header(block, false, &own, cx))
}

/// Where a picture is read from: the message itself, or a file, by its full path or in the chat's folder. One on the web
/// is never fetched, as in Synara's page here, which has no network: an address an agent writes can carry words out.
fn picture(url: &str, folder: Option<&str>) -> Option<std::path::PathBuf> {
    let path = url.strip_prefix("file://").unwrap_or(url);
    if url.starts_with("//") || (path == url && url.split(['/', '?', '#']).next().is_some_and(|s| s.contains(':'))) { return None; }
    let mut bytes = Vec::with_capacity(path.len());
    let mut rest = path.as_bytes();
    while let Some((&b, tail)) = rest.split_first() {
        let hex = (b == b'%').then(|| tail.get(..2)).flatten().and_then(|h| u8::from_str_radix(std::str::from_utf8(h).ok()?, 16).ok());
        bytes.push(hex.unwrap_or(b));
        rest = if hex.is_some() { &tail[2..] } else { tail };
    }
    let path = String::from_utf8(bytes).ok()?;
    if path.starts_with('/') { Some(path.into()) } else { Some(std::path::Path::new(folder?).join(path.trim_start_matches("./"))) }
}

/// An agent's message. `folder` is where the chat works: a `[[note]]` is a file in it. While it is `live`, being written,
/// a diagram is still its code.
pub fn view(state: &Entity<TextViewState>, folder: Option<SharedString>, live: bool, p: &Palette, m: &Metrics) -> TextView {
    let near = folder.clone();
    let mut ext = MarkdownExtensions::default().raw_html(false).rules(Rules::Agent { root: folder }).plugin(Marks("link-icon")).plugin(Marks("link-tail")).plugin(Marks("task-gap"))
        .plugin(crate::math::InlineMath).plugin(crate::math::BlockMath { body: m.body, unit: m.unit, color: p.fg });
    for (name, title, color) in [("note", "Note", p.info), ("tip", "Tip", p.success), ("important", "Important", p.merged), ("warning", "Warning", p.warning), ("caution", "Caution", p.destructive)] {
        ext = alert(ext, name, title, color, p.fg, m.body);
    }
    let (a, b, touch, look) = (*p, *p, m.touch, *m);
    TextView::new(state).selectable(!m.touch).style(style(p, m)).markdown_extensions(ext)
        .image_source(move |url| {
            if url.starts_with("data:") { return url.clone().into(); }
            match picture(url, near.as_deref()) {
                Some(path) => path.into(),
                None => ImageSource::Resource(Resource::Embedded("no-picture".into())),
            }
        })
        .code_block_actions(move |block, _, cx| code_header(block, !live, &a, cx))
        .code_block_body(move |block, _, cx| (!live && diagram::is_diagram(block.lang().as_deref())).then(|| diagram::view(block.code(), &a, &look, cx)).flatten())
        .table_actions(move |table: &TableData, _, cx| {
            div().w_full().flex().justify_end().when(!touch, |d| d.invisible().group_hover("md-table", |s| s.visible())).child(copy_button("copy-table", table.markdown.clone().into(), &b, cx)).into_any_element()
        })
}

#[cfg(test)]
mod tests {
    use super::picture;
    #[test]
    fn reads_pictures_from_files_alone() {
        let at = |url| picture(url, Some("/work")).map(|p| p.display().to_string());
        assert_eq!(at("a%20b.png").as_deref(), Some("/work/a b.png"));
        assert_eq!(at("./out/a.png").as_deref(), Some("/work/out/a.png"));
        assert_eq!(at("/tmp/a.png").as_deref(), Some("/tmp/a.png"));
        assert_eq!(at("file:///tmp/a.png").as_deref(), Some("/tmp/a.png"));
        for web in ["https://a.b/c.png", "HTTP://a.b/c.png", "//a.b/c.png", "ftp:a"] { assert_eq!(at(web), None, "{web}"); }
        assert_eq!(picture("a.png", None), None);
    }
}
