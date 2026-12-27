//! An open pull request in GPUI, read and written through `gh`: its Summary tab is GitHub's "Conversation" page (`talk.rs`), its
//! Changes tab "Files changed". They are one view, so that what is written in a thread is in both. It asks the
//! app for what it needs (`call`, answered by [`Review::reply`]; `picture`, by [`Review::picture`]) and tells it what the
//! reader did (`prefs`, `open`, `writing`); the app sends a call on to the backend's `pull_requests/` with the pull request it is for.
//!
//! `data.rs` is what is shown, `look.rs` GitHub's look, `threads.rs` comments and the box they are written in, `files.rs` pictures put in one, `told.rs` what the Summary tab shows.
mod data;
mod files;
mod look;
mod menus;
mod talk;
mod threads;
mod told;

use crate::{MONO, diff::Status};
use data::*;
use gpui_kit::base::text::TextViewState;
use gpui_kit::component::{diff::*, scroll::ScrollableElement, input::{Input, InputEvent, InputState, Textarea, TextareaState}, other_theme};
use gpui_kit::prelude::FluentBuilder;
use gpui_kit::*;
pub(crate) use look::OCTICONS;
use look::*;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{collections::{HashMap, HashSet}, rc::Rc, sync::Arc};
use talk::{Choice, Kind as Whose, Lit, Pick};
use threads::{Editor, Place};
use told::{Entry, Talk};

/// How the reader has it, kept by the app.
#[derive(Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
struct Prefs { split: bool, space: bool, compact: bool, minimized: bool, tree: bool, width: f32 }
impl Default for Prefs { fn default() -> Self { Self { split: false, space: false, compact: false, minimized: false, tree: true, width: 264. } } }

#[derive(Clone, PartialEq)]
enum Menu { Commits, Gear, Space, Filter, File(String), Comment(String), Hide(String), React(String), Submit, Apply(Option<String>), Pick(Pick), Way, Update, Lock, Dismiss(String), Line(DiffLinePosition, Point<Pixels>) }
#[derive(Clone, Copy, PartialEq)]
enum Tab { Talk, Files }
/// Lines a comment would have replaced.
#[derive(Clone, PartialEq, Serialize)]
struct Fix { #[serde(skip)] comment: String, #[serde(skip)] nth: usize, path: String, start: usize, end: usize, lines: Vec<String>, #[serde(skip)] by: String }

/// The pictures that have come, for words that are drawn where the page cannot be asked.
type Shots = Arc<std::sync::RwLock<HashMap<String, Arc<Image>>>>;
type Tell = Rc<dyn Fn(Value)>;
type Then = Box<dyn FnOnce(&mut Review, std::result::Result<Value, String>, &mut Context<Review>)>;
/// What is drawn for a kind of row reads the page where it stands.
type Me = WeakEntity<Review>;

pub struct Review {
    tell: Tell, hub: Hub, family: SharedString, size: f32,
    /// `loads` counts the reads of the changes, of which only the last is taken.
    data: Option<Changes>, loading: bool, loads: usize, failed: Option<String>,
    files: Vec<File>, at: HashMap<String, usize>, state: Entity<DiffState>, prefs: Prefs,
    /// The commits shown, by their places; none for all.
    range: Option<(usize, usize)>, picking: Option<(usize, usize)>,
    filter: Filter, search: Entity<InputState>, shut: HashSet<String>, viewed: HashSet<String>, folded: HashSet<String>,
    /// The files marked as viewed or not since the changes were last asked for, whose answer may not have it.
    marked: HashMap<String, bool>,
    menu: Option<Menu>, editors: Vec<Editor>, made: usize, flipped: HashSet<String>,
    texts: HashMap<String, (String, Entity<TextViewState>)>, pictures: HashMap<String, Option<Arc<Image>>>, missing: HashSet<String>,
    calls: HashMap<u64, Then>, called: u64, busy: HashSet<String>, error: Option<String>,
    verdict: &'static str, batch: Vec<Fix>, headline: Entity<InputState>, message: Entity<TextareaState>,
    copied: Option<String>, focus: FocusHandle, leaves: UniformListScrollHandle, dragging: bool, wrote: bool, leads: Option<String>, seen: Option<(usize, usize)>,
    /// The threads and the review not sent yet, as whichever tab was read last has them; `turn` counts what was done to them.
    threads: Vec<Thread>, pending: Option<Pending>, turn: usize, tab: Tab, ahead: bool,
    /// The Summary: `asked` counts its reads, of which only the last is taken, and `stale` says something was done since.
    talk: Option<Rc<Talk>>, talking: bool, talk_failed: Option<String>, asked: usize, stale: bool, talked: Option<std::time::Instant>, loaded: Option<std::time::Instant>, rests: Option<std::time::Instant>, tried: usize, narrow: bool,
    rows: Vec<Entry>, keys: Vec<String>, list: ListState, hunks: HashMap<String, Rc<Lit>>, lit: Option<String>, shots: Shots,
    /// What a menu at the side offers, and what was chosen in it that GitHub has not told back yet.
    options: HashMap<&'static str, Vec<Choice>>, sought: usize, turned: HashMap<String, bool>, seek: Entity<InputState>,
    /// The merge about to be made, by itself later or now, and its way, title and words.
    merging: Option<bool>, about: Vec<(u64, String)>, way: Option<String>, force: bool, title: Entity<InputState>, note: Entity<TextareaState>, _heard: Vec<Subscription>,
}

/// Does `f` to the page at a click that means nothing to what is under it.
fn on<E: 'static>(me: &Me, f: impl Fn(&mut Review, &mut Window, &mut Context<Review>) + 'static) -> impl Fn(&E, &mut Window, &mut App) + 'static {
    let me = me.clone();
    move |_, window, cx| { cx.stop_propagation(); _ = me.update(cx, |page, cx| f(page, window, cx)) }
}
/// A file as GitHub's addresses name it.
fn hashed(path: &str) -> String { use sha2::Digest; sha2::Sha256::digest(path.as_bytes()).iter().map(|b| format!("{b:02x}")).collect() }
fn shut(me: &Me) -> impl Fn(&mut Window, &mut App) + 'static { let me = me.clone(); move |_, cx| _ = me.update(cx, |page, cx| page.shut_menu(cx)) }

