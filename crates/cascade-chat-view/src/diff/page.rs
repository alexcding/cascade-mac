//! Virtualized unified diff shared by Changes, History, and chat patches.
use super::*;
use crate::{markup::file_icon, rune_chat::rows::glyph};
use rune::{Cursor, ScrollSpec};
use rune_kit::ScrollBar;
use std::{borrow::Cow, collections::HashSet};
enum Row {
    Header,
    Hunk(usize),
    Line(usize, usize),
    Note,
    Untracked(usize),
    More,
}
pub struct DiffPage {
    read: Option<Arc<Read>>,
    rows: Vec<(usize, String, Row)>,
    folded: HashSet<SharedString>,
    rev: u64,
    over: Option<(usize, usize)>,
    jump: Option<String>,
    tell: Tell,
    dark: bool,
    surface: Color,
    family: String,
    size: f32,
}
impl AsRef<DiffPage> for DiffPage {
    fn as_ref(&self) -> &Self { self }
}
impl AsMut<DiffPage> for DiffPage {
    fn as_mut(&mut self) -> &mut Self { self }
}
impl DiffPage {
    pub fn new(dark: bool, surface: u32, tell: impl Fn(Value) + 'static) -> Self {
        Self {
            read: None,
            rows: vec![],
            folded: HashSet::new(),
            rev: 0,
            over: None,
            jump: None,
            tell: Rc::new(tell),
            dark,
            surface: Color::srgb(surface),
            family: "Menlo".into(),
            size: 12.,
        }
    }
    pub fn look(&mut self, dark: bool, surface: u32, family: &str, size: f32) {
        self.dark = dark;
        self.surface = Color::srgb(surface);
        self.family = if family.is_empty() { "Menlo".into() } else { family.into() };
        self.size = size.clamp(9., 24.);
        self.rev += 1;
    }
    /// Drop the patch and its row storage when this pane leaves the window.
    pub fn clear(&mut self) {
        self.read = None;
        self.rows = Vec::new();
        self.folded = HashSet::new();
        self.over = None;
        self.jump = None;
        self.rev += 1;
    }
    pub fn show(&mut self, read: Read) {
        (self.tell)(read.told());
        self.show_embedded(read);
    }
    /// A Rune host reads the typed file entries directly instead of using the FFI notification.
    pub fn show_embedded(&mut self, read: Read) {
        if read.revision.is_none() || self.read.as_ref().is_none_or(|r| r.revision.is_none()) {
            self.folded.clear();
            self.jump = Some(String::new())
        } else {
            self.folded.retain(|k| read.at.contains_key(k) || k.as_ref() == UNTRACKED)
        }
        self.over = None;
        self.read = Some(Arc::new(read));
        self.rebuild();
    }
    fn rebuild(&mut self) {
        let Some(r) = &self.read else { return };
        self.rev += 1;
        self.rows.clear();
        for (i, file) in r.files.iter().enumerate() {
            self.rows.push((i, format!("head/{}", file.key), Row::Header));
            if self.folded.contains(&file.key) {
                continue;
            }
            if file.binary || file.unread {
                self.rows.push((i, format!("note/{}", file.key), Row::Note))
            }
            for (n, (_, lines)) in file.lines.hunks.iter().enumerate() {
                if n > 0 || lines.first().is_some_and(|l| l.old.max(l.new) > 1) {
                    self.rows.push((i, format!("h/{n}/{}", file.key), Row::Hunk(n)));
                }
                for j in 0..lines.len() {
                    self.rows.push((i, format!("l/{n}/{j}/{}", file.key), Row::Line(n, j)))
                }
            }
        }
        let i = r.files.len();
        if !r.untracked.is_empty() {
            self.rows.push((i, format!("head/{UNTRACKED}"), Row::Header));
            if !self.folded.contains(UNTRACKED) {
                for j in 0..r.untracked.len() {
                    self.rows.push((i, format!("other/{j}"), Row::Untracked(j)))
                }
                if r.more_untracked > 0 {
                    self.rows.push((i, "more".into(), Row::More))
                }
            }
        }
    }
    pub fn reveal(&mut self, untracked: bool, index: usize) {
        let Some(r) = &self.read else { return };
        let key = if untracked {
            if index >= r.untracked.len() {
                return;
            }
            self.folded.remove(UNTRACKED);
            format!("other/{index}")
        } else {
            let Some(f) = r.files.get(index) else { return };
            self.folded.remove(&f.key);
            format!("head/{}", f.key)
        };
        self.jump = Some(key);
        self.rebuild()
    }
    fn draw<S: AsMut<Self> + 'static>(&self, index: usize) -> El {
        let r = self.read.as_ref().unwrap();
        let (i, _, kind) = &self.rows[index];
        let file = r.files.get(*i);
        let fg = Color::srgb(if self.dark { 0xe6e6e6 } else { 0x242424 });
        let muted = fg.alpha(0.62);
        let good = Color::srgb(if self.dark { 0x4ed18b } else { 0x18864b });
        let bad = Color::srgb(if self.dark { 0xff7373 } else { 0xcc3039 });
        let label = |s: &str, c| text(s).color(c).font(TextStyle::new(12., 400.).lh(18.));
        let link = |el: El, path: &str, line: usize| {
            let path = path.to_owned();
            el.cursor(Cursor::Pointer)
                .hover(fg.alpha(0.07))
                .on_press(move |p: &mut S, _: &mut Tx| (p.as_mut().tell)(json!({"type":"open","path":path,"line":line})))
        };
        match *kind {
            Row::Header => {
                let key = file.map_or_else(|| UNTRACKED.into(), |f| f.key.clone());
                let mut head = row()
                    .h(35.)
                    .w_full()
                    .px(10.)
                    .items_center()
                    .gap(7.)
                    .fill(fg.alpha(0.045))
                    .child(glyph("tool-chevron-right", 12., muted).rotate(
                        if self.folded.contains(&key) { 0. } else { std::f32::consts::FRAC_PI_2 },
                    ))
                    .cursor(Cursor::Pointer)
                    .on_press(move |p: &mut S, tx: &mut Tx| {
                        let p = p.as_mut();
                        if !p.folded.remove(&key) {
                            p.folded.insert(key.clone());
                        }
                        p.rebuild();
                        tx.instant()
                    });
                let Some(f) = file else { return head.child(label(&r.label("untracked"), fg)) };
                let (folder, name) = f.path.rsplit_once('/').unwrap_or(("", &f.path));
                head = head.child(glyph(file_icon(&f.path), 14., muted));
                if f.status == Status::Renamed && f.old != f.path {
                    let old = f.old.rsplit('/').next().unwrap_or_default();
                    head = head.child(label(old, muted).strike(0, old.len(), None)).child(label("→", muted))
                }
                head = head.child(label(name, fg)).child(label(folder, muted).truncate().shrink().grow(1.).min_w(0.));
                if f.adds > 0 {
                    head = head.child(label(&format!("+{}", f.adds), good))
                }
                if f.dels > 0 {
                    head = head.child(label(&format!("-{}", f.dels), bad))
                }
                if r.links && f.opens() {
                    head = head.child(link(label(&r.label("openFile"), muted).px(6.), &f.path, 1))
                }
                head
            }
            Row::Untracked(j) => {
                let path = &r.untracked[j];
                let el = label(path, good).h(UNTRACKED_ROW).pl(28.).truncate();
                if r.links { link(el, path, 1) } else { el }
            }
            Row::Note => label(&r.label(if file.unwrap().binary { "binary" } else { "large" }), muted).px(12.).py(10.),
            Row::More => label(&format!("{}: {}", r.label("moreUntracked"), r.more_untracked), muted).px(12.),
            Row::Hunk(n) => label(&file.unwrap().lines.hunks[n].0, muted).truncate().px(12.).py(3.),
            Row::Line(n, j) => {
                let file = file.unwrap();
                let line = &file.lines.hunks[n].1[j];
                let at = line.position(&file.key);
                let over = r.revision.as_ref().and_then(|_| r.block(&at));
                let tint = match line.mark() {
                    "+" => good,
                    "-" => bad,
                    _ => fg.alpha(0.),
                };
                let height = (self.size * 1.6).max(20.);
                let mut el = row()
                    .w_full()
                    .min_h(height)
                    .fill(tint.alpha(if line.mark() == " " { 0. } else { 0.11 }))
                    .border_sides([0., 0., 0., 3.], tint)
                    .on_hover(move |s: &mut S| {
                        let s = s.as_mut();
                        if s.over != over {
                            s.over = over;
                            s.rev += 1
                        }
                    });
                for number in [line.old, line.new] {
                    let s = if number == 0 { String::new() } else { number.to_string() };
                    let num = label(&s, muted).w(42.).pr(6.).align(rune::Align::End);
                    el = el.child(if number > 0 && number == line.new && r.links && file.opens() {
                        link(num, &file.path, number)
                    } else {
                        num
                    });
                }
                el = el.child(
                    line.highlight(code(&file.path, &line.text, self.dark, fg, &self.family, self.size, height), tint.alpha(0.25))
                        .pr(10.),
                );
                if let Some((file_id, b)) = over.filter(|x| Some(*x) == self.over) {
                    let block = &file.blocks[b];
                    el = el.fill(if line.mark() == " " { fg.alpha(0.05) } else { tint.alpha(0.18) });
                    if at.side() == block.first.side() && at.line() == block.first.number() {
                        let selection = [file_id, block.hunk, block.block];
                        let revision = r.revision.clone();
                        el = el.child(
                            label(&r.label("discard"), bad)
                                .key("discard")
                                .px(10.)
                                .h(20.)
                                .fill(self.surface)
                                .radius(5.)
                                .border(1., muted.alpha(0.3))
                                .pin(None, Some(0.), Some(12.), None)
                                .cursor(Cursor::Pointer)
                                .on_press(move |p: &mut S, _: &mut Tx| {
                                    let p = p.as_mut();
                                    if p.read.as_ref().is_some_and(|r| r.revision == revision) {
                                        (p.tell)(json!({"type":"discard","selection":selection,"revision":revision}))
                                    }
                                }),
                        )
                    }
                }
                el
            }
        }
    }
}
impl crate::native::Page for DiffPage {
    fn blank() -> Self {
        Self::new(false, 0xffffff, |_| {})
    }
    fn dark(&self) -> bool {
        self.dark
    }
    fn changed(&mut self, tx: &mut Tx) {
        if let Some(key) = self.jump.take() {
            if key.is_empty() { tx.scroll_to_instant("changes", 0., 0.) } else { tx.scroll_key_to(key, 0.) }
        }
        tx.instant()
    }
    fn view(&self, _: &mut rune::Cx<Self>) -> El {
        self.panel::<Self>()
    }
}
impl DiffPage {
    /// Virtual rows and gestures resolve the page from the enclosing Rune window.
    pub fn panel<S: AsRef<Self> + AsMut<Self> + 'static>(&self) -> El {
        let mut page = col().w_full().h_full().fill(self.surface);
        let Some(r) = &self.read else { return page };
        let fg = if self.dark { Color::WHITE } else { Color::BLACK };
        if self.rows.is_empty() {
            return page
                .center()
                .child(text(r.label(if r.revision.is_some() { "empty" } else { "emptyCommit" }).as_ref()).color(fg.alpha(0.65)));
        }
        let list = col()
            .w_full()
            .selection_group(true)
            .growth(rune::GrowthSpec::default())
            .virtual_rows(
                self.rows.len(), 21.,
                |s: &S, i| Cow::Borrowed(&s.as_ref().rows[i].1),
                |s: &S, i| s.as_ref().draw::<S>(i),
            )
            .virtual_rows_version(self.rev);
        page = page.child(
            col()
                .key("changes")
                .grow(1.)
                .min_h(0.)
                .w_full()
                .scroll(ScrollSpec::default())
                .child(list)
                .scroll_bar_styled(crate::sheet::scroller(fg)),
        );
        if r.more > 0 {
            page = page.child(
                text(format!("{}: {}", r.label("moreFiles"), r.more))
                    .font(TextStyle::new(12., 400.))
                    .color(fg.alpha(0.65))
                    .px(12.)
                    .py(6.),
            )
        }
        page
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::native::{Page, pointer};
    use rune::{Env, Runtime};
    use std::cell::RefCell;
    const PATCH: &str = "diff --git a/App.swift b/App.swift\n--- a/App.swift\n+++ b/App.swift\n@@ -1,3 +1,3 @@\n import Foundation\n-let name = \"old\"\n+let name = \"new\"\n print(name)\ndiff --git a/a.png b/a.png\nBinary files a/a.png and b/a.png differ\n";
    fn draw(rt: &mut Runtime<DiffPage>) {
        for _ in 0..4 {
            rt.frame(1. / 60.);
        }
    }
    fn click(rt: &mut Runtime<DiffPage>, x: f32, y: f32) {
        for phase in [0, 2] {
            pointer(rt, phase, x, y, 0., 0.);
            draw(rt)
        }
    }
    #[test]
    fn discard_and_open_in_the_mac_layout() {
        let messages = Rc::new(RefCell::new(vec![]));
        let out = messages.clone();
        let mut page = DiffPage::new(false, 0xffffff, move |v| out.borrow_mut().push(v));
        let snapshot = |revision: &str| {
            read(
                json!({"diff":PATCH,"untracked":["Notes.md"],"revision":revision,"labels":{"discard":"Discard"}})
                    .to_string()
                    .as_bytes(),
            )
            .unwrap()
        };
        page.show(snapshot("r1"));
        let mut rt = Runtime::new(page, DiffPage::view, (600., 500.), Env::default());
        draw(&mut rt);
        click(&mut rt, 300., 63.);
        assert!(rt.presented("discard").is_some(), "hover {:?}", rt.state.over);
        click(&mut rt, 556., 63.);
        click(&mut rt, 50., 82.);
        click(&mut rt, 60., 229.);
        assert_eq!(
            messages.borrow()[1..],
            [
                json!({"type":"discard","selection":[0,0,0],"revision":"r1"}),
                json!({"type":"open","path":"App.swift","line":2}),
                json!({"type":"open","path":"Notes.md","line":1})
            ]
        );
        rt.update(|p, tx| {
            p.show(snapshot(""));
            p.changed(tx)
        });
        draw(&mut rt);
        click(&mut rt, 300., 63.);
        assert!(rt.presented("discard").is_none());
    }

