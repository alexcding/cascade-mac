//! The Changes diff: the working changes, or one commit's patch, drawn by Rune. The app
//! hands it a snapshot as JSON and hears back what the reader did, as JSON too: `files`, `open` and `discard`.
//!
//! [`read`] splits a patch into the blocks that can be discarded. The backend discards one by its place in the patch
//! (`crates/cascade-backend/src/local/patch.rs`), so both must split it the same way: they are held to one fixture.
use crate::sheet::*;
use rune::{Color, El, TextStyle, Tx, col, row, text};
use serde::Deserialize;
use serde_json::{Value, json};
use std::{collections::HashMap, rc::Rc, sync::Arc};

const MAX_FILES: usize = 500;
const MAX_UNTRACKED: usize = 200;
/// Changes with at most this many unchanged lines between them are one block.
const GAP: usize = 3;
/// What the untracked files go by among the diff's: no path has this character.
const UNTRACKED: &str = "\u{1}untracked";
const UNTRACKED_ROW: f32 = 20.;

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
struct Snapshot {
    diff: String,
    untracked: Vec<String>,
    revision: Option<String>,
    file_links: Option<bool>,
    labels: HashMap<String, String>,
}

#[derive(Clone, Copy, PartialEq, Debug)]
pub enum Status {
    Modified,
    Added,
    Deleted,
    Renamed,
    Copied,
}
impl Status {
    pub fn name(self) -> &'static str {
        match self {
            Self::Modified => "modified",
            Self::Added => "added",
            Self::Deleted => "deleted",
            Self::Renamed => "renamed",
            Self::Copied => "copied",
        }
    }
}
/// A changed or unchanged line, by its numbers; 0 on a side that does not have it.
#[derive(Clone, Copy, PartialEq, Debug)]
pub(crate) struct Line {
    kind: u8,
    old: usize,
    new: usize,
}
impl Line {
    fn side(self) -> DiffSide {
        if self.kind == b'-' { DiffSide::Original } else { DiffSide::Modified }
    }
    fn number(self) -> usize {
        if self.kind == b'-' { self.old } else { self.new }
    }
}
/// One run of changes that is discarded whole.
#[derive(Clone, PartialEq, Debug)]
struct Block {
    hunk: usize,
    block: usize,
    first: Line,
    last: Line,
    old: Option<(usize, usize)>,
    new: Option<(usize, usize)>,
}
impl Block {
    fn has(&self, side: DiffSide, line: usize) -> bool {
        (if side == DiffSide::Original { self.old } else { self.new }).is_some_and(|(first, last)| (first..=last).contains(&line))
    }
}
#[derive(Default)]
pub(crate) struct Parsed<'a> {
    pub old: String,
    pub new: String,
    pub status: Option<Status>,
    pub binary: bool,
    pub adds: usize,
    pub dels: usize,
    pub hunks: Vec<(&'a str, Vec<&'a str>, Vec<Line>)>,
    /// The file's mode before and after, where it changed.
    pub mode: Option<(String, String)>,
}

struct File {
    key: SharedString,
    path: String,
    old: String,
    status: Status,
    binary: bool,
    adds: usize,
    dels: usize,
    blocks: Vec<Block>,
    lines: DiffFile,
    unread: bool,
}
impl File {
    fn opens(&self) -> bool {
        self.status != Status::Deleted && !self.binary
    }
}

/// A snapshot read, on any thread.
pub struct Read {
    files: Vec<File>,
    at: HashMap<SharedString, usize>,
    more: usize,
    untracked: Vec<SharedString>,
    more_untracked: usize,
    revision: Option<String>,
    links: bool,
    labels: HashMap<String, String>,
}
impl Read {
    fn label(&self, name: &str) -> SharedString {
        self.labels.get(name).cloned().unwrap_or_default().into()
    }
    fn file(&self, key: &str) -> Option<(usize, &File)> {
        self.at.get(key).map(|ix| (*ix, &self.files[*ix]))
    }
    fn block(&self, at: &DiffLinePosition) -> Option<(usize, usize)> {
        let (ix, file) = self.file(at.path())?;
        file.blocks.iter().position(|b| b.has(at.side(), at.line())).map(|block| (ix, block))
    }
    fn told(&self) -> Value {
        json!({ "type": "files", "untracked": self.untracked, "files": self.files.iter().map(|f| json!({ "path": f.path, "status": f.status.name() })).collect::<Vec<_>>() })
    }
}