impl Review {
    pub fn new(dark: bool, prefs: &str, tell: impl Fn(Value) + 'static, window: &mut Window, cx: &mut Context<Self>) -> Self {
        let prefs: Prefs = serde_json::from_str(prefs).unwrap_or_default();
        let hub = Hub::new(dark);
        hub.theme(cx);
        let mode = if prefs.split { DiffMode::Split } else { DiffMode::Unified };
        let state = cx.new(|cx| DiffState::new([], cx).with_inline_unit(Some(DiffInlineUnit::Word)).with_context_lines(None).with_mode(mode).with_feet());
        let search = cx.new(|cx| InputState::new(window, cx).placeholder("Filter files…"));
        let headline = cx.new(|cx| InputState::new(window, cx));
        let message = cx.new(|cx| TextareaState::new(window, cx).auto_grow(3, 8).placeholder("Add an optional extended description…"));
        let heard = vec![
            cx.subscribe_in(&state, window, |page: &mut Self, _, event, window, cx| match event {
                DiffEvent::AnnotationRequested(range) => page.comment_on(range.clone(), None, window, cx),
                DiffEvent::Scrolled => cx.notify(),
                _ => {}
            }),
            cx.subscribe(&search, |page: &mut Self, search, event, cx| if matches!(event, InputEvent::Change) {
                page.filter.text = search.read(cx).value().to_string();
                page.lay(true, cx);
            }),
        ];
        let seek = cx.new(|cx| InputState::new(window, cx).placeholder("Filter"));
        let title = cx.new(|cx| InputState::new(window, cx));
        let note = cx.new(|cx| TextareaState::new(window, cx).auto_grow(3, 12).placeholder("Add an optional extended description…"));
        let mut heard = heard;
        heard.push(cx.subscribe(&seek, |page: &mut Self, seek, event, cx| if matches!(event, InputEvent::Change) { let query = seek.read(cx).value().to_string(); page.ask_options(&query, cx) }));
        // Its keys work before anything is pressed.
        let focus = cx.focus_handle();
        window.focus(&focus, cx);
        Self {
            tell: Rc::new(tell), hub, family: MONO.into(), size: 12., data: None, loading: false, loads: 0, failed: None, files: Vec::new(), at: HashMap::new(), state, prefs, range: None, picking: None,
            filter: Filter::default(), search, shut: HashSet::new(), viewed: HashSet::new(), marked: HashMap::new(), folded: HashSet::new(), menu: None, editors: Vec::new(), made: 0, flipped: HashSet::new(), texts: HashMap::new(), pictures: HashMap::new(), missing: HashSet::new(),
            calls: HashMap::new(), called: 0, busy: HashSet::new(), error: None, verdict: "COMMENT", batch: Vec::new(), headline, message, copied: None, focus, leaves: UniformListScrollHandle::new(),
            dragging: false, wrote: false, leads: None, seen: None, threads: Vec::new(), pending: None, turn: 0, tab: Tab::Files, ahead: false,
            talk: None, talking: false, talk_failed: None, asked: 0, stale: false, talked: None, loaded: None, rests: None, tried: 0, narrow: false, rows: Vec::new(), keys: Vec::new(), list: ListState::new(0, ListAlignment::Top, px(800.)), hunks: HashMap::new(), lit: None, shots: Default::default(),
            options: HashMap::new(), sought: 0, turned: HashMap::new(), seek, merging: None, about: Vec::new(), way: None, force: false, title, note, _heard: heard,
        }
    }
    pub fn look(&mut self, dark: bool, family: &str, cx: &mut Context<Self>) {
        self.hub = Hub::new(dark);
        self.hub.theme(cx);
        self.family = if family.is_empty() { MONO.into() } else { family.to_string().into() };
        self.hunks.clear();
        self.light(cx);
        cx.notify();
    }

    // MARK: Asking the app

    fn call(&mut self, method: &str, params: Value, then: impl FnOnce(&mut Self, std::result::Result<Value, String>, &mut Context<Self>) + 'static) {
        self.called += 1;
        self.calls.insert(self.called, Box::new(then));
        (self.tell)(json!({ "type": "call", "id": self.called, "method": method, "params": params }));
    }
    /// The answer to a call: JSON, or words saying what went wrong.
    pub fn reply(&mut self, id: u64, good: bool, said: &str, cx: &mut Context<Self>) {
        let Some(then) = self.calls.remove(&id) else { return };
        let answer = if good { serde_json::from_str(said).map_err(|e| e.to_string()) } else { Err(said.to_string()) };
        then(self, answer, cx);
        cx.notify();
    }
    /// A picture asked for; empty when there is none.
    pub fn picture(&mut self, key: &str, bytes: &[u8], cx: &mut Context<Self>) {
        let format = match bytes {
            [0x89, b'P', ..] => Some(ImageFormat::Png), [0xff, 0xd8, ..] => Some(ImageFormat::Jpeg), [b'G', b'I', b'F', ..] => Some(ImageFormat::Gif), [b'B', b'M', ..] => Some(ImageFormat::Bmp),
            [b'R', b'I', b'F', b'F', ..] => Some(ImageFormat::Webp), [0, 0, 1, 0, ..] => Some(ImageFormat::Ico),
            _ => std::str::from_utf8(&bytes[..bytes.len().min(400)]).ok().filter(|s| s.contains("<svg") || s.contains("<?xml")).map(|_| ImageFormat::Svg),
        };
        if format.is_none() { self.missing.insert(key.into()); }
        let image = format.map(|format| Arc::new(Image::from_bytes(format, bytes.to_vec())));
        if let (Some(image), Ok(mut shots)) = (&image, self.shots.write()) { shots.insert(key.into(), image.clone()); }
        self.pictures.insert(key.into(), image);
        cx.notify();
    }
    /// Asks for a picture once: an avatar by its address, a file's by its commit and path.
    fn want(&mut self, key: String, ask: Value) {
        if key.is_empty() || self.pictures.contains_key(&key) { return }
        self.pictures.insert(key.clone(), None);
        let mut ask = ask;
        ask["type"] = json!("picture");
        ask["key"] = json!(key);
        (self.tell)(ask);
    }
    /// One thing done to the pull request; `key` stands for it while it is on its way.
    fn write(&mut self, key: String, params: Value, then: impl FnOnce(&mut Self, bool, &mut Context<Self>) + 'static) {
        self.busy.insert(key.clone());
        self.error = None;
        // A file marked as viewed is in no conversation.
        let told = params["op"] != "viewed";
        // GitHub makes the new commit a little after it answers.
        let later = matches!(params["op"].as_str(), Some("updateBranch"));
        self.call("pullRequests.write", params, move |page, answer, cx| {
            page.busy.remove(&key);
            page.turn += 1;
            let good = answer.is_ok();
            match answer {
                Ok(said) => {
                    let said: Said = serde_json::from_value(said).unwrap_or_default();
                    if said.unread { page.error = Some("It was sent, but GitHub did not say how the comments stand now. Refresh to see it.".into()) }
                    if let Some(threads) = said.threads { (page.threads, page.pending) = (threads, said.pending); page.read_threads(cx) }
                }
                Err(said) => page.error = Some(said),
            }
            then(page, good, cx);
            // Read again whether it worked or not: GitHub may have done it, or have it otherwise than it was shown.
            if told { if page.tab == Tab::Talk { page.read_talk(cx); if later { page.read_later(3, cx) } } else { page.stale = true } }
        });
    }

    // MARK: Reading

    pub fn load(&mut self, cx: &mut Context<Self>) {
        self.loading = true;
        self.loads += 1;
        let busy = &self.busy;
        self.marked.retain(|path, _| busy.contains(&format!("viewed/{path}")));
        let (loads, turn) = (self.loads, self.turn);
        let (range, commits) = (self.range, self.data.as_ref().map(|d| d.pull.commits.as_slice()).unwrap_or_default());
        let mut params = json!({});
        if let Some((from, to)) = range && let (Some(first), Some(last)) = (commits.get(from), commits.get(to)) {
            params["head"] = json!(last.oid);
            if from > 0 { params["base"] = json!(first.parents.nodes.first().map(|p| &p.oid)) }
        }
        self.call("pullRequests.changes", params, move |page, answer, cx| {
            // Another was asked for since: of another range, or after something was done.
            if page.loads != loads || page.range != range { return }
            page.loading = false;
            match answer.and_then(|v| serde_json::from_value::<Changes>(v).map_err(|e| e.to_string())) {
                Ok(changes) => {
                    (page.failed, page.loaded) = (None, Some(std::time::Instant::now()));
                    page.rest(changes.rest.unwrap_or_default());
                    // Threads written in since it was asked are newer than its own.
                    if page.turn == turn { (page.threads, page.pending) = (changes.threads.clone(), changes.pending.clone()) }
                    page.take(changes, cx)
                }
                Err(said) => { page.refused(&said); if page.data.is_none() { page.failed = Some(said) } else { page.error = Some(said); page.range = page.seen } }
            }
            page.read_ahead(cx);
        });
        cx.notify();
    }
    /// The pull request has a new commit, or was asked for again. What is being written stays.
    pub fn refresh(&mut self, cx: &mut Context<Self>) {
        if !self.loading && (self.tab == Tab::Files || self.data.is_some()) { self.load(cx) }
        if !self.talking && (self.tab == Tab::Talk || self.talk.is_some()) { self.read_talk(cx) }
    }

