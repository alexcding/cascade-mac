use super::*;
use rune::{ScrollSpec, col, row, text};
use rune_kit::ScrollBar;
use std::borrow::Cow;
#[derive(Default)]
pub(super) struct Sheet {
    pub rows: Vec<(usize, String, Part)>,
    annotations: Vec<DiffAnnotation>,
    split: bool,
    pub pictures_pending: bool,
}
pub(super) enum Part {
    Header,
    Hunk(usize),
    Line(usize, Option<usize>, Option<usize>),
    Comment(SharedString),
    Notice,
    Foot,
}
pub(super) fn line_key(at: &DiffLinePosition) -> String {
    format!("line/{}/{:?}/{}", at.path(), at.side(), at.line())
}
impl Review {
    pub(super) fn sync_rows(&mut self) {
        if self.sheet.pictures_pending {
            self.sheet.pictures_pending = false;
            self.ask_pictures()
        }
        let annotations = self.annotations();
        if self.sheet.annotations != annotations || self.sheet.split != self.prefs.split {
            self.build_rows(annotations)
        }
    }
    pub(super) fn rebuild(&mut self) {
        self.build_rows(self.annotations())
    }
    fn build_rows(&mut self, annotations: Vec<DiffAnnotation>) {
        self.sheet.annotations = annotations.clone();
        self.sheet.split = self.prefs.split;
        let mut rows = Vec::new();
        let mut cards = HashMap::<_, Vec<_>>::new();
        for a in annotations {
            cards.entry((a.path, a.line)).or_default().push(a.id)
        }
        for (ix, f) in self.files.iter().enumerate().filter(|(_, f)| self.taken(f)) {
            let file = &f.shown;
            let path = &file.path;
            let mut add = |key: String, item| rows.push((ix, key, item));
            add(format!("file/{path}"), Part::Header);
            if !self.folded.contains(&f.path) {
                let mut comments = |line: Option<DiffLinePosition>, rows: &mut Vec<_>| {
                    for id in cards.remove(&(path.clone(), line)).into_iter().flatten() {
                        rows.push((ix, format!("annotation/{id}"), Part::Comment(id)))
                    }
                };
                comments(None, &mut rows);
                if f.note.is_some() {
                    rows.push((ix, format!("notice/{path}"), Part::Notice))
                }
                for (n, (_, lines)) in file.hunks.iter().enumerate() {
                    rows.push((ix, format!("gap/{path}/{n}"), Part::Hunk(n)));
                    for (a, b) in pairs(lines, self.prefs.split) {
                        let key = line_key(&lines[a.or(b).unwrap()].position(path));
                        rows.push((ix, key, Part::Line(n, a, b)));
                        if let Some(i) = a
                            && lines[i].old > 0
                        {
                            comments(Some(DiffLinePosition::new(path.clone(), DiffSide::Original, lines[i].old)), &mut rows)
                        }
                        if let Some(i) = b.or(a)
                            && lines[i].new > 0
                        {
                            comments(Some(DiffLinePosition::new(path.clone(), DiffSide::Modified, lines[i].new)), &mut rows)
                        }
                    }
                }
            }
            rows.push((ix, format!("foot/{path}"), Part::Foot));
        }
        self.sheet.rows = rows;
    }
    pub(super) fn diff<S: ReviewHost>(&self) -> Card {
        let h = self.hub;
        let list = col()
            .w_full()
            .selection_group(true)
            .growth(rune::GrowthSpec::default())
            .virtual_rows(self.sheet.rows.len(), 24., |s: &S, i| Cow::Borrowed(&s.review().sheet.rows[i].1), |s: &S, i| s.review().sheet_row::<S>(i))
            .virtual_rows_version(self.revision)
            .on_visible_rows(|s: &mut S, r| {
                let s = s.review_mut();
                let top = s.sheet.rows.get(r.start).map(|(i, _, _)| s.files[*i].path.clone());
                let moved = top != s.top;
                s.top = top;
                moved
            });
        Card::raw(
            col()
                .key("patch")
                .w_full()
                .h_full()
                .scroll(ScrollSpec::default())
                .child(list)
                .scroll_bar_styled(crate::sheet::scroller(h.fg)),
        )
    }
    fn sheet_row<S: ReviewHost>(&self, i: usize) -> El {
        let h = &self.hub;
        let (ix, _, part) = &self.sheet.rows[i];
        let file = &self.files[*ix].shown;
        let content = match part {
            Part::Header => return self.header(file).build::<S>(h),
            Part::Foot => return self.foot(file).build::<S>(h),
            Part::Hunk(n) => self.hunk(file, *n).build::<S>(h),
            Part::Notice => self.notice(file).build::<S>(h),
            Part::Comment(id) => self.card(id, chrono_now()).build::<S>(h),
            Part::Line(n, a, b) => {
                let lines = &file.hunks[*n].1;
                if self.prefs.split {
                    row().w_full().children([(*a, DiffSide::Original), (*b, DiffSide::Modified)].map(|(i, side)| {
                        let mut box_ = col().w_frac(0.5).fill(h.ground);
                        if let Some(i) = i {
                            box_ = box_.child(self.cell::<S>(file, &lines[i], Some(side)))
                        }
                        box_
                    }))
                } else {
                    self.cell::<S>(file, &lines[a.unwrap()], None)
                }
            }
        };
        col().w_full().px(MARGIN).child(col().w_full().border_sides([0., 1., 0., 1.], h.line).child(content))
    }
    fn cell<S: ReviewHost>(&self, file: &DiffFile, line: &Code, side: Option<DiffSide>) -> El {
        let h = self.hub;
        let height = if self.prefs.compact { 20. } else { 24. };
        let tint = match line.mark() {
            "+" => Some(h.added),
            "-" => Some(h.removed),
            _ => None,
        };
        let number = tint.map_or(h.page, |t| t.number);
        let paper = tint.map_or(h.page, |t| t.line);
        let at = if side == Some(DiffSide::Original) {
            DiffLinePosition::new(file.path.clone(), DiffSide::Original, line.old)
        } else {
            line.position(&file.path)
        };
        let mark = self.marker(&at);
        let selected = self
            .selected
            .as_ref()
            .is_some_and(|r| r.path() == at.path() && r.side() == at.side() && (r.start()..=r.end()).contains(&at.line()));
        let mut cell = row().data(at.clone()).w_full().min_h(height).fill(if selected { h.warn_soft } else { paper });
        let font = TextStyle::new(self.size, 400.).mono().lh(height);
        for (s, n) in [(DiffSide::Original, line.old), (DiffSide::Modified, line.new)] {
            if side.is_some_and(|v| v != s) {
                continue;
            }
            let mut gutter = row().w(40.).fill(number).pr(6.).justify_end();
            if n != 0 {
                let pos = DiffLinePosition::new(file.path.clone(), s, n);
                let start = pos.clone();
                gutter = gutter
                    .data(pos.clone())
                    .key(format!("gutter/{:?}/{n}", s))
                    .cursor(rune::Cursor::Pointer)
                    .hover(h.accent_soft)
                    .child(text(n.to_string()).font(font).color(h.muted))
                    .on_pressing_change(move |p: &mut S, on, _| {
                        let p = p.review_mut();
                        if on {
                            p.selected = None;
                            p.drag = Some(start.clone())
                        }
                    })
                    .on_hover(move |p: &mut S| p.review_mut().extend(&pos));
                if !S::NATIVE_POINTER {
                    gutter = gutter.on_drag(|s: &mut S, drag, tx| {
                        let p = s.review_mut();
                        if drag.phase == rune::Phase::Up && let Some(a) = p.drag.take() {
                            let range = p.selected.take().unwrap_or_else(|| DiffLineRange::new(a.path, a.side, a.line, a.line));
                            p.comment_on(range, None);
                            p.changed(tx)
                        }
                    })
                }
            }
            cell = cell.child(gutter)
        }
        let add = at.clone();
        cell = cell
            .child(
                row()
                    .w(22.)
                    .center()
                    .hover(h.accent_soft)
                    .cursor(rune::Cursor::Pointer)
                    .child(text(line.mark()).font(font).color(h.fg))
                    .on_press(move |p: &mut S, tx: &mut Tx| {
                        let p = p.review_mut();
                        p.comment_on(DiffLineRange::new(add.path.clone(), add.side, add.line, add.line), None);
                        p.changed(tx)
                    }),
            )
            .child(
                line.highlight(
                    code(&file.path, &line.text, h.dark, h.fg, &self.family, self.size, height),
                    tint.map_or(paper, |t| t.word),
                )
                .pr(8.),
            )
            .on_secondary_press(move |p: &mut S, point, tx| {
                let p = p.review_mut();
                p.open_menu(Menu::Line(at.clone(), Point { x: point.x, y: point.y }));
                p.changed(tx)
            });
        if line.unended {
            cell = cell.child(oct("no-entry", 14., h.bad).build::<S>(&h))
        }
        if let Some(mark) = mark {
            cell = cell.child(mark.build::<S>(&h))
        }
        cell
    }
    pub(super) fn extend(&mut self, end: &DiffLinePosition) {
        if let Some(start) = &self.drag
            && start.path == end.path
        {
            let (a, b) = if start.side == end.side && start.line > end.line { (end, start) } else { (start, end) };
            self.selected = Some(DiffLineRange::new(a.path.clone(), a.side, a.line, b.line).with_end_side(b.side));
            self.revision += 1
        }
    }
}
