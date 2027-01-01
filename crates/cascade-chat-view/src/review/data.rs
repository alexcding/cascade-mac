//! What the Changes tab shows, without its drawing: the pull request as the backend tells it (`pull_requests/changes.rs`),
//! its patch as files with their hidden lines, the tree of them, and what a filter and a range of commits leave.
use crate::diff::{Parsed, Status, lines_of, parse};
use crate::sheet::DiffFile;
use serde::Deserialize;
use std::collections::{BTreeMap, HashMap, HashSet};
use std::sync::Arc;

#[derive(Deserialize, Default, Clone, PartialEq)]
#[serde(rename_all = "camelCase", default)]
pub struct Person { pub login: String, pub avatar_url: String, #[serde(rename = "__typename")] pub kind: String }
#[derive(Deserialize, Default, Clone, PartialEq)]
#[serde(default)]
pub struct Oid { pub oid: String }
#[derive(Deserialize, Default, Clone, PartialEq)]
#[serde(default)]
pub struct Many<T> { #[serde(rename = "totalCount")] pub count: usize, pub nodes: Vec<T> }
#[derive(Deserialize, Default, Clone, PartialEq)]
#[serde(rename_all = "camelCase", default)]
pub struct Author { pub name: String, pub avatar_url: String, pub user: Option<Person> }
#[derive(Deserialize, Default, Clone, PartialEq)]
#[serde(default)]
pub struct Rollup { pub state: String }
#[derive(Deserialize, Default, Clone, PartialEq)]
#[serde(rename_all = "camelCase", default)]
pub struct Commit { pub oid: String, pub abbreviated_oid: String, pub message_headline: String, pub message_body: String, pub url: String, pub status_check_rollup: Option<Rollup>, pub committed_date: String, pub author: Option<Author>, pub parents: Many<Oid> }
impl Commit {
    pub fn who(&self) -> String { self.author.as_ref().map(|a| a.user.as_ref().map_or(a.name.clone(), |u| u.login.clone())).unwrap_or_default() }
}
#[derive(Deserialize, Default, Clone, PartialEq)]
#[serde(rename_all = "camelCase", default)]
pub struct Told { pub path: String, pub viewer_viewed_state: String }
#[derive(Deserialize, Default, Clone, PartialEq)]
#[serde(rename_all = "camelCase", default)]
pub struct Repository { pub name_with_owner: String }
#[derive(Deserialize, Default, Clone, PartialEq)]
#[serde(default)]
pub struct Review { pub state: String, pub commit: Option<Oid> }
#[derive(Deserialize, Default, Clone, PartialEq)]
#[serde(rename_all = "camelCase", default)]
pub struct Pull {
    pub id: String, pub url: String, pub state: String, pub head_ref_name: String, pub base_ref_oid: String, pub head_ref_oid: String, pub is_cross_repository: bool,
    pub maintainer_can_modify: bool, pub head_repository: Option<Repository>, pub author: Option<Person>, pub viewer_latest_review: Option<Review>, pub commits: Vec<Commit>, pub files: Vec<Told>,
}
#[derive(Deserialize, Default, Clone, PartialEq)]
#[serde(rename_all = "camelCase", default)]
pub struct Reaction { pub content: String, pub viewer_has_reacted: bool, pub reactors: Many<Person> }
#[derive(Deserialize, Default, Clone, PartialEq)]
#[serde(rename_all = "camelCase", default)]
pub struct Comment {
    pub id: String, pub database_id: u64, pub url: String, pub body: String, pub created_at: String, pub last_edited_at: Option<String>, pub is_minimized: bool, pub minimized_reason: Option<String>,
    pub viewer_did_author: bool, pub viewer_can_update: bool, pub viewer_can_delete: bool, pub viewer_can_minimize: bool, pub viewer_can_react: bool, pub author_association: String,
    pub author: Option<Person>, pub pull_request_review: Option<Review>, pub reaction_groups: Vec<Reaction>,
}
impl Comment {
    pub fn pending(&self) -> bool { self.pull_request_review.as_ref().is_some_and(|r| r.state == "PENDING") }
    pub fn who(&self) -> &str { self.author.as_ref().map_or("ghost", |a| &a.login) }
}
#[derive(Deserialize, Default, Clone, PartialEq)]
#[serde(rename_all = "camelCase", default)]
pub struct Thread {
    pub id: String, pub is_resolved: bool, pub is_outdated: bool, pub path: String, pub line: Option<usize>, pub start_line: Option<usize>, pub diff_side: String, pub start_diff_side: Option<String>,
    pub subject_type: String, pub viewer_can_reply: bool, pub viewer_can_resolve: bool, pub viewer_can_unresolve: bool, pub resolved_by: Option<Person>, pub comments: Vec<Comment>,
    /// The lines it was begun on, and the review it was begun in.
    pub diff_hunk: String, pub review: String,
}
impl Thread {
    pub fn left(&self) -> bool { self.diff_side == "LEFT" }
    pub fn on_file(&self) -> bool { self.subject_type == "FILE" }
    /// "Comment on line **R16**", in its two parts.
    pub fn title(&self) -> (&'static str, String) {
        let side = |side: Option<&str>| if side == Some("LEFT") { 'L' } else { 'R' };
        let end = side(Some(&self.diff_side));
        match (self.line, self.start_line) {
            (Some(line), Some(start)) if start != line || self.start_diff_side.as_deref().is_some_and(|side| side != self.diff_side) =>
                ("Comment on lines", format!("{}{start} to {end}{line}", side(self.start_diff_side.as_deref()))),
            (Some(line), _) => ("Comment on line", format!("{end}{line}")),
            _ => ("Comment on file", String::new()),
        }
    }
}
#[derive(Deserialize, Default, Clone, PartialEq)]
#[serde(default)]
pub struct Pending { pub id: String, pub count: usize }
#[derive(Deserialize, Default, Clone)]
#[serde(rename_all = "camelCase", default)]
pub struct Changes { pub rest: Option<u64>, pub pull: Pull, pub viewer: Person, pub can_write: bool, pub threads: Vec<Thread>, pub pending: Option<Pending>, pub patch: String, pub truncated: bool,
    /// A worktree's own changes or one of its commits, read from git by the app: nothing on GitHub to view, comment on or link to.
    pub local: bool,
    /// Of a worktree's own changes, how many files of the patch git tracks: the untracked come after them, and have nothing to discard.
    pub tracked: usize }
/// What an answer to something written holds.
#[derive(Deserialize, Default)]
#[serde(default)]
pub struct Said { pub threads: Option<Vec<Thread>>, pub pending: Option<Pending>, pub unread: bool }

// MARK: Files

#[derive(Clone, PartialEq, Debug)]
pub struct Row { pub kind: u8, pub text: String }
/// `old` and `new` number the first line on each side, or the one that would come next.
#[derive(Clone, PartialEq, Debug)]
pub struct Hunk { pub old: usize, pub new: usize, pub rows: Vec<Row>, pub section: String }
impl Hunk {
    fn count(&self, not: u8) -> usize { self.rows.iter().filter(|r| r.kind != not && r.kind != b'\\').count() }
    fn after(&self) -> (usize, usize) { (self.old + self.count(b'+'), self.new + self.count(b'-')) }
    fn label(&self) -> String {
        let range = |start: usize, count: usize| { let start = if count == 0 { start.saturating_sub(1) } else { start }; if count == 1 { format!("{start}") } else { format!("{start},{count}") } };
        let mut out = format!("@@ -{} +{} @@", range(self.old, self.count(b'+')), range(self.new, self.count(b'-')));
        if !self.section.is_empty() { out.push(' '); out.push_str(&self.section) }
        out
    }
}
/// Lines shown of those a patch leaves out: under the hunk before them, and over the one after.
#[derive(Clone, Copy, Default, PartialEq, Debug)]
pub struct Gap { pub down: usize, pub up: usize }
/// The gap after the last hunk; the others go by the first line of the hunk after them.
pub const TAIL: usize = usize::MAX;

/// Why a file's lines are not shown, in GitHub's words.
#[derive(Clone, Copy, PartialEq, Debug)]
pub enum Note { Binary, Picture, Empty, Renamed, Copied, Mode, Space, Deleted, Generated, Large, Unread }
impl Note {
    pub fn text(self) -> &'static str {
        match self {
            Self::Binary | Self::Picture => "Binary file not shown.", Self::Empty => "Empty file.", Self::Renamed => "File renamed without changes.", Self::Copied => "File copied without changes.",
            Self::Mode => "File mode changed.", Self::Space => "Whitespace-only changes.", Self::Deleted => "This file was deleted.",
            Self::Generated => "Some generated files are not rendered by default.", Self::Large => "Large diffs are not rendered by default.", Self::Unread => "This diff cannot be shown here.",
        }
    }
    /// The lines come when asked for.
    pub fn loads(self) -> bool { matches!(self, Self::Deleted | Self::Generated | Self::Large) }
}
/// Between two hunks: which gap, how many lines it hides, and what stands beside its buttons.
#[derive(Clone, PartialEq, Debug)]
pub struct Between { pub gap: usize, pub hidden: usize, pub label: String }

pub struct File {
    pub path: String, pub old: String, pub status: Status, pub binary: bool, pub adds: usize, pub dels: usize, pub mode: Option<(String, String)>,
    hunks: Vec<Hunk>, pub note: Option<Note>, pub shown: DiffFile, pub between: Vec<Between>,
    /// Lines hidden after the last hunk, as far as is known.
    pub tail: usize,
    pub contents: Option<Arc<Vec<String>>>, gaps: HashMap<usize, Gap>, pub all: bool, pub loaded: bool,
}
/// Lines more a press of an expander shows.
pub const STEP: usize = 20;
const LARGE_LINES: usize = 400;
const LARGE_BYTES: usize = 20 * 1024;

fn picture(path: &str) -> bool { matches!(extension(path).as_str(), ".png" | ".jpg" | ".jpeg" | ".gif" | ".webp" | ".svg" | ".bmp" | ".ico") }
fn generated(path: &str) -> bool {
    let name = path.rsplit('/').next().unwrap_or(path);
    ["package-lock.json", "npm-shrinkwrap.json", "yarn.lock", "pnpm-lock.yaml", "bun.lock", "Cargo.lock", "poetry.lock", "uv.lock", "Pipfile.lock", "composer.lock", "Gopkg.lock", "go.sum", "flake.lock"].contains(&name)
        || [".min.js", ".min.css", ".js.map", ".css.map", ".pb.go", ".g.dart", ".designer.cs"].iter().any(|end| name.to_lowercase().ends_with(end)) || path.split('/').any(|p| p == "node_modules" || p == "__generated__")
}
pub fn vendored(path: &str) -> bool { path.split('/').any(|p| ["vendor", "node_modules", "third_party", "third-party", "bower_components", "Pods", "Carthage"].contains(&p)) }
pub fn manifest(path: &str) -> bool {
    let name = path.rsplit('/').next().unwrap_or(path);
    ["package.json", "Cargo.toml", "Gemfile", "go.mod", "requirements.txt", "pyproject.toml", "Pipfile", "setup.py", "pom.xml", "build.gradle", "build.gradle.kts", "composer.json", "Package.swift", "Podfile", "pubspec.yaml", "mix.exs"].contains(&name) || name.ends_with(".csproj")
}
/// With its dot, in lower case; a name with none stands for itself.
pub fn extension(path: &str) -> String {
    let name = path.rsplit('/').next().unwrap_or(path);
    match name.rfind('.') { Some(at) if at > 0 => name[at..].to_lowercase(), _ if name.starts_with('.') => name.to_lowercase(), _ => "No extension".into() }
}

pub fn files(patch: &str, space: bool) -> Vec<File> {
    let mut files: Vec<File> = parse(patch).iter().map(|p| {
        let hunks = p.hunks.iter().map(|(header, body, _)| {
            let (old, new) = starts(header);
            Hunk { old, new, section: header.splitn(3, "@@").nth(2).unwrap_or("").trim().into(), rows: body.iter().map(|line| Row { kind: line.as_bytes()[0], text: line[1..].into() }).collect() }
        }).collect();
        let path = if p.new.is_empty() { p.old.clone() } else { p.new.clone() };
        let mut file = File { old: p.old.clone(), status: p.status.unwrap_or(Status::Modified), binary: p.binary, adds: p.adds, dels: p.dels, mode: p.mode.clone(), hunks, note: None,
            shown: lines_of(&path, None).unwrap_or_default(), between: Vec::new(), tail: 0, contents: None, gaps: HashMap::new(), all: false, loaded: false, path };
        file.build(space);
        file
    }).fold(Vec::new(), |mut all: Vec<File>, file| {
        // One that became a link, or a link a file, is told as deleted and added again: one file here, as its path names it.
        match all.last_mut() {
            Some(gone) if gone.path == file.path && gone.status == Status::Deleted && file.status == Status::Added => gone.replaced(file, space),
            _ => all.push(file),
        }
        all
    });
    // As the tree has them, which is not as Git does: a file that was renamed is where its new name is.
    let place: HashMap<usize, usize> = tree(files.iter().enumerate().map(|(ix, f)| (ix, f.path.as_str())), &HashSet::new()).into_iter().filter(|leaf| leaf.folder.is_none()).enumerate().map(|(at, leaf)| (leaf.file, at)).collect();
    let mut order: Vec<_> = files.drain(..).enumerate().collect();
    order.sort_by_key(|(ix, _)| place[ix]);
    order.into_iter().map(|(_, file)| file).collect()
}
/// The first lines of a hunk's header, or the ones after a side that has none.
pub(super) fn starts(header: &str) -> (usize, usize) {
    let mut parts = header.split(' ').skip(1).take(2).map(|part| {
        let mut n = part[1.min(part.len())..].split(',').map(|n| n.parse().unwrap_or(0));
        let start: usize = n.next().unwrap_or(0);
        if n.next() == Some(0) { start + 1 } else { start }
    });
    (parts.next().unwrap_or(1), parts.next().unwrap_or(1))
}

impl File {
    /// All its lines went, and `new`'s came in their place.
    fn replaced(&mut self, new: File, space: bool) {
        (self.status, self.binary) = (Status::Modified, self.binary || new.binary);
        match (self.hunks.first_mut(), new.hunks.into_iter().next()) {
            (Some(old), Some(new)) => old.rows.extend(new.rows),
            (None, Some(new)) => self.hunks.push(new),
            _ => {}
        }
        self.build(space)
    }
    /// Its lines as they are to be shown now.
    pub fn build(&mut self, space: bool) {
        let real: Vec<Hunk> = if space { self.hunks.iter().map(even).filter(|h| h.rows.iter().any(|r| r.kind != b' ' && r.kind != b'\\')).collect() } else { self.hunks.clone() };
        self.adds = real.iter().map(|h| h.count(b' ') - h.rows.iter().filter(|r| r.kind == b'-').count()).sum();
        self.dels = real.iter().flat_map(|h| &h.rows).filter(|r| r.kind == b'-').count();
        self.note = self.why(&real);
        let (hunks, between, tail) = if self.note.is_some() { Default::default() } else { self.expanded(real) };
        (self.between, self.tail) = (between, tail);
        let lines: Vec<(String, Vec<String>)> = hunks.iter().map(|h| (h.label(), h.rows.iter().map(|r| format!("{}{}", r.kind as char, r.text)).collect())).collect();
        let parsed = Parsed { hunks: lines.iter().map(|(label, rows)| (label.as_str(), rows.iter().map(String::as_str).collect(), Vec::new())).collect(), ..Default::default() };
        let read = lines_of(&self.path, (!lines.is_empty()).then_some(&parsed));
        if read.is_none() { self.note = Some(Note::Unread) }
        if let Some(read) = read.or_else(|| lines_of(&self.path, None)) { self.shown = read }
    }
    fn why(&self, real: &[Hunk]) -> Option<Note> {
        if self.binary { return Some(if picture(&self.path) { Note::Picture } else { Note::Binary }) }
        if self.hunks.is_empty() {
            return Some(match self.status { Status::Renamed => Note::Renamed, Status::Copied => Note::Copied, _ if self.mode.is_some() => Note::Mode, _ => Note::Empty })
        }
        if real.is_empty() { return Some(Note::Space) }
        if self.loaded { return None }
        if self.status == Status::Deleted { return Some(Note::Deleted) }
        if generated(&self.path) { return Some(Note::Generated) }
        let size: usize = real.iter().flat_map(|h| &h.rows).map(|r| r.text.len() + 1).sum();
        (self.adds + self.dels > LARGE_LINES || size > LARGE_BYTES).then_some(Note::Large)
    }
    fn expanded(&self, real: Vec<Hunk>) -> (Vec<Hunk>, Vec<Between>, usize) {
        let mut out: Vec<Hunk> = Vec::new();
        let mut between: Vec<Between> = Vec::new();
        // The first lines of the file came back: nothing is left to say over them.
        let mut shown_whole = Vec::new();
        let (mut old_next, mut new_next) = (1, 1);
        let whole = self.contents.as_deref();
        let line = |n: usize| whole.and_then(|w| w.get(n - 1)).map(|text| Row { kind: b' ', text: text.clone() });
        let lines = |from: usize, to: usize| (from..to).filter_map(line);
        for hunk in real {
            let length = hunk.new.saturating_sub(new_next);
            let gap = if whole.is_none() { Gap::default() } else if self.all { Gap { down: 0, up: length } } else { self.gaps.get(&hunk.new).copied().unwrap_or_default() };
            let (key, after) = (hunk.new, hunk.after());
            let up = gap.up.min(length);
            let down = if out.is_empty() { 0 } else { gap.down.min(length - up) };
            let Some(last) = out.last_mut().filter(|_| up + down == length) else {
                if let Some(last) = out.last_mut() { last.rows.extend(lines(new_next, new_next + down)) }
                let hunk = Hunk { old: hunk.old.saturating_sub(up), new: hunk.new - up, rows: lines(hunk.new - up, hunk.new).chain(hunk.rows).collect(), section: hunk.section };
                between.push(Between { gap: key, hidden: length - up - down, label: String::new() });
                shown_whole.push(hunk.new == 1 && up > 0);
                out.push(hunk);
                (old_next, new_next) = after;
                continue
            };
            last.rows.extend(lines(new_next, key).chain(hunk.rows));
            (old_next, new_next) = after;
        }
        _ = old_next;
        // A last hunk with fewer lines of context than it could have ends with its file.
        let context = out.last().map_or(0, |h| h.rows.iter().rev().take_while(|r| r.kind == b' ').count());
        let unended = out.last().is_some_and(|h| h.rows.last().is_some_and(|r| r.kind == b'\\'));
        let goes_on = !matches!(self.status, Status::Added | Status::Deleted) && !unended;
        let tail = match whole { Some(whole) if goes_on => (whole.len() + 1).saturating_sub(new_next), None if goes_on && context >= 3 => STEP, _ => 0 };
        let down = if whole.is_none() { 0 } else if self.all { tail } else { self.gaps.get(&TAIL).map_or(0, |g| g.down).min(tail) };
        if let Some(last) = out.last_mut() { last.rows.extend(lines(new_next, new_next + down)) }
        for ((between, hunk), whole) in between.iter_mut().zip(&out).zip(shown_whole) { if !whole { between.label = hunk.label() } }
        (out, between, tail - down)
    }
    /// The kind of the last line shown.
    pub fn end(&self) -> u8 { if self.grown() { b' ' } else { self.hunks.last().and_then(|h| h.rows.iter().rev().find(|r| r.kind != b'\\')).map_or(b' ', |r| r.kind) } }
    /// What was asked of the same file, read again.
    pub fn keep(&mut self, before: File, same: bool) {
        self.loaded = before.loaded;
        if same { (self.contents, self.gaps, self.all) = (before.contents, before.gaps, before.all) }
    }
    /// Whether there are lines the patch leaves out, as far as is known.
    pub fn hides(&self) -> bool { self.note.is_none() && (self.tail > 0 || self.between.iter().any(|b| b.hidden > 0)) }
    pub fn grown(&self) -> bool { self.all || !self.gaps.is_empty() }
    pub fn grow(&mut self, gap: usize, more: Gap) {
        let now = self.gaps.entry(gap).or_default();
        now.down = now.down.saturating_add(more.down);
        now.up = now.up.saturating_add(more.up);
    }
    pub fn shrink(&mut self) { self.gaps.clear(); self.all = false }
    /// Shows a line of the new file, with those around it, if it is hidden.
    pub fn reach(&mut self, line: usize) -> bool {
        let mut next = 1;
        for hunk in &self.hunks {
            if (next..hunk.new).contains(&line) {
                let (key, up) = (hunk.new, hunk.new - line + 3);
                let now = self.gaps.entry(key).or_default();
                now.up = now.up.max(up);
                return true
            }
            next = hunk.after().1;
            if line < next { return false }
        }
        let now = self.gaps.entry(TAIL).or_default();
        now.down = now.down.max(line - next + 4);
        true
    }
    /// A line's text, on either side.
    pub fn line(&self, left: bool, number: usize) -> Option<&str> {
        if !left && let Some(text) = self.contents.as_deref().and_then(|c| c.get(number.checked_sub(1)?)) { return Some(text) }
        for hunk in &self.hunks {
            let (mut old, mut new) = (hunk.old, hunk.new);
            for row in &hunk.rows {
                if row.kind == b'\\' { continue }
                if (left && row.kind != b'+' && old == number) || (!left && row.kind != b'-' && new == number) { return Some(&row.text) }
                if row.kind != b'+' { old += 1 }
                if row.kind != b'-' { new += 1 }
            }
        }
        None
    }
}

/// A hunk with the lines that differ in white space alone as lines that did not change.
fn even(hunk: &Hunk) -> Hunk {
    let bare = |text: &str| text.split_whitespace().collect::<String>();
    let mut rows = Vec::with_capacity(hunk.rows.len());
    let mut at = 0;
    while at < hunk.rows.len() {
        let taken = |from: usize, kind: u8| { let mut to = from; while hunk.rows.get(to).is_some_and(|r| r.kind == kind || r.kind == b'\\') { to += 1 } to };
        if hunk.rows[at].kind != b'-' { rows.push(hunk.rows[at].clone()); at += 1; continue }
        let middle = taken(at, b'-');
        let end = taken(middle, b'+');
        let (gone, come) = (&hunk.rows[at..middle], &hunk.rows[middle..end]);
        at = end;
        if gone.len() * come.len() > 1_000_000 { rows.extend(gone.iter().chain(come).cloned()); continue }
        let (a, b): (Vec<_>, Vec<_>) = (gone.iter().map(|r| bare(&r.text)).collect(), come.iter().map(|r| bare(&r.text)).collect());
        let same = |i: usize, j: usize| gone[i].kind == b'-' && come[j].kind == b'+' && a[i] == b[j];
        // The longest run of lines both have, from each place on.
        let mut best = vec![vec![0u32; b.len() + 1]; a.len() + 1];
        for i in (0..a.len()).rev() {
            for j in (0..b.len()).rev() { best[i][j] = if same(i, j) { best[i + 1][j + 1] + 1 } else { best[i + 1][j].max(best[i][j + 1]) } }
        }
        let (mut i, mut j) = (0, 0);
        let mut held: Vec<Row> = Vec::new();
        while i < a.len() || j < b.len() {
            if i < a.len() && j < b.len() && same(i, j) {
                rows.append(&mut held);
                rows.push(Row { kind: b' ', text: come[j].text.clone() });
                (i, j) = (i + 1, j + 1);
            } else if i < a.len() && (j == b.len() || best[i + 1][j] >= best[i][j + 1]) { rows.push(gone[i].clone()); i += 1 }
            // After every line gone before the next one both have.
            else { held.push(come[j].clone()); j += 1 }
        }
        rows.append(&mut held);
    }
    Hunk { rows, ..hunk.clone() }
}

// MARK: Commits

/// Commits picked one after another: one more takes those between, one less leaves what is on one side of it.
pub fn picked(now: Option<(usize, usize)>, at: usize) -> Option<(usize, usize)> {
    match now {
        None => Some((at, at)),
        Some((from, to)) if at < from || at > to => Some((from.min(at), to.max(at))),
        Some((from, to)) if at == from => (from < to).then_some((from + 1, to)),
        Some((from, _)) => Some((from, at - 1)),
    }
}

// MARK: The filter and the tree

#[derive(Clone, Default, PartialEq)]
pub struct Filter { pub text: String, pub extensions: HashSet<String>, pub manifests: bool, pub no_deleted: bool, pub no_vendored: bool, pub no_viewed: bool }
impl Filter {
    pub fn set(&self) -> bool { !self.extensions.is_empty() || self.manifests || self.no_deleted || self.no_vendored || self.no_viewed }
    pub fn takes(&self, file: &File, viewed: bool) -> bool {
        let words = self.text.trim().to_lowercase();
        (words.is_empty() || file.path.to_lowercase().contains(&words)) && (self.extensions.is_empty() || self.extensions.contains(&extension(&file.path)))
            && !(self.manifests && !manifest(&file.path)) && !(self.no_deleted && file.status == Status::Deleted) && !(self.no_vendored && vendored(&file.path)) && !(self.no_viewed && viewed)
    }
}
/// A line of the tree: a folder, by its whole path, or a file, by its place among the files.
#[derive(Clone, PartialEq, Debug)]
pub struct Leaf { pub depth: usize, pub name: String, pub folder: Option<String>, pub file: usize }
#[derive(Default)]
struct Folder { folders: BTreeMap<String, Folder>, files: Vec<(String, usize)> }
pub fn tree<'a>(paths: impl Iterator<Item = (usize, &'a str)>, shut: &HashSet<String>) -> Vec<Leaf> {
    let mut root = Folder::default();
    for (ix, path) in paths {
        let mut parts: Vec<&str> = path.split('/').collect();
        let name = parts.pop().unwrap_or_default();
        let mut at = &mut root;
        for part in parts { at = at.folders.entry(part.into()).or_default() }
        at.files.push((name.into(), ix));
    }
    fn walk(folder: &Folder, depth: usize, path: &str, shut: &HashSet<String>, out: &mut Vec<Leaf>) {
        for (name, mut inner) in &folder.folders {
            let mut name = name.clone();
            // A folder with nothing but a folder is one line with it.
            while inner.files.is_empty() && inner.folders.len() == 1 && let Some((next, deeper)) = inner.folders.iter().next() { name = format!("{name}/{next}"); inner = deeper }
            let whole = if path.is_empty() { name.clone() } else { format!("{path}/{name}") };
            out.push(Leaf { depth, name, folder: Some(whole.clone()), file: 0 });
            if !shut.contains(&whole) { walk(inner, depth + 1, &whole, shut, out) }
        }
        let mut files: Vec<_> = folder.files.iter().collect();
        files.sort_by_key(|(name, _)| name.to_lowercase());
        out.extend(files.into_iter().map(|(name, ix)| Leaf { depth, name: name.clone(), folder: None, file: *ix }));
    }
    let mut out = Vec::new();
    walk(&root, 0, "", shut, &mut out);
    out
}

