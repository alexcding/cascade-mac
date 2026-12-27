//! The Summary tab of an open pull request: GitHub's "Conversation" page. What happened, one thing under another; how a merge
//! stands; a box to write in; and at the side who and what it is with. `told.rs` has its words, `threads.rs` its comments.
use std::time::{Duration, Instant};

use super::*;
use super::told::{Check, Bit, Entry, Event, Label, Line, Stand, Talk, Tone, bare, boxes_before, clean, hunk, rows, sentence, summed, toggled, took, verdict};

/// The most a row is wide, and the room for faces at its left.
const WIDE: f32 = 960.;
const LEAD: f32 = 56.;
/// What a menu at the side offers.
#[derive(Clone, Copy, PartialEq, Debug)]
pub enum Pick { Reviewers, Assignees, Labels, Milestone }
impl Pick {
    fn kind(self) -> &'static str { match self { Self::Reviewers | Self::Assignees => "people", Self::Labels => "labels", Self::Milestone => "milestones" } }
}
#[derive(Deserialize, Default, Clone)]
#[serde(rename_all = "camelCase", default)]
pub struct Choice { pub id: String, pub login: String, pub name: String, pub color: String, pub description: String, pub avatar_url: String }
/// Who wrote what: which of GitHub's changes a menu makes to it.
#[derive(Clone, Copy, PartialEq, Debug)]
pub enum Kind { Thread, Pull, Comment, Review }
impl Kind { pub fn name(self) -> &'static str { match self { Self::Pull => "pull", Self::Review => "review", _ => "comment" } } }
pub type Lit = Vec<(Line, Vec<(std::ops::Range<usize>, HighlightStyle)>)>;

fn color(tone: Tone, h: &Hub) -> Hsla { match tone { Tone::Plain => h.muted, Tone::Good => h.good, Tone::Bad => h.bad, Tone::Done => h.done } }
/// An icon in a round, filled where it says something.
fn round(h: &Hub, icon: &str, tone: Tone, size: f32) -> Div {
    let plain = tone == Tone::Plain;
    div().flex_shrink_0().size(px(size)).rounded_full().flex().items_center().justify_center().border_2().border_color(h.page).bg(if plain { h.control_over } else { color(tone, h) }).child(oct(icon, size / 2., if plain { h.muted } else { white() }))
}
fn chip(h: &Hub, label: &Label) -> Div {
    let own: Hsla = rgb(u32::from_str_radix(&label.color, 16).unwrap_or(0xededed)).into();
    let c = own.to_rgb();
    let dark = c.r * 0.2126 + c.g * 0.7152 + c.b * 0.0722 < 0.55;
    div().flex_shrink_0().px(px(8.)).h(px(20.)).flex().items_center().rounded_full().text_size(px(12.)).font_weight(FontWeight::MEDIUM).border_1().child(label.name.clone())
        .map(|d| if h.dark { d.bg(own.opacity(0.18)).border_color(own.opacity(0.4)).text_color(Hsla { l: own.l.max(0.72), ..own }) } else { d.bg(own).border_color(own).text_color(if dark { white() } else { h.fg }) })
}
/// How the checks of a commit stand, small.
fn mark(h: &Hub, state: &str) -> Option<Svg> {
    Some(match state { "SUCCESS" => oct("check", 16., h.good), "FAILURE" | "ERROR" => oct("x", 16., h.bad), "PENDING" | "EXPECTED" => oct("dot-fill", 16., h.warn), _ => return None })
}
fn branch(h: &Hub, name: &str) -> Div { div().min_w_0().px(px(6.)).rounded(px(6.)).bg(h.accent_soft).text_color(h.accent).font_family(MONO).text_size(px(12.)).child(name.to_string()) }

impl Review {
    // MARK: Reading

    /// The tab the app shows, while someone goes on looking at it: it is read again once what it has is old.
    pub fn show(&mut self, summary: bool, cx: &mut Context<Self>) { self.shows(summary, 30, cx) }
    /// The person came to it: it is read again however new what it has is, which stays on screen until the answer comes.
    pub fn visit(&mut self, summary: bool, cx: &mut Context<Self>) { self.shows(summary, 0, cx) }
    fn shows(&mut self, summary: bool, old: u64, cx: &mut Context<Self>) {
        let tab = if summary { Tab::Talk } else { Tab::Files };
        if self.tab != tab { (self.tab, self.menu) = (tab, None); cx.notify() }
        match tab {
            Tab::Talk => if !self.talking && (self.stale || self.due(self.unread(), self.talk_failed.is_some(), self.talked, old)) { self.read_talk(cx) },
            Tab::Files => if !self.loading && self.due(self.data.is_none(), self.failed.is_some(), self.loaded, old) { self.load(cx) },
        }
    }
    /// Whether what a tab shows is to be read unasked: never read, or older than so many seconds. While GitHub's allowance is low
    /// only what was never tried is; the person can still ask, with Refresh or Try again.
    fn due(&self, missing: bool, failed: bool, read: Option<Instant>, old: u64) -> bool {
        let rests = self.rests.is_some_and(|until| Instant::now() < until);
        if missing { !(rests && failed) } else { !rests && read.is_some_and(|at| at.elapsed() >= Duration::from_secs(old)) }
    }
    /// Reads nothing again unasked for so many seconds.
    pub(super) fn rest(&mut self, seconds: u64) { self.rests = (seconds > 0).then(|| Instant::now() + Duration::from_secs(seconds)) }
    /// GitHub would not answer: when it is for having been asked too much, it is let be a while.
    pub(super) fn refused(&mut self, said: &str) { if said.to_lowercase().contains("rate limit") { self.rest(300) } }
    /// Turns the tab from inside, which the app hears of.
    fn turn(&mut self, tab: Tab, cx: &mut Context<Self>) {
        if self.tab == tab { return }
        self.visit(tab == Tab::Talk, cx);
        (self.tell)(json!({ "type": "tab", "tab": if tab == Tab::Talk { "summary" } else { "changes" } }));
    }
    /// Whether the conversation was never read: at most its description is here.
    pub(super) fn unread(&self) -> bool { self.talk.as_ref().is_none_or(|talk| talk.brief) }
    pub(super) fn read_talk(&mut self, cx: &mut Context<Self>) {
        (self.talking, self.stale) = (true, false);
        // The first time, the description comes ahead of the rest. One that does not is told of by the rest.
        if self.talk.is_none() {
            self.talk_failed = None;
            self.call("pullRequests.description", json!({}), |page, answer, cx| {
                if page.talk.is_some() || page.talk_failed.is_some() { return }
                let Some(talk) = answer.ok().and_then(|v| serde_json::from_value::<Talk>(bare(v)).ok()) else { return };
                if let Some(author) = &talk.pull.said.author { page.want(author.avatar_url.clone(), json!({})) }
                page.talk = Some(Rc::new(Talk { brief: true, ..talk }));
                page.read_threads(cx);
                page.lay_rows();
            });
        }
        self.asked += 1;
        let (asked, turn) = (self.asked, self.turn);
        self.call("pullRequests.conversation", json!({}), move |page, answer, cx| {
            // Another was asked for since, and tells more.
            if page.asked != asked { return }
            page.talking = false;
            // Something was done meanwhile that this may not have.
            if page.turn != turn && !page.unread() { page.stale = true; if page.tab == Tab::Talk && page.busy.is_empty() { page.read_talk(cx) } return }
            match answer.and_then(|v| serde_json::from_value::<Talk>(bare(v)).map_err(|e| e.to_string())) {
                Ok(talk) => { page.talk_failed = None; page.take_talk(talk, cx) }
                Err(said) => { page.refused(&said); if page.unread() { page.talk_failed = Some(said) } else { page.error = Some(said) } }
            }
            page.read_ahead(cx);
        });
        cx.notify();
    }
    /// What the other tab shows is read a moment after the first has come.
    pub(super) fn read_ahead(&mut self, cx: &mut Context<Self>) {
        if self.ahead { return }
        self.ahead = true;
        cx.spawn(async move |page, cx| {
            cx.background_executor().timer(std::time::Duration::from_millis(600)).await;
            _ = page.update(cx, |page, cx| {
                if page.data.is_none() && !page.loading { page.load(cx) }
                if page.unread() && !page.talking { page.read_talk(cx) }
            });
        }).detach();
    }
    /// Reads it again in a while: GitHub is still working something out.
    pub(super) fn read_later(&mut self, seconds: u64, cx: &mut Context<Self>) {
        cx.spawn(async move |page, cx| {
            cx.background_executor().timer(std::time::Duration::from_secs(seconds)).await;
            _ = page.update(cx, |page, cx| if page.tab == Tab::Talk { if !page.talking { page.read_talk(cx) } } else { page.stale = true });
        }).detach();
    }
    fn take_talk(&mut self, talk: Talk, cx: &mut Context<Self>) {
        self.talked = Some(Instant::now());
        self.rest(talk.rest);
        (self.threads, self.pending) = (talk.threads.clone(), talk.pending.clone());
        if self.busy.is_empty() { self.turned.clear() }
        let pull = &talk.pull;
        let faces = pull.assignees.nodes.iter().chain(&pull.participants.nodes).chain([&talk.viewer]).chain(pull.said.author.iter()).map(|p| p.avatar_url.clone())
            .chain(talk.reviewers().into_iter().map(|(p, _)| p.avatar_url)).chain(talk.told.iter().flat_map(|e| [e.said.author.as_ref().map(|p| p.avatar_url.clone()), e.actor.as_ref().map(|p| p.avatar_url.clone()),
                e.commit.author.as_ref().map(|a| a.user.as_ref().map(|u| u.avatar_url.clone()).filter(|u| !u.is_empty()).unwrap_or(a.avatar_url.clone()))]).flatten());
        for face in faces.collect::<Vec<_>>() { self.want(face, json!({})) }
        // New commits: the changes shown are of the ones before.
        if self.data.as_ref().is_some_and(|d| d.pull.head_ref_oid != talk.pull.head_ref_oid) && !self.loading { self.load(cx) }
        if talk.pull.state == "OPEN" && talk.stand() == Stand::Checking && talk.rest == 0 { if self.tried < 6 { self.tried += 1; self.read_later(2, cx) } } else { self.tried = 0 }
        self.talk = Some(Rc::new(talk));
        self.read_threads(cx);
        self.lay_rows();
        if self.tab == Tab::Talk && let Some(end) = self.leads.take() { self.go(&end, cx) }
        cx.notify();
    }
    /// Lays the rows out anew, keeping the reader's place and what is measured of those that stay.
    pub(super) fn lay_rows(&mut self) {
        let Some(talk) = self.talk.clone() else { return };
        let rows = rows(&talk, self.narrow);
        let keys: Vec<String> = rows.iter().map(|r| r.key(&talk)).collect();
        let head = keys.iter().zip(&self.keys).take_while(|(a, b)| a == b).count();
        let tail = keys[head..].iter().rev().zip(self.keys[head..].iter().rev()).take_while(|(a, b)| a == b).count();
        self.list.splice(head..self.keys.len() - tail, keys.len() - tail - head);
        self.list.remeasure();
        (self.rows, self.keys) = (rows, keys);
    }
    /// The words of everything written, made ready to draw: (its place, its text), and whose they are.
    pub(super) fn written(&self) -> Vec<(String, Vec<(String, String)>)> {
        let repo = self.repo();
        let mut out: Vec<(String, Vec<(String, String)>)> = Vec::new();
        let mut add = |c: &Comment, plain: bool| { let mut all = Vec::new(); gather(&c.id, &c.body, plain, &repo, &mut all); out.push((c.id.clone(), all)) };
        for c in self.threads.iter().flat_map(|t| &t.comments) { add(c, false) }
        if let Some(talk) = &self.talk { add(&talk.pull.said, true); for e in &talk.told { if !e.said.body.is_empty() { add(&e.said, true) } } }
        out
    }
    /// The repository's address.
    pub(super) fn repo(&self) -> String { self.pull_url().split("/pull/").next().unwrap_or_default().to_string() }
    pub(super) fn pull_url(&self) -> &str { self.talk.as_ref().map(|t| t.pull.said.url.as_str()).or(self.data.as_ref().map(|d| d.pull.url.as_str())).unwrap_or("") }
    pub(super) fn pull_id(&self) -> &str { self.talk.as_ref().map(|t| t.pull.said.id.as_str()).or(self.data.as_ref().map(|d| d.pull.id.as_str())).unwrap_or("") }
    /// Asks GitHub where the pictures among some words are read from: it signs the address of one that was uploaded.
    pub(super) fn ask_shots(&mut self, node: &str, texts: &[(String, String)]) {
        let urls: Vec<String> = texts.iter().flat_map(|(_, text)| told::pictures(text)).filter(|url| !self.pictures.contains_key(url)).collect();
        if urls.is_empty() { return }
        for url in &urls { self.pictures.insert(url.clone(), None); }
        self.call("pullRequests.pictures", json!({ "node": node, "urls": urls.clone() }), move |page, answer, _| {
            // Asked for again with the next read, when GitHub could not say.
            let Ok(answer) = answer else { for url in &urls { page.pictures.remove(url); } return };
            for url in urls {
                match answer["at"][&url].as_str() {
                    Some(at) => (page.tell)(json!({ "type": "picture", "key": url, "url": at })),
                    None => { page.missing.insert(url); }
                }
            }
        });
    }
    /// The lines each thread was begun on. They are coloured away from the main thread, as reading a language's rules takes tens of
    /// milliseconds; until then they are plain, and those that have not changed stay as they are.
    pub(super) fn light(&mut self, cx: &mut Context<Self>) {
        use gpui_kit::component::{Rope, highlighter::SyntaxHighlighter};
        let mut old = std::mem::take(&mut self.hunks);
        let mut plain: Vec<(String, SharedString, Vec<Line>)> = Vec::new();
        for t in &self.threads {
            let lines = hunk(t);
            let kept = old.remove(&t.id).filter(|lit| lit.iter().map(|(line, _)| line).eq(&lines));
            let lit = kept.unwrap_or_else(|| {
                if !lines.is_empty() && let Some(file) = crate::diff::lines_of(&t.path, None) { plain.push((t.id.clone(), file.language().to_string().into(), lines.clone())) }
                Rc::new(lines.into_iter().map(|line| (line, Vec::new())).collect())
            });
            self.hunks.insert(t.id.clone(), lit);
        }
        if plain.is_empty() { return }
        let (theme, dark) = (self.hub.syntax(), self.hub.dark);
        let lit = cx.background_executor().spawn(async move {
            let mut known: HashMap<SharedString, SyntaxHighlighter> = HashMap::new();
            plain.into_iter().map(|(id, language, lines)| {
                let by = known.entry(language.clone()).or_insert_with(|| SyntaxHighlighter::new(&language));
                let lit: Lit = lines.into_iter().map(|line| {
                    let styles = if line.text.len() < 1000 { by.update(None, &Rope::from_str(&line.text), None); by.styles(&(0..line.text.len()), &*theme) } else { Vec::new() };
                    (line, styles)
                }).collect();
                (id, lit)
            }).collect::<Vec<_>>()
        });
        cx.spawn(async move |page, cx| {
            let lit = lit.await;
            _ = page.update(cx, |page, cx| {
                // The look was changed meanwhile, which colours them all again.
                if page.hub.dark != dark { return }
                for (id, lit) in lit {
                    if let Some(now) = page.hunks.get_mut(&id).filter(|now| now.iter().map(|(line, _)| line).eq(lit.iter().map(|(line, _)| line))) { *now = Rc::new(lit) }
                }
                cx.notify();
            });
        }).detach();
    }