/// A path as a patch's header names it: git ends one that has a space with a tab, and quotes one with a byte outside ASCII, a
/// quote or a backslash as C does. Empty for the side that has no file.
fn clean(raw: &str) -> String {
    let raw = raw.strip_suffix('\t').unwrap_or(raw);
    let path = match raw.strip_prefix('"').and_then(|p| p.strip_suffix('"')) {
        Some(quoted) => unquote(quoted),
        None => raw.to_string(),
    };
    if path == "/dev/null" {
        return String::new();
    }
    path.strip_prefix("a/").or_else(|| path.strip_prefix("b/")).map(str::to_string).unwrap_or(path)
}
fn unquote(quoted: &str) -> String {
    let (mut out, mut rest) = (Vec::new(), quoted.as_bytes());
    while let [byte, tail @ ..] = rest {
        rest = tail;
        if *byte != b'\\' {
            out.push(*byte);
            continue;
        }
        if rest.len() >= 3 && rest[..3].iter().all(|d| (b'0'..=b'7').contains(d)) {
            out.push(rest[..3].iter().fold(0u8, |n, d| n.wrapping_mul(8).wrapping_add(d - b'0')));
            rest = &rest[3..];
        } else if let [escape, tail @ ..] = rest {
            rest = tail;
            out.push(match escape {
                b'a' => 7,
                b'b' => 8,
                b't' => b'\t',
                b'n' => b'\n',
                b'v' => 11,
                b'f' => 12,
                b'r' => b'\r',
                other => *other,
            });
        }
    }
    String::from_utf8_lossy(&out).into_owned()
}
/// The two paths of `diff --git a/X b/Y`: for a binary file, the only place they are. Nothing is quoted for a space, so the
/// two are told apart by being the same, as they are but for a rename, which names its paths again.
fn header_paths(line: &str) -> (String, String) {
    let cut = |at: usize| (clean(&line[..at]), clean(&line[at + 1..]));
    let cuts = || {
        line.match_indices(' ').map(|(at, _)| at).filter(|at| line[at + 1..].starts_with("b/") || line[at + 1..].starts_with("\"b/"))
    };
    cuts().map(cut).find(|(old, new)| old == new).or_else(|| cuts().next().map(cut)).unwrap_or_default()
}
fn hunk_starts(line: &str) -> Option<(usize, usize)> {
    let (old, rest) = line.strip_prefix("@@ -")?.split_once(" +")?;
    let (new, _) = rest.split_once(" @@")?;
    let start = |range: &str| range.split(',').next()?.parse().ok();
    Some((start(old)?, start(new)?))
}

pub(crate) fn parse(text: &str) -> Vec<Parsed<'_>> {
    let mut files: Vec<Parsed> = Vec::new();
    let (mut inside, mut old, mut new) = (false, 0, 0);
    // Not `lines`, which takes a CR off with the newline: it is the file's own.
    for line in text.split('\n') {
        if let Some(paths) = line.strip_prefix("diff --git ") {
            let (old, new) = header_paths(paths);
            files.push(Parsed { old, new, ..Default::default() });
            inside = false;
            continue;
        }
        let Some(file) = files.last_mut() else { continue };
        if inside {
            let (_, body, lines) = file.hunks.last_mut().unwrap();
            let kind = line.bytes().next();
            match kind {
                Some(b'+') => {
                    file.adds += 1;
                    lines.push(Line { kind: b'+', old: 0, new });
                    new += 1
                }
                Some(b'-') => {
                    file.dels += 1;
                    lines.push(Line { kind: b'-', old, new: 0 });
                    old += 1
                }
                Some(b' ') => {
                    lines.push(Line { kind: b' ', old, new });
                    old += 1;
                    new += 1
                }
                // "\ No newline at end of file", and a blank line that lost its space, or the patch's end.
                Some(b'\\') | None => {}
                _ => inside = false,
            }
            if inside {
                if kind.is_some() {
                    body.push(line)
                }
                continue;
            }
        }
        if let Some((from, to)) = hunk_starts(line) {
            (old, new, inside) = (from, to, true);
            file.hunks.push((line, Vec::new(), Vec::new()));
        } else if let Some(path) = line.strip_prefix("--- ") {
            let path = clean(path);
            if path.is_empty() { file.status = Some(Status::Added) } else { file.old = path }
        } else if let Some(path) = line.strip_prefix("+++ ") {
            let path = clean(path);
            if path.is_empty() { file.status = Some(Status::Deleted) } else { file.new = path }
        } else if let Some(path) = line.strip_prefix("rename from ") {
            file.old = clean_whole(path);
            file.status = Some(Status::Renamed)
        } else if let Some(path) = line.strip_prefix("rename to ") {
            file.new = clean_whole(path);
            file.status = Some(Status::Renamed)
        } else if let Some(path) = line.strip_prefix("copy from ") {
            file.old = clean_whole(path);
            file.status = Some(Status::Copied)
        } else if let Some(path) = line.strip_prefix("copy to ") {
            file.new = clean_whole(path);
            file.status = Some(Status::Copied)
        } else if let Some(mode) = line.strip_prefix("old mode ") {
            file.mode = Some((mode.into(), String::new()))
        } else if let Some(mode) = line.strip_prefix("new mode ") {
            if let Some(both) = &mut file.mode {
                both.1 = mode.into()
            }
        } else if line.starts_with("new file mode ") {
            file.status = Some(Status::Added)
        } else if line.starts_with("deleted file mode ") {
            file.status = Some(Status::Deleted)
        } else if line.starts_with("Binary files ") || line == "GIT binary patch" {
            file.binary = true
        }
    }
    files
}
/// A rename's path, which has no `a/` before it.
fn clean_whole(raw: &str) -> String {
    raw.strip_prefix('"').and_then(|p| p.strip_suffix('"')).map(unquote).unwrap_or_else(|| raw.to_string())
}