    fn take(&mut self, changes: Changes, cx: &mut Context<Self>) {
        let before = self.data.take();
        let moved = before.as_ref().is_some_and(|b| b.pull.head_ref_oid != changes.pull.head_ref_oid);
        if moved && self.range.is_some() && before.as_ref().is_some_and(|b| b.pull.commits != changes.pull.commits) {
            // The commits picked have other places now.
            self.range = None;
            self.data = Some(changes);
            return self.load(cx)
        }
        let mut viewed: HashSet<String> = changes.pull.files.iter().filter(|f| f.viewer_viewed_state == "VIEWED").map(|f| f.path.clone()).collect();
        for (path, on) in &self.marked { if *on { viewed.insert(path.clone()); } else { viewed.remove(path); } }
        // A file viewed is folded, and one with new changes since is not viewed and opens again.
        let (fold, unfold): (Vec<_>, Vec<_>) = (viewed.difference(&self.viewed).cloned().collect(), self.viewed.difference(&viewed).cloned().collect());
        self.viewed = viewed;
        let fresh = before.is_none();
        self.seen = self.range;
        let mut old: HashMap<String, File> = std::mem::take(&mut self.files).into_iter().map(|f| (f.path.clone(), f)).collect();
        self.files = files(&changes.patch, false);
        for file in &mut self.files {
            if let Some(before) = old.remove(&file.path) { file.keep(before, !moved) }
            file.build(self.prefs.space);
        }
        self.at = self.files.iter().enumerate().map(|(ix, f)| (f.path.clone(), ix)).collect();
        if moved { self.batch.clear() }
        self.want(changes.viewer.avatar_url.clone(), json!({}));
        self.data = Some(Changes { patch: String::new(), ..changes });
        self.read_threads(cx);
        self.folded.extend(fold);
        for path in unfold { self.folded.remove(&path); }
        self.lay(fresh, cx);
        if self.tab == Tab::Files && let Some(end) = self.leads.take() { self.go(&end, cx) }
    }
    /// Reads the threads' words, asks for their faces, and brings lines commented on out of hiding.
    fn read_threads(&mut self, cx: &mut Context<Self>) {
        let threads = self.threads.clone();
        for author in threads.iter().flat_map(|t| &t.comments).filter_map(|c| c.author.as_ref()) { self.want(author.avatar_url.clone(), json!({})) }
        let mut texts = std::mem::take(&mut self.texts);
        for (node, all) in self.written() {
            self.ask_shots(&node, &all);
            for (key, text) in all {
                let kept = texts.remove(&key).filter(|(said, _)| *said == text);
                let made = kept.unwrap_or_else(|| { let view = cx.new(|cx| TextViewState::markdown(&text, cx)); (text, view) });
                self.texts.insert(key, made);
            }
        }
        self.light(cx);
        self.batch.retain(|fix| threads.iter().any(|t| !t.is_resolved && t.comments.iter().any(|c| c.id == fix.comment)));
        let mut hidden: Vec<(String, usize)> = Vec::new();
        for thread in threads.iter().filter(|t| !t.left() && !t.is_outdated) {
            if let (Some(line), Some(ix)) = (thread.line, self.at.get(&thread.path)) && self.stands(thread) && self.files[*ix].note.is_none() && self.files[*ix].line(false, line).is_none() {
                hidden.push((thread.path.clone(), line));
            }
        }
        for (path, line) in hidden { self.with_contents(path, cx, move |file| _ = file.reach(line)) }
        cx.notify();
    }
    /// Whether a thread's line is among the lines the range shows: its number is of the whole pull request.
    fn stands(&self, thread: &Thread) -> bool {
        let last = self.data.as_ref().map_or(0, |d| d.pull.commits.len()).saturating_sub(1);
        self.range.is_none_or(|(from, to)| if thread.left() { from == 0 } else { to == last })
    }
    /// The commit whose files are shown.
    fn head(&self) -> String {
        let Some(data) = &self.data else { return String::new() };
        self.range.and_then(|(_, to)| data.pull.commits.get(to)).map_or(data.pull.head_ref_oid.clone(), |c| c.oid.clone())
    }
    fn base(&self) -> String {
        let Some(data) = &self.data else { return String::new() };
        let from = self.range.map_or(0, |(from, _)| from);
        data.pull.commits.get(from).and_then(|c| c.parents.nodes.first()).map_or(data.pull.base_ref_oid.clone(), |p| p.oid.clone())
    }
    /// Does `change` to a file once its whole text is here, which hidden lines come from.
    fn with_contents(&mut self, path: String, cx: &mut Context<Self>, change: impl FnOnce(&mut File) + 'static) {
        let Some(ix) = self.at.get(&path).copied() else { return };
        if self.files[ix].contents.is_some() {
            change(&mut self.files[ix]);
            self.files[ix].build(self.prefs.space);
            return self.lay(false, cx)
        }
        let head = self.head();
        self.call("pullRequests.contents", json!({ "head": head, "paths": [path] }), move |page, answer, cx| {
            if page.head() != head { return }
            let text = match answer { Ok(v) => v["files"][&path].as_str().map(str::to_string), Err(said) => { page.error = Some(said); return } };
            let (Some(text), Some(ix)) = (text, page.at.get(&path).copied()) else { page.error = Some("GitHub has no more of this file to show.".into()); return };
            let mut lines: Vec<String> = text.split('\n').map(str::to_string).collect();
            if lines.last().is_some_and(String::is_empty) { lines.pop(); }
            page.files[ix].contents = Some(Arc::new(lines));
            page.with_contents(path, cx, change);
        });
    }
    fn taken(&self, file: &File) -> bool { self.filter.takes(file, self.viewed.contains(&file.path)) }
    /// Gives the diff the files the filter leaves; `anew` starts from the top.
    fn lay(&mut self, anew: bool, cx: &mut Context<Self>) {
        let shown: Vec<DiffFile> = self.files.iter().filter(|f| self.taken(f)).map(|f| f.shown.clone()).collect();
        self.state.update(cx, |state, cx| {
            if anew { state.set_files(shown, cx) } else { state.refresh_files(shown, cx) }
            let (folded, open): (Vec<_>, Vec<_>) = state.files().iter().map(|f| f.path().clone()).partition(|path| self.folded.contains(path.as_ref()));
            state.set_files_collapsed(folded, true, cx);
            state.set_files_collapsed(open, false, cx);
        });
        cx.notify();
    }
    fn change(&mut self, path: &str, cx: &mut Context<Self>, change: impl FnOnce(&mut File)) {
        let Some(ix) = self.at.get(path).copied() else { return };
        change(&mut self.files[ix]);
        self.files[ix].build(self.prefs.space);
        self.lay(false, cx);
    }

    // MARK: What the reader does