    // MARK: Going somewhere

    /// Follows an address: to its place here if it is of this pull request, else to the browser.
    pub(super) fn follow(&mut self, url: &str, cx: &mut Context<Self>) {
        let own = url.strip_prefix(self.pull_url()).filter(|_| !self.pull_url().is_empty()).map(str::to_string);
        let Some(rest) = own else { return self.open(url.into(), cx) };
        let (path, end) = rest.split_once('#').unwrap_or((&rest, ""));
        let path = path.split('?').next().unwrap_or("").trim_matches('/');
        let tab = match path { "" => Tab::Talk, "files" | "changes" => Tab::Files, p if p.starts_with("commits/") => return self.show_commit(&p[8..].to_string(), cx), _ => return self.open(url.into(), cx) };
        self.turn(tab, cx);
        if !end.is_empty() { self.go(end, cx) }
    }
    /// A commit's changes, in the other tab.
    pub(super) fn show_commit(&mut self, oid: &str, cx: &mut Context<Self>) {
        // The commit is picked first, so that its changes alone are read, not all of them before.
        (self.tab, self.menu) = (Tab::Files, None);
        self.go(&format!("commit-{oid}"), cx);
        self.visit(false, cx);
        (self.tell)(json!({ "type": "tab", "tab": "changes" }));
        cx.notify()
    }
    /// Goes to where an address's end leads on GitHub's page.
    pub(super) fn go_talk(&mut self, end: &str, cx: &mut Context<Self>) {
        let Some(talk) = self.talk.clone().filter(|talk| !talk.brief) else { self.leads = Some(end.into()); return };
        let number = |lead: &str| end.strip_prefix(lead).and_then(|id| id.parse::<u64>().ok());
        let of = |id: u64, kind: &str| talk.told.iter().find(|e| e.said.database_id == id && e.kind == kind).map(|e| e.said.id.clone());
        let (row, lit) = if end.starts_with("issue-") { ("body".into(), talk.pull.said.id.clone()) }
            else if let Some(id) = number("issuecomment-").and_then(|n| of(n, "IssueComment")).or_else(|| number("pullrequestreview-").and_then(|n| of(n, "PullRequestReview"))) { (id.clone(), id) }
            else if let Some(id) = number("discussion_r").or(number("r")) {
                let Some((thread, comment)) = self.threads.iter().find_map(|t| Some((t.clone(), t.comments.iter().find(|c| c.database_id == id)?.id.clone()))) else { return };
                if !self.unfolded(&thread) { self.flip(&format!("talk/{}", thread.id), cx) }
                (thread.review, comment)
            } else { return };
        let Some(ix) = self.keys.iter().position(|k| *k == row) else { return };
        self.lit = Some(lit);
        self.list.scroll_to(ListOffset { item_ix: ix, offset_in_item: px(0.) });
        cx.notify();
    }
    /// Whether a thread is open in this tab: one that is resolved starts shut.
    pub(super) fn unfolded(&self, thread: &Thread) -> bool { thread.is_resolved == self.flipped.contains(&format!("talk/{}", thread.id)) }

    // MARK: Doing

