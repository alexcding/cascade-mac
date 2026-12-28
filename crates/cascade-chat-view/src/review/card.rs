//! Primer cards cascade typography down to their Rune text runs. Native
//! Rune controls, markdown and virtual lists keep their own typography.
use super::*;
use rune::{Align, Cursor, ScrollSpec, Side};
use rune_kit::ScrollBar;
#[derive(Default, Clone, Copy, PartialEq)]
pub struct Point {
    pub x: f32,
    pub y: f32,
}
pub enum Anchor {
    TopLeft,
    TopRight,
}
pub trait Name {
    fn name(self) -> String;
}
impl Name for &str {
    fn name(self) -> String {
        self.into()
    }
}
impl Name for String {
    fn name(self) -> String {
        self
    }
}
impl Name for SharedString {
    fn name(self) -> String {
        self.to_string()
    }
}
impl Name for (&str, usize) {
    fn name(self) -> String {
        format!("{}-{}", self.0, self.1)
    }
}
pub fn action(f: impl Fn(&mut Review) + 'static) -> impl Fn(&mut Review) + 'static {
    f
}
#[derive(Default, Clone, Copy)]
struct Type {
    fg: Option<Color>,
    size: Option<f32>,
    lh: Option<f32>,
    weight: Option<f32>,
    mono: Option<bool>,
    truncate: bool,
    nowrap: bool,
    center: bool,
    right: bool,
    italic: bool,
    strike: bool,
}
enum Content {
    Label(String),
    Child(Card),
}
// Install callbacks once the enclosing window's state type is known.
// Plain labels and layout cards don't need any binding storage.
type Handler = Box<dyn Fn(&mut Review)>;
type Checks = Option<(Whose, String, String)>;
#[derive(Default)]
struct Bindings {
    click: Option<Handler>,
    hover: Option<Handler>,
    input: Option<(String, usize)>,
    resize: bool,
    markdown: Option<Box<(rune_kit::Markdown, Checks)>>,
}

impl Bindings {
    fn attach<S: ReviewHost>(self, mut el: El, h: &Hub) -> El {
        if let Some(f) = self.click {
            el = el.on_press(move |s: &mut S, tx: &mut Tx| {
                let p = s.review_mut();
                f(p);
                p.changed(tx)
            })
        }
        if let Some(f) = self.hover {
            el = el.on_hover(move |s: &mut S| {
                let p = s.review_mut();
                f(p);
                p.revision += 1
            })
        }
        if self.resize {
            el = if S::NATIVE_POINTER {
                el.on_drag_start(|s: &mut S, _| s.review_mut().resizing = true)
            } else {
                el.on_drag(|s: &mut S, d, tx| {
                    let p = s.review_mut();
                    if d.phase == rune::Phase::Down {
                        d.data = p.prefs.width;
                    }
                    p.prefs.width = (d.data + d.dx).clamp(200., 480.);
                    if d.phase == rune::Phase::Up {
                        p.prefer(|_| {})
                    }
                    p.changed(tx)
                })
            };
        }
        if let Some((key, lines)) = self.input {
            el = bind_field::<S>(el, key, lines)
        }
        if let Some(markdown) = self.markdown {
            let (md, ticks) = *markdown;
            let mut md = md.on_link(|s: &mut S, url| s.review_mut().follow(url));
            if let Some((kind, id, key)) = ticks {
                md = md.key(key.clone()).on_task(move |p: &mut S, _, at, on| p.review_mut().check(kind, &id, &key, at, on))
            }
            let style = rune_kit::MarkdownStyle::neutral(h.dark)
                .body_font(TextStyle::new(14., 400.).lh(21.))
                .strong_weight(600.)
                .table_header_weight(600.)
                .text(h.fg)
                .link(h.accent)
                .muted(h.muted);
            el = el.child(crate::markup::render(md, &style, h.fg, None))
        }
        el
    }
}

pub struct Card {
    bindings: Option<Box<Bindings>>,
    el: El,
    ty: Type,
    children: Vec<Content>,
    edges: [f32; 4],
    stroke: Option<Color>,
    pos: Option<[Option<f32>; 4]>,
    scroll: bool,
    disabled: bool,
    corner: Option<Anchor>,
}
pub fn div() -> Card {
    Card::raw(rune::col())
}
pub fn img(i: rune::Image) -> Card {
    let [w, h] = i.size().unwrap_or([96, 96]);
    let scale = (420. / h.max(1) as f32).min(1.);
    Card::raw(rune::el().pixels_fit(i.pixels(), rune::SurfaceFit::Fit).size(w as f32 * scale, h as f32 * scale))
}
pub fn px(v: f32) -> f32 {
    v
}
impl From<String> for Card {
    fn from(label: String) -> Self {
        let mut card = div();
        card.children.push(Content::Label(label));
        card
    }
}
impl From<&str> for Card {
    fn from(label: &str) -> Self {
        label.to_string().into()
    }
}
impl From<SharedString> for Card {
    fn from(s: SharedString) -> Self {
        s.to_string().into()
    }
}
macro_rules! el_ops {
    ($($name:ident),*)=>{$(pub fn $name(mut self)->Self{self.el=self.el.$name();self})*}
}
macro_rules! dims {
    ($($name:ident),*)=>{$(pub fn $name(mut self,value:f32)->Self{self.el=self.el.$name(value);self})*}
}
#[derive(Default)]
pub struct Hover {
    fill: Option<Color>,
    ink: Option<Color>,
    link: bool,
}
impl Hover {
    pub fn bg(mut self, c: Color) -> Self {
        self.fill = Some(c);
        self
    }
    pub fn text_color(mut self, c: Color) -> Self {
        self.ink = Some(c);
        self
    }
    pub fn underline(mut self) -> Self {
        self.link = true;
        self
    }
}
impl Card {
    pub fn raw(el: El) -> Self {
        Self {
            el,
            ty: Type::default(),
            children: vec![],
            edges: [0.; 4],
            stroke: None,
            pos: None,
            scroll: false,
            disabled: false,
            corner: None,
            bindings: None,
        }
    }
    pub fn input(mut self, key: String, lines: usize) -> Self {
        self.bindings.get_or_insert_default().input = Some((key, lines));
        self
    }
    pub fn markdown(md: rune_kit::Markdown, ticks: Checks) -> Self {
        let mut card = div().w_full();
        card.bindings.get_or_insert_default().markdown = Some(Box::new((md, ticks)));
        card
    }
    pub fn build<S: ReviewHost>(self, h: &Hub) -> El {
        self.finish::<S>(h, Type::default())
    }
    fn finish<S: ReviewHost>(mut self, h: &Hub, parent: Type) -> El {
        if let Some(bindings) = self.bindings {
            self.el = bindings.attach::<S>(self.el, h)
        }
        let t = self.ty;
        let ty = Type {
            fg: t.fg.or(parent.fg),
            size: t.size.or(parent.size),
            lh: t.lh.or(parent.lh),
            weight: t.weight.or(parent.weight),
            mono: t.mono.or(parent.mono),
            truncate: t.truncate || parent.truncate,
            nowrap: t.nowrap || parent.nowrap,
            center: t.center || parent.center,
            right: t.right || parent.right,
            italic: t.italic || parent.italic,
            strike: t.strike || parent.strike,
        };
        if let Some(c) = self.stroke {
            let [left, top, right, bottom] = self.edges;
            self.el = self.el.border_sides([top, right, bottom, left], c)
        }
        if let Some([l, t, r, b]) = self.pos {
            self.el = self.el.pin(l, t, r, b)
        }
        for child in self.children {
            let el = match child {
                Content::Child(child) => child.finish::<S>(h, ty),
                Content::Label(label) => {
                    let mut font = TextStyle::new(ty.size.unwrap_or(14.), ty.weight.unwrap_or(400.)).lh(ty.lh.unwrap_or(20.));
                    if ty.mono == Some(true) {
                        font = font.mono()
                    }
                    if ty.italic {
                        font = font.italic()
                    }
                    let len = label.len();
                    let mut el = rune::text(label).font(font).color(ty.fg.unwrap_or(h.fg));
                    if ty.strike {
                        el = el.strike(0, len, None)
                    }
                    if ty.right {
                        el = el.align(Align::End).w_full()
                    }
                    if ty.center {
                        el = el.align(Align::Center)
                    }
                    if ty.truncate {
                        el.truncate().min_w(0.).shrink()
                    } else if ty.nowrap {
                        el
                    } else {
                        el.wrap().shrink()
                    }
                }
            };
            self.el = self.el.child(el)
        }
        if self.scroll {
            self.el = self
                .el
                .scroll(ScrollSpec::default())
                .scroll_bar_styled(crate::sheet::scroller(h.fg))
        }
        if let Some(corner) = self.corner {
            let right = matches!(corner, Anchor::TopRight);
            let anchor = if right { "panel-right" } else { "panel-left" };
            let pop = self
                .el
                .modal(true, |s: &mut S| {
                    let s = s.review_mut();
                    s.shut_menu();
                    s.prepare()
                })
                .anchored_fit(anchor, Side::Bottom, if right { Align::End } else { Align::Start }, 2.)
                .anchored_margin(8.);
            return rune::el().size(0., 0.).key(anchor).portal("menus", pop);
        }
        self.el
    }
    pub fn horizontal(mut self) -> Self {
        self.el.style.set_flex_direction(rune::row().style.flex_direction());
        self
    }
    pub fn child(mut self, c: impl Into<Card>) -> Self {
        self.children.push(Content::Child(c.into()));
        self
    }
    pub fn children<T: Into<Card>>(mut self, children: impl IntoIterator<Item = T>) -> Self {
        self.children.extend(children.into_iter().map(|c| Content::Child(c.into())));
        self
    }
    pub fn called(mut self, id: impl Name) -> Self {
        self.el = self.el.key(id.name());
        self
    }
    pub fn id(self, id: impl Name) -> Self {
        self.called(id)
    }
    pub fn map(self, f: impl FnOnce(Self) -> Self) -> Self {
        f(self)
    }
    pub fn when(self, b: bool, f: impl FnOnce(Self) -> Self) -> Self {
        if b { f(self) } else { self }
    }
    pub fn when_some<T>(self, v: Option<T>, f: impl FnOnce(Self, T) -> Self) -> Self {
        if let Some(t) = v { f(self, t) } else { self }
    }
    pub fn on_click(mut self, f: impl Fn(&mut Review) + 'static) -> Self {
        if !self.disabled {
            self.bindings.get_or_insert_default().click = Some(Box::new(f));
        }
        self
    }
    pub fn on_hover(mut self, f: impl Fn(&mut Review) + 'static) -> Self {
        self.bindings.get_or_insert_default().hover = Some(Box::new(f));
        self
    }
    pub fn hover(mut self, f: impl FnOnce(Hover) -> Hover) -> Self {
        let over = f(Hover::default());
        if let Some(c) = over.fill {
            self.el = self.el.hover(c)
        }
        if over.ink.is_some() || over.link {
            self.el = self.el.hover_brightness(1.16)
        }
        self
    }
    pub fn panel(mut self, a: Anchor) -> Self {
        self.corner = Some(a);
        self
    }
    pub fn resize_handle(mut self) -> Self {
        self.bindings.get_or_insert_default().resize = true;
        self
    }
    pub fn cursor_pointer(mut self) -> Self {
        self.el = self.el.cursor(Cursor::Pointer);
        self
    }
    pub fn cursor_not_allowed(mut self) -> Self {
        self.disabled = true;
        self.el = self.el.preserve_focus_on_press(true);
        self.bindings.get_or_insert_default().click = Some(Box::new(|_| {}));
        self
    }
    pub fn overflow_y_scroll(mut self) -> Self {
        self.scroll = true;
        self
    }
    pub fn overflow_hidden(mut self) -> Self {
        self.el = self.el.clip_soft(0.);
        self
    }
    pub fn bg(mut self, c: Color) -> Self {
        self.el = self.el.fill(c);
        self
    }
    pub fn font_family(mut self, f: impl AsRef<str>) -> Self {
        self.ty.mono = Some(f.as_ref() != UI);
        self
    }
    pub fn text_size(mut self, v: f32) -> Self {
        self.ty.size = Some(v);
        self
    }
    pub fn line_height(mut self, v: f32) -> Self {
        self.ty.lh = Some(v);
        self
    }
    pub fn font_weight(mut self, v: f32) -> Self {
        self.ty.weight = Some(v);
        self
    }
    pub fn text_color(mut self, c: Color) -> Self {
        self.ty.fg = Some(c);
        self
    }
    pub fn truncate(mut self) -> Self {
        self.ty.truncate = true;
        self.el = self.el.shrink().clip_x();
        self
    }
    pub fn whitespace_nowrap(mut self) -> Self {
        self.ty.nowrap = true;
        self
    }
    pub fn text_center(mut self) -> Self {
        self.ty.center = true;
        self
    }
    pub fn border_color(mut self, c: Color) -> Self {
        self.stroke = Some(c);
        self
    }
    pub fn border_1(mut self) -> Self {
        self.edges = [1.; 4];
        self
    }
    pub fn border_2(mut self) -> Self {
        self.edges = [2.; 4];
        self
    }
    pub fn border_l_1(mut self) -> Self {
        self.edges[0] = 1.;
        self
    }
    pub fn border_t_1(mut self) -> Self {
        self.edges[1] = 1.;
        self
    }
    pub fn border_t_2(mut self) -> Self {
        self.edges[1] = 2.;
        self
    }
    pub fn border_r_1(mut self) -> Self {
        self.edges[2] = 1.;
        self
    }
    pub fn border_b_1(mut self) -> Self {
        self.edges[3] = 1.;
        self
    }
    pub fn border_b_0(mut self) -> Self {
        self.edges[3] = 0.;
        self
    }
    pub fn rounded(mut self, r: f32) -> Self {
        self.el = self.el.radius(r);
        self
    }
    pub fn rounded_full(self) -> Self {
        self.rounded(999.)
    }
    pub fn rounded_b(mut self, r: f32) -> Self {
        self.el = self.el.corners([0., 0., r, r]);
        self
    }
    pub fn rounded_t(mut self, r: f32) -> Self {
        self.el = self.el.corners([r, r, 0., 0.]);
        self
    }
    pub fn rounded_bl(mut self, r: f32) -> Self {
        self.el = self.el.corners([0., 0., 0., r]);
        self
    }
    pub fn p(mut self, v: f32) -> Self {
        self.el = self.el.padding(v);
        self
    }
    pub fn flex_1(mut self) -> Self {
        self.el = self.el.grow(1.).flex_basis(0.).shrink();
        self
    }
    pub fn min_h_0(self) -> Self {
        self.min_h(0.)
    }
    pub fn min_w_0(self) -> Self {
        self.min_w(0.)
    }
    pub fn size(mut self, v: f32) -> Self {
        self.el = self.el.size(v, v);
        self
    }
    pub fn size_full(self) -> Self {
        self.w_full().h_full()
    }
    pub fn size_0(self) -> Self {
        self.size(0.)
    }
    pub fn absolute(mut self) -> Self {
        self.pos = Some([None; 4]);
        self
    }
    pub fn inset_0(mut self) -> Self {
        self.pos = Some([Some(0.); 4]);
        self
    }
    pub fn top(mut self, v: f32) -> Self {
        self.pos.get_or_insert([None; 4])[1] = Some(v);
        self
    }
    pub fn left(mut self, v: f32) -> Self {
        self.pos.get_or_insert([None; 4])[0] = Some(v);
        self
    }
    pub fn bottom(mut self, v: f32) -> Self {
        self.pos.get_or_insert([None; 4])[3] = Some(v);
        self
    }
    pub fn right(mut self, v: f32) -> Self {
        self.pos.get_or_insert([None; 4])[2] = Some(v);
        self
    }
    pub fn top_0(self) -> Self {
        self.top(0.)
    }
    pub fn bottom_0(self) -> Self {
        self.bottom(0.)
    }
    pub fn right_0(self) -> Self {
        self.right(0.)
    }
    pub fn left_0(self) -> Self {
        self.left(0.)
    }
    el_ops!(items_start, items_center, items_end, justify_center, justify_end, justify_between, w_full, h_full, flex_wrap, max_w_full);
    dims!(ml, w, h, gap, min_w, min_h, max_w, max_h, px, py, pt, pb, pl, pr, mx, my, mt, mb, opacity);
}
impl Card {
    pub fn border(mut self, v: f32) -> Self {
        self.edges = [v; 4];
        self
    }
    pub fn border_l_4(mut self) -> Self {
        self.edges[0] = 4.;
        self
    }
    pub fn border_l_0(mut self) -> Self {
        self.edges[0] = 0.;
        self
    }
    pub fn border_t_0(mut self) -> Self {
        self.edges[1] = 0.;
        self
    }
    pub fn rounded_r_none(mut self) -> Self {
        self.el = self.el.corners([6., 0., 0., 6.]);
        self
    }
    pub fn rounded_l_none(mut self) -> Self {
        self.el = self.el.corners([0., 6., 6., 0.]);
        self
    }
    pub fn rounded_br(mut self, v: f32) -> Self {
        self.el = self.el.corners([0., 0., v, 0.]);
        self
    }
    pub fn italic(mut self) -> Self {
        self.ty.italic = true;
        self
    }
    pub fn line_through(mut self) -> Self {
        self.ty.strike = true;
        self
    }
    pub fn text_right(mut self) -> Self {
        self.ty.right = true;
        self
    }
    pub fn cursor_text(mut self) -> Self {
        self.el = self.el.cursor(Cursor::Text);
        self
    }
}
pub fn ring(part: f32, fg: Color, bg: Color) -> Card {
    let mut base = div().size(16.);
    for i in 0..36 {
        let a = i as f32 / 36.;
        let t = a * std::f32::consts::TAU;
        base = base.child(div().absolute().left(7. + 6. * t.sin()).top(7. - 6. * t.cos()).size(2.).rounded(1.).bg(if a < part {
            fg
        } else {
            bg
        }))
    }
    base
}
