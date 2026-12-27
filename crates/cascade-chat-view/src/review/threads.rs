//! Comments on lines and files, and the box they are written in.
use super::*;

/// What is being written.
#[derive(Clone, PartialEq)]
pub enum Place {
    Lines(DiffLineRange),
    File(String),
    Reply(String),
    Edit(String),
    Review,
    Say,
    Rewrite(Whose, String),
}
pub struct Editor {
    pub id: usize,
    pub place: Place,
    pub text: Field,
    pub preview: Option<String>,
    pub sending: bool,
    pub error: Option<String>,
    /// Files on their way to GitHub, which it is not sent without.
    pub uploading: usize,
    /// Nothing is in it: kept as it changes, for what is drawn where it cannot be asked.

    /// The lines it is about and those beside them, as they read when it was begun.
    about: Vec<Line>,
}
/// A line of a file: whether it is one of those meant or only beside them, its side, its number and its words.
struct Line {
    own: bool,
    left: bool,
    number: usize,
    text: Option<String>,
}
const REACTIONS: [(&str, &str); 8] = [
    ("THUMBS_UP", "👍"),
    ("THUMBS_DOWN", "👎"),
    ("LAUGH", "😄"),
    ("HOORAY", "🎉"),
    ("CONFUSED", "😕"),
    ("HEART", "❤️"),
    ("ROCKET", "🚀"),
    ("EYES", "👀"),
];
const REASONS: [(&str, &str); 6] = [
    ("SPAM", "Spam"),
    ("ABUSE", "Abuse"),
    ("OFF_TOPIC", "Off-topic"),
    ("OUTDATED", "Outdated"),
    ("DUPLICATE", "Duplicate"),
    ("RESOLVED", "Resolved"),
];

fn on_click(key: String) -> impl Fn(&mut Review) + 'static {
    action(move |p| p.flip(&key))
}

impl Review {
    // MARK: Where they stand