    fn prefer(&mut self, change: impl FnOnce(&mut Prefs), cx: &mut Context<Self>) {
        let before = self.prefs.clone();
        change(&mut self.prefs);
        if before.split != self.prefs.split {
            let mode = if self.prefs.split { DiffMode::Split } else { DiffMode::Unified };
            self.state.update(cx, |state, cx| state.set_mode(mode, cx));
        }
        if before.space != self.prefs.space {
            for file in &mut self.files { file.build(self.prefs.space) }
            self.lay(false, cx);
        }
        if before.minimized != self.prefs.minimized { self.flipped.clear() }
        (self.tell)(json!({ "type": "prefs", "prefs": self.prefs }));
        cx.notify();
    }
    fn open_menu(&mut self, menu: Menu, cx: &mut Context<Self>) {
        self.menu = if self.menu.as_ref() == Some(&menu) { None } else { Some(menu) };
        self.picking = self.range;
        cx.notify();
    }
    /// The commits picked are shown once their menu is shut, as on GitHub.
    fn shut_menu(&mut self, cx: &mut Context<Self>) {
        if self.menu.take() == Some(Menu::Commits) && self.picking != self.range { self.show_commits(self.picking, cx) }
        cx.notify();
    }
    fn show_commits(&mut self, range: Option<(usize, usize)>, cx: &mut Context<Self>) {
        let last = self.data.as_ref().map_or(0, |d| d.pull.commits.len()).saturating_sub(1);
        (self.menu, self.picking) = (None, None);
        let range = range.filter(|r| *r != (0, last));
        if self.range == range { return cx.notify() }
        self.range = range;
        for file in &mut self.files { file.contents = None; file.shrink() }
        self.load(cx);
    }
    fn step_commit(&mut self, by: isize, cx: &mut Context<Self>) {
        let count = self.data.as_ref().map_or(0, |d| d.pull.commits.len());
        let next = match self.range { None if by > 0 => 0, None => return, Some((from, to)) => (if by > 0 { to } else { from }) as isize + by };
        if (0..count as isize).contains(&next) { self.show_commits(Some((next as usize, next as usize)), cx) }
    }
    fn go_to(&mut self, path: &str, cx: &mut Context<Self>) {
        self.state.update(cx, |state, cx| state.scroll_to_file(path, cx));
        cx.notify();
    }
    /// Goes to where an address of GitHub's leads: a file, a line of it or a comment, by the address's end. Before the changes are read it waits for them.
    pub fn go(&mut self, end: &str, cx: &mut Context<Self>) {
        if self.tab == Tab::Talk { return self.go_talk(end, cx) }
        let Some(data) = &self.data else { self.leads = Some(end.into()); return };
        if let Some(oid) = end.strip_prefix("commit-") {
            let Some(ix) = data.pull.commits.iter().position(|c| c.oid == oid) else { return };
            return self.show_commits(Some((ix, ix)), cx)
        }
        let thread = end.trim_start_matches("discussion_").strip_prefix('r').and_then(|id| id.parse::<u64>().ok())
            .and_then(|id| self.threads.iter().find(|t| t.comments.iter().any(|c| c.database_id == id)).cloned());
        let (path, line) = if let Some(thread) = thread {
            if !self.opened_out(&thread) { self.flip(&thread.id, cx) }
            let line = thread.line.map(|line| (thread.left(), line));
            (thread.path, line)
        } else {
            let Some((name, line)) = end.strip_prefix("diff-").filter(|e| e.len() >= 64 && e.is_ascii()).map(|e| e.split_at(64)) else { return };
            let Some(file) = self.files.iter().find(|f| hashed(&f.path) == name) else { return };
            let line = line.split('-').next().and_then(|at| Some((at.starts_with('L'), at.get(1..)?.parse().ok()?)));
            (file.path.clone(), line)
        };
        self.go_to(&path, cx);
        let Some((left, line)) = line else { return };
        let side = if left { DiffSide::Original } else { DiffSide::Modified };
        self.state.update(cx, |state, cx| state.scroll_to_line(DiffLinePosition::new(path, side, line), cx));
    }
    fn step_file(&mut self, by: isize, cx: &mut Context<Self>) {
        let state = self.state.read(cx);
        let next = state.top_file().map_or(0, |at| (at as isize + by).max(0) as usize);
        if let Some(path) = state.files().get(next).map(|f| f.path().to_string()) { self.go_to(&path, cx) }
    }
    fn fold(&mut self, path: &str, cx: &mut Context<Self>) {
        let on = !self.folded.contains(path);
        self.set_fold(path, on, cx);
    }
    fn set_fold(&mut self, path: &str, on: bool, cx: &mut Context<Self>) {
        if on { self.folded.insert(path.into()); } else { self.folded.remove(path); }
        // As its own button does, which keeps the header of a file folded from the pinned bar in view.
        self.state.update(cx, |state, cx| if state.is_file_collapsed(path) != on && let Some(ix) = state.files().iter().position(|f| f.path().as_ref() == path) { state.toggle_file_collapsed(ix, cx) });
        cx.notify();
    }
    fn view(&mut self, path: String, cx: &mut Context<Self>) {
        // Files are viewed as the whole pull request leaves them.
        let Some(pull) = self.data.as_ref().filter(|_| self.range.is_none()).map(|d| d.pull.id.clone()) else { return };
        let now = !self.viewed.contains(&path);
        self.mark(&path, now, cx);
        self.write(format!("viewed/{path}"), json!({ "op": "viewed", "pull": pull, "path": path, "on": now }), move |page, good, cx| if !good { page.mark(&path, !now, cx) });
    }
    fn mark(&mut self, path: &str, on: bool, cx: &mut Context<Self>) {
        if on { self.viewed.insert(path.into()); } else { self.viewed.remove(path); }
        self.marked.insert(path.into(), on);
        self.set_fold(path, on, cx);
        if self.filter.no_viewed { self.lay(false, cx) }
        cx.notify();
    }
    /// Whether what cannot be taken back was pressed a second time. The first press asks, for a few seconds alone: a button
    /// found still asking later would do it at one press.
    fn sure(&mut self, key: &str, cx: &mut Context<Self>) -> bool {
        if self.copied.as_deref() == Some(key) { self.copied = None; return true }
        self.copied = Some(key.into());
        let key = key.to_string();
        cx.spawn(async move |page, cx| {
            cx.background_executor().timer(std::time::Duration::from_secs(5)).await;
            _ = page.update(cx, |page, cx| if page.copied.as_ref() == Some(&key) { page.copied = None; cx.notify() });
        }).detach();
        cx.notify();
        false
    }
    fn copy(&mut self, key: &str, text: String, cx: &mut Context<Self>) {
        cx.write_to_clipboard(ClipboardItem::new_string(text));
        self.copied = Some(key.into());
        self.menu = None;
        cx.spawn(async move |page, cx| {
            cx.background_executor().timer(std::time::Duration::from_millis(1500)).await;
            _ = page.update(cx, |page, cx| { page.copied = None; cx.notify() });
        }).detach();
        cx.notify();
    }
    fn open(&mut self, url: String, cx: &mut Context<Self>) { self.menu = None; (self.tell)(json!({ "type": "open", "url": url })); cx.notify() }
    /// A file's page on GitHub, at the commit shown or on the pull request's branch.
    fn file_url(&self, way: &str, path: &str) -> String {
        let Some(data) = &self.data else { return String::new() };
        let mut path_out = String::new();
        for b in path.bytes() { if b.is_ascii_alphanumeric() || b"-_.~/".contains(&b) { path_out.push(b as char) } else { path_out.push_str(&format!("%{b:02X}")) } }
        let base = data.pull.url.split("/pull/").next().unwrap_or_default().to_string();
        let own = data.pull.head_repository.as_ref().map(|r| format!("https://github.com/{}", r.name_with_owner)).unwrap_or(base);
        let at = if way == "blob" { self.head() } else { data.pull.head_ref_name.clone() };
        format!("{own}/{way}/{at}/{path_out}")
    }
    /// A line's address: GitHub names it by its file's path, hashed.
    fn line_url(&self, at: &DiffLinePosition) -> String {
        let side = if at.side() == DiffSide::Original { 'L' } else { 'R' };
        format!("{}/files#diff-{}{side}{}", self.data.as_ref().map_or("", |d| &d.pull.url), hashed(&at.path()), at.line())
    }
    fn author(&self) -> &str { self.talk.as_ref().map(|t| t.pull.said.who()).or(self.data.as_ref().and_then(|d| d.pull.author.as_ref()).map(|a| a.login.as_str())).unwrap_or("") }
    fn opened(&self) -> bool { self.talk.as_ref().map(|t| t.pull.state.as_str()).or(self.data.as_ref().map(|d| d.pull.state.as_str())) == Some("OPEN") }

