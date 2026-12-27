//! The Changes diff: the working changes, or one commit's patch, drawn by the kit's own diff (`component/src/diff`). The app
//! hands it a snapshot as JSON and hears back what the reader did, as JSON too: `files`, `open` and `discard`.
//!
//! [`read`] splits a patch into the blocks that can be discarded. The backend discards one by its place in the patch
//! (`crates/cascade-backend/src/local/patch.rs`), so both must split it the same way: they are held to one fixture.
use crate::{MONO, Palette, file_icon, icon, paint};
use gpui_kit::component::diff::*;
use gpui_kit::prelude::FluentBuilder;
use gpui_kit::*;
use serde::Deserialize;
use serde_json::{Value, json};
use std::{collections::HashMap, fmt::Write, rc::Rc, sync::Arc};

const MAX_FILES: usize = 500;
const MAX_UNTRACKED: usize = 200;
/// Changes with at most this many unchanged lines between them are one block.
const GAP: usize = 3;
/// What the untracked files go by among the diff's: no path has this character.
const UNTRACKED: &str = "\u{1}untracked";
const UNTRACKED_ROW: f32 = 20.;
/// The type of what is not code.
const UI: &str = ".SystemUIFont";

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
struct Snapshot { diff: String, untracked: Vec<String>, revision: Option<String>, file_links: Option<bool>, labels: HashMap<String, String> }

#[derive(Clone, Copy, PartialEq, Debug)]
pub enum Status { Modified, Added, Deleted, Renamed, Copied }
impl Status {
    pub fn name(self) -> &'static str { match self { Self::Modified => "modified", Self::Added => "added", Self::Deleted => "deleted", Self::Renamed => "renamed", Self::Copied => "copied" } }
}
/// A changed or unchanged line, by its numbers; 0 on a side that does not have it.
#[derive(Clone, Copy, PartialEq, Debug)]
pub(crate) struct Line { kind: u8, old: usize, new: usize }
impl Line {
    fn side(self) -> DiffSide { if self.kind == b'-' { DiffSide::Original } else { DiffSide::Modified } }
    fn number(self) -> usize { if self.kind == b'-' { self.old } else { self.new } }
}
/// One run of changes that is discarded whole.
#[derive(Clone, PartialEq, Debug)]
struct Block { hunk: usize, block: usize, first: Line, last: Line, old: Option<(usize, usize)>, new: Option<(usize, usize)> }
impl Block {
    fn has(&self, side: DiffSide, line: usize) -> bool {
        (if side == DiffSide::Original { self.old } else { self.new }).is_some_and(|(first, last)| (first..=last).contains(&line))
    }
}
#[derive(Default)]
pub(crate) struct Parsed<'a> {
    pub old: String, pub new: String, pub status: Option<Status>, pub binary: bool, pub adds: usize, pub dels: usize, pub hunks: Vec<(&'a str, Vec<&'a str>, Vec<Line>)>,
    /// The file's mode before and after, where it changed.
    pub mode: Option<(String, String)>,
}

struct File { key: SharedString, path: String, old: String, status: Status, binary: bool, adds: usize, dels: usize, blocks: Vec<Block>, lines: DiffFile, unread: bool }
impl File {
    fn opens(&self) -> bool { self.status != Status::Deleted && !self.binary }
}