    /// One thing done, with no more to it than the reading after it.
    fn act(&mut self, key: &str, params: Value, cx: &mut Context<Self>) { self.menu = None; self.write(key.into(), params, |_, _, _| {}); cx.notify() }
    /// A choice in a menu at the side, shown as made at once.
    fn choose(&mut self, key: String, on: bool, params: Value, cx: &mut Context<Self>) {
        self.turned.insert(key.clone(), on);
        self.write(key.clone(), params, move |p, good, _| if !good { p.turned.remove(&key); });
        cx.notify();
    }
    fn held(&self, key: &str, now: bool) -> bool { self.turned.get(key).copied().unwrap_or(now) }
    /// A task box pressed: the words it is in are written again.
    pub(super) fn check(&mut self, kind: Kind, id: &str, key: &str, at: usize, on: bool, cx: &mut Context<Self>) {
        let all = self.written();
        let Some((_, texts)) = all.iter().find(|(node, _)| node == id) else { return };
        let Some(here) = texts.iter().position(|(k, _)| k == key) else { return };
        let nth = texts[..here].iter().map(|(_, text)| boxes_before(text, text.len())).sum::<usize>() + boxes_before(&texts[here].1, at);
        let Some(comment) = self.words_of(id) else { return };
        let before = comment.body.clone();
        let Some(body) = toggled(&before, nth, on) else { return };
        comment.body = body.clone();
        self.read_threads(cx);
        let params = if kind == Kind::Thread { json!({ "op": "edit", "comment": id, "body": body }) } else { json!({ "op": "rewrite", "kind": kind.name(), "id": id, "body": body }) };
        let id = id.to_string();
        self.write(format!("check/{id}"), params, move |p, good, cx| if !good { if let Some(c) = p.words_of(&id).filter(|c| c.body == body) { c.body = before } p.read_threads(cx) });
    }
    /// What somebody wrote, by its id.
    fn words_of(&mut self, id: &str) -> Option<&mut Comment> {
        if let Some(c) = self.threads.iter_mut().flat_map(|t| &mut t.comments).find(|c| c.id == id) { return Some(c) }
        let talk = Rc::make_mut(self.talk.as_mut()?);
        if talk.pull.said.id == id { Some(&mut talk.pull.said) } else { talk.told.iter_mut().map(|e| &mut e.said).find(|c| c.id == id) }
    }
    /// Closes or opens the pull request again; what is in the box is said first.
    pub(super) fn close(&mut self, cx: &mut Context<Self>) {
        let Some(talk) = &self.talk else { return };
        let (op, pull) = (if talk.pull.state == "OPEN" { "close" } else { "reopen" }, talk.pull.said.id.clone());
        if self.busy.contains("close") || self.editors.iter().any(|e| e.place == Place::Say && e.uploading > 0) { return }
        let said = self.editors.iter().find(|e| e.place == Place::Say).map(|e| (e.id, e.text.read(cx).value().to_string())).filter(|(_, t)| !t.trim().is_empty());
        let Some((id, body)) = said else { return self.act("close", json!({ "op": op, "pull": pull }), cx) };
        if let Some(e) = self.editors.iter_mut().find(|e| e.id == id) { (e.sending, e.error) = (true, None) }
        self.write("close".into(), json!({ "op": "say", "pull": pull, "body": body }), move |p, good, cx| {
            if good { p.editors.retain(|e| e.id != id); p.act("close", json!({ "op": op, "pull": pull }), cx) }
            else { let said = p.error.take(); if let Some(e) = p.editors.iter_mut().find(|e| e.id == id) { (e.sending, e.error) = (false, said) } }
        });
        cx.notify();
    }
    /// Opens the merge box's words, those GitHub would have for this way of merging.
    fn start_merge(&mut self, auto: bool, window: &mut Window, cx: &mut Context<Self>) {
        let Some(talk) = self.talk.clone() else { return };
        let squash = talk.way_of(self.way.as_deref()) == "SQUASH";
        let (title, body) = if squash { (&talk.pull.squash_headline, &talk.pull.squash_body) } else { (&talk.pull.merge_headline, &talk.pull.merge_body) };
        self.title.update(cx, |s, cx| s.set_value(title.clone(), window, cx));
        self.note.update(cx, |s, cx| s.set_value(body.clone(), window, cx));
        // What is merged is what was there when it was begun, not what came since.
        (self.merging, self.about, self.menu) = (Some(auto), talk.commits(), None);
        cx.notify();
    }
    fn merge(&mut self, cx: &mut Context<Self>) {
        let (Some(talk), Some(auto)) = (self.talk.clone(), self.merging) else { return };
        if self.busy.contains("merge") || self.about != talk.commits() || !(auto || talk.may_merge(self.force) || talk.may_queue()) { return }
        let way = talk.way_of(self.way.as_deref());
        let mut params = json!({ "op": if auto { "autoMerge" } else { "merge" }, "pull": talk.pull.said.id, "head": talk.pull.head_ref_oid, "way": way });
        if auto { params["on"] = json!(true) }
        if way != "REBASE" && (auto || talk.stack.is_none()) { (params["headline"], params["message"]) = (json!(self.title.read(cx).value().to_string()), json!(self.note.read(cx).value().to_string())) }
        if !auto && talk.stack.is_some() { params["stack"] = json!(self.about.iter().map(|(number, head)| json!({ "number": number, "head": head })).collect::<Vec<_>>()) }
        self.write("merge".into(), params, |p, good, _| if good { p.merging = None });
        cx.notify();
    }
    /// Opens a menu of the side, and asks what it offers.
    fn open_pick(&mut self, pick: Pick, window: &mut Window, cx: &mut Context<Self>) {
        self.seek.update(cx, |s, cx| { s.set_value("", window, cx); s.focus(window, cx) });
        self.open_menu(Menu::Pick(pick), cx);
        self.ask_options("", cx);
    }
    pub(super) fn ask_options(&mut self, query: &str, cx: &mut Context<Self>) {
        let Some(Menu::Pick(pick)) = self.menu else { return };
        let (kind, query) = (pick.kind(), query.trim().to_string());
        self.sought += 1;
        let sought = self.sought;
        self.call("pullRequests.options", json!({ "kind": kind, "query": query }), move |page, answer, _| {
            if page.sought != sought { return }
            match answer {
                Ok(v) => {
                    let all: Vec<Choice> = serde_json::from_value(bare(v["all"].clone())).unwrap_or_default();
                    for c in &all { page.want(c.avatar_url.clone(), json!({})) }
                    page.options.insert(kind, all);
                }
                Err(said) => page.error = Some(said),
            }
        });
        cx.notify();
    }

    // MARK: Drawing

