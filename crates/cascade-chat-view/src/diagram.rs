//! A ```mermaid fence as a diagram, in Synara's frame (`components/MermaidDiagram.tsx`, `MermaidDiagramViewer.tsx`).
//! Drawn by merman, which follows the Mermaid release Synara uses (12.4.1), ELK layout included.
use crate::{Metrics, Palette};
use gpui_kit::{prelude::FluentBuilder as _, *};
use merman::{MermaidEngine, OperationControl, ParseOptions, RenderOutput, RenderRequest, Renderer, SourcePresentationConfig, SvgRequest, svg::SvgRenderOptions};
use std::{collections::HashMap, sync::{Arc, LazyLock}};
use usvg::fontdb;

/// Synara's `MAX_MERMAID_DIAGRAM_LENGTH`.
const LONGEST: usize = 50_000;
const ZOOM: [f32; 8] = [0.5, 0.75, 1., 1.25, 1.5, 2., 2.5, 3.];
/// The system's font, as `outlined` knows it.
const FONT: &str = "sans-serif";
/// How much finer than its size a picture is drawn, over the two pixels to a point GPUI gives one.
const FINER: f32 = 1.5;

#[derive(Clone)]
struct Picture { image: Arc<Image>, width: f32, height: f32 }
/// What was drawn, by its code, theme and text size; `None` for one that could not be, which stays code.
#[derive(Default)]
struct Drawn(HashMap<(SharedString, bool, u32), Option<Picture>>);
impl Global for Drawn {}
/// How far in each diagram is, and where it was dragged to.
#[derive(Default)]
struct Zoomed { of: HashMap<SharedString, (f32, Point<Pixels>)>, held: Option<(SharedString, Point<Pixels>)> }
impl Global for Zoomed {}

fn svg(code: &str, dark: bool, size: f32, layout: Option<&str>) -> Option<String> {
    let mut config = serde_json::json!({ "theme": if dark { "dark" } else { "default" }, "fontFamily": FONT, "fontSize": size, "htmlLabels": false, "flowchart": { "htmlLabels": false } });
    if let Some(layout) = layout { config["layout"] = layout.into() }
    let request = SvgRequest { options: SvgRenderOptions { diagram_id: Some("chat-diagram".into()), ..Default::default() }, ..Default::default() };
    let drawn = Renderer::parity_v12()
        .with_presentation_engine(MermaidEngine::new().with_site_config(SourcePresentationConfig::from_value(config)))
        .with_parse_options(ParseOptions::strict())
        .render(RenderRequest::svg(code, OperationControl::new(), request));
    match drawn { Ok(RenderOutput::Svg(Some(svg))) => Some(svg.svg().to_string()), _ => None }
}

/// The drawing with its words as shapes, in the system's font. GPUI would read every font on the Mac to draw them (seconds,
/// the first time), and finds none on an iPhone.
fn outlined(svg: &str) -> Option<String> {
    static FONTS: LazyLock<Arc<fontdb::Database>> = LazyLock::new(|| {
        let mut fonts = fontdb::Database::new();
        for path in ["SFNS.ttf", "Core/SFUI.ttf", "CoreUI/SFUI.ttf"] {
            if fonts.is_empty() { let _ = fonts.load_font_file(format!("/System/Library/Fonts/{path}")); }
        }
        if fonts.is_empty() { fonts.load_fonts_dir("/System/Library/Fonts") }
        named(fonts)
    });
    /// For what the system's font has no letters for, such as Chinese; read only when a diagram has some.
    static MORE: LazyLock<Arc<fontdb::Database>> = LazyLock::new(|| {
        let mut fonts = (**FONTS).clone();
        fonts.load_fonts_dir("/System/Library/Fonts");
        named(fonts)
    });
    fn named(mut fonts: fontdb::Database) -> Arc<fontdb::Database> {
        let family = fonts.faces().next().and_then(|face| face.families.first()).map(|(name, _)| name.clone());
        if let Some(family) = family { fonts.set_sans_serif_family(family) }
        Arc::new(fonts)
    }
    // Latin, Greek and Cyrillic, and the punctuation and arrows people type.
    let plain = svg.chars().all(|c| matches!(c as u32, 0..0x530 | 0x2000..0x2070 | 0x20A0..0x2300));
    let options = usvg::Options { fontdb: if plain { FONTS.clone() } else { MORE.clone() }, ..Default::default() };
    Some(usvg::Tree::from_str(svg, &options).ok()?.to_string(&usvg::WriteOptions::default()))
}

