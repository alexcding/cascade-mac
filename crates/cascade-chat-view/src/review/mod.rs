//! An open pull request in Rune, read and written through `gh`: its Summary tab is GitHub's "Conversation" page (`talk.rs`), its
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

mod card;
mod input;
mod sheet_view;
use crate::sheet::*;
use card::*;
use input::*;
use rune::{Color, El, TextEdit, TextStyle, Tx};
use sheet_view::*;
const MONO: &str = "Menlo";
use crate::diff::Status;
use data::*;

use look::*;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    collections::{HashMap, HashSet},
    rc::Rc,
    sync::Arc,
};
use talk::{Choice, Kind as Whose, Pick};
use threads::{Editor, Place};
use told::{Entry, Talk};

/// How the reader has it, kept by the app.
#[derive(Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
struct Prefs {
    split: bool,
    space: bool,
    compact: bool,
    minimized: bool,
    tree: bool,
    width: f32,
}
impl Default for Prefs {
    fn default() -> Self {
        Self { split: false, space: false, compact: false, minimized: false, tree: true, width: 264. }
    }
}

#[derive(Clone, PartialEq)]
enum Menu {
    Commits,
    Gear,
    Space,
    Filter,
    File(String),
    Comment(String),
    Hide(String),
    React(String),
    Submit,
    Apply(Option<String>),
    Pick(Pick),
    Way,
    Update,
    Lock,
    Dismiss(String),
    Line(DiffLinePosition, Point),
}
#[derive(Clone, Copy, PartialEq)]
enum Tab {
    Talk,
    Files,
}
/// Lines a comment would have replaced.
#[derive(Clone, PartialEq, Serialize)]
struct Fix {
    #[serde(skip)]
    comment: String,
    #[serde(skip)]
    nth: usize,
    path: String,
    start: usize,
    end: usize,
    lines: Vec<String>,
    #[serde(skip)]
    by: String,
}

type Tell = Rc<dyn Fn(Value)>;
type Then = Box<dyn FnOnce(&mut Review, std::result::Result<Value, String>)>;
/// What is drawn for a kind of row reads the page where it stands.

/// How the app names the worktree's own changes as a head, followed by their revision.
const WORKTREE: &str = "WORKTREE";
/// Where the local changes' bar begins: after the app's button beside it, 8 points in and 28 wide, and a gap.
const LOCAL_LEAD: f32 = 48.;

pub struct Review {
    tell: Tell,
    hub: Hub,
    family: SharedString,
    size: f32,
    /// `loads` counts the reads of the changes, of which only the last is taken.
    data: Option<Changes>,
    /// The worktree's own patch while it is shown, whose blocks can be discarded (`diff::block_at`); empty otherwise.
    discardable: String,
    loading: bool,
    loads: usize,
    failed: Option<String>,
    files: Vec<File>,
    at: HashMap<String, usize>,
    sheet: Sheet,
    top: Option<String>,
    selected: Option<DiffLineRange>,
    prefs: Prefs,
    /// The commits shown, by their places; none for all.
    range: Option<(usize, usize)>,
    picking: Option<(usize, usize)>,
    filter: Filter,
    search: Field,
    shut: HashSet<String>,
    viewed: HashSet<String>,
    folded: HashSet<String>,
    /// The files marked as viewed or not since the changes were last asked for, whose answer may not have it.
    marked: HashMap<String, bool>,
    menu: Option<Menu>,
    editors: Vec<Editor>,
    made: usize,
    flipped: HashSet<String>,
    texts: HashMap<String, String>,
    pictures: HashMap<String, Option<rune::Image>>,
    missing: HashSet<String>,
    calls: HashMap<u64, Then>,
    called: u64,
    busy: HashSet<String>,
    error: Option<String>,
    verdict: &'static str,
    batch: Vec<Fix>,
    headline: Field,
    message: Field,
    copied: Option<String>,
    wrote: bool,
    leads: Option<String>,
    seen: Option<(usize, usize)>,
    /// The threads and the review not sent yet, as whichever tab was read last has them; `turn` counts what was done to them.
    threads: Vec<Thread>,
    pending: Option<Pending>,
    turn: usize,
    tab: Tab,
    ahead: bool,
    /// The Summary: `asked` counts its reads, of which only the last is taken, and `stale` says something was done since.
    talk: Option<Rc<Talk>>,
    talking: bool,
    talk_failed: Option<String>,
    asked: usize,
    stale: bool,
    talked: Option<std::time::Instant>,
    loaded: Option<std::time::Instant>,
    rests: Option<std::time::Instant>,
    tried: usize,
    narrow: bool,
    rows: Vec<Entry>,
    keys: Vec<String>,
    lit: Option<String>,
    images: rune::ImageCache,
    /// What a menu at the side offers, and what was chosen in it that GitHub has not told back yet.
    options: HashMap<&'static str, Vec<Choice>>,
    sought: usize,
    turned: HashMap<String, bool>,
    seek: Field,
    /// The merge about to be made, by itself later or now, and its way, title and words.
    merging: Option<bool>,
    about: Vec<(u64, String)>,
    way: Option<String>,
    force: bool,
    title: Field,
    note: Field,
    size_px: (f32, f32),
    revision: u64,
    focus: Option<String>,
    jump: Option<(String, f32)>,
    /// How far down the diff is read, as its host last told it (`scrolled`), and where it was left for each thing it showed
    /// before: the working changes, or a commit. Going back to one goes back to its place.
    read_at: f32,
    places: HashMap<String, f32>,
    flash_until: Option<std::time::Instant>,
    ahead_at: Option<std::time::Instant>,
    later: Option<std::time::Instant>,
    pointer: Point,
    drag: Option<DiffLinePosition>,
    resizing: bool,
    fallback: TextEdit,
    selected_text: String,
    active: Option<String>,
}