    fn key(&mut self, event: &KeyDownEvent, window: &mut Window, cx: &mut Context<Self>) {
        let (key, held) = (event.keystroke.key.as_str(), event.keystroke.modifiers);
        if key == "r" && held.platform && !held.shift && !held.alt { cx.stop_propagation(); return self.refresh(cx) }
        if let Some(ix) = self.editors.iter().position(|e| e.text.focus_handle(cx).is_focused(window)) {
            if key == "enter" && held.platform {
                cx.stop_propagation();
                if self.editors[ix].place == Place::Review { self.submit(cx) } else { self.send(self.editors[ix].id, self.pending.is_some(), cx) }
            } else if key == "escape" && self.editors[ix].place == Place::Review { cx.stop_propagation(); window.focus(&self.focus, cx); self.shut_menu(cx)
            } else if key == "escape" && self.editors[ix].text.read(cx).value().trim().is_empty() { cx.stop_propagation(); let id = self.editors[ix].id; self.drop_editor(id, window, cx) }
            return
        }
        if key == "escape" && self.menu.is_some() { cx.stop_propagation(); return self.shut_menu(cx) }
        let field = [self.search.focus_handle(cx), self.headline.focus_handle(cx), self.message.focus_handle(cx), self.seek.focus_handle(cx), self.title.focus_handle(cx), self.note.focus_handle(cx)];
        if field[0].is_focused(window) && key == "escape" { window.focus(&self.focus, cx); return }
        if field.iter().any(|f| f.is_focused(window)) { return }
        if self.tab == Tab::Talk { return }
        if held.platform && key == "enter" { cx.stop_propagation(); self.review_editor(window, cx); return self.open_menu(Menu::Submit, cx) }
        if held.platform || held.control || held.alt || held.shift { return }
        match key {
            "i" => self.prefer(|p| p.minimized = !p.minimized, cx),
            "t" => { if !self.prefs.tree { self.prefer(|p| p.tree = true, cx) } self.search.update(cx, |s, cx| s.focus(window, cx)) }
            "j" => self.step_file(1, cx), "k" => self.step_file(-1, cx),
            "n" => self.step_commit(1, cx), "p" => self.step_commit(-1, cx),
            "c" => self.open_menu(Menu::Commits, cx),
            _ => return,
        }
        cx.stop_propagation();
    }

    // MARK: Drawing

    fn toolbar(&self, me: &Me) -> Div {
        let h = &self.hub;
        let Some(data) = &self.data else { return div() };
        let commits = &data.pull.commits;
        let name = match self.range {
            None => "All commits".to_string(),
            Some((from, to)) if from == to => commits.get(from).map(|c| c.abbreviated_oid.clone()).unwrap_or_default(),
            Some((from, to)) => format!("{} commits", to - from + 1),
        };
        let down = |label: String| div().flex().items_center().gap(px(4.)).child(oct("versions", 16., h.muted)).child(label).child(oct("triangle-down", 16., h.muted));
        let is = |menu: Menu| self.menu.as_ref() == Some(&menu);
        let (viewed, all) = (self.files.iter().filter(|f| self.viewed.contains(&f.path)).count(), self.files.len());
        let part = if all == 0 { 0. } else { viewed as f32 / all as f32 };
        div().flex().flex_shrink_0().items_center().gap(px(8.)).h(px(56.)).px(px(MARGIN)).bg(h.page)
            .child(icon_button(h, "tree", "list-unordered", 28.).when(self.prefs.tree, |d| d.bg(h.hover)).on_click(on(me, |p, _, cx| p.prefer(|x| x.tree = !x.tree, cx))))
            .child(div().relative().child(button(h, "commits", down(name), Kind::Quiet, false, false).text_color(h.fg).on_click(on(me, |p, _, cx| p.open_menu(Menu::Commits, cx))))
                .when(is(Menu::Commits), |d| d.child(hung(false, self.commits_menu(me)))))
            .when(self.loading, |d| d.child(div().text_size(px(12.)).text_color(h.muted).child("Loading…")))
            .child(div().flex_1())
            .child(div().flex().flex_shrink_0().items_center().gap(px(8.)).text_size(px(12.)).text_color(h.muted).child(ring(part, h.good, h.line))
                .child(div().flex().gap(px(4.)).child(div().text_color(h.fg).font_weight(FontWeight::SEMIBOLD).child(format!("{viewed} / {all}"))).child("viewed")))
            .when(!self.batch.is_empty(), |d| d.child(div().relative()
                .child(button(h, "batch", div().flex().items_center().gap(px(6.)).child("Commit suggestions").child(count(h, self.batch.len())), Kind::Plain, false, false).on_click(on(me, |p, w, cx| p.open_apply(None, w, cx))))
                .when(is(Menu::Apply(None)), |d| d.child(hung(true, self.apply_menu(me))))))
            .when(self.opened(), |d| d.child(div().relative()
                .child(button(h, "submit", div().flex().items_center().gap(px(6.)).child("Submit review").children(self.pending.as_ref().map(|p| count(h, p.count).text_color(white()).bg(white().opacity(0.2)))).child(oct("triangle-down", 16., white())),
                    Kind::Primary, false, false).on_click(on(me, |p, w, cx| { p.review_editor(w, cx); p.open_menu(Menu::Submit, cx) })))
                .when(is(Menu::Submit), |d| d.child(hung(true, self.submit_menu(me))))))
            .child(div().relative().child(icon_button(h, "gear", "gear", 32.).on_click(on(me, |p, _, cx| p.open_menu(Menu::Gear, cx))))
                .when(is(Menu::Gear) || is(Menu::Space), |d| d.child(hung(true, self.gear_menu(me)))))
    }