    pub(super) fn talk_view(&self, me: &Me) -> AnyElement {
        let (h, view) = (&self.hub, me.clone());
        let now = chrono_now();
        let rows = list(self.list.clone(), move |ix, _, cx| view.upgrade().map_or_else(|| div().into_any_element(), |page| page.read(cx).row(&view, ix, now, cx))).size_full();
        div().flex_1().min_h_0().w_full().flex().child(div().called("talk").relative().flex_1().min_w_0().h_full().child(rows).vertical_scrollbar(&self.list))
            .when(!self.narrow, |d| d.child(div().id("side").debug_selector(|| "side".into()).flex_shrink_0().w(px(296.)).h_full().overflow_y_scroll().border_l_1().border_color(h.line_soft).p(px(16.)).children(self.talk.as_ref().filter(|t| !t.brief).map(|t| self.side(me, t))))).into_any_element()
    }
    fn row(&self, me: &Me, ix: usize, now: i64, cx: &App) -> AnyElement {
        let (h, Some(talk), Some(row)) = (&self.hub, &self.talk, self.rows.get(ix)) else { return div().into_any_element() };
        let lead = if self.narrow { 0. } else { LEAD };
        let linked = !matches!(row, Entry::Merge | Entry::Say | Entry::Side | Entry::Wait);
        let (face, inner) = match row {
            Entry::Body => (talk.pull.said.author.as_ref(), self.said(me, Kind::Pull, &talk.pull.said, now)),
            Entry::Said(at) => (talk.told[*at].said.author.as_ref(), self.said(me, Kind::Comment, &talk.told[*at].said, now)),
            Entry::Review(at) => (talk.told[*at].said.author.as_ref(), self.reviewed(me, &talk.told[*at], now)),
            Entry::Commits(all) => (None, div().flex().flex_col().gap(px(8.)).children(all.iter().map(|at| self.committed(me, &talk.told[*at])))),
            Entry::Event(all) => (None, self.happened(me, &all.iter().map(|at| &talk.told[*at]).collect::<Vec<_>>(), now)),
            Entry::Merge => (None, self.merge_box(me, talk)),
            Entry::Say => (Some(&talk.viewer), self.say_box(me, talk, cx)),
            Entry::Side => (None, self.side(me, talk)),
            Entry::Wait => (None, div().text_color(h.muted).child("Loading…")),
        };
        let own = div().relative().w_full().max_w(px(WIDE)).pl(px(lead)).pb(px(if linked { 16. } else { 24. })).when(ix == 0, |d| d.pt(px(16.)))
            .when(linked, |d| d.child(div().absolute().left(px(lead + 15.)).top(px(if ix == 0 { 16. } else { 0. })).bottom_0().w(px(2.)).bg(h.line_soft)))
            .when(matches!(row, Entry::Merge), |d| d.pt(px(16.)).border_t_2().border_color(h.line))
            .when(!self.narrow && face.is_some(), |d| d.child(div().absolute().left_0().top(px(if ix == 0 { 16. } else { 0. })).child(self.face(face, 40.))))
            .child(inner.relative().w_full().min_w_0());
        div().called(SharedString::from(format!("row/{}", self.keys[ix]))).w_full().flex().justify_center().px(px(if self.narrow { 12. } else { 24. })).child(own).into_any_element()
    }
    /// Somebody's words, in a card with its head.
    fn said(&self, me: &Me, kind: Kind, comment: &Comment, now: i64) -> Div {
        let h = &self.hub;
        let cid = comment.id.clone();
        let id = |name: &'static str| ElementId::from(SharedString::from(format!("{name}/{cid}")));
        let line = if self.lit.as_ref() == Some(&cid) { h.accent } else { h.line };
        let card = div().rounded(px(6.)).border_1().border_color(line).bg(h.page);
        if let Some(editor) = self.editors.iter().find(|e| e.place == Place::Rewrite(kind, cid.clone())) { return card.p(px(8.)).child(self.editor(me, editor)) }
        let shut = comment.is_minimized && !self.flipped.contains(&cid);
        let (url, flip, menu) = (comment.url.clone(), cid.clone(), Menu::Comment(cid.clone()));
        let is = |menu: Menu| self.menu.as_ref() == Some(&menu);
        let head = div().flex().w_full().items_center().gap(px(6.)).min_h(px(38.)).pl(px(16.)).pr(px(8.)).rounded_t(px(5.)).when(shut, |d| d.rounded_b(px(5.))).when(!shut, |d| d.border_b_1().border_color(line)).bg(if comment.viewer_did_author { h.accent_soft } else { h.ground }).text_color(h.muted)
            .child(div().min_w_0().truncate().font_weight(FontWeight::SEMIBOLD).text_color(h.fg).child(comment.who().to_string())).when(comment.author.as_ref().is_some_and(|a| a.kind == "Bot"), |d| d.child(self.badge("bot")))
            .child(div().flex_shrink_0().child(if kind == Kind::Review { "left a comment" } else { "commented" }))
            .child(div().called(id("when")).flex_shrink_0().cursor_pointer().hover(|s| s.underline()).child(ago(&comment.created_at, now)).on_click(on(me, move |p, _, cx| p.open(url.clone(), cx))))
            .when(comment.last_edited_at.is_some(), |d| d.child(div().flex_shrink_0().child("• edited"))).child(div().flex_1())
            .children(self.role(comment).map(|role| self.badge(role)))
            .child(div().relative().child(icon_button(h, id("more"), "kebab-horizontal", 28.).on_click(on(me, { let menu = menu.clone(); move |p, _, cx| p.open_menu(menu.clone(), cx) })))
                .when(is(menu), |d| d.child(hung(true, self.comment_menu(me, None, kind, comment)))).when(is(Menu::Hide(cid.clone())), |d| d.child(hung(true, self.hide_menu(me, &cid))))
                .when(is(Menu::Dismiss(cid.clone())), |d| d.child(hung(true, self.dismiss_menu(me, &cid)))));
        if shut { return card.child(head).child(div().px(px(16.)).py(px(8.)).child(self.hidden(me, comment, flip))) }
        let empty = comment.body.trim().is_empty();
        card.child(head).child(div().px(px(16.)).pt(px(12.)).pb(px(12.)).child(if empty { div().italic().text_color(h.muted).child("No description provided.") } else { self.words(me, kind, comment, None) }).child(self.reactions(me, comment, false)))
    }
    pub(super) fn badge(&self, text: &'static str) -> Div {
        let h = &self.hub;
        div().flex_shrink_0().px(px(6.)).rounded_full().border_1().border_color(h.line).text_size(px(12.)).line_height(px(18.)).font_weight(FontWeight::MEDIUM).text_color(h.muted).child(text)
    }
    fn reviewed(&self, me: &Me, event: &Event, now: i64) -> Div {
        let h = &self.hub;
        let (icon, tone, words) = verdict(&event.state);
        let pending = event.state == "PENDING";
        let id = event.said.id.clone();
        let threads: Vec<&Thread> = self.threads.iter().filter(|t| t.review == id).collect();
        let when = if event.submitted_at.is_empty() { &event.said.created_at } else { &event.submitted_at };
        let menu = event.said.body.trim().is_empty() && self.can_dismiss(&event.state);
        let open = self.menu == Some(Menu::Dismiss(id.clone()));
        let dismiss = id.clone();
        div().flex().flex_col().gap(px(12.)).child(div().flex().items_center().gap(px(8.)).min_h(px(32.)).child(round(h, icon, tone, 32.))
                .child(div().flex().flex_wrap().flex_1().min_w_0().gap(px(4.)).text_color(h.muted).child(self.name(me, event.said.who())).child(words).child(ago(when, now)))
                .when(pending, |d| d.child(button(h, "finish", "Finish your review", super::look::Kind::Primary, true, false).on_click(on(me, |p, w, cx| { p.turn(Tab::Files, cx); p.review_editor(w, cx); p.open_menu(Menu::Submit, cx) }))))
                .when(menu, |d| d.child(div().relative().child(button(h, SharedString::from(format!("dismiss/{id}")), "Dismiss review", super::look::Kind::Quiet, true, false).on_click(on(me, move |p, w, cx| p.start_dismiss(&dismiss, w, cx))))
                    .when(open, |d| d.child(hung(true, self.dismiss_menu(me, &id))))))
                .when(!pending, |d| d.child(button(h, SharedString::from(format!("changes/{id}")), "View reviewed changes", super::look::Kind::Quiet, true, false).on_click(on(me, |p, _, cx| p.turn(Tab::Files, cx))))))
            .when(!event.said.body.trim().is_empty(), |d| d.child(self.said(me, Kind::Review, &event.said, now)))
            .children(threads.into_iter().map(|t| self.thread(me, t, now)))
    }
    pub(super) fn can_dismiss(&self, state: &str) -> bool { self.opened() && matches!(state, "APPROVED" | "CHANGES_REQUESTED") && self.talk.as_ref().is_some_and(|t| t.can_write) }
    pub(super) fn start_dismiss(&mut self, review: &str, window: &mut Window, cx: &mut Context<Self>) {
        self.title.update(cx, |s, cx| { s.set_value("", window, cx); s.focus(window, cx) });
        self.menu = Some(Menu::Dismiss(review.into()));
        self.merging = None;
        cx.notify();
    }
    pub(super) fn dismiss(&mut self, cx: &mut Context<Self>) {
        let Some(Menu::Dismiss(review)) = self.menu.clone() else { return };
        let message = self.title.read(cx).value().to_string();
        if message.trim().is_empty() { return }
        self.act("dismiss", json!({ "op": "dismiss", "review": review, "message": message }), cx)
    }
    fn dismiss_menu(&self, me: &Me, _: &str) -> Deferred {
        let h = &self.hub;
        popup(h, Anchor::TopRight, 340., div().p(px(16.)).flex().flex_col().gap(px(12.)).child(div().font_weight(FontWeight::SEMIBOLD).child("Dismiss review")).child(div().text_size(px(12.)).text_color(h.muted).child("Say why you are dismissing this review."))
            .child(self.field(&self.title)).child(div().flex().justify_end().child(button(h, "do-dismiss", "Dismiss review", super::look::Kind::Danger, true, false).on_click(on(me, |p, _, cx| p.dismiss(cx))))), shut(me))
    }
    fn field(&self, input: &Entity<InputState>) -> Div { let h = &self.hub; div().h(px(32.)).flex().items_center().rounded(px(6.)).border_1().border_color(h.line).bg(h.page).child(Input::new(input).appearance(false).text_size(px(14.)).text_color(h.fg)) }
    /// A thread under the review it was begun in, with the lines it was begun on.
    fn thread(&self, me: &Me, thread: &Thread, now: i64) -> Div {
        let h = &self.hub;
        let open = self.unfolded(thread);
        let tid = thread.id.clone();
        let (key, end) = (format!("talk/{tid}"), thread.comments.first().map(|c| format!("discussion_r{}", c.database_id)).unwrap_or_default());
        let label = |text: &'static str, color: Hsla| div().flex_shrink_0().px(px(7.)).rounded_full().border_1().border_color(color.opacity(0.5)).text_size(px(12.)).line_height(px(18.)).text_color(color).child(text);
        let head = div().flex().items_center().gap(px(8.)).min_h(px(38.)).pl(px(12.)).pr(px(8.)).rounded_t(px(5.)).when(!open, |d| d.rounded_b(px(5.))).when(open, |d| d.border_b_1().border_color(h.line)).bg(h.ground)
            .child(div().called(SharedString::from(format!("path/{tid}"))).min_w_0().truncate().font_family(self.family.clone()).text_size(px(12.)).cursor_pointer().hover(|s| s.underline()).child(thread.path.clone())
                .on_click(on(me, move |p, _, cx| { p.turn(Tab::Files, cx); p.go(&end, cx) })))
            .when(thread.is_outdated, |d| d.child(label("Outdated", h.warn))).when(thread.is_resolved, |d| d.child(label("Resolved", h.done))).child(div().flex_1())
            .when(thread.is_resolved || !open, |d| d.child(button(h, SharedString::from(format!("unfold/{tid}")), div().flex().items_center().gap(px(6.)).child(oct(if open { "fold" } else { "unfold" }, 16., h.muted)).child(if open { "Hide" } else { "Show" }), super::look::Kind::Quiet, true, false)
                .on_click(on(me, move |p, _, cx| p.flip(&key, cx)))));
        let number = |n: Option<usize>, tint: Hsla| div().w(px(40.)).flex_shrink_0().px(px(6.)).bg(tint).text_color(h.muted).text_right().child(n.map(|n| n.to_string()).unwrap_or_default());
        let lines = self.hunks.get(&tid).filter(|l| open && !l.is_empty()).map(|lines| div().called(SharedString::from(format!("lines/{tid}"))).w_full().overflow_hidden().font_family(self.family.clone()).text_size(px(12.)).line_height(px(20.)).border_b_1().border_color(h.line).children(lines.iter().map(|(line, styles)| {
            let tint = match line.kind { b'+' => Some(h.added), b'-' => Some(h.removed), _ => None };
            let (gutter, ground) = tint.map_or((h.page, h.page), |t| (t.number, t.line));
            div().flex().w_full().bg(ground).child(number(line.old, gutter)).child(number(line.new, gutter)).child(div().w(px(20.)).flex_shrink_0().text_center().child((line.kind as char).to_string()))
                .child(div().flex_1().min_w_0().pr(px(8.)).child(StyledText::new(if line.text.is_empty() { " ".to_string() } else { line.text.clone() }).with_highlights(if line.text.is_empty() { Vec::new() } else { styles.clone() })))
        })));
        div().called(SharedString::from(format!("thread/{tid}"))).rounded(px(6.)).border_1().border_color(h.line).bg(h.page).child(head).children(lines).when(open, |d| d.child(self.exchange(me, thread, now))).map(|d| div().child(d))
    }
    fn name(&self, me: &Me, login: &str) -> impl IntoElement + use<> {
        let to = format!("https://github.com/{}", login.trim_end_matches("[bot]"));
        div().id(SharedString::from(format!("who/{login}"))).flex_shrink_0().font_weight(FontWeight::SEMIBOLD).text_color(self.hub.fg).cursor_pointer().hover(|s| s.underline()).child(login.to_string()).on_click(on(me, move |p, _, cx| p.open(to.clone(), cx)))
    }
    fn committed(&self, me: &Me, event: &Event) -> Div {
        let h = &self.hub;
        let commit = &event.commit;
        let person = commit.author.as_ref().map(|a| a.user.clone().filter(|u| !u.avatar_url.is_empty()).unwrap_or(Person { login: a.name.clone(), avatar_url: a.avatar_url.clone(), ..Default::default() }));
        let (key, oid, sha) = (format!("commit/{}", commit.oid), commit.oid.clone(), commit.oid.clone());
        let (more, open, flip) = (!commit.message_body.trim().is_empty(), self.flipped.contains(&key), key.clone());
        let state = commit.status_check_rollup.as_ref().and_then(|r| mark(h, &r.state));
        div().child(div().flex().items_center().gap(px(8.)).min_h(px(28.)).child(div().w(px(32.)).flex().justify_center().child(div().size(px(20.)).flex().items_center().justify_center().bg(h.page).child(oct("git-commit", 16., h.muted)))).child(self.face(person.as_ref(), 20.))
                .child(div().called(SharedString::from(key)).min_w_0().truncate().text_color(h.muted).cursor_pointer().hover(move |s| s.text_color(h.accent).underline()).child(commit.message_headline.clone()).on_click(on(me, move |p, _, cx| p.show_commit(&oid, cx))))
                .when(more, |d| d.child(div().called(SharedString::from(format!("words/{}", commit.oid))).flex_shrink_0().px(px(5.)).rounded(px(3.)).bg(h.hover).text_size(px(12.)).line_height(px(14.)).cursor_pointer().child("…").on_click(on(me, move |p, _, cx| p.flip(&flip, cx)))))
                .child(div().flex_1()).children(state)
                .child(div().called(SharedString::from(format!("sha/{}", commit.oid))).flex_shrink_0().font_family(MONO).text_size(px(12.)).text_color(h.muted).cursor_pointer().hover(|s| s.underline()).child(commit.abbreviated_oid.clone()).on_click(on(me, move |p, _, cx| p.show_commit(&sha, cx)))))
            .when(more && open, |d| d.child(div().pl(px(68.)).pt(px(4.)).font_family(MONO).text_size(px(12.)).text_color(h.muted).child(commit.message_body.clone())))
    }
    fn happened(&self, me: &Me, events: &[&Event], now: i64) -> Div {
        let h = &self.hub;
        let (icon, tone, bits) = sentence(events);
        let when = events.last().map(|e| ago(&e.said.created_at, now)).unwrap_or_default();
        let repo = self.repo();
        let link = |id: String, text: String, url: String| div().id(SharedString::from(id)).min_w_0().text_color(h.accent).cursor_pointer().hover(|s| s.underline()).child(text).on_click(on(me, move |p, _, cx| p.follow(&url, cx)));
        let who = events.first().and_then(|e| e.actor.as_ref());
        let words = bits.into_iter().enumerate().map(|(n, bit)| match bit {
            Bit::Text(text) => div().text_color(h.muted).child(text).into_any_element(),
            Bit::Strong(text) if n == 0 => self.name(me, &text).into_any_element(),
            Bit::Strong(text) => div().font_weight(FontWeight::SEMIBOLD).child(text).into_any_element(),
            Bit::Struck(text) => div().text_color(h.muted).line_through().child(text).into_any_element(),
            Bit::Branch(name) => branch(h, &name).into_any_element(),
            Bit::Sha(sha, url) => link(format!("sha{n}"), sha, url).font_family(MONO).text_size(px(12.)).into_any_element(),
            Bit::Chip(label) => chip(h, &label).into_any_element(),
            Bit::Issue(number, title, url, name) => link(format!("issue{n}"), if repo.ends_with(&format!("/{name}")) { format!("{title} #{number}") } else { format!("{title} {name}#{number}") }, url).into_any_element(),
            Bit::Link(text, url) => link(format!("link{n}"), text, url).into_any_element(),
        });
        let said = events.first().filter(|e| !e.dismissal_message.is_empty()).map(|e| div().ml(px(40.)).pl(px(12.)).border_l_4().border_color(h.line).text_color(h.muted).child(e.dismissal_message.clone()));
        div().flex().flex_col().gap(px(8.)).child(div().flex().items_start().gap(px(8.)).child(round(h, icon, tone, 32.)).child(div().flex().flex_1().min_w_0().flex_wrap().items_center().min_h(px(32.)).gap(px(4.)).child(self.face(who, 20.)).children(words).child(div().text_color(h.muted).child(when)))).children(said)
    }