// MARK: Comments

#[derive(Clone, PartialEq, Debug)]
pub enum Piece { Text(String), Suggestion(Vec<String>), Fold(String, String) }
/// A comment's words, the suggestions among them, and what it folds away.
pub fn pieces(body: &str) -> Vec<Piece> {
    fn flush(text: &mut String, out: &mut Vec<Piece>) { if !text.trim().is_empty() { out.push(Piece::Text(std::mem::take(text))) } text.clear() }
    let (mut out, mut text, mut at, mut fence) = (Vec::new(), String::new(), 0, 0);
    while at < body.len() {
        let end = body[at..].find('\n').map_or(body.len(), |n| at + n + 1);
        let line = body[at..end].trim_end_matches(['\n', '\r']);
        let open = line.trim_start();
        let ticks = open.bytes().take_while(|b| *b == b'`').count();
        let shuts = |line: &str, ticks: usize| { let line = line.trim(); line.len() >= ticks && line.bytes().all(|b| b == b'`') };
        if fence == 0 && ticks >= 3 && open[ticks..].trim() == "suggestion" {
            flush(&mut text, &mut out);
            let mut lines = Vec::new();
            at = end;
            while at < body.len() {
                let end = body[at..].find('\n').map_or(body.len(), |n| at + n + 1);
                let line = body[at..end].trim_end_matches(['\n', '\r']);
                at = end;
                if shuts(line, ticks) { break }
                lines.push(line.to_string());
            }
            out.push(Piece::Suggestion(lines));
            continue
        }
        if fence == 0 && open.get(..8).is_some_and(|o| o.eq_ignore_ascii_case("<details")) {
            let from = at + line.len() - open.len();
            if let Some((title, inner, n)) = super::told::folded(&body[from..]) { flush(&mut text, &mut out); out.push(Piece::Fold(title, inner)); at = from + n; continue }
        }
        if fence > 0 { if shuts(line, fence) { fence = 0 } } else if ticks >= 3 && !open[ticks..].contains('`') { fence = ticks }
        text.push_str(line);
        text.push('\n');
        at = end;
    }
    flush(&mut text, &mut out);
    out
}
pub fn suggestion(lines: &[&str]) -> String {
    let ticks = lines.iter().flat_map(|l| l.split(|c| c != '`')).map(str::len).max().unwrap_or(0).max(2) + 1;
    let fence = "`".repeat(ticks);
    format!("{fence}suggestion\n{}\n{fence}\n", lines.join("\n"))
}