/// A snapshot read, on any thread.
pub struct Read { files: Vec<File>, at: HashMap<SharedString, usize>, more: usize, untracked: Vec<SharedString>, more_untracked: usize, revision: Option<String>, links: bool, labels: HashMap<String, String> }
impl Read {
    fn label(&self, name: &str) -> SharedString { self.labels.get(name).cloned().unwrap_or_default().into() }
    fn file(&self, key: &str) -> Option<(usize, &File)> { self.at.get(key).map(|ix| (*ix, &self.files[*ix])) }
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
    if path == "/dev/null" { return String::new() }
    path.strip_prefix("a/").or_else(|| path.strip_prefix("b/")).map(str::to_string).unwrap_or(path)
}
fn unquote(quoted: &str) -> String {
    let (mut out, mut rest) = (Vec::new(), quoted.as_bytes());
    while let [byte, tail @ ..] = rest {
        rest = tail;
        if *byte != b'\\' { out.push(*byte); continue }
        if rest.len() >= 3 && rest[..3].iter().all(|d| (b'0'..=b'7').contains(d)) {
            out.push(rest[..3].iter().fold(0u8, |n, d| n.wrapping_mul(8).wrapping_add(d - b'0')));
            rest = &rest[3..];
        } else if let [escape, tail @ ..] = rest {
            rest = tail;
            out.push(match escape { b'a' => 7, b'b' => 8, b't' => b'\t', b'n' => b'\n', b'v' => 11, b'f' => 12, b'r' => b'\r', other => *other });
        }
    }
    String::from_utf8_lossy(&out).into_owned()
}
/// The two paths of `diff --git a/X b/Y`: for a binary file, the only place they are. Nothing is quoted for a space, so the
/// two are told apart by being the same, as they are but for a rename, which names its paths again.
fn header_paths(line: &str) -> (String, String) {
    let cut = |at: usize| (clean(&line[..at]), clean(&line[at + 1..]));
    let cuts = || line.match_indices(' ').map(|(at, _)| at).filter(|at| line[at + 1..].starts_with("b/") || line[at + 1..].starts_with("\"b/"));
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
            continue
        }
        let Some(file) = files.last_mut() else { continue };
        if inside {
            let (_, body, lines) = file.hunks.last_mut().unwrap();
            let kind = line.bytes().next();
            match kind {
                Some(b'+') => { file.adds += 1; lines.push(Line { kind: b'+', old: 0, new }); new += 1 }
                Some(b'-') => { file.dels += 1; lines.push(Line { kind: b'-', old, new: 0 }); old += 1 }
                Some(b' ') => { lines.push(Line { kind: b' ', old, new }); old += 1; new += 1 }
                // "\ No newline at end of file", and a blank line that lost its space, or the patch's end.
                Some(b'\\') | None => {}
                _ => inside = false,
            }
            if inside {
                if kind.is_some() { body.push(line) }
                continue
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
        } else if let Some(path) = line.strip_prefix("rename from ") { file.old = clean_whole(path); file.status = Some(Status::Renamed) }
        else if let Some(path) = line.strip_prefix("rename to ") { file.new = clean_whole(path); file.status = Some(Status::Renamed) }
        else if let Some(path) = line.strip_prefix("copy from ") { file.old = clean_whole(path); file.status = Some(Status::Copied) }
        else if let Some(path) = line.strip_prefix("copy to ") { file.new = clean_whole(path); file.status = Some(Status::Copied) }
        else if let Some(mode) = line.strip_prefix("old mode ") { file.mode = Some((mode.into(), String::new())) }
        else if let Some(mode) = line.strip_prefix("new mode ") { if let Some(both) = &mut file.mode { both.1 = mode.into() } }
        else if line.starts_with("new file mode ") { file.status = Some(Status::Added) }
        else if line.starts_with("deleted file mode ") { file.status = Some(Status::Deleted) }
        else if line.starts_with("Binary files ") || line == "GIT binary patch" { file.binary = true }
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

/// The kit's reading of a file, under a name of ours: git lists a file whose type changed twice, and the kit goes by the path.
pub(crate) fn lines_of(key: &str, file: Option<&Parsed>) -> Option<DiffFile> {
    let mut quoted = String::new();
    for c in key.chars() {
        match c { '"' | '\\' => { quoted.push('\\'); quoted.push(c) } c if c.is_ascii_control() => _ = write!(quoted, "\\{:03o}", c as u32), c => quoted.push(c) }
    }
    let mut patch = format!("diff --git \"a/{quoted}\" \"b/{quoted}\"\n");
    if let Some(file) = file {
        _ = writeln!(patch, "--- \"a/{quoted}\"\n+++ \"b/{quoted}\"");
        for (header, body, _) in &file.hunks {
            for line in std::iter::once(header).chain(body) { patch.push_str(line); patch.push('\n') }
        }
    }
    // A patch that lost the blank lines at its end is still drawn.
    let mut read = DiffFile::parse_with(&patch, DiffParseOptions::new().truncated_hunks(true)).ok()?;
    if read.len() == 1 { read.pop() } else { None }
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
        // A block goes by its lines' places, so where the kit counts them otherwise nothing is offered to discard.
        let agreed = |lines: &DiffFile| file.hunks.iter().flat_map(|h| &h.2).map(|l| (l.side(), l.number())).eq(lines.source_lines().map(|(at, _)| (at.side(), at.line())));
        let blocks = if lines.as_ref().is_some_and(agreed) { blocks(file) } else { Vec::new() };
        let Some(lines) = lines.or_else(|| lines_of(&key, None)) else { continue };
        files.push(File { key: key.into(), path, old: file.old.clone(), status: file.status.unwrap_or(Status::Modified), binary: file.binary, adds: file.adds, dels: file.dels, blocks, lines, unread });
    }
    let more_untracked = snapshot.untracked.len().saturating_sub(MAX_UNTRACKED);
    Some(Read {
        at: files.iter().enumerate().map(|(ix, f)| (f.key.clone(), ix)).collect(),
        files, more, more_untracked,
        untracked: snapshot.untracked.into_iter().take(MAX_UNTRACKED).map(Into::into).collect(),
        revision: snapshot.revision.filter(|r| !r.is_empty()), links: snapshot.file_links != Some(false), labels: snapshot.labels,
    })
}