    // MARK: The merge box

    fn part(&self, icon: &str, tone: Tone, title: &str, words: String, right: Option<AnyElement>) -> Div {
        let h = &self.hub;
        div().flex().w_full().items_center().gap(px(12.)).p(px(16.)).child(round(h, icon, tone, 32.)).child(div().flex_1().min_w_0().child(div().font_weight(FontWeight::SEMIBOLD).child(title.to_string())).when(!words.is_empty(), |d| d.child(div().text_size(px(12.)).text_color(h.muted).child(words)))).children(right)
    }
    fn merge_box(&self, me: &Me, talk: &Rc<Talk>) -> Div {
        use super::look::Kind as K;
        let (h, pull, stand) = (&self.hub, &talk.pull, talk.stand());
        let busy = |key: &str| self.busy.contains(key);
        let press = |id: &'static str, label: &'static str, kind: K, key: &'static str, params: Value| button(h, id, label, kind, false, busy(key)).when(!busy(key), |d| d.on_click(on(me, move |p, _, cx| p.act(key, params.clone(), cx))));
        let tone = match stand { Stand::Merged | Stand::Queued => Tone::Done, Stand::Ready if talk.checks.state != "FAILURE" => Tone::Good, Stand::Conflicts | Stand::Blocked => Tone::Bad, _ => Tone::Plain };
        let id = json!(pull.said.id);
        let delete = || pull.viewer_can_delete_head_ref.then(|| press("delete-branch", "Delete branch", K::Plain, "branch", json!({ "op": "deleteBranch" })).into_any_element());
        let mut parts: Vec<Div> = Vec::new();
        match stand {
            Stand::Merged => parts.push(self.part("git-merge", Tone::Done, "Pull request successfully merged and closed", if pull.viewer_can_delete_head_ref { format!("You’re all set — the {} branch can be safely deleted.", pull.head_ref_name) } else { "You’re all set — the branch has been merged.".into() }, delete())),
            Stand::Closed => {
                // Its commits are nowhere else, and the branch cannot be restored from here: asked twice.
                let sure = self.copied.as_deref() == Some("branch");
                let delete = pull.viewer_can_delete_head_ref.then(|| button(h, "delete-branch", if sure { "Delete it and its commits?" } else { "Delete branch" }, if sure { K::Danger } else { K::Plain }, false, busy("branch")).when(!busy("branch"), |d| d.on_click(on(me, |p, _, cx| {
                    if p.sure("branch", cx) { p.act("branch", json!({ "op": "deleteBranch" }), cx) }
                }))).into_any_element());
                parts.push(self.part("git-pull-request-closed", Tone::Plain, "Closed with unmerged commits", "This pull request is closed, but its branch has commits that were not merged.".into(), delete))
            }
            _ => {
                parts.extend(self.review_part(talk));
                if !talk.checks.all.is_empty() { parts.push(self.checks_part(me, talk)) }
                let update = pull.viewer_can_update_branch.then(|| {
                    let params = |way: &str| json!({ "op": "updateBranch", "pull": id, "head": pull.head_ref_oid, "way": way });
                    let choose = |to: &'static str, label: &'static str, way: &str| { let params = params(way); item(h, to, None, label, false).on_click(on(me, move |p, _, cx| p.act("update", params.clone(), cx))) };
                    div().relative().flex().child(press("update", "Update branch", K::Plain, "update", params("MERGE")).rounded_r_none()).child(button(h, "update-way", oct("triangle-down", 16., h.muted), K::Plain, false, false).px(px(6.)).border_l_0().rounded_l_none().on_click(on(me, |p, _, cx| p.open_menu(Menu::Update, cx))))
                        .when(self.menu == Some(Menu::Update), |d| d.child(hung(true, popup(h, Anchor::TopRight, 260., div().py(px(8.)).child(choose("by-merge", "Update with merge commit", "MERGE")).child(choose("by-rebase", "Update with rebase", "REBASE")), shut(me))))).into_any_element()
                });
                let behind = "Merge the latest changes from the base branch into this one.".to_string();
                match stand {
                    Stand::Draft => parts.push(self.part("git-pull-request-draft", Tone::Plain, "This pull request is still a work in progress", "Draft pull requests cannot be merged.".into(),
                        (talk.can_write || pull.said.viewer_did_author).then(|| press("ready", "Ready for review", K::Plain, "ready", json!({ "op": "ready", "pull": id })).into_any_element()))),
                    Stand::Checking => parts.push(self.part("clock", Tone::Plain, "Checking for the ability to merge automatically…", "Hang in there while GitHub checks the branch’s status.".into(), None)),
                    Stand::Conflicts => parts.push(self.part("alert", Tone::Bad, "This branch has conflicts that must be resolved", "Resolve them on GitHub, or on the branch itself, before merging.".into(),
                        Some(button(h, "conflicts", "Resolve conflicts", K::Plain, false, false).on_click(on(me, { let url = format!("{}/conflicts", pull.said.url); move |p, _, cx| p.open(url.clone(), cx) })).into_any_element()))),
                    Stand::Blocked => parts.push(self.part("x", Tone::Bad, "Merging is blocked", match pull.review_decision.as_str() { "REVIEW_REQUIRED" => "At least one approving review is required by those with write access.", "CHANGES_REQUESTED" => "Merging is blocked due to pending merge requirements: changes were requested.", _ => "The base branch’s rules are not all met." }.into(), None)),
                    Stand::Queued => parts.push(self.part("git-merge", Tone::Done, "Queued to merge", pull.merge_queue_entry.as_ref().map(|q| format!("Position {} in the merge queue.", q.position)).unwrap_or_default(),
                        talk.can_write.then(|| press("unqueue", "Remove from queue", K::Plain, "merge", json!({ "op": "queue", "pull": id, "head": pull.head_ref_oid, "on": false })).into_any_element()))),
                    Stand::Behind => {}
                    _ => parts.push(self.part("check", Tone::Good, "No conflicts with base branch", "Merging can be performed automatically.".into(), None)),
                }
                if let Some(stack) = &talk.stack {
                    let (n, blocker) = (stack.merges().len(), stack.blocker());
                    let words = blocker.clone().unwrap_or_else(|| if n > 1 { format!("Merging it also merges the {} under it.", if n == 2 { "pull request".to_string() } else { format!("{} pull requests", n - 1) }) } else { "Nothing under it is left to merge.".into() });
                    parts.push(self.part("versions", if blocker.is_some() { Tone::Bad } else { Tone::Plain }, &format!("Pull request {} of {} in a stack", stack.position, stack.size), words, None))
                } else if talk.stack_unknown {
                    parts.push(self.part("versions", Tone::Bad, "Its stack could not be read", "Merging one of a stack merges those under it, so it is not merged from here.".into(), None))
                }
                if update.is_some() || stand == Stand::Behind { parts.push(self.part("sync", Tone::Plain, "This branch is out-of-date with the base branch", behind, update)) }
                if let Some(auto) = &pull.auto_merge_request {
                    let by = auto.enabled_by.as_ref().map(|p| format!("Enabled by {}. ", p.login)).unwrap_or_default();
                    parts.push(self.part("git-merge", Tone::Done, "Auto-merge enabled", format!("{by}This pull request will merge by itself once its requirements are met."),
                        pull.viewer_can_disable_auto_merge.then(|| press("no-auto", "Disable auto-merge", K::Plain, "merge", json!({ "op": "autoMerge", "pull": id, "head": pull.head_ref_oid, "way": auto.merge_method, "on": false })).into_any_element())))
                }
                if !matches!(stand, Stand::Draft | Stand::Queued) { parts.push(div().p(px(16.)).bg(h.ground).rounded_b(px(5.)).child(self.merge_foot(me, talk))) }
            }
        }
        let edge = if tone == Tone::Plain { h.line } else { color(tone, h) };
        let last = parts.len().saturating_sub(1);
        div().relative().child(div().rounded(px(6.)).border_1().border_color(edge).bg(h.page).children(parts.into_iter().enumerate().map(|(n, part)| part.when(n < last, |d| d.border_b_1().border_color(h.line)))))
            .when(!self.narrow, |d| d.child(div().absolute().left(px(-LEAD)).top_0().size(px(40.)).rounded(px(6.)).flex().items_center().justify_center().bg(if tone == Tone::Plain { h.muted } else { color(tone, h) }).child(oct("git-merge", 24., white()))))
    }
    fn review_part(&self, talk: &Talk) -> Option<Div> {
        let all = talk.reviewers();
        let n = |state: &str| all.iter().filter(|(_, s)| s == state).count();
        let some = |n: usize, one: &str, more: &str| format!("{n} {}", if n == 1 { one } else { more });
        let (good, bad, waited) = (n("APPROVED"), n("CHANGES_REQUESTED"), n(""));
        let waiting = if waited > 0 { format!("{} pending", some(waited, "review", "reviews")) } else { String::new() };
        Some(match talk.pull.review_decision.as_str() {
            "CHANGES_REQUESTED" => self.part("file-diff", Tone::Bad, "Changes requested", format!("{} requesting changes by reviewers with write access.", some(bad.max(1), "review", "reviews")), None),
            "REVIEW_REQUIRED" => self.part("alert", Tone::Bad, "Review required", "Code owner or approving reviews are needed before merging.".into(), None),
            "APPROVED" => self.part("check", Tone::Good, "Changes approved", format!("{} by reviewers with write access.", some(good.max(1), "approving review", "approving reviews")), None),
            _ if bad > 0 => self.part("file-diff", Tone::Bad, "Changes requested", some(bad, "review requesting changes", "reviews requesting changes"), None),
            _ if good > 0 => self.part("check", Tone::Good, "Changes approved", some(good, "approving review", "approving reviews"), None),
            _ if waited > 0 => self.part("eye", Tone::Plain, "Review requested", waiting, None),
            _ => return None,
        })
    }
    fn checks_part(&self, me: &Me, talk: &Talk) -> Div {
        let h = &self.hub;
        let (title, words, tone) = summed(&talk.checks);
        // Those that ask for something are shown at once.
        let open = (tone != Tone::Good) != self.flipped.contains("checks");
        let icon = match tone { Tone::Good => "check", Tone::Bad => "x", _ => "dot-fill" };
        let mut all: Vec<(usize, &Check)> = talk.checks.all.iter().enumerate().collect();
        let place = |state: &str| match state { "bad" => 0, "cancelled" => 1, "running" => 2, "queued" => 3, "good" => 5, _ => 4 };
        all.sort_by_key(|(_, c)| place(&c.state));
        div().child(self.part(icon, tone, title, words, Some(icon_button(h, "checks", if open { "fold" } else { "unfold" }, 32.).on_click(on(me, |p, _, cx| p.flip("checks", cx))).into_any_element())))
            .when(open, |d| d.child(div().id("all-checks").max_h(px(320.)).overflow_y_scroll().border_t_1().border_color(h.line).children(all.into_iter().map(|(n, c)| {
                let sign = match c.state.as_str() { "good" => oct("check", 16., h.good), "bad" => oct("x", 16., h.bad), "running" | "queued" => oct("dot-fill", 16., h.warn), "cancelled" => oct("stop", 16., h.muted), _ => oct("skip", 16., h.muted) };
                let name = if c.group.is_empty() { c.name.clone() } else { format!("{} / {}", c.group, c.name) };
                let name = if c.event.is_empty() { name } else { format!("{name} ({})", c.event) };
                let ran = match (c.state.as_str(), took(&c.from, &c.to)) { ("good", Some(t)) => format!("Successful in {t}"), ("bad", Some(t)) => format!("Failing after {t}"), ("cancelled", Some(t)) => format!("Cancelled after {t}"), ("running", _) => "In progress".into(), ("queued", _) => "Queued".into(), ("skipped", _) => "Skipped".into(), _ => String::new() };
                let words = if c.words.is_empty() { ran } else if ran.is_empty() { c.words.clone() } else { format!("{ran} — {}", c.words) };
                let url = c.url.clone();
                div().called(("check", n)).flex().items_center().gap(px(8.)).px(px(16.)).py(px(8.)).when(!url.is_empty(), |d| d.cursor_pointer().hover(|s| s.bg(h.hover)).on_click(on(me, move |p, _, cx| p.open(url.clone(), cx)))).child(sign)
                    .child(div().flex_shrink_0().max_w(px(420.)).truncate().font_weight(FontWeight::MEDIUM).child(name)).child(div().flex_1().min_w_0().truncate().text_size(px(12.)).text_color(h.muted).child(words)).when(c.required, |d| d.child(self.badge("Required")))
            }))))
    }
    /// The button that merges, or the words of a merge about to be made.
    fn merge_foot(&self, me: &Me, talk: &Talk) -> Div {
        use super::look::Kind as K;
        let (h, pull) = (&self.hub, &talk.pull);
        if !talk.can_write { return div().text_color(h.muted).child("Only those with write access to this repository can merge pull requests.") }
        let way = talk.way_of(self.way.as_deref()).to_string();
        let busy = self.busy.contains("merge");
        if let Some(auto) = self.merging {
            let name = match (auto, way.as_str()) { (true, _) => "Confirm auto-merge", (_, "SQUASH") => "Confirm squash and merge", (_, "REBASE") => "Confirm rebase and merge", _ => "Confirm merge" };
            let moved = self.about != talk.commits();
            let off = busy || moved || !(auto || talk.may_merge(self.force) || talk.may_queue());
            // GitHub words a stack's commits itself.
            let stack = talk.stack.as_ref().filter(|_| !auto).map(|s| s.merges());
            return div().flex().flex_col().gap(px(12.))
                .map(|d| if let Some(all) = &stack { d.child(div().text_color(h.muted).child(format!("This merges {} into {}.", all.iter().map(|l| format!("#{}", l.number)).collect::<Vec<_>>().join(", "), talk.stack.as_ref().map_or("", |s| s.base_branch.as_str())))) } else if way == "REBASE" { d.child(div().text_color(h.muted).child(format!("The commits will be rebased and added to {}.", pull.base_ref_name))) } else {
                    d.child(div().font_weight(FontWeight::SEMIBOLD).child("Commit message")).child(self.field(&self.title)).child(div().font_weight(FontWeight::SEMIBOLD).child("Extended description"))
                        .child(div().p(px(4.)).rounded(px(6.)).border_1().border_color(h.line).bg(h.page).child(Textarea::new(&self.note).appearance(false).text_size(px(14.)).text_color(h.fg)))
                })
                .when(moved, |d| d.child(div().flex().items_center().gap(px(8.)).child(oct("alert", 16., h.warn)).child(div().flex_1().child("There are new commits since you began. Look at them before you merge.")).child(button(h, "merge-these", "Merge them too", K::Plain, false, busy).on_click(on(me, |p, _, cx| { if let Some(talk) = &p.talk { p.about = talk.commits() } cx.notify() })))))
                .child(div().flex().gap(px(8.)).child(button(h, "confirm", if busy { "Merging…" } else { name }, K::Primary, false, off).when(!off, |d| d.on_click(on(me, |p, _, cx| p.merge(cx))))).child(button(h, "no-merge", "Cancel", K::Quiet, false, busy).on_click(on(me, |p, _, cx| { p.merging = None; cx.notify() }))))
        }
        let queue = pull.is_merge_queue_enabled;
        // Not of a stack: it would merge those under it with nobody told.
        let auto = !talk.may_merge(self.force) && pull.viewer_can_enable_auto_merge && !queue && !talk.stack_unknown && talk.stack.is_none();
        let off = busy || !(talk.may_merge(self.force) || auto || talk.may_queue());
        // One of a stack goes into the queue with those under it, by the way that merges them and says which.
        let at_once = queue && talk.stack.is_none();
        let name = match (queue, auto, way.as_str()) { (true, ..) => "Merge when ready", (_, true, "SQUASH") => "Enable auto-merge (squash)", (_, true, "REBASE") => "Enable auto-merge (rebase)", (_, true, _) => "Enable auto-merge", (_, _, "SQUASH") => "Squash and merge", (_, _, "REBASE") => "Rebase and merge", _ => "Merge pull request" };
        let kind = if auto { K::Plain } else { K::Primary };
        let into = json!({ "op": "queue", "pull": pull.said.id, "head": pull.head_ref_oid, "on": true });
        let choices = talk.ways.iter().map(|to| {
            let (id, title, words) = match to.as_str() { "SQUASH" => ("way-squash", "Squash and merge", "The commits from this branch will be combined into one commit in the base branch."), "REBASE" => ("way-rebase", "Rebase and merge", "The commits from this branch will be rebased and added to the base branch."), _ => ("way-merge", "Create a merge commit", "All commits from this branch will be added to the base branch via a merge commit.") };
            let to = to.clone();
            item(h, id, Some(tick(h, to == way)), div().child(div().font_weight(FontWeight::SEMIBOLD).child(title)).child(div().text_size(px(12.)).text_color(h.muted).child(words)), false).on_click(on(me, move |p, _, cx| { (p.way, p.menu) = (Some(to.clone()), None); cx.notify() }))
        });
        let (force, can) = (self.force, pull.viewer_can_merge_as_admin && matches!(talk.stand(), Stand::Blocked | Stand::Behind) && !queue);
        div().flex().flex_col().gap(px(12.))
            .when(can, |d| d.child(div().called("force").flex().items_center().gap(px(8.)).cursor_pointer().child(checkbox(h, force)).child(div().text_color(h.bad).child("Merge without waiting for requirements to be met (bypass rules)")).on_click(on(me, |p, _, cx| { p.force = !p.force; cx.notify() }))))
            .child(div().flex().child(button(h, "merge", if busy { "Merging…" } else { name }, kind, false, off).when(!queue, |d| d.rounded_r_none()).when(!off, |d| d.on_click(on(me, move |p, w, cx| if at_once { p.act("merge", into.clone(), cx) } else { p.start_merge(auto, w, cx) }))))
                .when(!queue, |d| d.child(div().relative().child(button(h, "way", oct("triangle-down", 16., if kind == K::Primary { white() } else { h.muted }), kind, false, false).px(px(6.)).border_l_1().rounded_l_none().when(off, |d| d.opacity(0.7)).on_click(on(me, |p, _, cx| p.open_menu(Menu::Way, cx))))
                    .when(self.menu == Some(Menu::Way), |d| d.child(hung(false, popup(h, Anchor::TopLeft, 320., div().py(px(8.)).children(choices), shut(me))))))))
    }