fn blocks(file: &Parsed) -> Vec<Block> {
    let mut all = Vec::new();
    for (hunk, (_, _, lines)) in file.hunks.iter().enumerate() {
        let mut runs: Vec<(usize, usize)> = Vec::new();
        for (ix, _) in lines.iter().enumerate().filter(|(_, line)| line.kind != b' ') {
            match runs.last_mut() {
                Some((_, last)) if ix - *last - 1 <= GAP => *last = ix,
                _ => runs.push((ix, ix)),
            }
        }
        for (block, (first, last)) in runs.into_iter().enumerate() {
            let range = |number: fn(&Line) -> usize| {
                let mut on = lines[first..=last].iter().map(number).filter(|n| *n > 0);
                on.next().map(|start| (start, on.last().unwrap_or(start)))
            };
            all.push(Block { hunk, block, first: lines[first], last: lines[last], old: range(|l| l.old), new: range(|l| l.new) });
        }
    }
    all
}

/// The block a line is in, as the backend names it to discard: the file's place in the patch, its hunk and its block. None for a
/// binary file or a line no block has.
pub(crate) fn block_at(patch: &str, path: &str, side: DiffSide, line: usize) -> Option<[usize; 3]> {
    let parsed = parse(patch);
    let ix = parsed.iter().position(|f| !f.binary && (if f.new.is_empty() { &f.old } else { &f.new }) == path)?;
    blocks(&parsed[ix]).into_iter().find(|b| b.has(side, line)).map(|b| [ix, b.hunk, b.block])
}

/// The kit's reading of a file, under a name of ours: git lists a file whose type changed twice, and the kit goes by the path.
pub(crate) fn lines_of(key: &str, file: Option<&Parsed>) -> Option<DiffFile> {
    let mut shown = DiffFile { path: key.into(), ..Default::default() };
    for (header, body, _) in file.into_iter().flat_map(|f| &f.hunks) {
        let (mut old, mut new) = hunk_starts(header)?;
        let mut lines: Vec<Code> = Vec::new();
        for line in body {
            let kind = *line.as_bytes().first()?;
            if kind == b'\\' {
                if let Some(last) = lines.last_mut() {
                    last.unended = true
                }
                continue;
            }
            let mut code = Code { old: 0, new: 0, text: line[1..].into(), unended: false, emphasis: None };
            if kind != b'+' {
                code.old = old;
                old += 1
            }
            if kind != b'-' {
                code.new = new;
                new += 1
            }
            lines.push(code)
        }
        crate::sheet::emphasize(&mut lines);
        shown.hunks.push((header.to_string(), lines));
    }
    Some(shown)
}

