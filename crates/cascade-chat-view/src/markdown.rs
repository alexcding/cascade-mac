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
        if let Some(name) = path.strip_prefix("octicons/").and_then(|p| p.strip_suffix(".svg")) {
            return Ok(crate::review::OCTICONS.iter().find(|(n, _)| *n == name).map(|(_, b)| Cow::Borrowed(*b)));
        }
        if path.starts_with("math/") { return Ok(crate::math::image(path).map(Cow::Owned)); }
        gpui_kit::assets::Assets.load(path)
    }
    fn list(&self, path: &str) -> Result<Vec<SharedString>> { gpui_kit::assets::Assets.list(path) }
}

#[derive(Clone, Copy)]
pub struct Palette {
    pub dark: bool, pub surface: Hsla, pub fg: Hsla, pub muted: Hsla, pub border: Hsla, pub line: Hsla, pub info: Hsla,
    pub success: Hsla, pub warning: Hsla, pub destructive: Hsla, pub merged: Hsla, pub code: Hsla, pub chip: Hsla, pub block: Hsla, pub bubble: Hsla, pub hover: Hsla,
}
fn c(r: u8, g: u8, b: u8, a: f32) -> Hsla { Rgba { r: r as f32 / 255., g: g as f32 / 255., b: b as f32 / 255., a }.into() }
impl Palette {
    pub fn new(dark: bool) -> Self {
        if dark {
            Self { dark, surface: c(30, 30, 30, 1.), fg: c(237, 237, 237, 1.), muted: c(237, 244, 255, 0.65), border: c(252, 252, 252, 0.072), line: c(255, 255, 255, 0.2),
                info: c(242, 97, 45, 1.), success: c(0, 162, 64, 1.), warning: c(245, 180, 74, 1.), destructive: c(224, 46, 42, 1.), merged: c(145, 141, 255, 1.),
                code: c(252, 252, 252, 0.026), chip: c(247, 247, 247, 0.122), block: c(255, 255, 255, 0.1), bubble: c(51, 51, 51, 0.85), hover: c(252, 252, 252, 0.06) }
        } else {
            Self { dark, surface: c(255, 255, 255, 1.), fg: c(13, 13, 13, 1.), muted: c(9, 13, 20, 0.65), border: c(13, 13, 13, 0.069), line: c(0, 0, 0, 0.15),
                info: c(199, 70, 20, 1.), success: c(0, 162, 64, 1.), warning: c(217, 119, 6, 1.), destructive: c(224, 46, 42, 1.), merged: c(97, 95, 255, 1.),
                code: c(13, 13, 13, 0.03), chip: c(11, 11, 11, 0.09), block: c(0, 0, 0, 0.05), bubble: c(233, 233, 233, 0.5), hover: c(13, 13, 13, 0.05) }
        }
    }
}

fn code_theme(dark: bool) -> Arc<HighlightTheme> {
    // ChatGPT's code colours (`--color-codex-syntax-*`), by tree-sitter's names.
    let [plain, kw, name, literal, string, comment, tag, key, gone] = if dark {
        ["#ededed", "#f8a6c8", "#b897f4", "#f1a275", "#83d197", "#b9b9b9", "#63a8f8", "#f9dc78", "#ff8583"]
    } else {
        ["#0d0d0d", "#ab4f7a", "#643cae", "#ac4f23", "#3a843f", "#4f4f4f", "#1f4e94", "#b8802b", "#ba2623"]
    };
    let mut syntax = serde_json::Map::new();
    for (color, names) in [
        (plain, &["property", "punctuation", "punctuation.bracket", "punctuation.delimiter", "punctuation.special", "embedded", "primary", "text.literal"][..]),
        (kw, &["keyword", "operator", "preproc"][..]),
        (name, &["variable", "function", "type", "constructor", "enum", "hint"][..]),
        (literal, &["number", "boolean", "constant", "variable.special", "variant"][..]),
        (string, &["string", "string.escape", "string.regex", "string.special"][..]),
        (comment, &["comment", "comment_doc"][..]),
        (tag, &["tag", "label", "string.special.symbol", "link_uri", "link_text"][..]),
        (key, &["attribute", "title"][..]),
        // What a diff takes out: no language uses this name.
        (gone, &["predictive"][..]),
    ] {
        for name in names { syntax.insert((*name).into(), serde_json::json!({ "color": color })); }
    }
    Arc::new(serde_json::from_value(serde_json::json!({ "name": "chatgpt", "appearance": if dark { "dark" } else { "light" }, "style": { "syntax": syntax } })).unwrap())
}