/// Does `f` to the page at a click that means nothing to what is under it.
/// A file as GitHub's addresses name it.
fn hashed(path: &str) -> String {
    use sha2::Digest;
    sha2::Sha256::digest(path.as_bytes()).iter().map(|b| format!("{b:02x}")).collect()
}
impl Review {
    pub fn new(dark: bool, prefs: &str, tell: impl Fn(Value) + 'static, wake: Arc<dyn Fn() + Send + Sync>) -> Self {
        let prefs: Prefs = serde_json::from_str(prefs).unwrap_or_default();
        let hub = Hub::new(dark);
        let search = Field::new("search", "Filter files…", 1);
        let seek = Field::new("seek", "Filter", 1);
        let headline = Field::new("headline", "", 1);
        let title = Field::new("title", "", 1);
        let message = Field::new("message", "Add an optional extended description…", 8);
        let note = Field::new("note", "Add an optional extended description…", 12);
        Self {
            tell: Rc::new(tell),
            hub,
            family: MONO.into(),
            size: 12.,
            data: None,
            discardable: String::new(),
            loading: false,
            loads: 0,
            failed: None,
            files: Vec::new(),
            at: HashMap::new(),
            sheet: Sheet::default(),
            top: None,
            selected: None,
            prefs,
            range: None,
            picking: None,
            filter: Filter::default(),
            search,
            shut: HashSet::new(),
            viewed: HashSet::new(),
            marked: HashMap::new(),
            folded: HashSet::new(),
            menu: None,
            editors: Vec::new(),
            made: 0,
            flipped: HashSet::new(),
            texts: HashMap::new(),
            pictures: HashMap::new(),
            missing: HashSet::new(),
            calls: HashMap::new(),
            called: 0,
            busy: HashSet::new(),
            error: None,
            verdict: "COMMENT",
            batch: Vec::new(),
            headline,
            message,
            copied: None,
            wrote: false,
            leads: None,
            seen: None,
            threads: Vec::new(),
            pending: None,
            turn: 0,
            tab: Tab::Files,
            ahead: false,
            talk: None,
            talking: false,
            talk_failed: None,
            asked: 0,
            stale: false,
            talked: None,
            loaded: None,
            rests: None,
            tried: 0,
            narrow: false,
            rows: Vec::new(),
            keys: Vec::new(),
            lit: None,
            images: rune::ImageCache::new(wake),
            options: HashMap::new(),
            sought: 0,
            turned: HashMap::new(),
            seek,
            merging: None,
            about: Vec::new(),
            way: None,
            force: false,
            title,
            note,
            size_px: (960., 800.),
            revision: 0,
            focus: None,
            jump: None,
            read_at: 0.,
            places: HashMap::new(),
            flash_until: None,
            ahead_at: None,
            later: None,
            pointer: Point::default(),
            drag: None,
            resizing: false,
            fallback: TextEdit::new(""),
            selected_text: String::new(),
            active: None,
        }
    }
    pub fn look(&mut self, dark: bool, family: &str) {
        self.hub = Hub::new(dark);

        self.family = if family.is_empty() { MONO.into() } else { family.to_string().into() };
    }

    // MARK: Asking the app

    fn call(&mut self, method: &str, params: Value, then: impl FnOnce(&mut Self, std::result::Result<Value, String>) + 'static) {
        self.called += 1;
        self.calls.insert(self.called, Box::new(then));
        (self.tell)(json!({ "type": "call", "id": self.called, "method": method, "params": params }));
    }
    /// The answer to a call: JSON, or words saying what went wrong.
    pub fn reply(&mut self, id: u64, good: bool, said: &str) {
        let Some(then) = self.calls.remove(&id) else { return };
        let answer = if good { serde_json::from_str(said).map_err(|e| e.to_string()) } else { Err(said.to_string()) };
        then(self, answer);
    }
    /// A picture asked for; empty when there is none.
    pub fn picture(&mut self, key: &str, bytes: &[u8]) {
        if bytes.is_empty() {
            self.missing.insert(key.into());
        }
        let image = (!bytes.is_empty()).then(|| self.images.load_scaled(bytes.to_vec(), 768., 2.));
        self.pictures.insert(key.into(), image);
    }
    /// Asks for a picture once: an avatar by its address, a file's by its commit and path.
    fn want(&mut self, key: String, ask: Value) {
        if key.is_empty() || self.pictures.contains_key(&key) {
            return;
        }
        self.pictures.insert(key.clone(), None);
        let mut ask = ask;
        ask["type"] = json!("picture");
        ask["key"] = json!(key);
        (self.tell)(ask);
    }
    /// One thing done to the pull request; `key` stands for it while it is on its way.
    fn write(&mut self, key: String, params: Value, then: impl FnOnce(&mut Self, bool) + 'static) {
        self.busy.insert(key.clone());
        self.error = None;
        // A file marked as viewed is in no conversation.
        let told = params["op"] != "viewed";
        // GitHub makes the new commit a little after it answers.
        let later = matches!(params["op"].as_str(), Some("updateBranch"));
        self.call("pullRequests.write", params, move |page, answer| {
            page.busy.remove(&key);
            page.turn += 1;
            let good = answer.is_ok();
            match answer {
                Ok(said) => {
                    let said: Said = serde_json::from_value(said).unwrap_or_default();
                    if said.unread {
                        page.error = Some("It was sent, but GitHub did not say how the comments stand now. Refresh to see it.".into())
                    }
                    if let Some(threads) = said.threads {
                        (page.threads, page.pending) = (threads, said.pending);
                        page.read_threads()
                    }
                }
                Err(said) => page.error = Some(said),
            }
            then(page, good);
            // Read again whether it worked or not: GitHub may have done it, or have it otherwise than it was shown.
            if told {
                if page.tab == Tab::Talk {
                    page.read_talk();
                    if later {
                        page.read_later(3)
                    }
                } else {
                    page.stale = true
                }
            }
        });
    }

    // MARK: Reading

    pub fn load(&mut self) {
        self.loading = true;
        self.loads += 1;
        let busy = &self.busy;
        self.marked.retain(|path, _| busy.contains(&format!("viewed/{path}")));
        let (loads, turn) = (self.loads, self.turn);
        let (range, commits) = (self.range, self.data.as_ref().map(|d| d.pull.commits.as_slice()).unwrap_or_default());
        let mut params = json!({});
        if let Some((from, to)) = range
            && let (Some(first), Some(last)) = (commits.get(from), commits.get(to))
        {
            params["head"] = json!(last.oid);
            if from > 0 {
                params["base"] = json!(first.parents.nodes.first().map(|p| &p.oid))
            }
        }
        self.call("pullRequests.changes", params, move |page, answer| {
            // Another was asked for since: of another range, or after something was done.
            if page.loads != loads || page.range != range {
                return;
            }
            page.loading = false;
            match answer.and_then(|v| serde_json::from_value::<Changes>(v).map_err(|e| e.to_string())) {
                Ok(changes) => {
                    (page.failed, page.loaded) = (None, Some(std::time::Instant::now()));
                    page.rest(changes.rest.unwrap_or_default());
                    // Threads written in since it was asked are newer than its own.
                    if page.turn == turn {
                        (page.threads, page.pending) = (changes.threads.clone(), changes.pending.clone())
                    }
                    page.take(changes)
                }
                Err(said) => {
                    page.refused(&said);
                    if page.data.is_none() {
                        page.failed = Some(said)
                    } else {
                        page.error = Some(said);
                        page.range = page.seen
                    }
                }
            }
            page.read_ahead();
        });
    }
    /// The pull request has a new commit, or was asked for again. What is being written stays.
    pub fn refresh(&mut self) {
        if !self.loading && (self.tab == Tab::Files || self.data.is_some()) {
            self.load()
        }
        if !self.talking && (self.tab == Tab::Talk || self.talk.is_some()) {
            self.read_talk()
        }
    }

    /// Where the diff is read now, told by its host before each change, so it is known when another thing takes its place.
    pub fn scrolled(&mut self, y: f32) {
        self.read_at = y;
    }
    /// What a place in the diff is kept for: the working changes whatever their revision, or one head.
    fn place_of(head: &str) -> &str {
        if head.starts_with(WORKTREE) { WORKTREE } else { head }
    }