type Tell = Rc<dyn Fn(Value)>;
/// The diff on screen.
pub struct DiffPage { state: Entity<DiffState>, read: Option<Arc<Read>>, palette: Palette, family: SharedString, size: f32, over: Option<(usize, usize)>, tell: Tell }

impl DiffPage {
    pub fn new(palette: Palette, tell: impl Fn(Value) + 'static, cx: &mut Context<Self>) -> Self {
        paint(&palette, cx);
        let state = cx.new(|cx| DiffState::new([], cx).with_inline_unit(Some(DiffInlineUnit::Word)));
        Self { state, read: None, palette, family: MONO.into(), size: 12., over: None, tell: Rc::new(tell) }
    }
    /// Its colours and its code's font; an empty family is the usual one.
    pub fn look(&mut self, palette: Palette, family: &str, size: f32, cx: &mut Context<Self>) {
        paint(&palette, cx);
        self.palette = palette;
        self.family = if family.is_empty() { MONO.into() } else { family.to_string().into() };
        self.size = size.clamp(9., 24.);
        cx.notify();
    }
    /// The working changes read again keep their place and what is folded; a commit's patch starts from its top, all open.
    pub fn show(&mut self, read: Read, cx: &mut Context<Self>) {
        let same = self.read.as_ref().is_some_and(|before| before.revision.is_some() && read.revision.is_some());
        let mut files: Vec<DiffFile> = read.files.iter().map(|f| f.lines.clone()).collect();
        if !read.untracked.is_empty() { files.extend(lines_of(UNTRACKED, None)) }
        self.state.update(cx, |state, cx| {
            if same { state.refresh_files(files, cx) } else {
                state.set_all_files_collapsed(false, cx);
                state.set_files(files, cx);
            }
        });
        self.over = None;
        let told = read.told();
        self.read = Some(Arc::new(read));
        (self.tell)(told);
        cx.notify();
    }
    /// Goes to a file, by its place among the diff's or the untracked ones, and opens it if it is folded.
    pub fn reveal(&mut self, untracked: bool, index: usize, cx: &mut Context<Self>) {
        let Some(read) = self.read.clone() else { return };
        let key: SharedString = if untracked { UNTRACKED.into() } else { match read.files.get(index) { Some(f) => f.key.clone(), None => return } };
        self.state.update(cx, |state, cx| {
            state.set_file_collapsed(&key, false, cx);
            if untracked { state.scroll_to_notice(&key, px(UNTRACKED_ROW * index as f32), cx) } else { state.scroll_to_file(&key, cx) }
        });
    }
    fn hover(&mut self, over: Option<(usize, usize)>, cx: &mut Context<Self>) {
        if self.over != over { self.over = over; cx.notify() }
    }