/// Seconds from one time to another.
pub fn span(from: &str, to: &str) -> Option<i64> { Some((seconds(to)? - seconds(from)?).max(0)) }
fn seconds(iso: &str) -> Option<i64> {
    let n = |from: usize, to: usize| iso.get(from..to)?.parse::<i64>().ok();
    let (y, m, d) = (n(0, 4)?, n(5, 7)?, n(8, 10)?);
    let (y, m) = if m <= 2 { (y - 1, m + 9) } else { (y, m - 3) };
    let days = 365 * y + y.div_euclid(4) - y.div_euclid(100) + y.div_euclid(400) + (153 * m + 2) / 5 + d - 1 - 719_468;
    Some(days * 86_400 + n(11, 13)? * 3600 + n(14, 16)? * 60 + n(17, 19)?)
}
/// When, as GitHub says it: "4d ago", or the day once a month has gone by.
pub fn ago(iso: &str, now: i64) -> String {
    let Some(at) = seconds(iso) else { return String::new() };
    let gone = (now - at).max(0);
    match gone {
        0..60 => "now".into(),
        60..3600 => format!("{}m ago", gone / 60),
        3600..86_400 => format!("{}h ago", gone / 3600),
        86_400..2_592_000 => format!("{}d ago", gone / 86_400),
        _ => {
            let month = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"][iso[5..7].parse::<usize>().unwrap_or(1).clamp(1, 12) - 1];
            let day = iso[8..10].trim_start_matches('0');
            if gone < 31_536_000 { format!("on {month} {day}") } else { format!("on {month} {day}, {}", &iso[..4]) }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use core::prelude::v1::test;
    use crate::sheet::DiffSide;

    const TWO: &str = "diff --git a/a.txt b/a.txt\n--- a/a.txt\n+++ b/a.txt\n@@ -30,3 +30,4 @@ fn b\n l30\n+new\n l31\n l32\n@@ -40,4 +41,3 @@ fn c\n l40\n-l41\n l42\n l43\n";
    fn whole() -> Arc<Vec<String>> {
        let mut lines: Vec<String> = (1..=60).filter(|n| *n != 41).map(|n| format!("l{n}")).collect();
        lines.insert(30, "new".into());
        Arc::new(lines)
    }
    fn numbers(file: &File) -> Vec<(usize, usize)> { file.shown.source_lines().filter(|(at, _)| at.side() == DiffSide::Modified).map(|(at, text)| (at.line(), if text.starts_with('l') { text[1..].parse().unwrap() } else { 0 })).collect() }

    #[test]
    fn hidden_lines_are_shown_from_either_side_until_the_hunks_meet() {
        let mut file = files(TWO, false).remove(0);
        assert_eq!(file.between, [Between { gap: 30, hidden: 29, label: "@@ -30,3 +30,4 @@ fn b".into() }, Between { gap: 41, hidden: 7, label: "@@ -40,4 +41,3 @@ fn c".into() }]);
        assert!(file.tail == 0, "it has two lines of context at its end: that is the end of the file, as far as is known");
        file.contents = Some(whole());
        file.build(false);
        assert_eq!(file.tail, 17);
        file.grow(30, Gap { up: STEP, down: 0 });
        file.grow(41, Gap { up: 0, down: 2 });
        file.build(false);
        assert_eq!((file.between[0].hidden, file.between[1].hidden), (9, 5));
        assert_eq!(file.between[0].label, "@@ -10,25 +10,26 @@ fn b");
        // What is shown of the file is what is in it, at its own numbers, on both sides.
        let text = whole();
        assert!(numbers(&file).iter().all(|(line, said)| text[line - 1] == if *said == 0 { "new".into() } else { format!("l{said}") }));
        file.all = true;
        file.build(false);
        assert_eq!(file.between.len(), 1);
        assert_eq!((numbers(&file).len(), file.between[0].hidden, file.tail, file.hides()), (60, 0, 0, false));
        file.shrink();
        assert!(file.reach(38) && file.reach(55) && !file.reach(31));
        file.build(false);
        assert!([38, 55].iter().all(|line| numbers(&file).iter().any(|(n, _)| n == line)));
        assert_eq!((file.line(false, 31), file.line(true, 41), file.line(true, 5)), (Some("new"), Some("l41"), None));
    }
    #[test]
    fn white_space_alone_is_no_change_when_it_is_left_out() {
        let patch = "diff --git a/a b/a\n--- a/a\n+++ b/a\n@@ -1,4 +1,4 @@\n-if x {\n-a();\n-gone();\n+if  x {\n+    a();\n+come();\n end\ndiff --git a/b b/b\n--- a/b\n+++ b/b\n@@ -1 +1 @@\n-a\n+ a\n";
        let read = files(patch, true);
        assert_eq!((read[0].adds, read[0].dels, read[0].note), (1, 1, None));
        let lines: Vec<_> = read[0].shown.source_lines().map(|(at, text)| (at.side() == DiffSide::Original, at.line(), text.as_ref())).collect();
        assert_eq!(lines, [(false, 1, "if  x {"), (false, 2, "    a();"), (true, 3, "gone();"), (false, 3, "come();"), (false, 4, "end")]);
        assert_eq!(read[1].note, Some(Note::Space));
        assert_eq!(files(patch, false)[0].adds, 3);
    }
    #[test]
    fn a_file_says_why_its_lines_are_not_shown() {
        let big = format!("diff --git a/big b/big\nnew file mode 100644\n--- /dev/null\n+++ b/big\n@@ -0,0 +1,500 @@\n{}", "+x\n".repeat(500));
        let patch = ["diff --git a/o.md b/n.md\nsimilarity index 100%\nrename from o.md\nrename to n.md\n", "diff --git a/p.png b/p.png\nBinary files a/p.png and b/p.png differ\n",
            "diff --git a/run b/run\nold mode 100644\nnew mode 100755\n", "diff --git a/d b/d\ndeleted file mode 100644\n--- a/d\n+++ /dev/null\n@@ -1 +0,0 @@\n-x\n",
            "diff --git a/yarn.lock b/yarn.lock\n--- a/yarn.lock\n+++ b/yarn.lock\n@@ -1 +1 @@\n-x\n+y\n", &big].concat();
        let mut read = files(&patch, false);
        // In the order they came, which the tree's is not.
        read.sort_by_key(|f| ["n.md", "p.png", "run", "d", "yarn.lock", "big"].iter().position(|p| *p == f.path));
        assert_eq!(read.iter().map(|f| f.note.unwrap()).collect::<Vec<_>>(), [Note::Renamed, Note::Picture, Note::Mode, Note::Deleted, Note::Generated, Note::Large]);
        assert_eq!(read[2].mode, Some(("100644".into(), "100755".into())));
        assert_eq!((read[5].adds, read[5].between.len()), (500, 0));
        for file in &mut read[3..] { file.loaded = true; file.build(false); assert_eq!(file.note, None); assert_eq!(file.between.len(), 1) }
        assert_eq!((read[3].tail, read[5].tail), (0, 0));
    }
    #[test]
    fn a_file_that_became_a_link_is_one_file() {
        let patch = "diff --git a/l b/l\ndeleted file mode 100644\n--- a/l\n+++ /dev/null\n@@ -1,2 +0,0 @@\n-one\n-two\ndiff --git a/l b/l\nnew file mode 120000\n--- /dev/null\n+++ b/l\n@@ -0,0 +1 @@\n+to\n\\ No newline at end of file\n";
        let read = files(patch, false);
        assert_eq!(read.iter().map(|f| (f.path.as_str(), f.status, f.adds, f.dels, f.note)).collect::<Vec<_>>(), [("l", Status::Modified, 1, 2, None)]);
        assert!(read[0].line(true, 2).is_some() && read[0].line(false, 1).is_some(), "both sides can be commented on");
    }
    #[test]
    fn commits_are_picked_as_a_range() {
        assert_eq!([picked(None, 2), picked(Some((2, 2)), 4), picked(Some((2, 4)), 2), picked(Some((2, 4)), 3), picked(Some((2, 2)), 2), picked(Some((2, 4)), 0)],
            [Some((2, 2)), Some((2, 4)), Some((3, 4)), Some((2, 2)), None, Some((0, 4))]);
    }
    #[test]
    fn a_folder_with_one_folder_is_one_line() {
        let paths = ["a/b/z.rs", "a/b/c/d.rs", "Top.md"];
        let told = |shut: &[&str]| tree(paths.iter().copied().enumerate(), &shut.iter().map(|s| s.to_string()).collect()).into_iter().map(|l| (l.depth, l.name)).collect::<Vec<_>>();
        let all = |rows: &[(usize, &str)]| rows.iter().map(|(d, n)| (*d, n.to_string())).collect::<Vec<_>>();
        assert_eq!(told(&[]), all(&[(0, "a/b"), (1, "c"), (2, "d.rs"), (1, "z.rs"), (0, "Top.md")]));
        assert_eq!(told(&["a/b"]), all(&[(0, "a/b"), (0, "Top.md")]));
        let read = files(TWO, false);
        let takes = |filter: Filter| filter.takes(&read[0], true);
        assert!(takes(Filter { text: "A.T".into(), ..Default::default() }) && !takes(Filter { no_viewed: true, ..Default::default() }) && !takes(Filter { extensions: [".rs".to_string()].into(), ..Default::default() }));
    }
    #[test]
    fn a_suggestion_is_told_from_the_words_around_it() {
        let made = suggestion(&["let a = 1;", "```"]);
        assert_eq!(made, "````suggestion\nlet a = 1;\n```\n````\n");
        assert_eq!(pieces(&format!("Try\n{made}or not")), [Piece::Text("Try\n".into()), Piece::Suggestion(vec!["let a = 1;".into(), "```".into()]), Piece::Text("or not\n".into())]);
        assert_eq!(pieces("```rust\nx\n```"), [Piece::Text("```rust\nx\n```\n".into())]);
    }
    #[test]
    fn says_when_as_github_does() {
        let now = seconds("2026-12-26T12:00:00Z").unwrap();
        assert_eq!(seconds("1970-01-02T00:00:01Z"), Some(86_401));
        assert_eq!(["2026-12-26T11:59:30Z", "2026-12-26T11:00:01Z", "2026-12-22T10:00:00Z", "2026-11-03T10:00:00Z", "2024-02-29T10:00:00Z"].map(|at| ago(at, now)), ["now", "59m ago", "4d ago", "on Nov 3", "on Feb 29, 2024"]);
    }
}