    fn tree(&self, me: &Me, cx: &App) -> Div {
        let h = self.hub;
        let leaves = Rc::new(tree(self.files.iter().enumerate().filter(|(_, f)| self.taken(f)).map(|(ix, f)| (ix, f.path.as_str())), &self.shut));
        let state = self.state.read(cx);
        let top: Option<String> = state.top_file().and_then(|at| state.files().get(at)).map(|f| f.path().to_string());
        let said: HashMap<&str, usize> = self.threads.iter().filter(|t| !t.is_outdated && self.stands(t)).fold(HashMap::new(), |mut all, t| { *all.entry(t.path.as_str()).or_default() += t.comments.len(); all });
        let rows: Vec<_> = leaves.iter().map(|leaf| {
            let file = self.files.get(leaf.file).filter(|_| leaf.folder.is_none());
            (leaf.clone(), file.map(|f| (f.path.clone(), f.status, said.get(f.path.as_str()).copied().unwrap_or(0), self.viewed.contains(&f.path), top.as_deref() == Some(&f.path))), leaf.folder.as_ref().is_some_and(|f| self.shut.contains(f)))
        }).collect();
        let (rows, me_row) = (Rc::new(rows), me.clone());
        let row = move |ix: usize| {
            let (leaf, file, shut) = &rows[ix];
            let base = div().called(SharedString::from(leaf.folder.as_ref().map(|f| format!("folder/{f}")).or(file.as_ref().map(|f| format!("leaf/{}", f.0))).unwrap_or_default())).relative().w_full().flex().items_center().gap(px(8.)).h(px(32.)).pl(px(2. + 8. * leaf.depth as f32)).pr(px(8.)).rounded(px(6.)).cursor_pointer().text_size(px(14.)).text_color(h.fg).hover(move |s| s.bg(h.hover));
            let name = div().flex_1().min_w_0().truncate().child(leaf.name.clone());
            match file {
                None => {
                    let folder = leaf.folder.clone().unwrap_or_default();
                    base.child(oct(if *shut { "chevron-right" } else { "chevron-down" }, 12., h.muted)).child(oct(if *shut { "file-directory-fill" } else { "file-directory-open-fill" }, 16., if h.dark { h.muted } else { rgb(0x54aeff).into() }))
                        .child(name).on_click(on(&me_row, move |p, _, cx| { if !p.shut.remove(&folder) { p.shut.insert(folder.clone()); } cx.notify() }))
                }
                Some((path, status, comments, viewed, top)) => {
                    let path = path.clone();
                    let (mark, color) = mark_of(*status, &h);
                    base.pl(px(24. + 8. * leaf.depth as f32)).when(*top, |d| d.bg(h.hover).child(div().absolute().left(px(-8.)).top(px(4.)).bottom(px(4.)).w(px(4.)).rounded(px(3.)).bg(h.accent_strong)))
                        .child(oct(mark, 16., color)).child(name.when(*viewed, |d| d.text_color(h.muted)))
                        .when(*comments > 0, |d| d.child(div().flex().flex_shrink_0().items_center().gap(px(4.)).text_size(px(12.)).font_weight(FontWeight::MEDIUM).child(oct("comment", 16., h.muted)).child(comments.to_string())))
                        .on_click(on(&me_row, move |p, _, cx| p.go_to(&path, cx)))
                }
            }
        };
        let count = leaves.len();
        div().relative().flex_shrink_0().w(px(self.prefs.width)).h_full().flex().flex_col().border_r_1().border_color(h.line_soft)
            .child(div().flex().flex_shrink_0().items_center().gap(px(8.)).px(px(8.)).pt(px(12.)).pb(px(16.))
                .child(div().flex_1().min_w_0().h(px(32.)).flex().items_center().rounded(px(6.)).border_1().border_color(h.line).bg(h.page).pl(px(8.)).child(oct("search", 16., h.muted))
                    .child(Input::new(&self.search).appearance(false).text_size(px(14.)).text_color(h.fg)))
                .child(div().relative().child(icon_button(&h, "filter", "filter", 32.).border_1().border_color(h.line).when(self.filter.set(), |d| d.bg(h.accent_soft).border_color(h.accent)).on_click(on(me, |p, _, cx| p.open_menu(Menu::Filter, cx))))
                    .when(self.menu == Some(Menu::Filter), |d| d.child(hung(false, self.filter_menu(me))))))
            .child(if count == 0 { div().p(px(MARGIN)).text_color(h.muted).text_size(px(14.)).child("No files match your filters.").into_any_element() } else {
                uniform_list("files", count, move |range, _, _| range.map(&row).collect()).flex_1().min_h_0().px(px(8.)).pb(px(8.)).track_scroll(&self.leaves).into_any_element() })
            .child(div().called("edge").absolute().right(px(-3.)).top_0().bottom_0().w(px(6.)).cursor(CursorStyle::ResizeLeftRight).hover(move |s| s.bg(h.accent.opacity(0.4)))
                .on_mouse_down(MouseButton::Left, on(me, |p, _, _| p.dragging = true)))
    }