    fn take(&mut self, changes: Changes) {
        // Another thing shown in its place (the working changes, a commit) keeps where this one was read, and is shown where it was.
        // Local alone: a pull request's new head is the same pull request, read on where it was.
        if let Some(before) = self.data.as_ref().filter(|before| before.local && changes.local) {
            let (from, to) = (Self::place_of(&before.pull.head_ref_oid), Self::place_of(&changes.pull.head_ref_oid));
            if from != to {
                self.places.insert(from.to_string(), self.read_at);
                let y = self.places.get(to).copied().unwrap_or(0.);
                self.read_at = y;
                self.jump = Some(("patch".into(), y));
            }
        }
        let before = self.data.take();
        let moved = before.as_ref().is_some_and(|b| b.pull.head_ref_oid != changes.pull.head_ref_oid);
        if moved && self.range.is_some() && before.as_ref().is_some_and(|b| b.pull.commits != changes.pull.commits) {
            // The commits picked have other places now.
            self.range = None;
            self.data = Some(changes);
            return self.load();
        }
        let mut viewed: HashSet<String> =
            changes.pull.files.iter().filter(|f| f.viewer_viewed_state == "VIEWED").map(|f| f.path.clone()).collect();
        for (path, on) in &self.marked {
            if *on {
                viewed.insert(path.clone());
            } else {
                viewed.remove(path);
            }
        }
        // A file viewed is folded, and one with new changes since is not viewed and opens again.
        let (fold, unfold): (Vec<_>, Vec<_>) =
            (viewed.difference(&self.viewed).cloned().collect(), self.viewed.difference(&viewed).cloned().collect());
        self.viewed = viewed;
        let fresh = before.is_none();
        self.seen = self.range;
        let mut old: HashMap<String, File> = std::mem::take(&mut self.files).into_iter().map(|f| (f.path.clone(), f)).collect();
        self.files = files(&changes.patch, false);
        self.sheet.pictures_pending = true;
        for file in &mut self.files {
            if let Some(before) = old.remove(&file.path) {
                file.keep(before, !moved)
            }
            file.build(self.prefs.space);
        }
        self.at = self.files.iter().enumerate().map(|(ix, f)| (f.path.clone(), ix)).collect();
        if moved {
            self.batch.clear()
        }
        self.want(changes.viewer.avatar_url.clone(), json!({}));
        self.discardable = if changes.local && changes.pull.head_ref_oid.starts_with(WORKTREE) { changes.patch.clone() } else { String::new() };
        self.data = Some(Changes { patch: String::new(), ..changes });
        self.read_threads();
        self.folded.extend(fold);
        for path in unfold {
            self.folded.remove(&path);
        }
        self.lay(fresh);
        if self.tab == Tab::Files
            && let Some(end) = self.leads.take()
        {
            self.go(&end)
        }
    }
    /// Reads the threads' words, asks for their faces, and brings lines commented on out of hiding.
    fn read_threads(&mut self) {
        let threads = self.threads.clone();
        for author in threads.iter().flat_map(|t| &t.comments).filter_map(|c| c.author.as_ref()) {
            self.want(author.avatar_url.clone(), json!({}))
        }
        self.texts.clear();
        for (node, all) in self.written() {
            self.ask_shots(&node, &all);
            self.texts.extend(all);
        }

        self.batch.retain(|fix| threads.iter().any(|t| !t.is_resolved && t.comments.iter().any(|c| c.id == fix.comment)));
        let mut hidden: Vec<(String, usize)> = Vec::new();
        for thread in threads.iter().filter(|t| !t.left() && !t.is_outdated) {
            if let (Some(line), Some(ix)) = (thread.line, self.at.get(&thread.path))
                && self.stands(thread)
                && self.files[*ix].note.is_none()
                && self.files[*ix].line(false, line).is_none()
            {
                hidden.push((thread.path.clone(), line));
            }
        }
        for (path, line) in hidden {
            self.with_contents(path, move |file| _ = file.reach(line))
        }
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
    fn with_contents(&mut self, path: String, change: impl FnOnce(&mut File) + 'static) {
        let Some(ix) = self.at.get(&path).copied() else { return };
        if self.files[ix].contents.is_some() {
            change(&mut self.files[ix]);
            self.files[ix].build(self.prefs.space);
            return self.lay(false);
        }
        let head = self.head();
        self.call("pullRequests.contents", json!({ "head": head, "paths": [path] }), move |page, answer| {
            if page.head() != head {
                return;
            }
            let text = match answer {
                Ok(v) => v["files"][&path].as_str().map(str::to_string),
                Err(said) => {
                    page.error = Some(said);
                    return;
                }
            };
            let (Some(text), Some(ix)) = (text, page.at.get(&path).copied()) else {
                page.error = Some("GitHub has no more of this file to show.".into());
                return;
            };
            let mut lines: Vec<String> = text.split('\n').map(str::to_string).collect();
            if lines.last().is_some_and(String::is_empty) {
                lines.pop();
            }
            page.files[ix].contents = Some(Arc::new(lines));
            page.with_contents(path, change);
        });
    }
    fn taken(&self, file: &File) -> bool {
        self.filter.takes(file, self.viewed.contains(&file.path))
    }
    /// Gives the diff the files the filter leaves; `anew` starts from the top.
    fn lay(&mut self, anew: bool) {
        if anew {
            self.jump = Some(("patch".into(), 0.));
        }
        self.rebuild();
    }
    fn change(&mut self, path: &str, change: impl FnOnce(&mut File)) {
        let Some(ix) = self.at.get(path).copied() else { return };
        change(&mut self.files[ix]);
        self.files[ix].build(self.prefs.space);
        self.lay(false);
    }

    // MARK: What the reader does

    fn prefer(&mut self, change: impl FnOnce(&mut Prefs)) {
        let before = self.prefs.clone();
        change(&mut self.prefs);
        if before.space != self.prefs.space {
            for file in &mut self.files {
                file.build(self.prefs.space)
            }
            self.lay(false);
        }
        if before.minimized != self.prefs.minimized {
            self.flipped.clear()
        }
        (self.tell)(json!({ "type": "prefs", "prefs": self.prefs }));
    }
    fn open_menu(&mut self, menu: Menu) {
        self.menu = if self.menu.as_ref() == Some(&menu) { None } else { Some(menu) };
        self.picking = self.range;
    }
    /// The commits picked are shown once their menu is shut, as on GitHub.
    fn shut_menu(&mut self) {
        if self.menu.take() == Some(Menu::Commits) && self.picking != self.range {
            self.show_commits(self.picking)
        }
    }
    fn show_commits(&mut self, range: Option<(usize, usize)>) {
        let last = self.data.as_ref().map_or(0, |d| d.pull.commits.len()).saturating_sub(1);
        (self.menu, self.picking) = (None, None);
        let range = range.filter(|r| *r != (0, last));
        if self.range == range {
            return;
        }
        self.range = range;
        for file in &mut self.files {
            file.contents = None;
            file.shrink()
        }
        self.load();
    }
    fn step_commit(&mut self, by: isize) {
        let count = self.data.as_ref().map_or(0, |d| d.pull.commits.len());
        let next = match self.range {
            None if by > 0 => 0,
            None => return,
            Some((from, to)) => (if by > 0 { to } else { from }) as isize + by,
        };
        if (0..count as isize).contains(&next) {
            self.show_commits(Some((next as usize, next as usize)))
        }
    }
    /// Where a line's block can be discarded, in the worktree's own changes: its file, hunk and block, as the backend names them.
    pub(super) fn discard_at(&self, at: &DiffLinePosition) -> Option<[usize; 3]> {
        let tracked = self.data.as_ref().map_or(0, |d| d.tracked);
        (!self.discardable.is_empty())
            .then(|| crate::diff::block_at(&self.discardable, at.path(), at.side(), at.line()))
            .flatten()
            .filter(|selection| selection[0] < tracked)
    }
    /// A worktree's own changes or one of its commits: no comments, no viewed marks, no links to GitHub, and the app keeps the files' list.
    pub(super) fn local(&self) -> bool {
        self.data.as_ref().is_some_and(|d| d.local)
    }
    /// Whether hidden lines can be shown: a pull request's files and the worktree's are read whole, a commit's only as its patch has them.
    pub(super) fn expands(&self) -> bool {
        self.data.as_ref().is_none_or(|d| !d.local || d.pull.head_ref_oid.starts_with(WORKTREE))
    }
    fn go_to(&mut self, path: &str) {
        self.jump = Some((format!("file/{path}"), 0.));
    }
    /// Goes to where an address of GitHub's leads: a file, a line of it or a comment, by the address's end. Before the changes are read it waits for them.
    pub fn go(&mut self, end: &str) {
        if self.tab == Tab::Talk {
            return self.go_talk(end);
        }
        let Some(data) = &self.data else {
            self.leads = Some(end.into());
            return;
        };
        if let Some(path) = end.strip_prefix("file:") {
            return self.go_to(path);
        }
        if let Some(oid) = end.strip_prefix("commit-") {
            let Some(ix) = data.pull.commits.iter().position(|c| c.oid == oid) else { return };
            return self.show_commits(Some((ix, ix)));
        }
        let thread = end
            .trim_start_matches("discussion_")
            .strip_prefix('r')
            .and_then(|id| id.parse::<u64>().ok())
            .and_then(|id| self.threads.iter().find(|t| t.comments.iter().any(|c| c.database_id == id)).cloned());
        let (path, line) = if let Some(thread) = thread {
            if !self.opened_out(&thread) {
                self.flip(&thread.id)
            }
            let line = thread.line.map(|line| (thread.left(), line));
            (thread.path, line)
        } else {
            let Some((name, line)) = end.strip_prefix("diff-").filter(|e| e.len() >= 64 && e.is_ascii()).map(|e| e.split_at(64))
            else {
                return;
            };
            let Some(file) = self.files.iter().find(|f| hashed(&f.path) == name) else { return };
            let line = line.split('-').next().and_then(|at| Some((at.starts_with('L'), at.get(1..)?.parse().ok()?)));
            (file.path.clone(), line)
        };
        self.go_to(&path);
        let Some((left, line)) = line else { return };
        let side = if left { DiffSide::Original } else { DiffSide::Modified };
        self.jump = Some((line_key(&DiffLinePosition::new(path, side, line)), 0.));
    }
    fn step_file(&mut self, by: isize) {
        let paths: Vec<_> = self.files.iter().filter(|f| self.taken(f)).map(|f| f.path.clone()).collect();
        let current = paths.iter().position(|p| Some(p) == self.top.as_ref()).unwrap_or_default();
        if let Some(path) = paths.get(current.saturating_add_signed(by)) {
            self.go_to(path)
        }
    }
    fn fold(&mut self, path: &str) {
        let on = !self.folded.contains(path);
        self.set_fold(path, on);
    }
    fn set_fold(&mut self, path: &str, on: bool) {
        if on {
            self.folded.insert(path.into());
        } else {
            self.folded.remove(path);
        }
        self.rebuild();
    }
    fn view(&mut self, path: String) {
        // Files are viewed as the whole pull request leaves them.
        let Some(pull) = self.data.as_ref().filter(|_| self.range.is_none()).map(|d| d.pull.id.clone()) else { return };
        let now = !self.viewed.contains(&path);
        self.mark(&path, now);
        self.write(format!("viewed/{path}"), json!({ "op": "viewed", "pull": pull, "path": path, "on": now }), move |page, good| {
            if !good {
                page.mark(&path, !now)
            }
        });
    }
    fn mark(&mut self, path: &str, on: bool) {
        if on {
            self.viewed.insert(path.into());
        } else {
            self.viewed.remove(path);
        }
        self.marked.insert(path.into(), on);
        self.set_fold(path, on);
        if self.filter.no_viewed {
            self.lay(false)
        }
    }
    /// Whether what cannot be taken back was pressed a second time. The first press asks, for a few seconds alone: a button
    /// found still asking later would do it at one press.
    fn sure(&mut self, key: &str) -> bool {
        if self.copied.as_deref() == Some(key) {
            self.copied = None;
            return true;
        }
        self.copied = Some(key.into());
        self.flash(key, 5.);
        false
    }
    fn copy(&mut self, key: &str, text: String) {
        (self.tell)(json!({"type":"copy","text":text}));
        self.flash(key, 1.5);
        self.menu = None;
    }
    fn open(&mut self, url: String) {
        self.menu = None;
        (self.tell)(json!({ "type": "open", "url": url }));
    }
    /// A file's page on GitHub, at the commit shown or on the pull request's branch.
    fn file_url(&self, way: &str, path: &str) -> String {
        let Some(data) = &self.data else { return String::new() };
        let mut path_out = String::new();
        for b in path.bytes() {
            if b.is_ascii_alphanumeric() || b"-_.~/".contains(&b) {
                path_out.push(b as char)
            } else {
                path_out.push_str(&format!("%{b:02X}"))
            }
        }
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
    fn author(&self) -> &str {
        self.talk
            .as_ref()
            .map(|t| t.pull.said.who())
            .or(self.data.as_ref().and_then(|d| d.pull.author.as_ref()).map(|a| a.login.as_str()))
            .unwrap_or("")
    }
    fn opened(&self) -> bool {
        self.talk.as_ref().map(|t| t.pull.state.as_str()).or(self.data.as_ref().map(|d| d.pull.state.as_str())) == Some("OPEN")
    }

    // MARK: Drawing

    fn toolbar(&self) -> Card {
        let h = &self.hub;
        let Some(data) = &self.data else { return div() };
        if data.local {
            return self.local_toolbar(data);
        }
        let commits = &data.pull.commits;
        let name = match self.range {
            None => "All commits".to_string(),
            Some((from, to)) if from == to => commits.get(from).map(|c| c.abbreviated_oid.clone()).unwrap_or_default(),
            Some((from, to)) => format!("{} commits", to - from + 1),
        };
        let down = |label: String| {
            div().horizontal().items_center().gap(4.).child(oct("versions", 16., h.muted)).child(label).child(oct(
                "triangle-down",
                16.,
                h.muted,
            ))
        };
        let is = |menu: Menu| self.menu.as_ref() == Some(&menu);
        let (viewed, all) = (self.files.iter().filter(|f| self.viewed.contains(&f.path)).count(), self.files.len());
        let part = if all == 0 { 0. } else { viewed as f32 / all as f32 };
        div()
            .horizontal()
            .items_center()
            .gap(8.)
            .h(56.)
            .px(px(MARGIN))
            .bg(h.page)
            .child(
                icon_button(h, "tree", "list-unordered", 28.)
                    .when(self.prefs.tree, |d| d.bg(h.hover))
                    .on_click(action(|p| p.prefer(|x| x.tree = !x.tree))),
            )
            .child(
                div()
                    .child(
                        button(h, "commits", down(name), Kind::Quiet, false, false)
                            .text_color(h.fg)
                            .on_click(action(|p| p.open_menu(Menu::Commits))),
                    )
                    .when(is(Menu::Commits), |d| d.child(hung(false, self.commits_menu()))),
            )
            .when(self.loading, |d| d.child(div().text_size(12.).text_color(h.muted).child("Loading…")))
            .child(div().flex_1())
            .child(
                div().horizontal().items_center().gap(8.).text_size(12.).text_color(h.muted).child(ring(part, h.good, h.line)).child(
                    div()
                        .horizontal()
                        .gap(4.)
                        .child(div().text_color(h.fg).font_weight(600.).child(format!("{viewed} / {all}")))
                        .child("viewed"),
                ),
            )
            .when(!self.batch.is_empty(), |d| {
                d.child(
                    div()
                        .child(
                            button(
                                h,
                                "batch",
                                div()
                                    .horizontal()
                                    .items_center()
                                    .gap(6.)
                                    .child("Commit suggestions")
                                    .child(count(h, self.batch.len())),
                                Kind::Plain,
                                false,
                                false,
                            )
                            .on_click(action(|p| p.open_apply(None))),
                        )
                        .when(is(Menu::Apply(None)), |d| d.child(hung(true, self.apply_menu()))),
                )
            })
            .when(self.opened(), |d| {
                d.child(
                    div()
                        .child(
                            button(
                                h,
                                "submit",
                                div()
                                    .horizontal()
                                    .items_center()
                                    .gap(6.)
                                    .child("Submit review")
                                    .children(
                                        self.pending.as_ref().map(|p| count(h, p.count).text_color(white()).bg(white().alpha(0.2))),
                                    )
                                    .child(oct("triangle-down", 16., white())),
                                Kind::Primary,
                                false,
                                false,
                            )
                            .on_click(action(|p| {
                                p.review_editor();
                                p.open_menu(Menu::Submit)
                            })),
                        )
                        .when(is(Menu::Submit), |d| d.child(hung(true, self.submit_menu()))),
                )
            })
            .child(
                div()
                    .child(icon_button(h, "gear", "gear", 32.).on_click(action(|p| p.open_menu(Menu::Gear))))
                    .when(is(Menu::Gear) || is(Menu::Space), |d| d.child(hung(true, self.gear_menu()))),
            )
    }

    /// What it shows, how much changed, and the diff's settings.
    fn local_toolbar(&self, data: &Changes) -> Card {
        let h = &self.hub;
        let is = |menu: Menu| self.menu.as_ref() == Some(&menu);
        let (adds, dels) = self.files.iter().fold((0, 0), |(a, d), f| (a + f.adds, d + f.dels));
        let count = self.files.len();
        div()
            .horizontal()
            .items_center()
            .gap(8.)
            .h(44.)
            .px(px(MARGIN))
            // The app's button that hides its panel stands at the start (`CodeController.toggleRoom`).
            .pl(px(LOCAL_LEAD))
            .bg(h.page)
            .child(div().min_w_0().truncate().text_size(14.).font_weight(600.).text_color(h.fg).child(data.pull.head_ref_name.clone()))
            .when(self.loading, |d| d.child(div().text_size(12.).text_color(h.muted).child("Loading…")))
            .child(div().flex_1())
            .child(
                div()
                    .horizontal()
                    .items_center()
                    .gap(4.)
                    .text_size(12.)
                    .text_color(h.muted)
                    .child(format!("{count} {}", if count == 1 { "file" } else { "files" }))
                    .child(div().font_weight(600.).text_color(h.good).child(format!("+{adds}")))
                    .child(div().font_weight(600.).text_color(h.bad).child(format!("-{dels}"))),
            )
            .child(
                div()
                    .child(icon_button(h, "gear", "gear", 32.).on_click(action(|p| p.open_menu(Menu::Gear))))
                    .when(is(Menu::Gear) || is(Menu::Space), |d| d.child(hung(true, self.gear_menu()))),
            )
    }

    fn tree(&self) -> Card {
        let h = self.hub;
        let leaves = Rc::new(tree(
            self.files.iter().enumerate().filter(|(_, f)| self.taken(f)).map(|(ix, f)| (ix, f.path.as_str())),
            &self.shut,
        ));
        let top = &self.top;
        let said: HashMap<&str, usize> =
            self.threads.iter().filter(|t| !t.is_outdated && self.stands(t)).fold(HashMap::new(), |mut all, t| {
                *all.entry(t.path.as_str()).or_default() += t.comments.len();
                all
            });
        let rows: Vec<_> = leaves
            .iter()
            .map(|leaf| {
                let file = self.files.get(leaf.file).filter(|_| leaf.folder.is_none());
                (
                    leaf.clone(),
                    file.map(|f| {
                        (
                            f.path.clone(),
                            f.status,
                            said.get(f.path.as_str()).copied().unwrap_or(0),
                            self.viewed.contains(&f.path),
                            top.as_deref() == Some(&f.path),
                        )
                    }),
                    leaf.folder.as_ref().is_some_and(|f| self.shut.contains(f)),
                )
            })
            .collect();

        let row = move |ix: usize| {
            let (leaf, file, shut) = &rows[ix];
            let base = div()
                .called(SharedString::from(
                    leaf.folder
                        .as_ref()
                        .map(|f| format!("folder/{f}"))
                        .or(file.as_ref().map(|f| format!("leaf/{}", f.0)))
                        .unwrap_or_default(),
                ))
                .w_full()
                .horizontal()
                .items_center()
                .gap(8.)
                .h(32.)
                .pl(px(2. + 8. * leaf.depth as f32))
                .pr(8.)
                .rounded(6.)
                .cursor_pointer()
                .text_size(14.)
                .text_color(h.fg)
                .hover(move |s| s.bg(h.hover));
            let name = div().flex_1().min_w_0().truncate().child(leaf.name.clone());
            match file {
                None => {
                    let folder = leaf.folder.clone().unwrap_or_default();
                    base.child(oct(if *shut { "chevron-right" } else { "chevron-down" }, 12., h.muted))
                        .child(oct(
                            if *shut { "file-directory-fill" } else { "file-directory-open-fill" },
                            16.,
                            if h.dark { h.muted } else { rgb(0x54aeff).into() },
                        ))
                        .child(name)
                        .on_click(action(move |p| {
                            if !p.shut.remove(&folder) {
                                p.shut.insert(folder.clone());
                            }
                            ()
                        }))
                }
                Some((path, status, comments, viewed, top)) => {
                    let path = path.clone();
                    let (mark, color) = mark_of(*status, &h);
                    base.pl(px(24. + 8. * leaf.depth as f32))
                        .when(*top, |d| {
                            d.bg(h.hover).child(div().absolute().left(-8.).top(4.).bottom(4.).w(4.).rounded(3.).bg(h.accent_strong))
                        })
                        .child(oct(mark, 16., color))
                        .child(name.when(*viewed, |d| d.text_color(h.muted)))
                        .when(*comments > 0, |d| {
                            d.child(
                                div()
                                    .horizontal()
                                    .items_center()
                                    .gap(4.)
                                    .text_size(12.)
                                    .font_weight(500.)
                                    .child(oct("comment", 16., h.muted))
                                    .child(comments.to_string()),
                            )
                        })
                        .on_click(action(move |p| p.go_to(&path)))
                }
            }
        };
        let count = leaves.len();
        div()
            .w(px(self.prefs.width))
            .h_full()
            .border_r_1()
            .border_color(h.line_soft)
            .child(
                div()
                    .horizontal()
                    .items_center()
                    .gap(8.)
                    .px(8.)
                    .pt(12.)
                    .pb(16.)
                    .child(
                        div()
                            .flex_1()
                            .min_w_0()
                            .h(32.)
                            .horizontal()
                            .items_center()
                            .rounded(6.)
                            .border_1()
                            .border_color(h.line)
                            .bg(h.page)
                            .pl(8.)
                            .child(oct("search", 16., h.muted))
                            .child(field(&self.search, h.fg).text_size(14.).text_color(h.fg)),
                    )
                    .child(
                        div()
                            .child(
                                icon_button(&h, "filter", "filter", 32.)
                                    .border_1()
                                    .border_color(h.line)
                                    .when(self.filter.set(), |d| d.bg(h.accent_soft).border_color(h.accent))
                                    .on_click(action(|p| p.open_menu(Menu::Filter))),
                            )
                            .when(self.menu == Some(Menu::Filter), |d| d.child(hung(false, self.filter_menu()))),
                    ),
            )
            .child(if count == 0 {
                div().p(px(MARGIN)).text_color(h.muted).text_size(14.).child("No files match your filters.")
            } else {
                div().called("files").flex_1().min_h_0().px(8.).pb(8.).overflow_y_scroll().children((0..count).map(row))
            })
            .child(
                div()
                    .called("edge")
                    .absolute()
                    .right(-3.)
                    .top_0()
                    .bottom_0()
                    .w(6.)
                    .hover(move |s| s.bg(h.accent.alpha(0.4)))
                    .resize_handle(),
            )
    }

    /// The top of a file's card.
    fn header(&self, shown: &DiffFile) -> Card {
        let h = &self.hub;
        let Some(file) = self.at.get(shown.path().as_ref()).map(|ix| &self.files[*ix]) else { return div() };
        let path = file.path.clone();
        let (folded, viewed) = (self.folded.contains(&path), self.viewed.contains(&path));
        let id = |name: &'static str| format!("{name}/{path}");
        let act = |f: fn(&mut Self, &str)| {
            let path = path.clone();
            action(move |p: &mut Self| f(p, &path))
        };
        let name = if matches!(file.status, Status::Renamed | Status::Copied) && file.old != file.path {
            format!("{} → {}", file.old, file.path)
        } else {
            path.clone()
        };
        // Of five squares, each side has its whole share; what is left over is neither's.
        let total = (file.adds + file.dels).max(1);
        let share = |n: usize| if total <= 5 { n } else { n * 5 / total };
        let (good, bad) = (share(file.adds), share(file.dels));
        let squares = (0..5).map(|n| {
            let d = div().size(8.).rounded(2.);
            if n < good {
                d.bg(h.good)
            } else if n < good + bad {
                d.border_1().border_color(h.bad).bg(h.bad.alpha(0.6))
            } else {
                d.bg(h.line)
            }
        });
        let whole = self.range.is_none();
        let local = self.local();
        // Where there is little room, the name keeps it: what can be done from the menu or the toolbar goes.
        let tight = self.size_px.0 < 560.;
        let copied = self.copied.as_ref() == Some(&path);
        let open = self.menu.as_ref() == Some(&Menu::File(path.clone()));
        div().w_full().px(px(MARGIN)).bg(h.page).font_family(UI).child(
            div()
                .horizontal()
                .w_full()
                .min_w_0()
                .items_center()
                .gap(4.)
                .min_h(42.)
                .px(8.)
                .py(6.)
                .border_1()
                .border_color(h.line)
                .bg(h.ground)
                .text_color(h.fg)
                .rounded_t(6.)
                .when(folded, |d| d.rounded_b(6.))
                .child(
                    icon_button(h, id("fold"), if folded { "chevron-right" } else { "chevron-down" }, 28.)
                        .on_click(act(|p, path| p.fold(path))),
                )
                .child(
                    div()
                        .called(id("name"))
                        .min_w_0()
                        .truncate()
                        .font_family(self.family.clone())
                        .text_size(12.)
                        .cursor_pointer()
                        .hover(|s| s.underline())
                        .child(name)
                        .on_click(act(|p, path| p.go_to(path))),
                )
                .when(!tight, |d| d.child(
                    icon_button(h, id("copy"), if copied { "check" } else { "copy" }, 28.)
                        .on_click(act(|p, path| p.copy(path, path.to_string()))),
                ))
                .when(!tight && self.expands() && (file.hides() || file.grown()), |d| {
                    d.child(icon_button(h, id("all"), if file.all { "fold" } else { "unfold" }, 28.).on_click(act(|p, path| {
                        if p.at.get(path).is_some_and(|ix| p.files[*ix].all) {
                            p.change(path, File::shrink)
                        } else {
                            p.with_contents(path.into(), |f| f.all = true)
                        }
                    })))
                })
                .children(file.mode.as_ref().filter(|_| !tight).map(|(old, new)| {
                    div().font_family(self.family.clone()).text_size(12.).text_color(h.muted).child(format!("{old} → {new}"))
                }))
                .child(div().flex_1())
                .when(!file.binary, |d| {
                    d.child(
                        div()
                            .horizontal()
                            .items_center()
                            .gap(4.)
                            .pr(4.)
                            .text_size(12.)
                            .font_weight(600.)
                            .child(div().text_color(h.good).child(format!("+{}", file.adds)))
                            .child(div().text_color(h.bad).child(format!("-{}", file.dels)))
                            .when(!tight, |d| d.child(div().horizontal().gap(2.).pl(4.).children(squares))),
                    )
                })
                .when(!local, |d| d.child(
                    button(
                        h,
                        id("viewed"),
                        div().horizontal().items_center().gap(6.).child(checkbox(h, viewed)).child("Viewed"),
                        Kind::Quiet,
                        true,
                        !whole,
                    )
                    .when(viewed, |d| d.text_color(h.fg))
                    .on_click(act(|p, path| p.view(path.into()))),
                ))
                .when(!local, |d| d.child(icon_button(h, id("say"), "comment", 28.).on_click(act(|p, path| {
                    if p.folded.contains(path) {
                        p.fold(path)
                    }
                    p.start(Place::File(path.into()), "")
                }))))
                .child(
                    div()
                        .child(
                            icon_button(h, id("more"), "kebab-horizontal", 28.)
                                .on_click(act(|p, path| p.open_menu(Menu::File(path.into())))),
                        )
                        .when(open, |d| d.child(hung(true, self.file_menu(file)))),
                ),
        )
    }
    /// What stands over a hunk: its place, and buttons for the lines before it that are hidden.
    fn hunk(&self, shown: &DiffFile, nth: usize) -> Card {
        let h = &self.hub;
        let found = self.at.get(shown.path().as_ref()).map(|ix| &self.files[*ix]).and_then(|f| Some((f, f.between.get(nth)?)));
        let Some((file, between)) = found.filter(|(_, b)| b.hidden > 0 || !b.label.is_empty()) else { return div() };
        let more = |icon: &'static str, gap: Gap| self.expander(&file.path, between.gap, icon, gap);
        let buttons = match (between.hidden, nth) {
            (0, _) => vec![],
            _ if !self.expands() => vec![],
            (hidden, 0) => vec![more("fold-up", Gap { up: STEP.min(hidden), down: 0 })],
            (hidden, _) if hidden <= STEP => vec![more("unfold", Gap { up: hidden, down: 0 })],
            _ => vec![more("fold-down", Gap { up: 0, down: STEP }), more("fold-up", Gap { up: STEP, down: 0 })],
        };
        div()
            .called(SharedString::from(format!("hunk/{}/{nth}", file.path)))
            .horizontal()
            .w_full()
            .bg(h.hunk)
            .child(
                div().w(px(self.numbers())).min_h(24.).bg(if buttons.is_empty() { h.hunk } else { h.hunk_number }).children(buttons),
            )
            .child(
                div()
                    .horizontal()
                    .flex_1()
                    .min_w_0()
                    .items_center()
                    .px(8.)
                    .py(2.)
                    .font_family(self.family.clone())
                    .text_size(px(self.size))
                    .text_color(h.muted)
                    .child(
                        div()
                            .min_w_0()
                            .truncate()
                            .child(between.label.find(" @@").map_or(between.label.clone(), |at| between.label[..at + 3].to_string())),
                    ),
            )
    }
    fn numbers(&self) -> f32 {
        if self.prefs.split { 40. } else { 80. }
    }
    fn expander(&self, path: &str, gap: usize, icon: &'static str, more: Gap) -> Card {
        let (h, to) = (self.hub, path.to_string());
        div()
            .called(SharedString::from(format!("{icon}/{path}/{gap}")))
            .w_full()
            .flex_1()
            .min_h(24.)
            .horizontal()
            .items_center()
            .justify_center()
            .cursor_pointer()
            .hover(move |s| s.bg(h.accent_strong))
            .child(oct(icon, 16., h.muted))
            .on_click(action(move |p| p.with_contents(to.clone(), move |f| f.grow(gap, more))))
    }
    /// A card's end, and the space after it.
    fn foot(&self, shown: &DiffFile) -> Card {
        let h = &self.hub;
        let gap = div().h(16.);
        let Some(file) = self.at.get(shown.path().as_ref()).map(|ix| &self.files[*ix]).filter(|f| !self.folded.contains(&f.path))
        else {
            return gap;
        };
        let body = if file.tail > 0 && file.note.is_none() && self.expands() {
            div().horizontal().w_full().bg(h.hunk).rounded_b(5.).child(
                div()
                    .horizontal()
                    .w(px(self.numbers()))
                    .bg(h.hunk_number)
                    .rounded_bl(5.)
                    .child(self.expander(&file.path, TAIL, "fold-down", Gap { up: 0, down: STEP }).rounded_bl(5.)),
            )
        } else {
            // The last line's colours to the card's round corners.
            let (left, right) = match file.end() {
                _ if file.note.is_some() => (h.page, h.page),
                b'+' if !self.prefs.split => (h.added.number, h.added.line),
                b'-' if !self.prefs.split => (h.removed.number, h.removed.line),
                _ => (h.page, h.page),
            };
            div()
                .horizontal()
                .w_full()
                .h(5.)
                .child(div().w(px(self.numbers())).bg(left).rounded_bl(5.))
                .child(div().flex_1().bg(right).rounded_br(5.))
        };
        div().child(div().mx(px(MARGIN)).border_1().border_t_0().border_color(h.line).rounded_b(6.).child(body)).child(gap)
    }
    /// A file whose lines are not shown says why.
    fn notice(&self, shown: &DiffFile) -> Card {
        let h = &self.hub;
        let Some((file, note)) = self.at.get(shown.path().as_ref()).map(|ix| &self.files[*ix]).and_then(|f| Some((f, f.note?))) else {
            return div();
        };
        let path = file.path.clone();
        let words = div().text_size(14.).text_color(h.muted).child(note.text());
        let body = div().w_full().items_center().gap(8.).p(24.).font_family(UI);
        if note == Note::Picture {
            let side = |title: &'static str, at: String, path: &str, color: Color| {
                let key = format!("{at}:{path}");
                let shown = self.pictures.get(&key).cloned().flatten();
                div()
                    .flex_1()
                    .min_w_0()
                    .items_center()
                    .gap(8.)
                    .child(div().text_size(12.).font_weight(600.).text_color(color).child(title))
                    .child(match shown {
                        Some(image) => div().p(1.).border_1().border_color(color).child(img(image).max_w_full().max_h(420.)),
                        None => div().text_size(12.).text_color(h.muted).child(if self.missing.contains(&key) {
                            "This picture cannot be shown."
                        } else {
                            "Loading…"
                        }),
                    })
            };
            let old = (file.status != Status::Added).then(|| side("Deleted", self.base(), &file.old, h.bad));
            let new = (file.status != Status::Deleted).then(|| side("Added", self.head(), &file.path, h.good));
            return body.child(div().horizontal().w_full().gap(16.).children(old).children(new));
        }
        body.child(words).when(note.loads(), |d| {
            d.child(
                div()
                    .called(SharedString::from(format!("load/{path}")))
                    .text_size(14.)
                    .font_weight(600.)
                    .text_color(h.accent)
                    .cursor_pointer()
                    .hover(|s| s.underline())
                    .child("Load Diff")
                    .on_click(action(move |p| p.change(&path, |f| f.loaded = true))),
            )
        })
    }
    /// The pictures among the files, asked for once they are shown.
    fn ask_pictures(&mut self) {
        let (base, head) = (self.base(), self.head());
        let wanted: Vec<_> = self
            .files
            .iter()
            .filter(|f| f.note == Some(Note::Picture))
            .flat_map(|f| {
                [
                    (f.status != Status::Added).then(|| (base.clone(), f.old.clone())),
                    (f.status != Status::Deleted).then(|| (head.clone(), f.path.clone())),
                ]
            })
            .flatten()
            .take(50)
            .collect();
        for (head, path) in wanted {
            self.want(format!("{head}:{path}"), json!({ "head": head, "path": path }))
        }
    }
}
fn chrono_now() -> i64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_secs() as i64)
}
fn mark_of(status: Status, h: &Hub) -> (&'static str, Color) {
    match status {
        Status::Added | Status::Copied => ("file-added", h.good),
        Status::Deleted => ("file-removed", h.bad),
        Status::Renamed => ("file-moved", h.warn),
        Status::Modified => ("file-diff", h.muted),
    }
}