/// `size` is the text around it, which Mermaid draws some kinds with.
fn draw(code: &str, dark: bool, size: f32) -> Option<Picture> {
    if code.trim().is_empty() || code.len() > LONGEST { return None; }
    // Mermaid passes over a layout the diagram has no use for; merman refuses it.
    let svg = svg(code, dark, size, Some("elk")).or_else(|| svg(code, dark, size, None))?;
    // A picture in a diagram would be loaded from where its author says.
    if svg.contains("<image") { return None; }
    let root = &svg[..svg.find('>')?];
    let view = root.split("viewBox=\"").nth(1)?.split('"').next()?;
    let mut size = view.split_whitespace().skip(2).filter_map(|v| v.parse::<f32>().ok()).filter(|v| v.is_finite() && *v > 0.);
    let (width, height) = (size.next()?, size.next()?);
    let svg = svg.replacen("width=\"100%\"", &format!("width=\"{}\" height=\"{}\"", width * FINER, height * FINER), 1);
    let svg = outlined(&svg)?;
    Some(Picture { image: Arc::new(Image::from_bytes(ImageFormat::Svg, svg.into_bytes())), width, height })
}

pub(crate) fn is_diagram(lang: Option<&str>) -> bool { lang.is_some_and(|lang| lang.trim().eq_ignore_ascii_case("mermaid")) }

/// The diagram and its zoom, or nothing for one that is to stay code.
pub(crate) fn view(code: SharedString, p: &Palette, m: &Metrics, cx: &mut App) -> Option<AnyElement> {
    let size = m.body / m.unit;
    let key = (code.clone(), p.dark, size.to_bits());
    if !cx.default_global::<Drawn>().0.contains_key(&key) {
        let picture = draw(&code, p.dark, size);
        cx.global_mut::<Drawn>().0.insert(key.clone(), picture);
    }
    let picture = cx.global::<Drawn>().0[&key].clone()?;
    let (scale, offset) = cx.default_global::<Zoomed>().of.get(&code).copied().unwrap_or((1., Point::default()));
    let u = |v: f32| px(v * m.unit);
    let zoom = |id: &'static str, to: Option<f32>, face: AnyElement| {
        let code = code.clone();
        div().id(id).size(u(28.)).rounded(u(8.)).flex().items_center().justify_center()
            .map(|d| match to {
                Some(to) => d.hover(|s| s.bg(white().opacity(0.12))).on_click(move |_, _, cx| {
                    let zoomed = cx.global_mut::<Zoomed>();
                    if to == 1. { zoomed.of.remove(&code); } else { zoomed.of.entry(code.clone()).or_default().0 = to; }
                    cx.refresh_windows();
                }),
                None => d.opacity(0.4),
            })
            .child(face)
    };
    let light = white().opacity(0.85);
    let controls = div().flex().items_center().gap(u(2.)).rounded_full().border_1().border_color(white().opacity(0.15)).bg(black().opacity(0.6)).px(u(4.)).py(u(2.))
        .child(zoom("out", ZOOM.iter().rev().copied().find(|z| *z < scale), div().w(u(8.)).h(u(1.2)).rounded_full().bg(light).into_any_element()))
        .child(zoom("reset", Some(1.), div().text_size(u(11.)).text_color(white().opacity(0.8)).child(format!("{}%", (scale * 100.).round())).into_any_element()).w(u(44.)))
        .child(zoom("in", ZOOM.iter().copied().find(|z| *z > scale), svg_icon("plus-medium", u(12.), light)));
    let (width, height) = (picture.width * m.unit, picture.height * m.unit);
    // As wide as it is, or as the block; the height follows, and stays when it is zoomed.
    let canvas = Canvas { code: code.clone(), image: picture.image, width, height, scale, offset, drags: scale > 1. && !m.touch };
    Some(div().w_full().p(u(12.)).child(div().flex().justify_end().mb(u(8.)).child(controls)).child(canvas).into_any_element())
}