    /// The top of a file's card.
    fn header(&self, me: &Me, shown: &DiffFile) -> AnyElement {
        let h = &self.hub;
        let Some(file) = self.at.get(shown.path().as_ref()).map(|ix| &self.files[*ix]) else { return div().into_any_element() };
        let path = file.path.clone();
        let (folded, viewed) = (self.folded.contains(&path), self.viewed.contains(&path));
        let id = |name: &'static str| ElementId::from(SharedString::from(format!("{name}/{path}")));
        let act = |f: fn(&mut Self, &str, &mut Window, &mut Context<Self>)| { let path = path.clone(); on(me, move |p: &mut Self, w, cx| f(p, &path, w, cx)) };
        let name = if matches!(file.status, Status::Renamed | Status::Copied) && file.old != file.path { format!("{} → {}", file.old, file.path) } else { path.clone() };
        // Of five squares, each side has its whole share; what is left over is neither's.
        let total = (file.adds + file.dels).max(1);
        let share = |n: usize| if total <= 5 { n } else { n * 5 / total };
        let (good, bad) = (share(file.adds), share(file.dels));
        let squares = (0..5).map(|n| { let d = div().size(px(8.)).rounded(px(2.)); if n < good { d.bg(h.good) } else if n < good + bad { d.border_1().border_color(h.bad).bg(pattern_slash(h.bad, 1., 1.5)) } else { d.bg(h.line) } });
        let whole = self.range.is_none();
        let copied = self.copied.as_ref() == Some(&path);
        let open = self.menu.as_ref() == Some(&Menu::File(path.clone()));
        div().w_full().px(px(MARGIN)).bg(h.page).font_family(UI).child(div().flex().w_full().min_w_0().items_center().gap(px(4.)).min_h(px(42.)).px(px(8.)).py(px(6.)).border_1().border_color(h.line).bg(h.ground).text_color(h.fg)
            .rounded_t(px(6.)).when(folded, |d| d.rounded_b(px(6.)))
            .child(icon_button(h, id("fold"), if folded { "chevron-right" } else { "chevron-down" }, 28.).on_click(act(|p, path, _, cx| p.fold(path, cx))))
            .child(div().called(id("name")).min_w_0().truncate().font_family(self.family.clone()).text_size(px(12.)).cursor_pointer().hover(|s| s.underline()).child(name).on_click(act(|p, path, _, cx| p.go_to(path, cx))))
            .child(icon_button(h, id("copy"), if copied { "check" } else { "copy" }, 28.).on_click(act(|p, path, _, cx| p.copy(path, path.to_string(), cx))))
            .when(file.hides() || file.grown(), |d| d.child(icon_button(h, id("all"), if file.all { "fold" } else { "unfold" }, 28.).on_click(act(|p, path, _, cx| {
                if p.at.get(path).is_some_and(|ix| p.files[*ix].all) { p.change(path, cx, File::shrink) } else { p.with_contents(path.into(), cx, |f| f.all = true) }
            }))))
            .children(file.mode.as_ref().map(|(old, new)| div().flex_shrink_0().font_family(self.family.clone()).text_size(px(12.)).text_color(h.muted).child(format!("{old} → {new}"))))
            .child(div().flex_1())
            .when(!file.binary, |d| d.child(div().flex().flex_shrink_0().items_center().gap(px(4.)).pr(px(4.)).text_size(px(12.)).font_weight(FontWeight::SEMIBOLD)
                .child(div().text_color(h.good).child(format!("+{}", file.adds))).child(div().text_color(h.bad).child(format!("-{}", file.dels))).child(div().flex().gap(px(2.)).pl(px(4.)).children(squares))))
            .child(button(h, id("viewed"), div().flex().items_center().gap(px(6.)).child(checkbox(h, viewed)).child("Viewed"), Kind::Quiet, true, !whole)
                .when(viewed, |d| d.text_color(h.fg)).on_click(act(|p, path, _, cx| p.view(path.into(), cx))))
            .child(icon_button(h, id("say"), "comment", 28.).on_click(act(|p, path, w, cx| { if p.folded.contains(path) { p.fold(path, cx) } p.start(Place::File(path.into()), "", w, cx) })))
            .child(div().relative().child(icon_button(h, id("more"), "kebab-horizontal", 28.).on_click(act(|p, path, _, cx| p.open_menu(Menu::File(path.into()), cx))))
                .when(open, |d| d.child(hung(true, self.file_menu(me, file))))))
            .into_any_element()
    }
    /// What stands over a hunk: its place, and buttons for the lines before it that are hidden.
    fn hunk(&self, me: &Me, shown: &DiffFile, nth: usize) -> AnyElement {
        let h = &self.hub;
        let found = self.at.get(shown.path().as_ref()).map(|ix| &self.files[*ix]).and_then(|f| Some((f, f.between.get(nth)?)));
        let Some((file, between)) = found.filter(|(_, b)| b.hidden > 0 || !b.label.is_empty()) else { return div().into_any_element() };
        let more = |icon: &'static str, gap: Gap| self.expander(me, &file.path, between.gap, icon, gap);
        let buttons = match (between.hidden, nth) {
            (0, _) => vec![],
            (hidden, 0) => vec![more("fold-up", Gap { up: STEP.min(hidden), down: 0 })],
            (hidden, _) if hidden <= STEP => vec![more("unfold", Gap { up: hidden, down: 0 })],
            _ => vec![more("fold-down", Gap { up: 0, down: STEP }), more("fold-up", Gap { up: STEP, down: 0 })],
        };
        div().called(SharedString::from(format!("hunk/{}/{nth}", file.path))).flex().w_full().bg(h.hunk).child(div().flex().flex_col().flex_shrink_0().w(px(self.numbers())).min_h(px(24.)).bg(if buttons.is_empty() { h.hunk } else { h.hunk_number }).children(buttons))
            .child(div().flex().flex_1().min_w_0().items_center().px(px(8.)).py(px(2.)).font_family(self.family.clone()).text_size(px(self.size)).text_color(h.muted).child(div().min_w_0().truncate().child(between.label.find(" @@").map_or(between.label.clone(), |at| between.label[..at + 3].to_string()))))
            .into_any_element()
    }
    fn numbers(&self) -> f32 { if self.prefs.split { 40. } else { 80. } }
    fn expander(&self, me: &Me, path: &str, gap: usize, icon: &'static str, more: Gap) -> Stateful<Div> {
        let (h, to) = (self.hub, path.to_string());
        div().called(SharedString::from(format!("{icon}/{path}/{gap}"))).group("grow").w_full().flex_1().min_h(px(24.)).flex().items_center().justify_center().cursor_pointer().hover(move |s| s.bg(h.accent_strong))
            .child(oct(icon, 16., h.muted).group_hover("grow", |s| s.text_color(white())))
            .on_click(on(me, move |p, _, cx| p.with_contents(to.clone(), cx, move |f| f.grow(gap, more))))
    }
    /// A card's end, and the space after it.
    fn foot(&self, me: &Me, shown: &DiffFile) -> AnyElement {
        let h = &self.hub;
        let gap = div().h(px(16.));
        let Some(file) = self.at.get(shown.path().as_ref()).map(|ix| &self.files[*ix]).filter(|f| !self.folded.contains(&f.path)) else { return gap.into_any_element() };
        let body = if file.tail > 0 && file.note.is_none() {
            div().flex().w_full().bg(h.hunk).rounded_b(px(5.))
                .child(div().flex().w(px(self.numbers())).bg(h.hunk_number).rounded_bl(px(5.)).child(self.expander(me, &file.path, TAIL, "fold-down", Gap { up: 0, down: STEP }).rounded_bl(px(5.))))
        } else {
            // The last line's colours to the card's round corners.
            let (left, right) = match file.end() { _ if file.note.is_some() => (h.page, h.page), b'+' if !self.prefs.split => (h.added.number, h.added.line), b'-' if !self.prefs.split => (h.removed.number, h.removed.line), _ => (h.page, h.page) };
            div().flex().w_full().h(px(5.)).child(div().w(px(self.numbers())).bg(left).rounded_bl(px(5.))).child(div().flex_1().bg(right).rounded_br(px(5.)))
        };
        div().flex().flex_col().child(div().mx(px(MARGIN)).border_1().border_t_0().border_color(h.line).rounded_b(px(6.)).child(body)).child(gap).into_any_element()
    }
    /// A file whose lines are not shown says why.
    fn notice(&self, me: &Me, shown: &DiffFile) -> AnyElement {
        let h = &self.hub;
        let Some((file, note)) = self.at.get(shown.path().as_ref()).map(|ix| &self.files[*ix]).and_then(|f| Some((f, f.note?))) else { return div().into_any_element() };
        let path = file.path.clone();
        let words = div().text_size(px(14.)).text_color(h.muted).child(note.text());
        let body = div().w_full().flex().flex_col().items_center().gap(px(8.)).p(px(24.)).font_family(UI);
        if note == Note::Picture {
            let side = |title: &'static str, at: String, path: &str, color: Hsla| {
                let key = format!("{at}:{path}");
                let shown = self.pictures.get(&key).cloned().flatten();
                div().flex().flex_col().flex_1().min_w_0().items_center().gap(px(8.)).child(div().text_size(px(12.)).font_weight(FontWeight::SEMIBOLD).text_color(color).child(title))
                    .child(match shown { Some(image) => div().p(px(1.)).border_1().border_color(color).child(img(image).max_w_full().max_h(px(420.)).object_fit(ObjectFit::ScaleDown)).into_any_element(), None => div().text_size(px(12.)).text_color(h.muted).child(if self.missing.contains(&key) { "This picture cannot be shown." } else { "Loading…" }).into_any_element() })
            };
            let old = (file.status != Status::Added).then(|| side("Deleted", self.base(), &file.old, h.bad));
            let new = (file.status != Status::Deleted).then(|| side("Added", self.head(), &file.path, h.good));
            return body.child(div().flex().w_full().gap(px(16.)).children(old).children(new)).into_any_element()
        }
        body.child(words).when(note.loads(), |d| d.child(div().called(SharedString::from(format!("load/{path}"))).text_size(px(14.)).font_weight(FontWeight::SEMIBOLD).text_color(h.accent).cursor_pointer().hover(|s| s.underline()).child("Load Diff")
            .on_click(on(me, move |p, _, cx| p.change(&path, cx, |f| f.loaded = true))))).into_any_element()
    }
    /// The pictures among the files, asked for once they are shown.
    fn ask_pictures(&mut self) {
        let (base, head) = (self.base(), self.head());
        let wanted: Vec<_> = self.files.iter().filter(|f| f.note == Some(Note::Picture)).flat_map(|f| {
            [(f.status != Status::Added).then(|| (base.clone(), f.old.clone())), (f.status != Status::Deleted).then(|| (head.clone(), f.path.clone()))]
        }).flatten().take(50).collect();
        for (head, path) in wanted { self.want(format!("{head}:{path}"), json!({ "head": head, "path": path })) }
    }
    fn diff(&self, cx: &mut Context<Self>) -> Diff {
        let h = self.hub;
        let me = cx.entity().downgrade();
        let read = |cx: &App, me: &Me, f: &mut dyn FnMut(&Self) -> AnyElement| me.upgrade().map_or_else(|| div().into_any_element(), |page| f(page.read(cx)));
        let sheet = DiffSheet::new(h.sheet(self.prefs.compact),
            { let me = me.clone(); move |file, _, cx| read(cx, &me, &mut |p| p.header(&me, file)) },
            { let me = me.clone(); move |file, nth, _, cx| read(cx, &me, &mut |p| p.hunk(&me, file, nth)) },
            { let me = me.clone(); move |file, _, cx| read(cx, &me, &mut |p| p.foot(&me, file)) })
            .on_menu({ let me = me.clone(); move |at, place, _, cx| _ = me.update(cx, |p, cx| { p.menu = None; p.open_menu(Menu::Line(at.clone(), place), cx) }) })
            .unended(move || oct("no-entry", 14., h.bad).into_any_element());
        Diff::new(&self.state).soft_wrap(true).sheet(sheet).annotations(self.annotations()).on_add_annotation(|_, _, _| {})
            .notice({ let me = me.clone(); move |file, _, cx| Some(read(cx, &me, &mut |p| p.notice(&me, file))) })
            .render_annotation({ let me = me.clone(); move |annotation, _, cx| { let id = annotation.id().to_string(); let now = chrono_now(); read(cx, &me, &mut |p| p.card(&me, &id, now, cx)) } })
            .render_line_overlay({ let me = me.clone(); move |at, _, cx| { let page = me.upgrade()?; page.read(cx).marker(&me, at) } })
            .border_0().size_full().bg(h.page).font_family(self.family.clone()).text_size(px(self.size))
    }
}
fn chrono_now() -> i64 { std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_secs() as i64) }
fn mark_of(status: Status, h: &Hub) -> (&'static str, Hsla) {
    match status { Status::Added | Status::Copied => ("file-added", h.good), Status::Deleted => ("file-removed", h.bad), Status::Renamed => ("file-moved", h.warn), Status::Modified => ("file-diff", h.muted) }
}
/// How much of the files is viewed, as a ring.
fn ring(part: f32, color: Hsla, ground: Hsla) -> impl IntoElement {
    canvas(|_, _, _| {}, move |bounds, _, window, _| {
        let (center, r) = (bounds.center(), px(6.));
        let mut arc = |part: f32, color: Hsla| {
            let at = |turn: f32| { let a = turn * std::f32::consts::TAU - std::f32::consts::FRAC_PI_2; point(center.x + r * a.cos(), center.y + r * a.sin()) };
            let mut path = PathBuilder::stroke(px(2.));
            path.move_to(at(0.));
            for step in 1..=48 { path.line_to(at(part * step as f32 / 48.)) }
            if let Ok(path) = path.build() { window.paint_path(path, color) }
        };
        arc(1., ground);
        if part > 0. { arc(part, color) }
    }).size(px(16.))
}