/// Reads what the app hands over; none when it is no snapshot.
pub fn read(snapshot: &[u8]) -> Option<Read> {
    let snapshot: Snapshot = serde_json::from_slice(snapshot).ok()?;
    let parsed = parse(&snapshot.diff);
    let more = parsed.len().saturating_sub(MAX_FILES);
    let mut seen: HashMap<String, usize> = HashMap::new();
    let mut files = Vec::new();
    for file in parsed.iter().take(MAX_FILES) {
        let path = if file.new.is_empty() { &file.old } else { &file.new }.clone();
        let nth = seen.entry(path.clone()).or_default();
        let key = if *nth == 0 { path.clone() } else { format!("\u{1}{nth}/{path}") };
        *nth += 1;
        let shown = !file.binary && !file.hunks.is_empty();
        let lines = if shown { lines_of(&key, Some(file)) } else { None };
        let unread = shown && lines.is_none();
        // A block goes by its lines' places, so where the displayed lines disagree nothing is offered to discard.
        let agreed = |lines: &DiffFile| {
            file.hunks
                .iter()
                .flat_map(|h| &h.2)
                .map(|l| (l.side(), l.number()))
                .eq(lines.source_lines().map(|(at, _)| (at.side(), at.line())))
        };
        let blocks = if lines.as_ref().is_some_and(agreed) { blocks(file) } else { Vec::new() };
        let Some(lines) = lines.or_else(|| lines_of(&key, None)) else { continue };
        files.push(File {
            key: key.into(),
            path,
            old: file.old.clone(),
            status: file.status.unwrap_or(Status::Modified),
            binary: file.binary,
            adds: file.adds,
            dels: file.dels,
            blocks,
            lines,
            unread,
        });
    }
    let more_untracked = snapshot.untracked.len().saturating_sub(MAX_UNTRACKED);
    Some(Read {
        at: files.iter().enumerate().map(|(ix, f)| (f.key.clone(), ix)).collect(),
        files,
        more,
        more_untracked,
        untracked: snapshot.untracked.into_iter().take(MAX_UNTRACKED).map(Into::into).collect(),
        revision: snapshot.revision.filter(|r| !r.is_empty()),
        links: snapshot.file_links != Some(false),
        labels: snapshot.labels,
    })
}

type Tell = Rc<dyn Fn(Value)>;
mod page;
pub use page::DiffPage;
#[cfg(test)]
mod tests {
    use super::*;
    use core::prelude::v1::test;
    const PATCH: &str = include_str!("../../cascade-backend/src/local/discard-blocks.patch");
    fn of(diff: &str) -> Read {
        read(json!({ "diff": diff, "untracked": ["Notes.md"], "revision": "r1" }).to_string().as_bytes()).unwrap()
    }
    fn hunk(path: &str, header: &str, lines: &[&str]) -> String {
        format!(
            "diff --git a/{path} b/{path}\nindex 1111111..2222222 100644\n--- a/{path}\n+++ b/{path}\n{header}\n{}\n",
            lines.join("\n")
        )
    }