impl Review {
    fn render(&self) -> Card {
        let h = self.hub;
        let page = div().called("review").size_full().bg(h.page).text_color(h.fg).text_size(14.).line_height(20.);
        let error = self.error.as_ref().map(|said| {
            div()
                .horizontal()
                .items_center()
                .gap(8.)
                .mx(px(MARGIN))
                .my(8.)
                .px(12.)
                .py(8.)
                .rounded(6.)
                .border_1()
                .border_color(h.bad.alpha(0.4))
                .bg(h.bad.alpha(0.1))
                .child(oct("alert", 16., h.bad))
                .child(div().flex_1().min_w_0().child(said.clone()))
                .child(icon_button(&h, "unsay", "x", 24.).on_click(action(|p| {
                    p.error = None;
                })))
        });
        let middle = |content: Card| div().flex_1().items_center().justify_center().gap(12.).child(content);
        let (there, failed, title) = if self.tab == Tab::Talk {
            (
                !self.unread() || (self.talk.is_some() && self.talk_failed.is_none()),
                &self.talk_failed,
                "This pull request cannot be loaded",
            )
        } else {
            (self.data.is_some(), &self.failed, "Changes cannot be loaded")
        };
        if !there {
            return match failed {
                Some(said) => page.child(middle(
                    div()
                        .items_center()
                        .gap(8.)
                        .max_w(480.)
                        .child(oct("alert", 24., h.muted))
                        .child(div().font_weight(600.).child(title))
                        .child(div().text_color(h.muted).text_center().child(said.clone()))
                        .child(
                            button(
                                &h,
                                "again",
                                "Try again",
                                Kind::Plain,
                                false,
                                if self.tab == Tab::Talk { self.talking } else { self.loading },
                            )
                            .on_click(action(|p| p.refresh())),
                        ),
                )),
                None => page.child(middle(div().text_color(h.muted).child("Loading…"))),
            };
        }
        if self.tab == Tab::Talk {
            return page.children(error).children(self.strip()).child(self.talk_view());
        }
        let shown = self.sheet.rows.len();
        let tree = self.prefs.tree && self.size_px.0 >= 620. && !self.local();
        let truncated = self.data.as_ref().is_some_and(|d| d.truncated);
        let body = if shown == 0 {
            middle(div().text_color(h.muted).child(if self.files.is_empty() {
                "No changes to show"
            } else {
                "No files match your filters."
            }))
        } else {
            div().flex_1().min_w_0().min_h_0().child(div().absolute().inset_0().child(self.diff()))
        };
        let menu = match &self.menu {
            Some(Menu::Line(at, place)) => Some(self.line_menu(at, *place)),
            _ => None,
        };
        let main = div()
            .flex_1()
            .min_w_0()
            .min_h_0()
            .h_full()
            .child(self.toolbar())
            .children(error)
            .when(truncated, |d| {
                d.child(
                    div()
                        .mx(px(MARGIN))
                        .mb(8.)
                        .px(12.)
                        .py(8.)
                        .rounded(6.)
                        .border_1()
                        .border_color(h.line)
                        .bg(h.warn_soft)
                        .child("This diff is too large to show whole: only its first files are here."),
                )
            })
            .children(self.strip())
            .child(body);
        page.horizontal().when(tree, |d| d.child(self.tree())).child(main).children(menu)
    }
}
impl Review {
    fn flash(&mut self, key: &str, duration: f32) {
        self.copied = Some(key.into());
        self.flash_until = Some(std::time::Instant::now() + std::time::Duration::from_secs_f32(duration));
        (self.tell)(json!({"type":"wake","delay":duration}));
    }
    fn changed(&mut self, tx: &mut Tx) {
        self.prepare();
        if let Some(key) = self.focus.take() {
            if key.is_empty() { tx.blur() } else { tx.focus_when_shown(key, false) }
        }
        if let Some((key, y)) = self.jump.take() {
            if key == "patch" { tx.scroll_to_instant(key, 0., y) } else { tx.scroll_key_to(key, y) }
        }
        tx.instant();
    }
    fn prepare(&mut self) {
        self.revision += 1;
        let narrow = self.size_px.0 < 820.;
        if self.narrow != narrow {
            self.narrow = narrow;
            self.lay_rows()
        }
        if self.tab == Tab::Talk && self.talk.is_some() && !self.editors.iter().any(|e| e.place == Place::Say) {
            self.make(Place::Say, "");
        }
        if self.tab == Tab::Files {
            self.sync_rows()
        }
        let wrote = !self.batch.is_empty() || self.editors.iter().any(|e| !e.text.edit.text.trim().is_empty() || e.uploading > 0);
        if wrote != self.wrote {
            self.wrote = wrote;
            (self.tell)(json!({"type":"writing","on":wrote}))
        }
    }
}