impl Render for Review {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        // What the kit measures in rems is GitHub's 14 points, whatever the chats have.
        window.set_rem_size(px(14.));
        self.ask_pictures();
        // A batch of suggestions is only here until it is committed.
        let wrote = !self.batch.is_empty() || self.editors.iter().any(|e| !e.text.read(cx).value().trim().is_empty());
        if self.wrote != wrote { self.wrote = wrote; (self.tell)(json!({ "type": "writing", "on": wrote })) }
        let (h, me) = (self.hub, cx.entity().downgrade());
        let page = div().id("review").track_focus(&self.focus).key_context("Review").capture_key_down(cx.listener(|p, event, window, cx| p.key(event, window, cx))).relative().size_full().flex().flex_col()
            .bg(h.page).text_color(h.fg).font_family(UI).text_size(px(14.)).line_height(px(20.));
        let error = self.error.as_ref().map(|said| div().flex().flex_shrink_0().items_center().gap(px(8.)).mx(px(MARGIN)).my(px(8.)).px(px(12.)).py(px(8.)).rounded(px(6.)).border_1().border_color(h.bad.opacity(0.4)).bg(h.bad.opacity(0.1))
            .child(oct("alert", 16., h.bad)).child(div().flex_1().min_w_0().child(said.clone())).child(icon_button(&h, "unsay", "x", 24.).on_click(on(&me, |p, _, cx| { p.error = None; cx.notify() }))));
        let middle = |content: Div| div().flex_1().flex().flex_col().items_center().justify_center().gap(px(12.)).child(content);
        let (there, failed, title) = if self.tab == Tab::Talk { (!self.unread() || (self.talk.is_some() && self.talk_failed.is_none()), &self.talk_failed, "This pull request cannot be loaded") } else { (self.data.is_some(), &self.failed, "Changes cannot be loaded") };
        if !there {
            return other_theme(match failed {
                Some(said) => page.child(middle(div().flex().flex_col().items_center().gap(px(8.)).max_w(px(480.)).child(oct("alert", 24., h.muted)).child(div().font_weight(FontWeight::SEMIBOLD).child(title))
                    .child(div().text_color(h.muted).text_center().child(said.clone())).child(button(&h, "again", "Try again", Kind::Plain, false, self.loading || self.talking).on_click(on(&me, |p, _, cx| p.refresh(cx)))))),
                None => page.child(middle(div().text_color(h.muted).child("Loading…"))),
            })
        }
        if self.tab == Tab::Talk {
            let narrow = window.viewport_size().width < px(820.);
            if self.narrow != narrow { self.narrow = narrow; self.lay_rows() }
            // The box to write in is always there, as GitHub's is.
            if !self.editors.iter().any(|e| e.place == Place::Say) { self.make(Place::Say, "", window, cx); }
            return other_theme(page.children(error).children(self.strip(&me)).child(self.talk_view(&me)))
        }
        let shown = self.state.read(cx).files().len();
        let tree = self.prefs.tree && window.viewport_size().width >= px(620.);
        let truncated = self.data.as_ref().is_some_and(|d| d.truncated);
        let body = if shown == 0 { middle(div().text_color(h.muted).child(if self.files.is_empty() { "No changes to show" } else { "No files match your filters." })).into_any_element() } else {
            div().flex_1().min_w_0().min_h_0().relative().child(div().absolute().inset_0().child(self.diff(cx))).into_any_element()
        };
        let menu = match &self.menu { Some(Menu::Line(at, place)) => Some(self.line_menu(&me, at, *place, cx)), _ => None };
        let main = div().flex_1().min_w_0().min_h_0().h_full().flex().flex_col().child(self.toolbar(&me))
            .children(error)
            .when(truncated, |d| d.child(div().flex_shrink_0().mx(px(MARGIN)).mb(px(8.)).px(px(12.)).py(px(8.)).rounded(px(6.)).border_1().border_color(h.line).bg(h.warn_soft).child("This diff is too large to show whole: only its first files are here.")))
            .children(self.strip(&me))
            .child(body);
        other_theme(page.flex_row().when(tree, |d| d.child(self.tree(&me, cx))).child(main).children(menu)
            .when(self.dragging, |d| d.on_mouse_move(cx.listener(|p, event: &MouseMoveEvent, _, cx| {
                if event.pressed_button == Some(MouseButton::Left) { p.prefs.width = f32::from(event.position.x).clamp(200., 480.); cx.notify() }
            })).on_mouse_up(MouseButton::Left, cx.listener(|p, _, _, cx| { p.dragging = false; p.prefer(|_| {}, cx) }))))
    }
}
impl Focusable for Review { fn focus_handle(&self, _: &App) -> FocusHandle { self.focus.clone() } }
#[cfg(test)]
mod tests;