    // MARK: Saying something

    fn say_box(&self, me: &Me, talk: &Talk, _: &App) -> Div {
        let h = &self.hub;
        if talk.pull.locked && !talk.can_write { return div().flex().items_center().gap(px(8.)).p(px(16.)).rounded(px(6.)).border_1().border_color(h.line).bg(h.ground).child(oct("lock", 16., h.muted)).child("This conversation has been locked and limited to collaborators.") }
        let editor = self.editors.iter().find(|e| e.place == Place::Say);
        div().flex().flex_col().gap(px(8.)).child(div().font_weight(FontWeight::SEMIBOLD).child("Add a comment")).children(editor.map(|e| self.editor(me, e)))
    }
    /// The buttons under that box.
    pub(super) fn say_buttons(&self, me: &Me, editor: &Editor) -> Div {
        use super::look::Kind as K;
        let h = &self.hub;
        let Some(talk) = &self.talk else { return div() };
        let (said, id, open, busy) = (!editor.empty.get(), editor.id, talk.pull.state == "OPEN", editor.sending || editor.uploading > 0 || self.busy.contains("close"));
        let can = if open { talk.pull.viewer_can_close } else { talk.pull.viewer_can_reopen && talk.pull.state == "CLOSED" };
        let name = match (open, said) { (true, true) => "Close with comment", (true, false) => "Close pull request", (false, true) => "Reopen and comment", _ => "Reopen pull request" };
        div().flex().justify_end().gap(px(8.)).when(can, |d| d.child(button(h, "close-pull", div().flex().items_center().gap(px(6.)).when(open, |d| d.child(oct("git-pull-request-closed", 16., h.bad))).child(name), K::Plain, false, busy).when(!busy, |d| d.on_click(on(me, |p, _, cx| p.close(cx))))))
            .child(button(h, "say", if editor.sending { "Sending…" } else { "Comment" }, K::Primary, false, !said || busy).when(said && !busy, |d| d.on_click(on(me, move |p, _, cx| p.send(id, false, cx)))))
    }