    fn header(read: &Read, p: Palette, state: &Entity<DiffState>, tell: &Tell, file: &DiffFile) -> AnyElement {
        let small = |text: SharedString, color: Hsla| div().text_size(px(12.)).text_color(color).child(text);
        let fold = {
            let (state, key) = (state.clone(), file.path().clone());
            move |_: &ClickEvent, _: &mut Window, cx: &mut App| state.update(cx, |state, cx| {
                if let Some(ix) = state.files().iter().position(|f| *f.path() == key) { state.toggle_file_collapsed(ix, cx) }
            })
        };
        let row = div().id("head").font_family(UI).flex().items_center().gap(px(8.)).w_full().min_w_0().h(px(26.)).cursor_pointer().on_click(fold);
        let Some((_, shown)) = read.file(file.path()) else {
            return row.child(small(read.label("untracked"), p.fg).font_weight(FontWeight::MEDIUM)).into_any_element()
        };
        let split = |path: &str| path.rsplit_once('/').map_or((String::new(), path.to_string()), |(folder, name)| (folder.to_string(), name.to_string()));
        let (folder, name) = split(&shown.path);
        let renamed = shown.status == Status::Renamed && shown.old != shown.path;
        let open = (read.links && shown.opens()).then(|| {
            let (tell, path) = (tell.clone(), shown.path.clone());
            small(read.label("openFile"), p.muted).id("open").flex_shrink_0().px(px(6.)).rounded(px(5.)).hover(move |s| s.text_color(p.fg).bg(p.hover))
                .on_click(move |_, _, cx| { cx.stop_propagation(); tell(json!({ "type": "open", "path": path, "line": 1 })) })
        });
        row.child(icon(file_icon(&shown.path), px(14.), p.fg.opacity(0.75)))
            .child(div().flex().flex_1().items_baseline().gap(px(6.)).min_w_0().overflow_hidden()
                .when(renamed, |d| d.child(small(split(&shown.old).1.into(), p.muted).flex_shrink_0().line_through()).child(small("→".into(), p.muted).flex_shrink_0()))
                .child(small(name.into(), p.fg).font_weight(FontWeight::MEDIUM).flex_shrink_0())
                .child(small(folder.into(), p.muted).min_w_0().truncate()))
            .when(shown.adds > 0, |d| d.child(small(format!("+{}", shown.adds).into(), p.success).flex_shrink_0()))
            .when(shown.dels > 0, |d| d.child(small(format!("-{}", shown.dels).into(), p.destructive).flex_shrink_0()))
            .children(open)
            .into_any_element()
    }
    /// What stands under the header of a file without lines, and the untracked files.
    fn below(read: &Read, p: Palette, family: SharedString, tell: &Tell, file: &DiffFile) -> AnyElement {
        let note = |text: SharedString| div().font_family(UI).px(px(12.)).py(px(8.)).text_size(px(12.)).text_color(p.muted).child(text);
        if let Some((_, shown)) = read.file(file.path()) {
            return if shown.binary { note(read.label("binary")).into_any_element() } else if shown.unread { note(read.label("large")).into_any_element() } else { div().into_any_element() }
        }
        div().flex().flex_col().w_full().children(read.untracked.iter().enumerate().map(|(ix, path)| {
            let (tell, at) = (tell.clone(), path.clone());
            div().id(ix).h(px(UNTRACKED_ROW)).pl(px(28.)).pr(px(12.)).font_family(family.clone()).text_size(px(12.)).line_height(px(UNTRACKED_ROW)).text_color(p.success)
                .child(div().truncate().child(path.clone()))
                .when(read.links, |d| d.cursor_pointer().hover(|s| s.underline()).on_click(move |_, _, _| tell(json!({ "type": "open", "path": at, "line": 1 }))))
        })).when(read.more_untracked > 0, |d| d.child(note(format!("{}: {}", read.label("moreUntracked"), read.more_untracked).into()))).into_any_element()
    }
}