/// The colours the kit's own parts take from its theme.
pub fn paint(p: &Palette, cx: &mut App) {
    let p = *p;
    Theme::update(cx, |t| {
        t.highlight_theme = code_theme(p.dark);
        t.colors.foreground = p.fg;
        t.colors.background = p.surface;
        t.colors.border = p.border;
        t.colors.muted = p.block;
        t.colors.muted_foreground = p.muted;
        t.colors.success = p.success;
        t.colors.danger = p.destructive;
        t.colors.selection = c(0, 122, 255, 0.25);
        t.colors.list_hover = p.hover;
        t.colors.secondary_foreground = p.muted;
        t.colors.accent = p.hover;
        t.colors.accent_foreground = p.fg;
    });
}

pub fn install(p: &Palette, m: &Metrics, cx: &mut App) {
    let m = *m;
    Theme::update(cx, |t| {
        t.mono_font_family = MONO.into();
        t.mono_font_size = px(m.code);
        t.font_size = m.rem();
    });
    paint(p, cx);
}

/// ChatGPT's look for Markdown (`SOURCES.md`). Its margins, and how its lists, quotes and tables stand, are the kit's
/// (`text/node.rs`); sizes follow the text's, which is what a rem is here.
pub fn style(p: &Palette) -> TextViewStyle {
    let mut block = StyleRefinement::default().line_height(u(20.)).text_color(p.fg);
    block.overflow.x = Some(Overflow::Scroll);
    let mut table = StyleRefinement::default();
    table.overflow.x = Some(Overflow::Scroll);
    TextViewStyle::default()
        .with_foreground(p.fg).with_muted_foreground(p.muted).with_link(p.fg).with_link_hover(p.fg).with_border(p.line)
        .with_selection(c(0, 122, 255, 0.25)).with_code_background(p.block).with_dark(p.dark)
        .with_paragraph_gap(u(16.))
        .with_strong(HighlightStyle { font_weight: Some(FontWeight::SEMIBOLD), ..Default::default() })
        .with_inline_code(HighlightStyle { background_color: Some(p.chip), ..Default::default() })
        .with_inline_code_style(StyleRefinement::default().font_family(MONO).text_color(p.fg).bg(p.chip).rounded(u(6.)).px(u(6.)).py(u(1.)))
        .with_code_block(block).with_table(table)
        .with_table_head(StyleRefinement::default().font_weight(FontWeight::SEMIBOLD))
        .with_table_row_hover(transparent_black())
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

/// The icon before a file link's words, and the space after them.
struct Marks(&'static str);
impl MarkdownPlugin for Marks {
    fn name(&self) -> &str { self.0 }
    fn parse(&self, _: &markdown_ast::Node, _: &MarkdownParseContext<'_>) -> Option<MarkdownNode> { None }
    fn render_inline(&self, node: &MarkdownNode, cx: &InlineRenderContext, _: &mut Window, _: &mut App) -> Option<InlineElement> {
        let em = f32::from(cx.font_size());
        Some(match self.0 {
            "link-icon" => {
                let url = node.data::<String>()?;
                let path = url.split('#').next().unwrap_or(url);
                let path = path.trim_end_matches(|c: char| c.is_ascii_digit() || c == ':');
                let glyph = icon(file_icon(path), px(em), cx.text_style().color);
                InlineElement::new(div().h(px(em)).pl(px(2.)).pr(u(4.)).child(glyph)).with_baseline(px(em * 0.846))
            }
            _ => InlineElement::new(div().w(u(2.)).h(px(1.))).with_baseline(px(1.)),
        })
    }
}

fn alert(ext: MarkdownExtensions, name: &'static str, title: &'static str, color: Hsla, fg: Hsla, body: f32) -> MarkdownExtensions {
    ext.block_surface(name, move |_, _| {
        // As a quote stands, in its own colour.
        div().relative().py(u(8.)).pl(u(24.)).text_color(fg).child(div().absolute().left_0().top(u(8.)).bottom(u(8.)).w(u(4.)).rounded(u(2.)).bg(color)).child(
            div().flex().items_center().gap(px(body * 0.5)).h(px(body * 1.625)).font_weight(FontWeight::SEMIBOLD).text_color(color)
                .child(icon(&format!("md-alert-{name}"), px(body * 1.1), color)).child(title))
    })
}

/// Shows a tick for a moment after a copy, by what was copied.
#[derive(Default)]
struct Copied(Option<SharedString>);
impl Global for Copied {}
/// Calls `then` as a tick comes and goes, for a host that runs the frames.
pub fn on_copied(cx: &mut App, then: impl Fn() + 'static) { cx.observe_global::<Copied>(move |_| then()).detach() }

fn button(id: impl Into<ElementId>, name: &str, size: f32, p: &Palette, active: bool, on: impl Fn(&mut Window, &mut App) + 'static) -> impl IntoElement {
    icon_button(id, icon(name, u(size / 2.), if active { p.fg } else { p.muted }), size, p, on)
}
pub(crate) fn icon_button(id: impl Into<ElementId>, icon: Svg, size: f32, p: &Palette, on: impl Fn(&mut Window, &mut App) + 'static) -> Stateful<Div> {
    let (fg, hover) = (p.fg, p.hover);
    div().id(id).group("b").size(u(size)).flex_shrink_0().rounded_full().flex().items_center().justify_center().hover(move |s| s.bg(hover))
        .child(icon.group_hover("b", move |s| s.text_color(fg)))
        .on_click(move |_, w, cx| on(w, cx))
}
pub(crate) fn copy_button(id: &'static str, text: SharedString, size: f32, p: &Palette, cx: &App) -> impl IntoElement {
    copying(id, text, "md-copy", size, size / 2., p, cx)
}
/// The same with an icon of its own, `glyph` large.
pub(crate) fn copying(id: &'static str, text: SharedString, name: &str, size: f32, glyph: f32, p: &Palette, cx: &App) -> Stateful<Div> {
    let done = cx.try_global::<Copied>().is_some_and(|c| c.0.as_ref() == Some(&text));
    icon_button(id, icon(if done { "check" } else { name }, u(glyph), p.muted), size, p, move |_, cx| {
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

/// A fence's language as people write it.
fn language_name(name: &str) -> String {
    let known = [("js", "JavaScript"), ("javascript", "JavaScript"), ("ts", "TypeScript"), ("typescript", "TypeScript"), ("tsx", "TSX"), ("jsx", "JSX"), ("json", "JSON"), ("jsonc", "JSON"),
        ("html", "HTML"), ("css", "CSS"), ("scss", "SCSS"), ("sql", "SQL"), ("xml", "XML"), ("yaml", "YAML"), ("yml", "YAML"), ("toml", "TOML"), ("ini", "INI"), ("csv", "CSV"), ("php", "PHP"),
        ("md", "Markdown"), ("py", "Python"), ("rb", "Ruby"), ("rs", "Rust"), ("kt", "Kotlin"), ("sh", "Shell"), ("zsh", "Shell"), ("shell", "Shell"), ("bash", "Bash"), ("cpp", "C++"), ("c++", "C++"),
        ("cs", "C#"), ("csharp", "C#"), ("objc", "Objective-C"), ("latex", "LaTeX"), ("tex", "LaTeX"), ("graphql", "GraphQL")];
    let lower = name.to_lowercase();
    if let Some((_, shown)) = known.iter().find(|(key, _)| *key == lower) { return (*shown).into(); }
    let mut letters = name.chars();
    letters.next().map_or_else(String::new, |first| first.to_uppercase().chain(letters).collect())
}

fn code_header(block: &CodeBlock, diagrams: bool, p: &Palette, cx: &mut App) -> AnyElement {
    let info = fence(&block.lang().unwrap_or_default());
    let text = |s: String, color: Hsla| div().text_size(u(14.)).line_height(u(20.)).text_color(color).whitespace_nowrap().child(s);
    let title = match info.file {
        Some((name, dir, lines)) => div().flex().min_w_0().items_center().gap(u(8.)).child(icon(file_icon(&name), u(18.), p.fg))
            .child(text(name, p.fg).font_weight(FontWeight::MEDIUM).flex_shrink_0())
            .when(!dir.is_empty(), |d| d.child(text(dir, p.muted).min_w_0().text_ellipsis().overflow_hidden()))
            .children(lines.map(|l| text(l, p.muted.opacity(0.8)).pl(u(2.)).flex_shrink_0())),
        None => div().flex().min_w_0().items_center().gap(u(8.)).child(icon("code-brackets", u(18.), p.fg))
            .child(text(language_name(&info.language), p.fg).font_weight(FontWeight::MEDIUM).min_w_0().overflow_hidden()),
    };
    let key = block.wrap_key();
    // Nothing makes it beforehand: a pull request may be drawn with no chat opened yet, and this must not count on one.
    let wrapped = cx.try_global::<CodeWrap>().is_some_and(|wrap| wrap.0.contains(&key));
    div().size_full().flex().items_center().justify_between().gap(u(8.)).pl(u(20.)).pr(u(6.)).child(title)
        .child(div().flex().flex_shrink_0().items_center().gap(u(2.))
            .when(!(diagrams && diagram::is_diagram(block.lang().as_deref())), |d| d.child(button("wrap", "md-wrap", 36., p, wrapped, move |_, cx| {
                let wrap = &mut cx.default_global::<CodeWrap>().0;
                if !wrap.remove(&key) { wrap.insert(key); }
                cx.refresh_windows();
            })))
            .child(copy_button("copy", block.code(), 36., p, cx)))
        .into_any_element()
}

/// The person's own message, in the same look with no maths
/// (with no plugin to claim them, dollars stay as typed).
pub fn view_user(state: &Entity<TextViewState>, p: &Palette) -> TextView {
    let own = if p.dark { Palette { fg: white(), ..*p } } else { *p };
    // An empty line between its paragraphs, as it was typed.
    let look = style(&own).with_paragraph_gap(u(26.));
    TextView::new(state).selectable(true).style(look)
        .markdown_extensions(MarkdownExtensions::default().raw_html(false).rules(Rules::User).plugin(Marks("link-icon")).plugin(Marks("link-tail")))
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
    let mut ext = MarkdownExtensions::default().raw_html(false).rules(Rules::Agent { root: folder }).plugin(Marks("link-icon")).plugin(Marks("link-tail"))
        .plugin(crate::math::InlineMath).plugin(crate::math::BlockMath { body: m.body, unit: m.unit, color: p.fg });
    for (name, title, color) in [("note", "Note", p.info), ("tip", "Tip", p.success), ("important", "Important", p.merged), ("warning", "Warning", p.warning), ("caution", "Caution", p.destructive)] {
        ext = alert(ext, name, title, color, p.fg, m.body);
    }
    let (a, b, touch, look) = (*p, *p, m.touch, *m);
    TextView::new(state).selectable(true).style(style(p)).markdown_extensions(ext)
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
            div().when(!touch, |d| d.invisible().group_hover("md-table", |s| s.visible())).child(copy_button("copy-table", table.markdown.clone().into(), 24., &b, cx)).into_any_element()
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
