//! A file as the Mac's pane edits it: Rune Kit's code editor with the app's colours and font. The app has the keyboard, the
//! clipboard, the find bar and the file itself (`macos/Scenes/Documents/EditorPage.swift`); this has the text, its undo
//! history and what was last saved.
use crate::changes::{self, Change};
use crate::native::Page;
use rune::{Color, Cx, El, Family, Key, KeyEvent, Mods, Runtime, SelectionStyle, TextEdit, TextHighlight, TextStyle, Tx, col};
use rune_kit::{CodeEditor, CodeLayoutHandle, GutterEvent, GutterLineFill, GutterPhase, IndentStyle, Kit, syntax::{Syntax, SyntaxTheme, lang_for_path}};
use std::{ops::Range, rc::Rc};

/// More matches than this are not marked: each costs a little to draw, and nobody reads them all.
const MARKS: usize = 2_000;

/// The colours of the theme chosen, as 0xRRGGBB, and the code font. No family is the system's monospaced one.
#[derive(Clone, Debug, PartialEq, serde::Deserialize)]
pub struct Look {
    pub dark: bool,
    pub family: String,
    pub size: f32,
    pub background: u32,
    pub text: u32,
    pub selection: u32,
    pub keyword: u32,
    pub string: u32,
    pub comment: u32,
    pub number: u32,
    pub function: u32,
    #[serde(rename = "type")]
    pub kind: u32,
    /// The gutter's marks of lines added, changed and taken out: the app's success, accent and danger.
    #[serde(default = "Look::added")]
    pub added: u32,
    #[serde(default = "Look::changed")]
    pub changed: u32,
    #[serde(default = "Look::removed")]
    pub removed: u32,
}
impl Default for Look {
    fn default() -> Self {
        let ink = 0x16181d;
        Self {
            dark: false, family: String::new(), size: 12., background: 0xffffff, text: ink, selection: 0xc9dcff,
            keyword: ink, string: ink, comment: 0x808080, number: ink, function: ink, kind: ink,
            added: Self::added(), changed: Self::changed(), removed: Self::removed(),
        }
    }
}
impl Look {
    fn added() -> u32 { 0x16a34a }
    fn changed() -> u32 { 0x2563eb }
    fn removed() -> u32 { 0xdc2626 }
    fn style(&self) -> TextStyle {
        let size = self.size.clamp(9., 24.);
        let mut style = TextStyle::new(size, 400.).lh((size * 1.4).round());
        style.family = if self.family.is_empty() { Family::SystemMono } else { Family::intern(&self.family) };
        style
    }
    fn kit(&self) -> Kit {
        let mut kit = Kit::neutral(self.dark);
        let c = &mut kit.c;
        c.bg_base = Color::srgb(self.background);
        // The line numbers stand on the same paper.
        c.layer_01 = c.bg_base;
        c.border_muted = Color::TRANSPARENT;
        c.text_base = Color::srgb(self.text);
        c.text_strong = c.text_base;
        c.text_muted = Color::srgb(self.comment);
        c.text_faint = c.text_muted.alpha(0.75);
        kit
    }
    fn syntax(&self) -> SyntaxTheme {
        let c = Color::srgb;
        [
            (Syntax::Keyword, self.keyword), (Syntax::Attribute, self.keyword), (Syntax::Heading, self.keyword), (Syntax::Deleted, self.keyword),
            (Syntax::String, self.string), (Syntax::Regex, self.string), (Syntax::Inserted, self.string),
            (Syntax::Number, self.number), (Syntax::Comment, self.comment),
            (Syntax::Function, self.function), (Syntax::Link, self.function), (Syntax::Type, self.kind),
            (Syntax::Property, self.text), (Syntax::Punctuation, self.text), (Syntax::Parameter, self.text),
            (Syntax::Operator, self.text), (Syntax::Variable, self.text),
        ]
        .into_iter()
        .fold(SyntaxTheme::neutral(self.dark), |theme, (kind, color)| theme.with(kind, c(color)))
    }
}
pub struct Editor {
    edit: TextEdit,
    /// The text on disk, as loaded and as each save wrote it, and what was last handed out to be saved.
    saved: String,
    submitted: Option<(u64, String)>,
    /// Its lines end in CR LF, all of them: they are edited as LF and written back as they were.
    crlf: bool,
    language: Option<&'static str>,
    indent: IndentStyle,
    read_only: bool,
    frozen: bool,
    look: Look,
    kit: Kit,
    syntax: SyntaxTheme,
    size: (f32, f32),
    layout: CodeLayoutHandle,
    marks: Vec<Range<usize>>,
    /// Text to bring into sight once it is laid out; `true` puts it in the middle though it is in sight already.
    reveal: Option<(usize, bool)>,
    focus: Option<bool>,
    tell: Rc<dyn Fn()>,
    /// The file as committed, when its part of the working changes could be undone on the saved text; nil marks nothing.
    base: Option<String>,
    /// Where the text differs from it, marked in the gutter.
    changes: Vec<Change>,
    /// What it says of its changes, as JSON: how many there are, and the one a click in the gutter asked about.
    say: Rc<dyn Fn(&str)>,
}
impl Editor {
    /// `tell` is called whenever the text may have changed.
    pub fn new(text: &str, path: &str, read_only: bool, look: Look, tell: impl Fn() + 'static) -> Self {
        let ends = text.matches('\n').count();
        let crlf = ends > 0 && text.matches("\r\n").count() == ends && text.matches('\r').count() == ends;
        let text = if crlf { text.replace("\r\n", "\n") } else { text.into() };
        let mut edit = TextEdit::new(text.clone());
        edit.set_caret(0);
        Self {
            language: lang_for_path(path),
            indent: indent(&text),
            kit: look.kit(),
            syntax: look.syntax(),
            edit, saved: text, submitted: None, crlf, read_only, look,
            frozen: false,
            size: (0., 0.),
            layout: CodeLayoutHandle::new(),
            marks: vec![],
            reveal: None,
            focus: None,
            tell: Rc::new(tell),
            base: None,
            changes: vec![],
            say: Rc::new(|_| {}),
        }
    }
    /// Where what it says of its changes goes.
    pub fn saying(mut self, say: impl Fn(&str) + 'static) -> Self { self.say = Rc::new(say); self }

    /// Compares the text with the file as committed: the saved text with `patch` undone, the file's part of the working changes; no
    /// patch is no change, and `untracked` a file new to git. A patch that does not fit the saved text keeps the last comparison.
    pub fn compare(&mut self, patch: &str, untracked: bool) {
        let base = if untracked { Some(String::new()) } else if patch.trim().is_empty() { Some(self.saved.clone()) } else { changes::base(&self.saved, patch) };
        if base.is_none() && self.base.is_some() { return }
        self.base = base;
        self.recount(true);
    }
    pub fn changes(&self) -> &[Change] { &self.changes }
    fn recount(&mut self, tell: bool) {
        let before = self.changes.len();
        self.changes = self.base.as_deref().map_or(vec![], |base| changes::changes(base, &self.edit.text));
        if tell || self.changes.len() != before {
            (self.say)(&serde_json::json!({"type": "count", "count": self.changes.len()}).to_string())
        }
    }
    /// The caret to the next change after its line, or the one before; round past the last. Its place among them, from 1.
    pub fn step(&mut self, forward: bool) -> usize {
        if self.changes.is_empty() { return 0 }
        let line = self.edit.text[..self.edit.focus].matches('\n').count();
        let index = if forward {
            self.changes.iter().position(|c| c.start > line).unwrap_or(0)
        } else {
            self.changes.iter().rposition(|c| c.start + c.count.max(1) <= line).unwrap_or(self.changes.len() - 1)
        };
        self.go(self.changes[index].start + 1, 1);
        index + 1
    }
    /// Puts back what a change took away, as one step to undo: the change at `index`, while it still starts at `start`.
    pub fn revert(&mut self, index: usize, start: usize) -> bool {
        let Some(change) = self.changes.get(index).filter(|c| c.start == start).cloned() else { return false };
        if !self.writable() { return false }
        let text = &self.edit.text;
        let offset = |line: usize| -> usize {
            if line == 0 { return 0 }
            text.match_indices('\n').nth(line - 1).map_or(text.len(), |(i, _)| i + 1)
        };
        let (from, to) = (offset(change.start), offset(change.start + change.count));
        let mut old: String = change.old.iter().map(|l| format!("{l}\n")).collect();
        // The text's last line has no end: neither does what replaces it.
        if to == text.len() && !text.ends_with('\n') && !old.is_empty() && from < to { old.pop(); }
        if to == text.len() && from == to && !text.is_empty() && !text.ends_with('\n') { old.insert(0, '\n'); old.pop(); }
        self.edit.set_selection(from, to);
        self.edit.insert(&old);
        self.edit.set_caret(from);
        self.reveal = Some((from, false));
        self.edited();
        true
    }
    /// A click on a change's mark: what it was, and where to show it, told to the app.
    fn pressed(&mut self, event: GutterEvent) -> bool {
        if event.phase != GutterPhase::Down { return false }
        // A dot for lines taken out past the last line is drawn on the last line, and pressed there.
        let last = self.edit.text.matches('\n').count();
        let Some(index) = self.changes.iter().position(|c| {
            c.covers(event.line) || (c.kind() == changes::Kind::Removed && c.start.min(last) == event.line)
        }) else { return false };
        let change = &self.changes[index];
        let line = change.start.min(last);
        let at = self.edit.line_range(line).start;
        let place = self.layout.position_for_byte(at).zip(self.layout.text_rect()).map(|([x, y], [left, top, ..])| {
            let row = self.look.style().line_px();
            [left + x, top + y + row * change.count.max(1) as f32, row]
        });
        (self.say)(&serde_json::json!({
            "type": "change", "index": index, "of": self.changes.len(), "start": change.start, "count": change.count,
            "kind": change.kind(), "old": change.old, "place": place,
        }).to_string());
        true
    }
    pub fn look(&mut self, look: Look) {
        (self.kit, self.syntax) = (look.kit(), look.syntax());
        self.look = look;
    }
    /// Nothing is typed into it while it is being saved to be closed.
    pub fn freeze(&mut self, on: bool) { self.frozen = on }
    pub fn writable(&self) -> bool { !self.read_only && !self.frozen }
    pub fn version(&self) -> u64 { self.edit.content_revision() }
    /// Undone back to what was saved, it is not edited.
    pub fn dirty(&self) -> bool { self.edit.text != self.saved }
    /// The text as it is edited, its lines ending in LF.
    pub fn text(&self) -> &str { &self.edit.text }
    /// The text as the file has it, to be saved.
    pub fn submit(&mut self) -> String {
        // What is typed next is a step of its own to undo, back to what was saved.
        self.edit.break_history_group();
        self.submitted = Some((self.version(), self.edit.text.clone()));
        if self.crlf { self.edit.text.replace('\n', "\r\n") } else { self.edit.text.clone() }
    }
    /// What was handed out at `version` is on disk now; whether the text has moved on since.
    pub fn acknowledge(&mut self, version: u64) -> bool {
        if let Some((_, text)) = self.submitted.take_if(|s| s.0 == version) { self.saved = text }
        self.dirty()
    }
    /// Puts the caret at a line and a column, both counted from 1, the column in characters.
    pub fn go(&mut self, line: usize, column: usize) {
        let range = self.edit.line_range((line.max(1) - 1).min(self.edit.text.matches('\n').count()));
        let line = &self.edit.text[range.clone()];
        let at = range.start + line.char_indices().nth(column.max(1) - 1).map_or(line.len(), |c| c.0);
        self.edit.set_caret(at);
        self.reveal = Some((at, true));
    }
    pub fn focus(&mut self, on: bool) { self.focus = Some(on) }

    // AppKit counts in UTF-16 units, over the text as it is edited.
    pub fn selection(&self) -> Range<usize> {
        let (a, b) = self.edit.range();
        let start = units(&self.edit.text[..a]);
        start..start + units(&self.edit.text[a..b])
    }
    pub fn select(&mut self, range: Range<usize>) {
        let [range] = &self.bytes(&[range])[..] else { return };
        self.edit.set_selection(range.start, range.end)
    }
    pub fn show(&mut self, range: Range<usize>) { self.reveal = self.bytes(&[range]).first().map(|r| (r.start, false)) }
    /// The matches of a search. They go with the next change of the text.
    pub fn mark(&mut self, ranges: &[Range<usize>]) { self.marks = self.bytes(&ranges[..ranges.len().min(MARKS)]) }
    /// Replaces each range by its text as one step to undo, the ranges in their order and apart.
    pub fn replace(&mut self, parts: &[(Range<usize>, String)]) {
        if !self.writable() { return }
        let ranges = self.bytes(&parts.iter().map(|p| p.0.clone()).collect::<Vec<_>>());
        if let ([range], [(_, text)]) = (&ranges[..], parts) {
            self.edit.set_selection(range.start, range.end);
            self.edit.insert(&lines(text));
        } else {
            // What is selected stays so, among the text as it is then.
            let (a, b) = self.edit.range();
            let (mut start, mut end) = (a, b);
            let (mut all, mut at) = (String::with_capacity(self.edit.text.len()), 0);
            for (range, (_, text)) in ranges.iter().zip(parts) {
                if range.start < at { return }
                all.push_str(&self.edit.text[at..range.start]);
                all.push_str(&lines(text));
                at = range.end;
                for (old, new) in [(a, &mut start), (b, &mut end)] {
                    if old >= range.end { *new = all.len() + old - range.end } else if old > range.start { *new = all.len() }
                }
            }
            // Past the last of them it is as far from the end as it was.
            all.push_str(&self.edit.text[at..]);
            self.edit.replace_text_recorded(all);
            self.edit.set_selection(start, end)
        }
        self.edited()
    }
    fn edited(&mut self) {
        self.marks.clear();
        self.recount(false);
        (self.tell)()
    }
    /// UTF-16 ranges, in their order, as bytes; all in one walk of the text.
    fn bytes(&self, ranges: &[Range<usize>]) -> Vec<Range<usize>> {
        let text = &self.edit.text;
        let (mut chars, mut unit) = (text.char_indices().peekable(), 0);
        let mut byte = |to: usize| {
            while unit < to && let Some((_, c)) = chars.next() { unit += c.len_utf16() }
            chars.peek().map_or(text.len(), |c| c.0)
        };
        ranges.iter().map(|r| { let start = byte(r.start); start..byte(r.end.max(r.start)) }).collect()
    }

    /// The lines the selection touches, whole.
    fn block(&self) -> Range<usize> {
        let (a, b) = self.edit.range();
        let text = &self.edit.text;
        // A selection that ends at a line's start has none of that line.
        let end = if b > a && text[..b].ends_with('\n') { b - 1 } else { b };
        text[..a].rfind('\n').map_or(0, |i| i + 1)..text[end..].find('\n').map_or(text.len(), |i| end + i)
    }
    /// Writes the selection's lines again, each as `f` has it, and keeps them selected, or the caret beside its words.
    fn rewrite(&mut self, f: impl Fn(&str) -> String) {
        let range = self.block();
        let (a, b) = self.edit.range();
        let old = self.edit.text[range.clone()].to_owned();
        let new = old.split('\n').map(f).collect::<Vec<_>>().join("\n");
        if new == old { return }
        self.edit.set_selection(range.start, range.end);
        self.edit.insert(&new);
        if a == b {
            let mut at = (b + new.len()).saturating_sub(old.len()).clamp(range.start, range.start + new.len());
            while !self.edit.text.is_char_boundary(at) { at -= 1 }
            self.edit.set_caret(at)
        } else {
            self.edit.set_selection(range.start, range.start + new.len())
        }
        self.edited()
    }
    fn comment(&mut self) {
        let Some((open, close)) = self.language.and_then(comment) else { return };
        let text = &self.edit.text[self.block()];
        let words = || text.split('\n').filter(|l| !l.trim().is_empty());
        if words().next().is_none() { return }
        let on = !words().all(|l| l.trim_start().starts_with(open));
        let column = words().map(|l| l.len() - l.trim_start().len()).min().unwrap_or(0);
        self.rewrite(|line| {
            if line.trim().is_empty() { return line.into() }
            if on {
                // Another line's indent may be of wider spaces than this one's.
                let (before, rest) = line.split_at(line.floor_char_boundary(column));
                return if close.is_empty() { format!("{before}{open} {rest}") } else { format!("{before}{open} {rest} {close}") }
            }
            let blank = line.len() - line.trim_start().len();
            let rest = &line[blank + open.len()..];
            let rest = rest.strip_prefix(' ').unwrap_or(rest);
            let rest = if close.is_empty() { rest } else { rest.trim_end().strip_suffix(close).map_or(rest, |r| r.strip_suffix(' ').unwrap_or(r)) };
            format!("{}{rest}", &line[..blank])
        })
    }

    /// A key by its name with what is held ("shift-cmd-left"), or `type:`, `commit:`, `marked:`, `paste:` and `held:` before what they
    /// carry. What it copies is given to `copy`.
    pub fn key(rt: &mut Runtime<Self>, key: &str, copy: impl FnOnce(&str)) {
        let (what, text) = key.split_once(':').unwrap_or((key, ""));
        let writable = rt.state.writable();
        match what {
            "held" => {
                let (_, mods) = named(text);
                rt.physical_observation(rune::PhysicalInput::Modifiers(mods));
                return;
            }
            "copy" | "cut" => {
                let text = rt.state.edit.selected_all();
                if text.is_empty() { return }
                copy(&text);
                if what == "cut" && writable { rt.key(Key::Backspace.into()) }
            }
            _ if !writable && ["type", "commit", "marked", "paste", "kill", "comment"].contains(&what) => return,
            "type" => rt.key(Key::Text(text.into()).into()),
            "commit" => rt.ime(rune::Ime::Commit(text.into())),
            "marked" => rt.ime(rune::Ime::Preedit(text.into(), Some((text.len(), text.len())), vec![])),
            "paste" => rt.paste(lines(text)),
            // To the end of the line, or the line's end itself.
            "kill" => {
                rt.update(|s, _| {
                    let at = s.edit.focus;
                    let rest = s.edit.text[at..].find('\n').unwrap_or(s.edit.text.len() - at);
                    if s.edit.range().0 == s.edit.range().1 && rest > 0 { s.edit.set_selection(at, at + rest) }
                });
                rt.key(Key::Delete.into())
            }
            "comment" => rt.update(|s, _| s.comment()),
            _ => {
                let (key, mods) = named(key);
                rt.key(KeyEvent { key, mods })
            }
        }
        // Done now, not with the next frame: what is asked next is of the text with this key in it.
        rt.step_headless(0.);
    }
    /// Where text is on screen: its left, top, width and height, for as much of it as is on one line.
    pub fn place(&self, range: Range<usize>) -> Option<[f32; 4]> {
        let s = self;
        let [range] = &s.bytes(&[range])[..] else { return None };
        let ([x, y], [left, top, ..]) = (s.layout.position_for_byte(range.start)?, s.layout.text_rect()?);
        let end = s.layout.position_for_byte(range.end)?;
        let width = if end[1] == y { end[0] - x } else { 0. };
        Some([left + x, top + y, width.max(1.), s.look.style().line_px()])
    }
}

/// A key and what is held with it, by the names the app gives them.
fn named(key: &str) -> (Key, Mods) {
    let (mut name, mut mods) = (key, Mods::default());
    while let Some((part, rest)) = name.split_once('-') {
        match part {
            "cmd" => mods.cmd = true,
            "ctrl" => mods.ctrl = true,
            "alt" => mods.alt = true,
            "shift" => mods.shift = true,
            _ => break,
        }
        name = rest;
    }
    let key = match name {
        "enter" => Key::Enter,
        "escape" => Key::Escape,
        "tab" => Key::Tab,
        "backspace" => Key::Backspace,
        "delete" => Key::Delete,
        "left" => Key::Left,
        "right" => Key::Right,
        "up" => Key::Up,
        "down" => Key::Down,
        "home" => Key::Home,
        "end" => Key::End,
        "pageup" => Key::PageUp,
        "pagedown" => Key::PageDown,
        _ if mods.cmd => Key::Command(name.chars().next().unwrap_or(' ')),
        _ => Key::Text(name.into()),
    };
    (key, mods)
}
fn units(text: &str) -> usize { if text.is_ascii() { text.len() } else { text.encode_utf16().count() } }
/// Text from elsewhere, its lines ending as the editor's do.
fn lines(text: &str) -> String { text.replace("\r\n", "\n").replace('\r', "\n") }

/// How a file is indented, by its first lines that are: tabs, or as many spaces as the least of them.
fn indent(text: &str) -> IndentStyle {
    let (mut tabs, mut least, mut seen) = (0, usize::MAX, 0);
    for line in text.split('\n').take(5_000) {
        let spaces = line.len() - line.trim_start_matches(' ').len();
        if line.starts_with('\t') { tabs += 1 } else if spaces >= 2 && spaces < line.len() { least = least.min(spaces) } else { continue }
        seen += 1;
        if seen == 200 { break }
    }
    if tabs * 2 > seen { IndentStyle::Tabs } else { IndentStyle::Spaces(if least == 2 { 2 } else { 4 }) }
}
/// What begins a comment in a language, and what ends it where a line's end does not.
fn comment(language: &str) -> Option<(&'static str, &'static str)> {
    Some(match language {
        "bash" | "shell" | "sh" | "zsh" | "fish" | "python" | "ruby" | "perl" | "yaml" | "toml" | "makefile" | "make" | "cmake" | "dockerfile" | "docker" | "r"
        | "elixir" | "julia" | "powershell" | "graphql" | "nix" | "hcl" | "terraform" => ("#", ""),
        "sql" | "lua" | "haskell" | "ada" | "vhdl" => ("--", ""),
        "clojure" | "lisp" | "scheme" => (";;", ""),
        "html" | "xml" | "svg" | "vue" | "svelte" | "markdown" | "md" => ("<!--", "-->"),
        "css" => ("/*", "*/"),
        "json" | "auto" | "diff" | "plaintext" | "text" => return None,
        _ => ("//", ""),
    })
}

impl Page for Editor {
    fn blank() -> Self { Self::new("", "", true, Look::default(), || {}) }
    fn dark(&self) -> bool { self.look.dark }
    fn resize(&mut self, size: (f32, f32)) { self.size = size }
    fn changed(&mut self, tx: &mut Tx) {
        match self.focus.take() {
            Some(true) => tx.focus_when_shown("code", false),
            Some(false) => tx.blur(),
            None => {}
        }
        tx.instant()
    }
    fn selection(rt: &Runtime<Self>) -> Option<String> { Some(rt.state.edit.selected_all()).filter(|t| !t.is_empty()) }
    /// Laid out only by the first frame, which another must follow for what is to be brought into sight.
    fn waits(&self) -> bool { self.reveal.is_some() }
    fn tick(rt: &mut Runtime<Self>) {
        let s = &rt.state;
        let Some((at, middle)) = s.reveal else { return };
        if !s.layout.is_wrap_settled() { return }
        let Some(y) = s.layout.y_for_byte(at) else { return };
        let (line, top, height) = (s.look.style().line_px(), s.layout.scroll_offset()[1], s.size.1);
        let out = y < top + line || y > top + height - 3. * line;
        rt.update(|s, tx| {
            s.reveal = None;
            if middle || out { tx.scroll_to_instant("scroll", 0., (y - (height - line) / 2.).max(0.)) }
        })
    }
    fn view(&self, _: &mut Cx<Self>) -> El {
        let look = &self.look;
        let (ink, selection) = (Color::srgb(look.text), Color::srgb(look.selection));
        let marks = self.marks.iter().map(|r| TextHighlight::new(r.clone(), Color::srgb(0xffcc00).alpha(if look.dark { 0.35 } else { 0.45 })));
        // Each change's bar beside its lines, as a Git client's editor has it: green for lines added, blue for lines changed, a red dot
        // before lines taken out.
        let last = self.edit.text.matches('\n').count();
        let (added, changed, removed) = (look.added, look.changed, look.removed);
        // A run that is longer than what it replaced is that many lines changed, and the rest added.
        let bar = |from: usize, to: usize, color: u32| (to > from).then(|| GutterLineFill::new(from, to - 1).left_bar(3., Color::srgb(color)));
        let bars = self.changes.iter().flat_map(|c| match c.kind() {
            changes::Kind::Added => [bar(c.start, c.start + c.count, added), None],
            changes::Kind::Changed => {
                let edited = c.start + c.count.min(c.old.len());
                [bar(c.start, edited, changed), bar(edited, c.start + c.count, added)]
            }
            changes::Kind::Removed => [Some(GutterLineFill::line(c.start.min(last)).dot(Color::srgb(removed))), None],
        }).flatten();
        let editor = CodeEditor::new(&self.edit)
            .key("code")
            .language_opt(self.language.map(Into::into))
            .syntax_theme(self.syntax)
            .style(look.style())
            .indent(self.indent)
            .auto_close_pairs(true)
            .wrap_anywhere(true)
            .plain()
            .height(self.size.1)
            .layout_handle(&self.layout)
            .scroll_bar_styled(crate::sheet::scroller(ink))
            .selection_style(SelectionStyle::new(selection).inactive(selection.alpha(0.7), None))
            .caret_color(ink)
            .text_highlights(marks)
            .gutter_line_fills(bars)
            .on_gutter_press(|s: &mut Self, event, _| s.pressed(event))
            .read_only(!self.writable())
            .without_field_menu()
            .on_edit(|s: &mut Self| &mut s.edit)
            .on_change(|s: &mut Self, _| s.edited())
            .build(&self.kit);
        col().w_full().h_full().fill(Color::srgb(look.background)).child(editor)
    }
}

#[cfg(test)]
#[path = "editor_tests.rs"]
mod tests;