impl Render for DiffPage {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        // What the kit measures in rems, the numbers' column with it, whatever size the chats have.
        window.set_rem_size(px(16.));
        let p = self.palette;
        let page = div().id("changes").size_full().flex().flex_col().bg(p.surface).text_color(p.fg);
        let Some(read) = self.read.clone() else { return page };
        if read.files.is_empty() && read.untracked.is_empty() {
            let empty = read.label(if read.revision.is_some() { "empty" } else { "emptyCommit" });
            return page.items_center().justify_center().child(div().text_size(px(13.)).text_color(p.muted).child(empty))
        }
        let discards = read.revision.is_some();
        let over = self.over.filter(|_| discards).and_then(|(file, block)| { let f = read.files.get(file)?; Some((f.key.clone(), f.blocks.get(block)?.clone(), file)) });
        let marked: Vec<_> = over.iter().flat_map(|(key, block, _)| [(DiffSide::Original, block.old), (DiffSide::Modified, block.new)].into_iter()
            .filter_map(|(side, lines)| lines.map(|(first, last)| DiffDecoration::new(DiffLineRange::new(key.clone(), side, first, last)).with_background(p.fg.opacity(0.06))))).collect();
        let (state, tell, weak) = (self.state.clone(), self.tell.clone(), cx.entity().downgrade());
        let diff = Diff::new(&self.state).soft_wrap(true).hunk_separator(DiffHunkSeparator::LineInfo).change_indicator(DiffChangeIndicator::Bars)
            .decorations(marked)
            .render_header({ let (read, tell) = (read.clone(), tell.clone()); move |file, _, _| Self::header(&read, p, &state, &tell, file) })
            .notice({ let (read, tell, family) = (read.clone(), tell.clone(), self.family.clone()); move |file, _, _| Some(Self::below(&read, p, family.clone(), &tell, file)) })
            .on_line_number_click({ let (read, tell) = (read.clone(), tell.clone()); move |at, _, _, _| {
                let Some((_, file)) = read.file(at.path()) else { return };
                if read.links && at.side() == DiffSide::Modified && file.opens() { tell(json!({ "type": "open", "path": file.path, "line": at.line() })) }
            } })
            // Told of a line left after the one come to: a block is left for another, or with the whole page.
            .on_line_hover({ let read = read.clone(); move |at, _, cx| if let Some(at) = at { let over = read.block(at); _ = weak.update(cx, |page, cx| page.hover(over, cx)) } })
            .render_line_overlay({ let read = read.clone(); move |at, _, _| {
                let (key, block, file) = over.as_ref()?;
                if key != at.path() || block.first.side() != at.side() || block.first.number() != at.line() { return None }
                let (tell, revision, selection) = (tell.clone(), read.revision.clone(), [*file, block.hunk, block.block]);
                Some(div().id("discard").absolute().top_0().right(px(12.)).h_full().max_h(px(22.)).px(px(10.)).flex().items_center().rounded(px(5.)).border_1().border_color(p.line).bg(p.surface)
                    .font_family(UI).text_size(px(11.)).font_weight(FontWeight::MEDIUM).text_color(p.destructive).cursor_pointer()
                    .hover(move |s| s.bg(p.surface.blend(p.destructive.opacity(0.1)))).child(read.label("discard"))
                    .on_mouse_down(MouseButton::Left, |_, _, cx| cx.stop_propagation())
                    .on_click(move |_, _, cx| { cx.stop_propagation(); tell(json!({ "type": "discard", "selection": selection, "revision": revision })) }))
            } })
            .border_0().size_full().bg(p.surface).font_family(self.family.clone()).text_size(px(self.size));
        page.on_hover(cx.listener(|page, over: &bool, _, cx| if !over { page.hover(None, cx) }))
            .child(div().flex_1().min_h_0().w_full().relative().child(div().absolute().inset_0().child(diff)))
            .when(read.more > 0, |d| d.child(div().flex_shrink_0().px(px(12.)).py(px(6.)).border_t_1().border_color(p.border).text_size(px(12.)).text_color(p.muted)
                .child(format!("{}: {}", read.label("moreFiles"), read.more))))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use core::prelude::v1::test;
    const PATCH: &str = include_str!("../../cascade-backend/src/local/discard-blocks.patch");
    fn of(diff: &str) -> Read { read(json!({ "diff": diff, "untracked": ["Notes.md"], "revision": "r1" }).to_string().as_bytes()).unwrap() }
    fn hunk(path: &str, header: &str, lines: &[&str]) -> String {
        format!("diff --git a/{path} b/{path}\nindex 1111111..2222222 100644\n--- a/{path}\n+++ b/{path}\n{header}\n{}\n", lines.join("\n"))
    }