fn svg_icon(name: &str, size: Pixels, color: Hsla) -> AnyElement { gpui_kit::svg().path(format!("synara/{name}.svg")).size(size).text_color(color).into_any_element() }

#[derive(IntoElement)]
struct Canvas { code: SharedString, image: Arc<Image>, width: f32, height: f32, scale: f32, offset: Point<Pixels>, drags: bool }
impl RenderOnce for Canvas {
    fn render(self, _: &mut Window, _: &mut App) -> impl IntoElement {
        let Self { code, image, width, height, scale, offset, drags } = self;
        let (grown, moved) = (scale, code.clone());
        // Percentages of a box with the picture's own shape, so it is centred at any width.
        let picture = img(image).absolute().w(relative(scale)).h(relative(scale)).left(relative((1. - scale) / 2.)).top(relative((1. - scale) / 2.)).ml(offset.x).mt(offset.y);
        let shape = div().relative().w_full().max_w(px(width)).aspect_ratio(width / height).child(picture);
        div().id("canvas").w_full().overflow_hidden().flex().justify_center().child(shape)
            .when(drags, |d| d.cursor_grab()
                .on_mouse_down(MouseButton::Left, move |e, _, cx| { cx.global_mut::<Zoomed>().held = Some((code.clone(), e.position)); cx.stop_propagation(); })
                .on_mouse_up(MouseButton::Left, |_, _, cx| cx.global_mut::<Zoomed>().held = None)
                .on_mouse_up_out(MouseButton::Left, |_, _, cx| cx.global_mut::<Zoomed>().held = None)
                .on_mouse_move(move |e, _, cx| {
                    let zoomed = cx.global_mut::<Zoomed>();
                    let Some((held, from)) = zoomed.held.clone().filter(|(held, _)| *held == moved) else { return };
                    let far = |size: f32| px(size * (grown - 1.) / 2.);
                    if let Some((_, offset)) = zoomed.of.get_mut(&held) {
                        offset.x = (offset.x + e.position.x - from.x).clamp(-far(width), far(width));
                        offset.y = (offset.y + e.position.y - from.y).clamp(-far(height), far(height));
                    }
                    zoomed.held = Some((held, e.position));
                    cx.refresh_windows();
                }))
    }
}

#[cfg(test)]
mod tests {
    use super::{draw, outlined, svg};
    #[test]
    fn draws_the_common_ones_and_leaves_the_rest_as_code() {
        for code in ["flowchart TD\n A[One] --> B{Two}\n B -- yes --> C", "sequenceDiagram\n A->>B: Hello", "stateDiagram-v2\n [*] --> Idle", "classDiagram\n A <|-- B",
            "erDiagram\n A ||--o{ B : has", "gantt\n title T\n section S\n One :a1, 2026-01-01, 3d", "pie\n \"a\" : 1\n \"b\" : 2", "gitGraph\n commit\n branch b\n commit", "mindmap\n  root\n    one"] {
            for dark in [false, true] { assert!(draw(code, dark, 13.).is_some_and(|p| p.width > 10. && p.height > 10.), "{code}"); }
        }
        let words = |code: &str| outlined(&svg(code, false, 13., None).unwrap()).unwrap();
        // Words are shapes: more of them, more shapes, and none is left as text.
        let (few, many, chinese) = (words("flowchart TD\n A[x]"), words("flowchart TD\n A[xoxoxoxoxoxo]"), words("flowchart TD\n A[\u{4f60}\u{597d}]"));
        assert!(!many.contains("<text") && many.len() > few.len() + 500 && chinese.len() > few.len());
        for code in ["", "flowchart TD\n A[", "no such thing", "flowchart TD\n A@{ img: \"https://a.b/c.png\", label: \"x\" }"] { assert!(draw(code, false, 13.).is_none(), "{code}"); }
    }
}