    /// The line a thread is drawn under, if it is shown.
    pub(super) fn position(&self, thread: &Thread) -> Option<DiffLinePosition> {
        if thread.is_outdated || thread.on_file() || !self.stands(thread) {
            return None;
        }
        Some(DiffLinePosition::new(
            thread.path.clone(),
            if thread.left() { DiffSide::Original } else { DiffSide::Modified },
            thread.line?,
        ))
    }
    pub(super) fn opened_out(&self, thread: &Thread) -> bool {
        (!self.prefs.minimized && !thread.is_resolved) != self.flipped.contains(&thread.id)
    }
    pub(super) fn flip(&mut self, id: &str) {
        if !self.flipped.remove(id) {
            self.flipped.insert(id.into());
        }
    }
    pub(super) fn flip_at(&mut self, at: &DiffLinePosition) {
        self.menu = None;
        let here: Vec<String> = self.threads.iter().filter(|t| self.position(t).as_ref() == Some(at)).map(|t| t.id.clone()).collect();
        for id in here {
            self.flip(&id)
        }
    }
    /// The lines of a range and two on either side, as they read now.
    fn about(&self, range: &DiffLineRange) -> Vec<Line> {
        let Some(file) = self.at.get(range.path().as_ref()).map(|ix| &self.files[*ix]) else { return Vec::new() };
        let runs = if range.side() == range.end_side() {
            vec![(range.side(), range.start(), range.end())]
        } else {
            vec![(range.side(), range.start(), range.start()), (range.end_side(), range.end(), range.end())]
        };
        runs.into_iter()
            .flat_map(|(side, start, end)| {
                let left = side == DiffSide::Original;
                (start.saturating_sub(2).max(1)..=end + 2).map(move |number| Line {
                    own: (start..=end).contains(&number),
                    left,
                    number,
                    text: file.line(left, number).map(str::to_string),
                })
            })
            .collect()
    }
    /// Whether the lines a box was opened on read otherwise now: there are new commits, or others are shown.
    fn lost(&self, editor: &Editor) -> bool {
        let Place::Lines(range) = &editor.place else { return false };
        let Some(file) = self.at.get(range.path().as_ref()).map(|ix| &self.files[*ix]) else { return true };
        editor.about.iter().any(|line| {
            let now = file.line(line.left, line.number);
            now != line.text.as_deref() && (line.own || (now.is_some() && line.text.is_some()))
        })
    }
    /// Why what is written cannot be sent as it stands: GitHub would put it on other lines, or nowhere.
    pub(super) fn why_not(&self, editor: &Editor, review: bool) -> Option<&'static str> {
        let threads = &self.threads[..];
        match &editor.place {
            Place::Lines(range) => {
                let last = self.data.as_ref().map_or(0, |d| d.pull.commits.len()).saturating_sub(1);
                if !self.at.contains_key(range.path().as_ref()) {
                    return Some("This file is not among the changes shown. What you wrote is kept here.");
                }
                if self.range != self.seen {
                    return Some("The commits chosen are being read.");
                }
                if self.lost(editor) {
                    return Some("These lines are not as they were when you began. Pick the lines it is about, and it moves to them.");
                }
                let left = range.side() == DiffSide::Original || range.end_side() == DiffSide::Original;
                match self.range {
                    Some((from, _)) if left && from > 0 => {
                        Some("GitHub counts removed lines from the pull request's base. Show all commits to comment on one.")
                    }
                    Some((_, to)) if review && to < last => {
                        Some("A review is of the latest commit. Show all commits to add this to one.")
                    }
                    _ => None,
                }
            }
            Place::File(path) => {
                (!self.at.contains_key(path)).then_some("This file is not among the changes shown. What you wrote is kept here.")
            }
            Place::Reply(thread) => {
                threads.iter().all(|t| t.id != *thread).then_some("This conversation is gone. What you wrote is kept here.")
            }
            Place::Edit(comment) => threads
                .iter()
                .flat_map(|t| &t.comments)
                .all(|c| c.id != *comment)
                .then_some("This comment is gone. What you wrote is kept here."),
            Place::Review | Place::Say => None,
            Place::Rewrite(_, id) => self
                .talk
                .as_ref()
                .is_none_or(|t| t.pull.said.id != *id && t.told.iter().all(|e| e.said.id != *id))
                .then_some("This comment is gone. What you wrote is kept here."),
        }
    }
    /// What is being written that has no place in the diff now, and the file it was about.
    pub(super) fn adrift(&self) -> Vec<(&Editor, String)> {
        let threads = &self.threads[..];
        // Both tabs have every thread's box, but for one GitHub has no more.
        if self.tab == Tab::Talk {
            return self
                .editors
                .iter()
                .filter(|e| {
                    matches!(e.place, Place::Reply(_) | Place::Edit(_) | Place::Rewrite(..)) && self.why_not(e, false).is_some()
                })
                .map(|e| (e, if matches!(e.place, Place::Reply(_)) { "Your reply" } else { "Your edit of a comment" }.to_string()))
                .collect();
        }
        let of = |thread: Option<&Thread>, what: &str| match thread {
            Some(t) if self.at.contains_key(&t.path) && if t.on_file() { !t.is_outdated } else { self.position(t).is_some() } => None,
            Some(t) => Some(format!("{what} on {}", t.path)),
            None => Some(what.to_string()),
        };
        self.editors
            .iter()
            .filter_map(|e| {
                Some((
                    e,
                    match &e.place {
                        Place::Lines(range) => {
                            (!self.at.contains_key(range.path().as_ref())).then(|| format!("Your comment on {}", range.path()))?
                        }
                        Place::File(path) => (!self.at.contains_key(path)).then(|| format!("Your comment on {path}"))?,
                        Place::Reply(id) => of(threads.iter().find(|t| t.id == *id), "Your reply")?,
                        Place::Edit(id) => {
                            of(threads.iter().find(|t| t.comments.iter().any(|c| c.id == *id)), "Your edit of a comment")?
                        }
                        Place::Rewrite(..) => self.why_not(e, false).map(|_| "Your edit of a comment".to_string())?,
                        Place::Review | Place::Say => return None,
                    },
                ))
            })
            .collect()
    }
    /// Those, over the diff, where they can be sent or copied from.
    pub(super) fn strip(&self) -> Option<Card> {
        let (h, adrift) = (&self.hub, self.adrift());
        (!adrift.is_empty()).then(|| {
            div()
                .id("adrift")
                .max_h(320.)
                .overflow_y_scroll()
                .mx(px(MARGIN))
                .mb(8.)
                .p(12.)
                .rounded(6.)
                .border_1()
                .border_color(h.line)
                .bg(h.warn_soft)
                .gap(12.)
                .children(adrift.into_iter().map(|(editor, title)| {
                    div().gap(8.).child(div().text_size(12.).font_weight(600.).child(title)).child(self.editor(editor))
                }))
        })
    }
    /// What stands under lines and files: threads that are open, and what is being written.
    pub(super) fn annotations(&self) -> Vec<DiffAnnotation> {
        let mut out = Vec::new();
        for thread in self.threads.iter() {
            let id = SharedString::from(format!("t/{}", thread.id));
            if thread.on_file() {
                if !thread.is_outdated {
                    out.push(DiffAnnotation::file(id, thread.path.clone()))
                }
            } else if let Some(at) = self.position(thread).filter(|_| self.opened_out(thread)) {
                out.push(DiffAnnotation::line(id, at))
            }
        }
        for editor in &self.editors {
            let id = SharedString::from(format!("e/{}", editor.id));
            match &editor.place {
                Place::Lines(range) => {
                    let at = DiffLinePosition::new(range.path().clone(), range.end_side(), range.end());
                    let there = !self.lost(editor)
                        && self.at.get(range.path().as_ref()).is_some_and(|ix| {
                            self.files[*ix].note.is_none()
                                && self.files[*ix].shown.source_lines().any(|(line, _)| {
                                    line.line() == at.line() && (line.side() == at.side() || at.side() == DiffSide::Original)
                                })
                        });
                    // A line that is gone leaves what was written about it with its file.
                    out.push(if there { DiffAnnotation::line(id, at) } else { DiffAnnotation::file(id, range.path().clone()) });
                }
                Place::File(path) => out.push(DiffAnnotation::file(id, path.clone())),
                _ => {}
            }
        }
        out
    }
    /// What stands for a line's threads while they are shut: who wrote in them, and how much.
    pub(super) fn marker(&self, at: &DiffLinePosition) -> Option<Card> {
        let h = &self.hub;
        let shut: Vec<&Thread> =
            self.threads.iter().filter(|t| self.position(t).as_ref() == Some(at) && !self.opened_out(t)).collect();
        let first = shut.first()?;
        let mut faces: Vec<&Person> = Vec::new();
        for who in shut.iter().flat_map(|t| &t.comments).filter_map(|c| c.author.as_ref()) {
            if !faces.contains(&who) && faces.len() < 3 {
                faces.push(who)
            }
        }
        let (n, done, at) = (shut.iter().map(|t| t.comments.len()).sum::<usize>(), shut.iter().all(|t| t.is_resolved), at.clone());
        Some(
            div()
                .called(SharedString::from(format!("m/{}", first.id)))
                .absolute()
                .top(2.)
                .right(8.)
                .h(20.)
                .px(4.)
                .horizontal()
                .items_center()
                .gap(4.)
                .rounded_full()
                .border_1()
                .border_color(h.line)
                .bg(h.page)
                .font_family(UI)
                .text_size(11.)
                .line_height(16.)
                .text_color(h.muted)
                .cursor_pointer()
                .hover(|s| s.bg(h.control_over))
                .children(faces.into_iter().map(|who| self.face(Some(who), 14.)))
                .child(n.to_string())
                .when(done, |d| d.child(oct("check", 12., h.done)))
                .on_click(action(move |p| p.flip_at(&at))),
        )
    }
    pub(super) fn face(&self, who: Option<&Person>, size: f32) -> Card {
        let round = if who.is_some_and(|w| w.kind == "Bot") { px(size / 4.) } else { px(size) };
        let shown = who.and_then(|w| self.pictures.get(&w.avatar_url)).cloned().flatten();
        let base = div().size(px(size)).rounded(round).bg(self.hub.hover).border_1().border_color(self.hub.line);
        match shown {
            Some(image) => base.child(img(image).size(px(size)).rounded(round)),
            None => base,
        }
    }

    // MARK: Writing

    /// Lines were picked for a comment. In either order: the pointer may have gone up.
    pub(super) fn comment_on(&mut self, range: DiffLineRange, suggest: Option<bool>) {
        self.menu = None;
        if !self.opened() {
            self.error = Some("This pull request is closed: comment on it in Summary.".into());
            return;
        }
        let mut range = range;
        if range.side() != range.end_side()
            && let Some(ix) = self.at.get(range.path().as_ref())
        {
            let place = |side: DiffSide, line: usize| {
                self.files[*ix].shown.source_lines().position(|(at, _)| at.side() == side && at.line() == line)
            };
            if place(range.side(), range.start()) > place(range.end_side(), range.end()) {
                range =
                    DiffLineRange::new(range.path().clone(), range.end_side(), range.end(), range.start()).with_end_side(range.side())
            }
        }
        // One whose lines are gone is moved to the lines picked for it.
        if let Some(ix) = self
            .editors
            .iter()
            .position(|e| !e.sending && matches!(&e.place, Place::Lines(r) if r.path() == range.path()) && self.lost(e))
        {
            let about = self.about(&range);
            let editor = &mut self.editors[ix];
            (editor.place, editor.about, editor.error) = (Place::Lines(range), about, None);
            self.focus = Some(editor.text.key.clone());
            return;
        }
        let text = if suggest == Some(true) {
            suggestion(&self.text_of(&range).iter().map(String::as_str).collect::<Vec<_>>())
        } else {
            String::new()
        };
        self.start(Place::Lines(range), &text);
    }
    pub(super) fn text_of(&self, range: &DiffLineRange) -> Vec<String> {
        let Some(file) = self.at.get(range.path().as_ref()).map(|ix| &self.files[*ix]) else { return Vec::new() };
        let left = range.end_side() == DiffSide::Original;
        let start = if range.side() == range.end_side() { range.start() } else { range.end() };
        (start..=range.end()).filter_map(|n| file.line(left, n).map(|t| t.trim_end_matches('\r').to_string())).collect()
    }
    pub(super) fn start(&mut self, place: Place, text: &str) {
        self.menu = None;
        if let Some(editor) = self.editors.iter_mut().find(|e| e.place == place) {
            if !text.is_empty() && !matches!(place, Place::Edit(_) | Place::Rewrite(..)) {
                let old = &editor.text.edit.text;
                editor.text.set(format!("{old}{}{text}", if old.is_empty() { "" } else { "\n" }));
            }
            self.focus = Some(editor.text.key.clone());
        } else {
            self.focus = Some(self.make(place, text));
        }
    }
    pub(super) fn make(&mut self, place: Place, text: &str) -> String {
        self.made += 1;
        let key = format!("draft-{}", self.made);
        let mut field = Field::new(&key, "Leave a comment", 20);
        field.set(text);
        let about = if let Place::Lines(range) = &place { self.about(range) } else { Vec::new() };
        self.editors.push(Editor {
            id: self.made,
            place,
            text: field,
            preview: None,
            sending: false,
            error: None,
            uploading: 0,
            about,
        });

        key
    }
    pub(super) fn review_editor(&mut self) {
        match self.editors.iter().find(|e| e.place == Place::Review) {
            Some(editor) => self.focus = Some(editor.text.key.clone()),
            None => self.start(Place::Review, ""),
        }
    }
    pub(super) fn drop_editor(&mut self, id: usize) {
        self.editors.retain(|e| e.id != id);
        self.selected = None;
        self.focus = Some(String::new());
    }
    pub(super) fn send(&mut self, id: usize, review: bool) {
        let Some(editor) = self.editors.iter().find(|e| e.id == id) else { return };
        let body = editor.text.edit.text.to_string();
        // A description may be left empty.
        if editor.sending
            || editor.uploading > 0
            || (body.trim().is_empty() && !matches!(editor.place, Place::Rewrite(Whose::Pull, _)))
            || self.why_not(editor, review).is_some()
        {
            return;
        }
        let side = |side: DiffSide| if side == DiffSide::Original { "LEFT" } else { "RIGHT" };
        let (pull, pending) = (self.pull_id(), self.pending.as_ref().map(|p| p.id.clone()));
        let params = match &editor.place {
            Place::Lines(r) => {
                json!({ "op": "comment", "pull": pull, "head": self.head(), "path": r.path().as_ref(), "body": body, "line": r.end(), "side": side(r.end_side()), "startLine": r.start(), "startSide": side(r.side()), "review": review })
            }
            Place::File(path) => {
                json!({ "op": "comment", "pull": pull, "head": self.head(), "path": path, "body": body, "review": review })
            }
            Place::Reply(thread) => {
                let Some(first) = self.threads.iter().find(|t| t.id == *thread).and_then(|t| t.comments.first()) else { return };
                if review && pending.is_none() {
                    json!({ "op": "startReply", "pull": pull, "thread": thread, "body": body })
                } else {
                    json!({ "op": "reply", "thread": thread, "comment": first.database_id, "body": body, "review": pending })
                }
            }
            Place::Edit(comment) => json!({ "op": "edit", "comment": comment, "body": body }),
            Place::Say => json!({ "op": "say", "pull": pull, "body": body }),
            Place::Rewrite(kind, id) => json!({ "op": "rewrite", "kind": kind.name(), "id": id, "body": body }),
            Place::Review => return,
        };
        if let Some(editor) = self.editors.iter_mut().find(|e| e.id == id) {
            (editor.sending, editor.error) = (true, None)
        }
        self.write(format!("editor/{id}"), params, move |p, good| {
            if good {
                p.editors.retain(|e| e.id != id);
                p.selected = None
            } else {
                let said = p.error.take();
                if let Some(editor) = p.editors.iter_mut().find(|e| e.id == id) {
                    (editor.sending, editor.error) = (false, said)
                }
            }
            ()
        });
    }
    /// Puts marks around what is selected in a box, or before each of its lines.
    fn mark_up(&mut self, id: usize, before: &'static str, after: &'static str) {
        let Some(editor) = self.editors.iter_mut().find(|e| e.id == id) else { return };
        let s = &mut editor.text;
        let (all, range) = (s.edit.text.clone(), s.selected_range());
        let (range, lines) = if after.is_empty() {
            let start = all[..range.start].rfind('\n').map_or(0, |at| at + 1);
            (start..range.end.max(start), true)
        } else {
            (range, false)
        };
        let held = &all[range.clone()];
        let made = if lines {
            held.split('\n')
                .enumerate()
                .map(|(n, line)| format!("{}{line}", if before == "1. " { format!("{}. ", n + 1) } else { before.to_string() }))
                .collect::<Vec<_>>()
                .join("\n")
        } else {
            format!("{before}{held}{after}")
        };
        let caret = if held.is_empty() && !lines { range.start + before.len() } else { range.start + made.len() };
        s.set(format!("{}{made}{}", &all[..range.start], &all[range.end..]));
        s.set_selected_range(caret..caret);
        self.focus = Some(s.key.clone());
    }
    pub(super) fn show_preview(&mut self, id: usize, on: bool) {
        let Some(at) = self.editors.iter().position(|e| e.id == id) else { return };
        let text = self.editors[at].text.edit.text.to_string();
        let repo = self.repo();
        self.editors[at].preview = on.then(|| told::clean(&text, &repo));
    }
    /// A text drawn, `ticks` saying whose and which it is where its task boxes can be pressed.
    pub(super) fn markdown(&self, view: &String, ticks: Option<(Whose, String, String)>) -> Card {
        let h = self.hub;
        let images = told::pictures(view)
            .into_iter()
            .filter_map(|url| Some((url.clone(), self.pictures.get(&url)?.clone()?)))
            .collect::<HashMap<_, _>>();
        let mut md = rune_kit::Markdown::new(view)
            .selectable(true)
            .images(move |url| images.get(told::address(url)).cloned())
            .on_link(|s: &mut Review, url| s.follow(url));
        if let Some((kind, id, key)) = ticks {
            md = md.key(key.clone()).on_task(move |p: &mut Review, _, at, on| p.check(kind, &id, &key, at, on))
        }
        let style = rune_kit::MarkdownStyle::neutral(h.dark)
            .body_font(TextStyle::new(14., 400.).lh(21.))
            .strong_weight(600.)
            .table_header_weight(600.)
            .text(h.fg)
            .link(h.accent)
            .muted(h.muted);
        Card::raw(crate::markup::render(md, &style, h.fg, None))
    }
    /// The words of a comment. Of one on lines, `on` is its thread, whose suggestions can be committed.
    pub(super) fn words(&self, kind: Whose, comment: &Comment, on: Option<&Thread>) -> Card {
        self.pieces_of(kind, comment, &comment.id, &comment.body, on)
    }
    fn pieces_of(&self, kind: Whose, comment: &Comment, key: &str, body: &str, on: Option<&Thread>) -> Card {
        let h = &self.hub;
        let fixes = on.map(|t| self.fixes(t)).unwrap_or_default();
        div().gap(8.).w_full().min_w_0().children(pieces(body).into_iter().enumerate().filter_map(|(n, piece)| {
            let key = format!("{key}/{n}");
            match (piece, on) {
                (Piece::Suggestion(lines), Some(thread)) => {
                    Some(self.suggestion(thread, comment, n, &lines, fixes.iter().find(|f| f.comment == comment.id && f.nth == n)))
                }
                (Piece::Fold(title, inner), _) => {
                    let (flip, open) = (format!("fold/{key}"), self.flipped.contains(&format!("fold/{key}")));
                    let title = told::plain(&title);
                    Some(
                        div()
                            .child(
                                div()
                                    .called(SharedString::from(flip.clone()))
                                    .horizontal()
                                    .items_center()
                                    .gap(6.)
                                    .cursor_pointer()
                                    .child(oct(if open { "chevron-down" } else { "chevron-right" }, 16., h.muted))
                                    .child(div().flex_1().min_w_0().child(title))
                                    .on_click(on_click(flip)),
                            )
                            .when(open, |d| d.child(div().pt(8.).child(self.pieces_of(kind, comment, &key, &inner, None)))),
                    )
                }
                _ => self
                    .texts
                    .get(&key)
                    .map(|view| self.markdown(view, comment.viewer_can_update.then(|| (kind, comment.id.clone(), key.clone())))),
            }
        }))
    }

    /// The box, with its tabs, its tools and its buttons.
    pub(super) fn editor(&self, editor: &Editor) -> Card {
        let (h, id) = (&self.hub, editor.id);
        let tab = |name: &'static str, on_it: bool, preview: bool| {
            div()
                .called((name, id))
                .h(32.)
                .px(12.)
                .horizontal()
                .items_center()
                .text_size(12.)
                .font_weight(500.)
                .cursor_pointer()
                .text_color(if on_it { h.fg } else { h.muted })
                .when(on_it, |d| d.bg(h.page).rounded_t(6.).border_1().border_b_0().border_color(h.line))
                .child(name)
                .on_click(action(move |p| p.show_preview(id, preview)))
        };
        let tool = |icon: &'static str, before: &'static str, after: &'static str| {
            icon_button(h, (icon, id), icon, 26.).on_click(action(move |p| p.mark_up(id, before, after)))
        };
        let suggests =
            matches!(&editor.place, Place::Lines(r) if r.end_side() == DiffSide::Modified && r.side() == DiffSide::Modified);
        let pending = self.pending.is_some();
        let (at_once, later) = (self.why_not(editor, false), self.why_not(editor, true));
        let why = if pending { later } else { at_once.or(later) };
        let off = editor.text.edit.text.trim().is_empty() || editor.sending || editor.uploading > 0;
        let send = |name: &'static str, kind: Kind, review: bool| {
            let off = off || (if review { later } else { at_once }).is_some();
            button(h, (name, id), if editor.sending { "Sending…" } else { name }, kind, true, off)
                .when(!off, |d| d.on_click(action(move |p| p.send(id, review))))
        };
        let tools = div()
            .horizontal()
            .flex_1()
            .justify_end()
            .overflow_hidden()
            .items_center()
            .pr(4.)
            .when(suggests, |d| {
                d.child(icon_button(h, ("suggestion", id), "file-diff", 26.).on_click(action(move |p| {
                    if let Some(Place::Lines(r)) = p.editors.iter().find(|e| e.id == id).map(|e| e.place.clone()) {
                        let text = p.text_of(&r);
                        let text = suggestion(&text.iter().map(String::as_str).collect::<Vec<_>>());
                        p.start(Place::Lines(r), &text)
                    }
                })))
            })
            .child(tool("heading", "### ", ""))
            .child(tool("bold", "**", "**"))
            .child(tool("italic", "_", "_"))
            .child(tool("quote", "> ", ""))
            .child(tool("code", "`", "`"))
            .child(tool("link", "[", "](url)"))
            .child(tool("list-ordered", "1. ", ""))
            .child(tool("list-unordered", "- ", ""))
            .child(tool("tasklist", "- [ ] ", ""));
        let body = match &editor.preview {
            Some(view) => div().min_h(96.).p(12.).child(if editor.text.edit.text.trim().is_empty() {
                div().text_color(h.muted).child("Nothing to preview")
            } else {
                self.markdown(view, None)
            }),
            None => div()
                .child(div().p(4.).child(field(&editor.text, h.fg).text_size(14.).line_height(20.).text_color(h.fg)))
                .children(self.files_foot(editor)),
        };
        let buttons = match editor.place {
            Place::Review | Place::Say => None,
            Place::Rewrite(Whose::Pull, _) => {
                let off = editor.sending || editor.uploading > 0;
                Some(
                    div().child(
                        button(
                            h,
                            ("Update comment", id),
                            if editor.sending { "Sending…" } else { "Update comment" },
                            Kind::Primary,
                            true,
                            off,
                        )
                        .when(!off, |d| d.on_click(action(move |p| p.send(id, false)))),
                    ),
                )
            }
            Place::Edit(_) | Place::Rewrite(..) => Some(div().child(send("Update comment", Kind::Primary, false))),
            _ if pending => Some(div().horizontal().gap(8.).child(send(
                if matches!(editor.place, Place::Reply(_)) { "Add review reply" } else { "Add review comment" },
                Kind::Primary,
                true,
            ))),
            _ => Some(
                div()
                    .horizontal()
                    .gap(8.)
                    .child(send(if matches!(editor.place, Place::Reply(_)) { "Reply" } else { "Comment" }, Kind::Plain, false))
                    .child(send("Start a review", Kind::Primary, true)),
            ),
        };
        div()
            .w_full()
            .gap(8.)
            .font_family(UI)
            .text_size(14.)
            .line_height(20.)
            .text_color(h.fg)
            .child(
                div()
                    .called(("box", id))
                    .w_full()
                    .rounded(6.)
                    .border_1()
                    .border_color(h.line)
                    .bg(h.page)
                    .child(
                        div()
                            .horizontal()
                            .items_end()
                            .w_full()
                            .bg(h.ground)
                            .rounded_t(6.)
                            .border_b_1()
                            .border_color(h.line)
                            .child(tab("Write", editor.preview.is_none(), false))
                            .child(tab("Preview", editor.preview.is_some(), true))
                            .child(tools),
                    )
                    .child(body),
            )
            .children(why.map(|said| div().text_size(12.).text_color(h.muted).child(said)))
            .children(editor.error.clone().map(|said| {
                div()
                    .horizontal()
                    .gap(6.)
                    .text_size(12.)
                    .text_color(h.bad)
                    .child(oct("alert", 14., h.bad))
                    .child(div().flex_1().min_w_0().child(said))
            }))
            .children(buttons.map(|buttons| {
                div()
                    .horizontal()
                    .justify_end()
                    .gap(8.)
                    .child(button(h, ("Cancel", id), "Cancel", Kind::Quiet, true, false).on_click(action(move |p| p.drop_editor(id))))
                    .child(buttons)
            }))
            .when(editor.place == Place::Say, |d| d.child(self.say_buttons(editor)))
    }

    // MARK: What is said

    /// A thread, or a box of its own, under a line or a file's header.
    pub(super) fn card(&self, id: &str, now: i64) -> Card {
        let h = &self.hub;
        let frame = |inner: Card| {
            div().w_full().p(8.).child(
                inner
                    .w_full()
                    .max_w(738.)
                    .rounded(6.)
                    .border_1()
                    .border_color(h.line)
                    .bg(h.page)
                    .font_family(UI)
                    .text_size(14.)
                    .line_height(20.)
                    .text_color(h.fg),
            )
        };
        if let Some(editor) =
            id.strip_prefix("e/").and_then(|n| n.parse().ok()).and_then(|n: usize| self.editors.iter().find(|e| e.id == n))
        {
            let side = |side: DiffSide| if side == DiffSide::Original { 'L' } else { 'R' };
            let (title, bold) = match &editor.place {
                Place::Lines(r) if r.start() == r.end() && r.side() == r.end_side() => {
                    ("Add a comment on line", format!("{}{}", side(r.side()), r.end()))
                }
                Place::Lines(r) => {
                    ("Add a comment on lines", format!("{}{} to {}{}", side(r.side()), r.start(), side(r.end_side()), r.end()))
                }
                _ => ("Add a comment on this file", String::new()),
            };
            return frame(
                div()
                    .p(8.)
                    .gap(8.)
                    .child(
                        div()
                            .horizontal()
                            .gap(4.)
                            .text_size(12.)
                            .text_color(h.muted)
                            .child(title)
                            .child(div().text_color(h.fg).font_weight(600.).child(bold)),
                    )
                    .child(self.editor(editor)),
            );
        }
        let Some(thread) = id.strip_prefix("t/").and_then(|id| self.threads.iter().find(|t| t.id == id)) else { return div() };
        let (title, bold) = thread.title();
        let (tid, flip) = (thread.id.clone(), thread.id.clone());
        let open = self.opened_out(thread);
        let label = |text: &'static str, color: Color| {
            div()
                .px(7.)
                .rounded_full()
                .border_1()
                .border_color(color.alpha(0.5))
                .text_size(12.)
                .line_height(18.)
                .text_color(color)
                .child(text)
        };
        let head = div()
            .called(SharedString::from(format!("h/{tid}")))
            .horizontal()
            .items_center()
            .gap(8.)
            .h(32.)
            .px(8.)
            .cursor_pointer()
            .text_size(12.)
            .text_color(h.muted)
            .when(open, |d| d.border_b_1().border_color(h.line))
            .child(div().size(24.).horizontal().items_center().justify_center().child(oct(
                if open { "chevron-down" } else { "chevron-right" },
                16.,
                h.muted,
            )))
            .child(div().horizontal().gap(4.).child(title).child(div().text_color(h.fg).font_weight(600.).child(bold)))
            .when(thread.is_resolved, |d| d.child(label("Resolved", h.done)))
            .when(!open, |d| d.child(count(h, thread.comments.len())))
            .on_click(action(move |p| p.flip(&flip)));
        if !open {
            return frame(div().child(head));
        }
        frame(div().child(head).child(self.exchange(thread, now)))
    }
    /// What is said in a thread, the box to answer in and the button that resolves it.
    pub(super) fn exchange(&self, thread: &Thread, now: i64) -> Card {
        let h = &self.hub;
        let tid = thread.id.clone();
        let reply = self.editors.iter().find(|e| e.place == Place::Reply(tid.clone()));
        let can = if thread.is_resolved { thread.viewer_can_unresolve } else { thread.viewer_can_resolve };
        let (resolve, busy) = (thread.is_resolved, self.busy.contains(&format!("resolve/{tid}")));
        let (to, about) = (tid.clone(), tid.clone());
        div()
            .children(thread.comments.iter().enumerate().map(|(nth, comment)| self.comment(thread, comment, nth, now)))
            .when(thread.viewer_can_reply, |d| {
                d.child(
                    div()
                        .px(8.)
                        .pb(8.)
                        .when(thread.comments.len() < 2, |d| d.pt(8.).border_t_1().border_color(h.line_soft))
                        .when(thread.comments.len() > 1, |d| d.bg(h.ground))
                        .child(match reply {
                            Some(editor) => self.editor(editor),
                            None => div()
                                .called(SharedString::from(format!("r/{tid}")))
                                .h(32.)
                                .px(9.)
                                .horizontal()
                                .items_center()
                                .rounded(6.)
                                .border_1()
                                .border_color(h.line)
                                .bg(h.page)
                                .text_color(h.muted)
                                .cursor_text()
                                .child("Write a reply")
                                .on_click(action(move |p| p.start(Place::Reply(to.clone()), ""))),
                        }),
                )
            })
            .when(can || resolve, |d| {
                d.child(
                    div()
                        .horizontal()
                        .items_center()
                        .gap(8.)
                        .p(8.)
                        .border_t_1()
                        .border_color(h.line)
                        .when(can, |d| {
                            d.child(
                                button(
                                    h,
                                    SharedString::from(format!("s/{tid}")),
                                    if resolve { "Unresolve comment" } else { "Resolve comment" },
                                    Kind::Plain,
                                    false,
                                    busy,
                                )
                                .when(!busy, |d| d.on_click(action(move |p| p.resolve(&about, !resolve)))),
                            )
                        })
                        .when(resolve, |d| {
                            d.child(
                                div()
                                    .horizontal()
                                    .gap(4.)
                                    .text_size(12.)
                                    .text_color(h.muted)
                                    .children(
                                        thread
                                            .resolved_by
                                            .as_ref()
                                            .map(|w| div().font_weight(600.).text_color(h.fg).child(w.login.clone())),
                                    )
                                    .child("marked this thread as resolved"),
                            )
                        }),
                )
            })
    }
    fn resolve(&mut self, thread: &str, on: bool) {
        self.write(format!("resolve/{thread}"), json!({ "op": "resolve", "thread": thread, "on": on }), {
            let thread = thread.to_string();
            move |p, good| {
                if good {
                    p.flipped.remove(&thread);
                    p.flipped.remove(&format!("talk/{thread}"));
                }
            }
        });
    }
    fn comment(&self, thread: &Thread, comment: &Comment, nth: usize, now: i64) -> Card {
        let h = &self.hub;
        let cid = comment.id.clone();
        let id = |name: &'static str| SharedString::from(SharedString::from(format!("{name}/{cid}")));
        let is = |menu: Menu| self.menu.as_ref() == Some(&menu);
        let url = comment.url.clone();
        let menu = Menu::Comment(cid.clone());
        let head = div()
            .horizontal()
            .items_center()
            .gap(8.)
            .w_full()
            .child(self.face(comment.author.as_ref(), 24.))
            .child(div().font_weight(600.).min_w_0().truncate().child(comment.who().to_string()))
            .child(
                div()
                    .called(id("when"))
                    .text_size(12.)
                    .text_color(h.muted)
                    .cursor_pointer()
                    .border_b_1()
                    .border_color(h.muted.alpha(0.6))
                    .line_height(16.)
                    .child(ago(&comment.created_at, now))
                    .on_click(action(move |p| p.open(url.clone()))),
            )
            .when(comment.last_edited_at.is_some(), |d| d.child(div().text_size(12.).text_color(h.muted).child("edited")))
            .child(div().flex_1())
            .when(comment.pending(), |d| d.child(self.badge("Pending").text_color(h.warn).border_color(h.warn)))
            .children(self.role(comment).map(|role| self.badge(role)))
            .child(
                div()
                    .child(icon_button(h, id("more"), "kebab-horizontal", 28.).on_click(action({
                        let menu = menu.clone();
                        move |p| p.open_menu(menu.clone())
                    })))
                    .when(is(menu), |d| d.child(hung(true, self.comment_menu(Some(thread), Whose::Thread, comment))))
                    .when(is(Menu::Hide(cid.clone())), |d| d.child(hung(true, self.hide_menu(&cid)))),
            );
        let editing = self.editors.iter().find(|e| e.place == Place::Edit(cid.clone()));
        let shut = comment.is_minimized && !self.flipped.contains(&cid);
        let flip = cid.clone();
        let words = if let Some(editor) = editing {
            self.editor(editor)
        } else if shut {
            self.hidden(comment, flip)
        } else {
            self.words(Whose::Thread, comment, Some(thread))
        };
        let foot = self.reactions(comment, shut);
        let reply = nth > 0;
        div().w_full().px(12.).py(8.).when(reply, |d| d.bg(h.ground)).child(head).child(
            div()
                .w_full()
                .pt(6.)
                .when(reply, |d| d.pl(32.).child(div().absolute().left(11.).top_0().bottom_0().w(1.).bg(h.line_soft)))
                .child(words)
                .child(foot),
        )
    }
    /// Who somebody is to the pull request.
    pub(super) fn role(&self, comment: &Comment) -> Option<&'static str> {
        if comment.who() == self.author() {
            return Some("Author");
        }
        Some(match comment.author_association.as_str() {
            "OWNER" => "Owner",
            "MEMBER" => "Member",
            "COLLABORATOR" => "Collaborator",
            "CONTRIBUTOR" => "Contributor",
            "FIRST_TIME_CONTRIBUTOR" | "FIRST_TIMER" => "First-time contributor",
            _ => return None,
        })
    }
    /// What stands for a comment that was hidden.
    pub(super) fn hidden(&self, comment: &Comment, flip: String) -> Card {
        let h = &self.hub;
        let why = comment
            .minimized_reason
            .clone()
            .filter(|r| !r.is_empty())
            .unwrap_or_else(|| "hidden".into())
            .to_lowercase()
            .replace('_', "-");
        div()
            .horizontal()
            .items_center()
            .gap(8.)
            .text_size(12.)
            .text_color(h.muted)
            .child(format!("This comment was marked as {why}."))
            .child(
                div()
                    .called(SharedString::from(format!("show/{}", comment.id)))
                    .text_color(h.accent)
                    .cursor_pointer()
                    .child("Show comment")
                    .on_click(action(move |p| p.flip(&flip))),
            )
    }
    /// The reactions under a comment.
    pub(super) fn reactions(&self, comment: &Comment, shut: bool) -> Card {
        let (h, cid) = (&self.hub, comment.id.clone());
        let reacted = comment.reaction_groups.iter().filter(|r| r.reactors.count > 0).filter_map(|r| {
            let glyph = REACTIONS.iter().find(|(name, _)| *name == r.content)?.1;
            let (to, what, on_it) = (cid.clone(), r.content.clone(), r.viewer_has_reacted);
            Some(
                div()
                    .called(SharedString::from(format!("x/{cid}/{what}")))
                    .h(26.)
                    .px(8.)
                    .horizontal()
                    .items_center()
                    .gap(6.)
                    .rounded_full()
                    .border_1()
                    .text_size(12.)
                    .cursor_pointer()
                    .map(|d| {
                        if on_it {
                            d.bg(h.accent_soft).border_color(h.accent)
                        } else {
                            d.border_color(h.line).hover(|s| s.bg(h.hover))
                        }
                    })
                    .child(glyph)
                    .child(r.reactors.count.to_string())
                    .on_click(action(move |p| p.react(&to, &what, !on_it))),
            )
        });
        let react = Menu::React(cid.clone());
        let open = self.menu.as_ref() == Some(&react);
        div()
            .horizontal()
            .flex_wrap()
            .items_center()
            .gap(6.)
            .pt(8.)
            .when(comment.viewer_can_react && !shut, |d| {
                d.child(
                    div()
                        .child(
                            icon_button(h, SharedString::from(format!("smile/{cid}")), "smiley", 26.)
                                .rounded_full()
                                .border_1()
                                .border_color(h.line)
                                .on_click(action(move |p| p.open_menu(react.clone()))),
                        )
                        .when(open, |d| d.child(hung(false, self.react_menu(comment)))),
                )
            })
            .children(reacted)
    }
    pub(super) fn comment_menu(&self, thread: Option<&Thread>, kind: Whose, comment: &Comment) -> Card {
        let h = &self.hub;
        let lead = |icon: &'static str| Some(oct(icon, 16., h.muted));
        let (url, quote, tid) = (
            comment.url.clone(),
            comment.body.lines().map(|l| format!("> {l}")).collect::<Vec<_>>().join("\n") + "\n\n",
            thread.map(|t| Place::Reply(t.id.clone())).unwrap_or(Place::Say),
        );
        let (edit, words, hide, show, gone) =
            (comment.id.clone(), comment.body.clone(), comment.id.clone(), comment.id.clone(), comment.id.clone());
        let sure = self.copied.as_deref() == Some(&format!("delete/{}", comment.id));
        let review = comment.id.clone();
        let dismisses = kind == Whose::Review
            && self
                .talk
                .as_ref()
                .and_then(|t| t.told.iter().find(|e| e.said.id == review))
                .is_some_and(|e| self.can_dismiss(&e.state));
        let body = div()
            .py(8.)
            .child(item(h, "link", lead("link"), "Copy link", false).on_click(action(move |p| p.copy("link", url.clone()))))
            .when(thread.map_or(!self.unread(), |t| t.viewer_can_reply), |d| {
                d.child(item(h, "quote", lead("quote"), "Quote reply", false).on_click(action(move |p| p.start(tid.clone(), &quote))))
            })
            .when(comment.viewer_can_update || comment.viewer_can_minimize || comment.viewer_can_delete, |d| d.child(rule(h)))
            .when(comment.viewer_can_update, |d| {
                d.child(item(h, "edit", lead("pencil"), "Edit", false).on_click(action(move |p| {
                    p.start(if kind == Whose::Thread { Place::Edit(edit.clone()) } else { Place::Rewrite(kind, edit.clone()) }, &words)
                })))
            })
            .when(comment.viewer_can_minimize, |d| {
                d.child(if comment.is_minimized {
                    item(h, "show", lead("eye"), "Unhide", false).on_click(action(move |p| {
                        p.menu = None;
                        p.write(format!("hide/{show}"), json!({ "op": "hide", "comment": show, "reason": null }), |_, _| {});
                    }))
                } else {
                    item(h, "hide", lead("x"), "Hide", false).on_click(action(move |p| p.open_menu(Menu::Hide(hide.clone()))))
                })
            })
            .when(dismisses, |d| {
                d.child(item(h, "dismiss", lead("x"), "Dismiss review", false).on_click(action(move |p| p.start_dismiss(&review))))
            })
            .when(comment.viewer_can_delete && matches!(kind, Whose::Thread | Whose::Comment), |d| {
                d.child(rule(h)).child(
                    item(h, "delete", Some(oct("trash", 16., h.bad)), if sure { "Delete this comment?" } else { "Delete" }, false)
                        .text_color(h.bad)
                        .on_click(action(move |p| {
                            // Asked twice, in place of GitHub's dialog.
                            let key = format!("delete/{gone}");
                            if !p.sure(&key) {
                                return;
                            }
                            p.menu = None;
                            p.write(
                                key,
                                if kind == Whose::Thread {
                                    json!({ "op": "delete", "comment": gone })
                                } else {
                                    json!({ "op": "erase", "id": gone })
                                },
                                |_, _| {},
                            );
                        })),
                )
            });
        popup(h, Anchor::TopRight, 200., body, Review::shut_menu)
    }
    pub(super) fn hide_menu(&self, comment: &str) -> Card {
        let h = &self.hub;
        let body = div().py(8.).child(heading(h, "Choose a reason")).children(REASONS.iter().map(|(reason, name)| {
            let comment = comment.to_string();
            item(h, *reason, None, *name, false).on_click(action(move |p| {
                p.menu = None;
                p.write(format!("hide/{comment}"), json!({ "op": "hide", "comment": comment, "reason": reason }), |_, _| {});
            }))
        }));
        popup(h, Anchor::TopRight, 200., body, Review::shut_menu)
    }
    fn react_menu(&self, comment: &Comment) -> Card {
        let h = &self.hub;
        let body = div().p(6.).horizontal().gap(2.).children(REACTIONS.iter().map(|(name, glyph)| {
            let (to, mine) = (comment.id.clone(), comment.reaction_groups.iter().any(|r| r.content == *name && r.viewer_has_reacted));
            div()
                .called(*name)
                .size(32.)
                .horizontal()
                .items_center()
                .justify_center()
                .rounded(6.)
                .text_size(16.)
                .cursor_pointer()
                .when(mine, |d| d.bg(h.accent_soft))
                .hover(|s| s.bg(h.hover))
                .child(*glyph)
                .on_click(action(move |p| p.react(&to, name, !mine)))
        }));
        popup(h, Anchor::TopLeft, 286., body, Review::shut_menu)
    }
    fn react(&mut self, comment: &str, content: &str, on: bool) {
        self.menu = None;
        self.write(
            format!("react/{comment}/{content}"),
            json!({ "op": "react", "comment": comment, "content": content, "on": on }),
            |_, _| {},
        );
    }

    // MARK: Suggestions

    /// The suggestions in a thread that can be committed.
    pub(super) fn fixes(&self, thread: &Thread) -> Vec<Fix> {
        if self.blocked(thread).is_some() {
            return Vec::new();
        }
        let Some(end) = thread.line else { return Vec::new() };
        let start = thread.start_line.unwrap_or(end);
        thread
            .comments
            .iter()
            .filter(|c| !c.pending())
            .flat_map(|c| {
                pieces(&c.body).into_iter().enumerate().filter_map(move |(nth, piece)| match piece {
                    Piece::Suggestion(lines) => {
                        let by = c.author.as_ref().map_or(String::new(), |a| format!("Suggested by @{}", a.login));
                        Some(Fix { comment: c.id.clone(), nth, path: thread.path.clone(), start, end, lines, by })
                    }
                    _ => None,
                })
            })
            .collect()
    }
    fn blocked(&self, thread: &Thread) -> Option<&'static str> {
        let Some(data) = &self.data else { return Some("The changes are being read.") };
        let own = data.pull.author.as_ref().is_some_and(|a| a.login == data.viewer.login);
        if data.pull.state != "OPEN" {
            Some("Suggestions cannot be applied while the pull request is closed.")
        } else if thread.is_resolved {
            Some("Suggestions cannot be applied to resolved comments.")
        } else if thread.is_outdated || thread.line.is_none() {
            Some("This suggestion is outdated and cannot be applied.")
        } else if thread.left() || thread.start_diff_side.as_deref() == Some("LEFT") {
            Some("Suggestions cannot be applied on deleted lines.")
        } else if self.range.is_some() {
            Some("Suggestions cannot be applied while viewing a subset of changes.")
        } else if data.pull.head_repository.is_none()
            || !(own || (data.can_write && (!data.pull.is_cross_repository || data.pull.maintainer_can_modify)))
        {
            Some("Only those who can write to this branch can apply suggestions.")
        } else {
            None
        }
    }
    fn suggestion(&self, thread: &Thread, comment: &Comment, nth: usize, lines: &[String], fix: Option<&Fix>) -> Card {
        let h = &self.hub;
        let key = format!("{}/{nth}", comment.id);
        let (path, end) = (thread.path.clone(), thread.line.unwrap_or(0));
        let old = if end > 0 {
            self.text_of(&DiffLineRange::new(
                path,
                if thread.left() { DiffSide::Original } else { DiffSide::Modified },
                thread.start_line.unwrap_or(end).min(end),
                end,
            ))
        } else {
            Vec::new()
        };
        let line = |mark: &'static str, text: &str, tint: DiffTint| {
            div()
                .horizontal()
                .w_full()
                .bg(tint.line)
                .child(div().w(24.).bg(tint.number).text_center().child(mark))
                .child(div().flex_1().min_w_0().px(8.).child(if text.is_empty() { " ".to_string() } else { text.to_string() }))
        };
        let why = if comment.pending() { Some("Suggestions cannot be applied from pending reviews.") } else { self.blocked(thread) };
        let held = self.batch.iter().any(|f| f.comment == comment.id && f.nth == nth);
        let open = self.menu == Some(Menu::Apply(Some(key.clone())));
        let buttons = fix.map(|fix| {
            let (one, fix, off) = (key.clone(), fix.clone(), self.busy.contains("apply"));
            div()
                .horizontal()
                .justify_end()
                .gap(8.)
                .p(8.)
                .border_t_1()
                .border_color(h.line)
                .child(
                    button(
                        h,
                        SharedString::from(format!("b/{key}")),
                        if held { "Remove from batch" } else { "Add to batch" },
                        Kind::Plain,
                        true,
                        off,
                    )
                    .on_click(action(move |p| {
                        if held {
                            p.batch.retain(|f| (&f.comment, f.nth) != (&fix.comment, fix.nth))
                        } else if p.batch.iter().any(|f| f.path == fix.path && f.start <= fix.end && fix.start <= f.end) {
                            p.error = Some("The batch already has a suggestion for these lines.".into())
                        } else {
                            p.batch.push(fix.clone())
                        }
                        ()
                    })),
                )
                .when(self.batch.is_empty(), |d| {
                    d.child(
                        div()
                            .child(
                                button(h, SharedString::from(format!("a/{key}")), "Commit suggestion", Kind::Plain, true, off)
                                    .on_click(action(move |p| p.open_apply(Some(one.clone())))),
                            )
                            .when(open, |d| d.child(hung(true, self.apply_menu()))),
                    )
                })
        });
        div()
            .w_full()
            .rounded(6.)
            .border_1()
            .border_color(h.line)
            .bg(h.page)
            .child(div().px(12.).py(6.).border_b_1().border_color(h.line).text_size(12.).text_color(h.muted).child("Suggested change"))
            .child(
                div()
                    .font_family(self.family.clone())
                    .text_size(12.)
                    .line_height(20.)
                    .children(old.iter().map(|t| line("-", t, h.removed)))
                    .children(lines.iter().map(|t| line("+", t, h.added))),
            )
            .children(buttons)
            .when_some(why.filter(|_| fix.is_none()), |d, why| {
                d.child(div().px(12.).py(6.).border_t_1().border_color(h.line).text_size(12.).text_color(h.muted).child(why))
            })
    }
}
