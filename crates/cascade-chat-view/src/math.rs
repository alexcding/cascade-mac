//! Maths. Synara draws it with KaTeX; here RaTeX (a Rust port of KaTeX's parser and layout, with
//! KaTeX's fonts) lays it out, and its glyph outlines are drawn as one vector image in the text's colour.
use gpui_kit::base::text::{InlineElement, InlineRenderContext, MarkdownNode, MarkdownParseContext, MarkdownPlugin, markdown_ast::Node};
use gpui_kit::*;
use ratex_types::math_style::MathStyle;
use std::{collections::HashMap, hash::{DefaultHasher, Hash as _, Hasher as _}, sync::{Arc, LazyLock, Mutex}};

/// The picture's scale and the room around it, for glyphs that reach past their boxes.
const EM: f64 = 100.;
const PAD: f64 = 20.;

/// A formula laid out, in ems.
#[derive(Clone)]
struct Formula { path: SharedString, width: f32, height: f32, depth: f32 }

#[derive(Default)]
struct Store { formulas: HashMap<(String, bool), Option<Formula>>, images: HashMap<String, Arc<[u8]>> }
static STORE: LazyLock<Mutex<Store>> = LazyLock::new(Default::default);

/// KaTeX sets maths this much larger than the text around it.
const SCALE: f32 = 1.21;

/// The image the asset source is asked for (`math/<hash>.svg`).
pub(crate) fn image(path: &str) -> Option<Vec<u8>> { STORE.lock().ok()?.images.get(path).map(|b| b.to_vec()) }

fn formula(tex: &str, display: bool) -> Option<Formula> {
    let key = (tex.to_string(), display);
    if let Some(known) = STORE.lock().ok()?.formulas.get(&key) { return known.clone(); }
    let made = ratex_parser::parse(tex).ok().map(|nodes| {
        let options = ratex_layout::LayoutOptions { style: if display { MathStyle::Display } else { MathStyle::Text }, ..Default::default() };
        let list = ratex_layout::to_display_list(&ratex_layout::layout(&nodes, &options));
        let svg = ratex_svg::render_to_svg(&list, &ratex_svg::SvgOptions { font_size: EM, padding: PAD, stroke_width: 4., embed_glyphs: true, font_dir: String::new() });
        let mut hash = DefaultHasher::new();
        key.hash(&mut hash);
        let path = format!("math/{:016x}.svg", hash.finish());
        (Formula { path: path.clone().into(), width: list.width as f32, height: list.height as f32, depth: list.depth as f32 }, path, svg)
    });
    let mut store = STORE.lock().ok()?;
    let formula = made.map(|(formula, path, svg)| { store.images.insert(path, svg.into_bytes().into()); formula });
    store.formulas.insert(key, formula.clone());
    formula
}

/// A point is added under it: rounded to pixels, a formula with nothing under its baseline would else be
/// shorter than that, and the kit draws the source instead.
fn draw(f: &Formula, em: f32, color: Hsla) -> Div {
    let pad = em * (PAD / EM) as f32;
    let (w, h) = (f.width * em, (f.height + f.depth) * em);
    div().relative().flex_shrink_0().w(px(w)).h(px(h + 1.)).child(
        svg().path(f.path.clone()).absolute().left(px(-pad)).top(px(-pad)).w(px(w + 2. * pad)).h(px(h + 2. * pad)).text_color(color))
}

/// Which dollars are maths is decided before parsing (the kit's `format/dollars.rs`).
pub(crate) struct InlineMath;
impl MarkdownPlugin for InlineMath {
    fn name(&self) -> &str { "math-inline" }
    fn parse(&self, node: &Node, cx: &MarkdownParseContext<'_>) -> Option<MarkdownNode> {
        let Node::InlineMath(math) = node else { return None };
        let source = cx.node_source(node)?.to_string();
        Some(MarkdownNode::new("math-inline", formula(&math.value, false)?).text(source.clone()).markdown(source))
    }
    fn render_inline(&self, node: &MarkdownNode, cx: &InlineRenderContext, _: &mut Window, _: &mut App) -> Option<InlineElement> {
        let f = node.data::<Formula>()?;
        let em = f32::from(cx.font_size()) * SCALE;
        Some(InlineElement::new(draw(f, em, cx.text_style().color)).with_baseline(px(f.height * em)))
    }
}

/// `$$` on lines of its own: centred, and scrolled sideways when it is wider than the message.
pub(crate) struct BlockMath { pub body: f32, pub unit: f32, pub color: Hsla }
impl MarkdownPlugin for BlockMath {
    fn is_block(&self) -> bool { true }
    fn name(&self) -> &str { "math-block" }
    fn parse(&self, node: &Node, cx: &MarkdownParseContext<'_>) -> Option<MarkdownNode> {
        let Node::Math(math) = node else { return None };
        let source = cx.node_source(node)?.to_string();
        Some(MarkdownNode::new("math-block", formula(&math.value, true)?).text(source.clone()).markdown(source))
    }
    fn render(&self, node: &MarkdownNode, _: &mut Window, _: &mut App) -> impl IntoElement {
        let f = node.data::<Formula>().cloned();
        let id = node.source_range().map_or(0, |r| r.start);
        div().id(("math", id)).w_full().overflow_x_scroll().py(px(16. * self.unit))
            .children(f.map(|f| div().flex().min_w_full().child(div().mx_auto().child(draw(&f, self.body * SCALE, self.color)))))
    }
}