impl crate::native::Page for Review {
    fn blank() -> Self {
        Self::new(false, "", |_| {}, Arc::new(|| {}))
    }
    fn dark(&self) -> bool {
        self.hub.dark
    }
    fn resize(&mut self, size: (f32, f32)) {
        self.size_px = size
    }
    fn changed(&mut self, tx: &mut Tx) {
        Review::changed(self, tx)
    }
    fn view(&self, _: &mut rune::Cx<Self>) -> El {
        rune::col()
            .w_full()
            .h_full()
            .child(self.render().build(&self.hub))
            .child(rune::el().pin(Some(0.), Some(0.), Some(0.), Some(0.)).overlay_target("menus"))
    }
    fn tick(rt: &mut rune::Runtime<Self>) {
        let now = std::time::Instant::now();
        let due = |t: Option<std::time::Instant>| t.is_some_and(|at| at <= now);
        let p = &rt.state;
        if !due(p.ahead_at) && !due(p.later) && !due(p.flash_until) {
            return;
        }
        rt.update(|s, tx| {
            if due(s.ahead_at) {
                s.ahead_at = None;
                if s.data.is_none() && !s.loading {
                    s.load()
                }
                if s.unread() && !s.talking {
                    s.read_talk()
                }
            }
            if due(s.later) {
                s.later = None;
                if s.tab == Tab::Talk {
                    if !s.talking {
                        s.read_talk()
                    }
                } else {
                    s.stale = true
                }
            }
            if due(s.flash_until) {
                s.flash_until = None;
                s.copied = None
            }
            s.changed(tx)
        })
    }
    fn after_pointer(rt: &mut rune::Runtime<Self>, phase: u8, x: f32, y: f32) {
        rt.state.pointer = Point { x, y };
        if phase == 5 {
            rt.state.selected_text = rt.selected_text().unwrap_or_default()
        }
        if rt.state.resizing && (phase == 1 || phase == 2) {
            rt.update(|p, tx| {
                p.prefs.width = x.clamp(200., 480.);
                if phase == 2 {
                    p.resizing = false;
                    p.prefer(|_| {})
                }
                p.changed(tx)
            })
        }
        if (phase == 1 || phase == 2)
            && rt.state.drag.is_some()
            && let Some(pos) = rt.elements_at(x, y).into_iter().find_map(|hit| hit.data::<DiffLinePosition>().cloned())
        {
            rt.update(|s, _| s.extend(&pos))
        }
        if phase == 2
            && let Some(a) = rt.state.drag.take()
        {
            rt.update(|p, tx| {
                let range = p.selected.take().unwrap_or_else(|| DiffLineRange::new(a.path, a.side, a.line, a.line));
                p.comment_on(range, None);
                p.changed(tx)
            })
        }
    }
    fn selection(rt: &rune::Runtime<Self>) -> Option<String> {
        Review::selection(rt)
    }
}
#[cfg(test)]
mod tests;