    #[gpui::test]
    fn it_is_laid_out_the_same_whatever_size_the_chats_have(cx: &mut gpui::TestAppContext) {
        use gpui::{VisualTestContext, point, size};
        cx.update(gpui_kit::component::init);
        let mut widths = Vec::new();
        for body in [14., 16., 22.] {
            cx.update(|cx| crate::install(&Palette::new(false), &crate::Metrics::MAC.at(body), cx));
            let told: Rc<std::cell::RefCell<Vec<Value>>> = Default::default();
            let hear = told.clone();
            let mut page = None;
            let (_, cx) = cx.add_window_view(|window, cx| {
                let diff = cx.new(|cx| DiffPage::new(Palette::new(false), move |said| hear.borrow_mut().push(said), cx));
                page = Some(diff.clone());
                gpui_kit::component::Root::new(diff, window, cx)
            });
            // SAFETY: the context is leaked by `add_window_view`, and lives as long as the test.
            let cx = unsafe { &mut *(cx as *mut VisualTestContext) };
            cx.simulate_resize(size(px(600.), px(500.)));
            let read = of(&hunk("a.txt", "@@ -1,3 +1,3 @@", &[" 1", "-2", "+two", " 3"]));
            page.unwrap().update(cx, |page, cx| page.show(Read { links: true, ..read }, cx));
            // How far the number of the line put in takes a click, from the left.
            let mut last = 0;
            for x in 0..90 {
                for _ in 0..2 { cx.run_until_parked(); cx.update(|window, cx| { let drawn = window.draw(cx); drawn.clear(cx) }) }
                told.borrow_mut().clear();
                cx.simulate_click(point(px(x as f32), px(82.)), gpui::Modifiers::default());
                if told.borrow().iter().any(|t| t["type"] == "open") { last = x }
            }
            widths.push(last);
        }
        assert!(widths[0] >= 50 && widths.iter().all(|w| *w == widths[0]), "{widths:?}");
    }
    #[test]
    fn splits_a_patch_into_the_blocks_the_backend_discards() {
        let expected: Vec<Value> = serde_json::from_str(include_str!("../../cascade-backend/src/local/discard-blocks.json")).unwrap();
        let name = |l: Line| format!("{}{}", l.kind as char, l.number());
        let found: Vec<Value> = of(PATCH).files.iter().enumerate().flat_map(|(ix, f)| f.blocks.iter()
            .map(|b| json!({ "selection": [ix, b.hunk, b.block], "first": name(b.first), "last": name(b.last) })).collect::<Vec<_>>()).collect();
        let expected: Vec<Value> = expected.iter().map(|e| json!({ "selection": e["selection"], "first": e["first"], "last": e["last"] })).collect();
        assert_eq!(found, expected);
    }
    #[test]
    fn names_every_file_as_the_app_lists_it() {
        let told = of(PATCH).told();
        let all = |field: &str| told["files"].as_array().unwrap().iter().map(|f| f[field].as_str().unwrap().to_string()).collect::<Vec<_>>();
        assert_eq!(all("path"), ["App.swift", "fä.txt", "gone.py", "new name.ts", "new.rs", "pic.bin", "sql.txt", "tail.txt"]);
        assert_eq!(all("status"), ["modified", "modified", "deleted", "renamed", "added", "modified", "modified", "modified"]);
        assert_eq!(told["untracked"], json!(["Notes.md"]));
    }
    #[test]
    fn the_kit_draws_the_lines_that_were_read_in_gits_order() {
        let odd = [
            hunk("above.js", "@@ -1,3 +1,4 @@", &[" const a = 1;", "-const total = sum(items);", "+log('start');", "+const total = sum(items, 0);", " done();"]),
            hunk("blank.js", "@@ -1,7 +1,8 @@", &[" one", "-two", "+TWO", " three", " ", " ", " ", "+", " four"]),
            hunk("cr.txt", "@@ -1 +1 @@", &["-x", "+one\rdiff --git a/q b/q\u{2028}diff --git a/r b/r"]),
            // One that lost the blank line at its end.
            hunk("cut.txt", "@@ -1,3 +1,3 @@", &["-one", "+ONE", " two"]),
            // One whose blank line lost its space, as `diff.suppressBlankEmpty` has it.
            hunk("lost.txt", "@@ -1,4 +1,4 @@", &[" 1", "", "-3", "+3a", " 4"]),
        ].concat();
        for patch in [PATCH, &odd] {
            let (parsed, read) = (parse(patch), of(patch));
            assert_eq!(parsed.len(), read.files.len());
            for (parsed, file) in parsed.iter().zip(&read.files) {
                assert!(!file.unread, "{}", file.path);
                if file.binary { continue }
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
        assert_eq!([at(Old, 1), at(Old, 2), at(Old, 3), at(New, 2), at(New, 3), at(New, 4)], [None, Some(0), Some(0), Some(0), Some(0), None]);
        assert_eq!([at(Old, 7), at(Old, 8), at(Old, 9), at(New, 7)], [None, Some(1), Some(1), None]);
    }
    #[test]
    fn a_file_listed_twice_goes_by_two_names_and_paths_with_spaces_or_quotes_are_read() {
        let twice = "diff --git a/link b/link\ndeleted file mode 100644\n--- a/link\n+++ /dev/null\n@@ -1 +0,0 @@\n-text\n\
                     diff --git a/link b/link\nnew file mode 120000\n--- /dev/null\n+++ b/link\n@@ -0,0 +1 @@\n+target\n\\ No newline at end of file\n";
        let read = of(twice);
        assert_eq!(read.files.iter().map(|f| (f.path.as_str(), f.status)).collect::<Vec<_>>(), [("link", Status::Deleted), ("link", Status::Added)]);
        assert_eq!(read.at.len(), 2);
        let paths = of("diff --git a/x b/y.png b/x b/y.png\nBinary files a/x b/y.png and b/x b/y.png differ\ndiff --git \"a/a\\\"b.png\" \"b/a\\\"b.png\"\nBinary files differ\n");
        assert_eq!(paths.files.iter().map(|f| f.path.as_str()).collect::<Vec<_>>(), ["x b/y.png", "a\"b.png"]);
        assert!(paths.files.iter().all(|f| f.binary && f.key.as_ref() == f.lines.path().as_ref()));
        assert!(super::read(b"nonsense").is_none());
    }
}