    #[test]
    fn reveal_after_refresh_uses_the_new_block_indices() {
        let messages = Rc::new(RefCell::new(vec![]));
        let out = messages.clone();
        let mut page = DiffPage::new(false, 0xffffff, move |v| out.borrow_mut().push(v));
        let snapshot = |diff: &str, revision: &str| {
            read(json!({"diff":diff,"revision":revision,"labels":{"discard":"Discard"}}).to_string().as_bytes()).unwrap()
        };
        page.show(snapshot(PATCH, "r1"));
        let mut rt = Runtime::new(page, DiffPage::view, (600., 500.), Env::default());
        draw(&mut rt);
        click(&mut rt, 60., 17.);
        let (a, b) = PATCH.split_at(PATCH.find("diff --git a/a.png").unwrap());
        rt.update(|p, tx| {
            p.show(snapshot(&format!("{b}{a}"), "r2"));
            p.changed(tx)
        });
        rt.step_headless(0.); // Mounted flushes a pending snapshot before mouse down.
        click(&mut rt, 60., 17.);
        click(&mut rt, 300., 98.);
        click(&mut rt, 556., 98.);
        assert_eq!(rt.state.folded.len(), 2);
        assert!(rt.presented("discard").is_none());
        rt.update(|p, tx| {
            p.reveal(false, 1);
            p.changed(tx)
        });
        click(&mut rt, 300., 98.);
        assert!(rt.presented("discard").is_some(), "{:?}", rt.state.over);
        click(&mut rt, 556., 98.);
        assert_eq!(messages.borrow().last(), Some(&json!({"type":"discard","selection":[1,0,0],"revision":"r2"})));
    }
}