    // MARK: The side

    fn side(&self, me: &Me, talk: &Rc<Talk>) -> Div {
        use super::look::Kind as K;
        let (h, pull) = (&self.hub, &talk.pull);
        let own = pull.said.viewer_did_author;
        let part = |title: String, pick: Option<Pick>| div().flex().flex_col().gap(px(8.)).pb(px(16.)).mb(px(16.)).border_b_1().border_color(h.line_soft).text_size(px(12.)).child(div().relative().flex().items_center().justify_between().min_h(px(24.)).text_color(h.muted).font_weight(FontWeight::SEMIBOLD).child(title)
            .children(pick.map(|pick| div().relative().child(icon_button(h, SharedString::from(format!("pick/{}", pick.name())), "gear", 24.).on_click(on(me, move |p, w, cx| p.open_pick(pick, w, cx)))).when(self.menu == Some(Menu::Pick(pick)), |d| d.child(hung(true, self.pick_menu(me, talk, pick)))))));
        let none = |words: &'static str| div().text_color(h.muted).child(words);
        let can = |yes: bool, pick: Pick| yes.then_some(pick);
        let person = |who: &Person| div().flex().flex_1().min_w_0().items_center().gap(px(8.)).child(self.face(Some(who), 20.)).child(div().min_w_0().truncate().font_weight(FontWeight::SEMIBOLD).child(who.login.clone()));
        let link = |id: &'static str, words: &'static str| div().called(id).text_color(h.accent).cursor_pointer().hover(|s| s.underline()).child(words);
        let reviewers = talk.reviewers();
        let open = pull.state == "OPEN";
        let id = json!(pull.said.id);
        let mut asked = part("Reviewers".into(), can(open && (talk.can_triage || own), Pick::Reviewers));
        if reviewers.is_empty() { asked = asked.child(none("No reviews")) }
        for (who, state) in &reviewers {
            let (icon, tint) = match state.as_str() { "APPROVED" => ("check", h.good), "CHANGES_REQUESTED" => ("file-diff", h.bad), "" => ("dot-fill", h.warn), _ => ("comment", h.muted) };
            let (key, login, team) = (format!("again/{}", who.login), who.login.clone(), who.kind == "Team");
            asked = asked.child(div().flex().items_center().gap(px(8.)).child(person(who)).when(!state.is_empty() && open && (talk.can_triage || own) && who.kind != "Bot", |d| d.child(icon_button(h, SharedString::from(key.clone()), "sync", 20.).on_click(on(me, move |p, _, cx| p.act(&key, json!({ "op": "reviewer", "login": login, "team": team, "on": true }), cx))))).child(oct(icon, 16., tint)))
        }
        if open && !pull.is_draft && (talk.can_write || own) { let id = id.clone(); asked = asked.child(div().flex().gap(px(4.)).text_color(h.muted).child("Still in progress?").child(link("draft", "Convert to draft").on_click(on(me, move |p, _, cx| p.act("ready", json!({ "op": "draft", "pull": id }), cx))))) }
        let mut assigned = part("Assignees".into(), can(talk.can_triage, Pick::Assignees));
        for who in &pull.assignees.nodes { assigned = assigned.child(person(who)) }
        if pull.assignees.nodes.is_empty() {
            let me_too = talk.viewer.login.clone();
            assigned = assigned.child(div().flex().gap(px(4.)).child(none(if talk.can_triage { "No one —" } else { "No one assigned" })).when(talk.can_triage, |d| d.child(link("assign-me", "assign yourself").on_click(on(me, move |p, _, cx| p.act("assign-me", json!({ "op": "assign", "login": me_too, "on": true }), cx))))))
        }
        let labels = part("Labels".into(), can(talk.can_triage, Pick::Labels)).child(if pull.labels.nodes.is_empty() { none("None yet") } else { div().flex().flex_wrap().gap(px(4.)).children(pull.labels.nodes.iter().map(|l| chip(h, l))) });
        let milestone = part("Milestone".into(), can(talk.can_triage, Pick::Milestone)).child(match &pull.milestone { Some(m) => div().font_weight(FontWeight::SEMIBOLD).child(m.title.clone()), None => none("No milestone") });
        let mut development = part("Development".into(), None).child(none(if pull.closing_issues_references.nodes.is_empty() { "No issues are linked to this pull request." } else { "Successfully merging this pull request may close these issues." }));
        for issue in &pull.closing_issues_references.nodes {
            let (icon, tint) = if issue.state == "OPEN" { ("issue-opened", h.good) } else { ("issue-closed", h.done) };
            let url = issue.url.clone();
            development = development.child(div().called(SharedString::from(format!("issue/{}", issue.number))).flex().items_center().gap(px(8.)).cursor_pointer().hover(|s| s.underline()).child(oct(icon, 16., tint)).child(div().min_w_0().truncate().child(format!("{} #{}", issue.title, issue.number))).on_click(on(me, move |p, _, cx| p.open(url.clone(), cx))))
        }
        let stack = talk.stack.as_ref().map(|s| {
            let line = |mark: Svg| div().flex().items_center().gap(px(8.)).child(mark);
            part(format!("Stack: {} of {}", s.position, s.size), None).children(s.entries.iter().rev().map(|l| {
                let (icon, tint) = match l.state.as_str() { "merged" => ("git-merge", h.done), "closed" => ("git-pull-request-closed", h.bad), _ if l.is_draft => ("git-pull-request-draft", h.muted), _ => ("git-pull-request", h.good) };
                let (own, number) = (l.position == s.position, l.number);
                line(oct(icon, 16., tint)).called(("layer", number as usize)).child(div().min_w_0().truncate().when(own, |d| d.font_weight(FontWeight::SEMIBOLD)).child(l.title.clone())).child(div().flex_shrink_0().text_color(h.muted).child(format!("#{number}")))
                    .when(!own, |d| d.cursor_pointer().hover(|s| s.underline()).on_click(on(me, move |p, _, _| (p.tell)(json!({ "type": "pull", "number": number })))))
            })).child(line(oct("git-branch", 16., h.muted)).text_color(h.muted).child(div().min_w_0().truncate().child(s.base_branch.clone())))
        });
        let hears = self.held("subscribe", pull.viewer_subscription == "SUBSCRIBED");
        let news = part("Notifications".into(), None).when(pull.viewer_can_subscribe, |d| { let id = id.clone(); d.child(button(h, "subscribe", div().flex().items_center().gap(px(6.)).child(oct(if hears { "bell-slash" } else { "bell" }, 16., h.muted)).child(if hears { "Unsubscribe" } else { "Subscribe" }), K::Plain, true, false).on_click(on(me, move |p, _, cx| p.choose("subscribe".into(), !hears, json!({ "op": "subscribe", "pull": id, "on": !hears }), cx)))) })
            .child(none(if hears { "You’re receiving notifications because you’re subscribed to this pull request." } else { "You’re not receiving notifications from this pull request." }));
        let count = pull.participants.count;
        let people = part(format!("{count} participant{}", if count == 1 { "" } else { "s" }), None).child(div().flex().flex_wrap().gap(px(4.)).children(pull.participants.nodes.iter().map(|who| {
            let to = format!("https://github.com/{}", who.login);
            div().id(SharedString::from(format!("face/{}", who.login))).cursor_pointer().child(self.face(Some(who), 26.)).on_click(on(me, move |p, _, cx| p.open(to.clone(), cx)))
        })));
        let lock = talk.can_write.then(|| {
            let locked = pull.locked;
            let reasons = [("", "No reason"), ("OFF_TOPIC", "Off-topic"), ("TOO_HEATED", "Too heated"), ("RESOLVED", "Resolved"), ("SPAM", "Spam")];
            let rows = reasons.into_iter().map(|(reason, name)| { let params = json!({ "op": "lock", "pull": id, "on": true, "reason": (!reason.is_empty()).then_some(reason) }); item(h, name, None, name, false).on_click(on(me, move |p, _, cx| p.act("lock", params.clone(), cx))) }).collect::<Vec<_>>();
            let free = json!({ "op": "lock", "pull": id, "on": false });
            div().relative().text_size(px(12.)).child(button(h, "lock", div().flex().items_center().gap(px(6.)).child(oct(if locked { "unlock" } else { "lock" }, 16., h.muted)).child(if locked { "Unlock conversation" } else { "Lock conversation" }), K::Quiet, true, self.busy.contains("lock")).on_click(on(me, move |p, _, cx| if locked { p.act("lock", free.clone(), cx) } else { p.open_menu(Menu::Lock, cx) })))
                .when(self.menu == Some(Menu::Lock), |d| d.child(hung(false, popup(h, Anchor::TopLeft, 240., div().py(px(8.)).child(heading(h, "Reason for locking")).children(rows), shut(me)))))
        });
        div().flex().flex_col().children(stack).child(asked).child(assigned).child(labels).child(milestone).child(development).child(news).child(people).children(lock)
    }
    fn pick_menu(&self, me: &Me, talk: &Talk, pick: Pick) -> Deferred {
        let (h, pull) = (&self.hub, &talk.pull);
        let id = pull.said.id.clone();
        let title = match pick { Pick::Reviewers => "Request a review from", Pick::Assignees => "Assign people to this pull request", Pick::Labels => "Apply labels", Pick::Milestone => "Set milestone" };
        let all = self.options.get(pick.kind());
        let rows = all.into_iter().flatten().filter(|c| pick != Pick::Reviewers || c.login != pull.said.who()).map(|c| {
            let name = if c.login.is_empty() { &c.id } else { &c.login };
            let key = format!("{}/{name}", pick.name());
            let now = match pick {
                Pick::Reviewers => pull.review_requests.nodes.iter().any(|r| r.requested_reviewer.as_ref().is_some_and(|p| p.login == c.login)), Pick::Assignees => pull.assignees.nodes.iter().any(|p| p.login == c.login),
                Pick::Labels => pull.labels.nodes.iter().any(|l| l.id == c.id), Pick::Milestone => pull.milestone.as_ref().is_some_and(|m| m.id == c.id),
            };
            let on_it = self.held(&key, now);
            let params = match pick {
                Pick::Reviewers => json!({ "op": "reviewer", "login": c.login, "team": false, "on": !on_it }), Pick::Assignees => json!({ "op": "assign", "login": c.login, "on": !on_it }),
                Pick::Labels => json!({ "op": "label", "pull": id, "id": c.id, "on": !on_it }), Pick::Milestone => json!({ "op": "milestone", "pull": id, "id": (!on_it).then_some(&c.id) }),
            };
            let label = match pick {
                Pick::Reviewers | Pick::Assignees => { let who = Person { login: c.login.clone(), avatar_url: c.avatar_url.clone(), ..Default::default() }; div().flex().items_center().gap(px(8.)).child(self.face(Some(&who), 20.)).child(div().font_weight(FontWeight::SEMIBOLD).child(c.login.clone())).child(div().min_w_0().truncate().text_color(h.muted).child(c.name.clone())) }
                Pick::Labels => { let dot: Hsla = rgb(u32::from_str_radix(&c.color, 16).unwrap_or(0xededed)).into(); div().child(div().flex().items_center().gap(px(8.)).child(div().size(px(12.)).rounded_full().bg(dot)).child(div().font_weight(FontWeight::SEMIBOLD).child(c.name.clone()))).when(!c.description.is_empty(), |d| d.child(div().text_size(px(12.)).text_color(h.muted).child(c.description.clone()))) }
                Pick::Milestone => div().font_weight(FontWeight::SEMIBOLD).child(c.name.clone()),
            };
            item(h, SharedString::from(key.clone()), Some(tick(h, on_it)), label, false).on_click(on(me, move |p, _, cx| if pick == Pick::Milestone { p.act("milestone", params.clone(), cx) } else { p.choose(key.clone(), !on_it, params.clone(), cx) }))
        }).collect::<Vec<_>>();
        let none = all.map_or(Some("Loading…"), |_| rows.is_empty().then_some("Nothing matches."));
        popup(h, Anchor::TopRight, 300., div().py(px(8.)).child(heading(h, title)).child(div().px(px(8.)).pb(px(8.)).child(self.field(&self.seek))).children(rows).children(none.map(|words| div().px(px(16.)).py(px(8.)).text_color(h.muted).child(words))), shut(me))
    }
}
impl Pick { fn name(self) -> &'static str { match self { Self::Reviewers => "reviewer", Self::Assignees => "assignee", Self::Labels => "label", Self::Milestone => "milestone" } } }
/// A body's texts, each with its place in it: what is folded away has those of its own.
pub fn gather(key: &str, body: &str, plain: bool, repo: &str, out: &mut Vec<(String, String)>) {
    for (n, piece) in pieces(body).into_iter().enumerate() {
        let key = format!("{key}/{n}");
        match piece {
            Piece::Text(text) => out.push((key, clean(&text, repo))),
            Piece::Suggestion(lines) => if plain { out.push((key, suggestion(&lines.iter().map(String::as_str).collect::<Vec<_>>()))) },
            Piece::Fold(_, inner) => gather(&key, &inner, true, repo, out),
        }
    }
}