    #[test]
    fn splits_a_patch_into_the_blocks_the_backend_discards() {
        let expected: Vec<Value> = serde_json::from_str(include_str!("../../cascade-backend/src/local/discard-blocks.json")).unwrap();
        let name = |l: Line| format!("{}{}", l.kind as char, l.number());
        let found: Vec<Value> = of(PATCH)
            .files
            .iter()
            .enumerate()
            .flat_map(|(ix, f)| {
                f.blocks
                    .iter()
                    .map(|b| json!({ "selection": [ix, b.hunk, b.block], "first": name(b.first), "last": name(b.last) }))
                    .collect::<Vec<_>>()
            })
            .collect();
        let expected: Vec<Value> =
            expected.iter().map(|e| json!({ "selection": e["selection"], "first": e["first"], "last": e["last"] })).collect();
        assert_eq!(found, expected);
    }
    #[test]
    fn a_line_names_the_block_the_backend_discards() {
        let expected: Vec<Value> = serde_json::from_str(include_str!("../../cascade-backend/src/local/discard-blocks.json")).unwrap();
        let read = of(PATCH);
        for e in &expected {
            let ix = e["selection"][0].as_u64().unwrap() as usize;
            let first = e["first"].as_str().unwrap();
            let side = if first.starts_with('-') { DiffSide::Original } else { DiffSide::Modified };
            let line: usize = first[1..].parse().unwrap();
            let at = block_at(PATCH, &read.files[ix].path, side, line).map(|s| json!(s));
            assert_eq!(at.as_ref(), Some(&e["selection"]), "{first}");
        }
        assert_eq!(block_at(PATCH, "App.swift", DiffSide::Modified, 1), None);
    }
    #[test]
    fn names_every_file_as_the_app_lists_it() {
        let told = of(PATCH).told();
        let all =
            |field: &str| told["files"].as_array().unwrap().iter().map(|f| f[field].as_str().unwrap().to_string()).collect::<Vec<_>>();
        assert_eq!(all("path"), ["App.swift", "fä.txt", "gone.py", "new name.ts", "new.rs", "pic.bin", "sql.txt", "tail.txt"]);
        assert_eq!(all("status"), ["modified", "modified", "deleted", "renamed", "added", "modified", "modified", "modified"]);
        assert_eq!(told["untracked"], json!(["Notes.md"]));
    }
    #[test]
    fn rune_draws_the_lines_that_were_read_in_gits_order() {
        let odd = [
            hunk(
                "above.js",
                "@@ -1,3 +1,4 @@",
                &[" const a = 1;", "-const total = sum(items);", "+log('start');", "+const total = sum(items, 0);", " done();"],
            ),
            hunk("blank.js", "@@ -1,7 +1,8 @@", &[" one", "-two", "+TWO", " three", " ", " ", " ", "+", " four"]),
            hunk("cr.txt", "@@ -1 +1 @@", &["-x", "+one\rdiff --git a/q b/q\u{2028}diff --git a/r b/r"]),
            // One that lost the blank line at its end.
            hunk("cut.txt", "@@ -1,3 +1,3 @@", &["-one", "+ONE", " two"]),
            // One whose blank line lost its space, as `diff.suppressBlankEmpty` has it.
            hunk("lost.txt", "@@ -1,4 +1,4 @@", &[" 1", "", "-3", "+3a", " 4"]),
        ]
        .concat();
        for patch in [PATCH, &odd] {
            let (parsed, read) = (parse(patch), of(patch));
            assert_eq!(parsed.len(), read.files.len());
            for (parsed, file) in parsed.iter().zip(&read.files) {
                assert!(!file.unread, "{}", file.path);
                if file.binary {
                    continue;
                }
                let ours: Vec<_> = parsed.hunks.iter().flat_map(|h| &h.2).map(|l| (l.side(), l.number())).collect();
                let kits: Vec<_> = file.lines.source_lines().map(|(at, _)| (at.side(), at.line())).collect();
                assert_eq!(ours, kits, "{}", file.path);
                assert!(!file.blocks.is_empty(), "{}", file.path);
            }
        }
    }
    #[test]
    fn a_block_is_found_from_each_of_its_lines_and_no_other() {
        let read = of(&hunk("a.txt", "@@ -1,9 +1,8 @@", &[" 1", "-2", " 3", "+3a", " 4", " 5", " 6", " 7", "-8", "-9"]));
        let at = |side, line| read.block(&DiffLinePosition::new("a.txt", side, line)).map(|(_, b)| b);
        use DiffSide::{Modified as New, Original as Old};
        assert_eq!(
            [at(Old, 1), at(Old, 2), at(Old, 3), at(New, 2), at(New, 3), at(New, 4)],
            [None, Some(0), Some(0), Some(0), Some(0), None]
        );
        assert_eq!([at(Old, 7), at(Old, 8), at(Old, 9), at(New, 7)], [None, Some(1), Some(1), None]);
    }
    #[test]
    fn a_file_listed_twice_goes_by_two_names_and_paths_with_spaces_or_quotes_are_read() {
        let twice = "diff --git a/link b/link\ndeleted file mode 100644\n--- a/link\n+++ /dev/null\n@@ -1 +0,0 @@\n-text\n\
                     diff --git a/link b/link\nnew file mode 120000\n--- /dev/null\n+++ b/link\n@@ -0,0 +1 @@\n+target\n\\ No newline at end of file\n";
        let read = of(twice);
        assert_eq!(
            read.files.iter().map(|f| (f.path.as_str(), f.status)).collect::<Vec<_>>(),
            [("link", Status::Deleted), ("link", Status::Added)]
        );
        assert_eq!(read.at.len(), 2);
        let paths = of(
            "diff --git a/x b/y.png b/x b/y.png\nBinary files a/x b/y.png and b/x b/y.png differ\ndiff --git \"a/a\\\"b.png\" \"b/a\\\"b.png\"\nBinary files differ\n",
        );
        assert_eq!(paths.files.iter().map(|f| f.path.as_str()).collect::<Vec<_>>(), ["x b/y.png", "a\"b.png"]);
        assert!(paths.files.iter().all(|f| f.binary && f.key.as_ref() == f.lines.path().as_ref()));
        assert!(super::read(b"nonsense").is_none());
    }
}
