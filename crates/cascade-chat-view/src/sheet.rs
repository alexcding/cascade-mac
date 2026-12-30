//! The patch model shared by the working diff and Files changed. Keep the
//! actual git line numbers even when two sides are displayed on one row.
use std::sync::Arc;
pub(crate) type SharedString = Arc<str>;
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum DiffSide {
    Original,
    Modified,
}
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct DiffLinePosition {
    pub(crate) path: SharedString,
    pub(crate) side: DiffSide,
    pub(crate) line: usize,
}
impl DiffLinePosition {
    pub fn new(path: impl Into<SharedString>, side: DiffSide, line: usize) -> Self {
        Self { path: path.into(), side, line }
    }
    pub fn path(&self) -> &SharedString {
        &self.path
    }
    pub fn side(&self) -> DiffSide {
        self.side
    }
    pub fn line(&self) -> usize {
        self.line
    }
}
#[derive(Debug, Clone, PartialEq)]
pub struct DiffLineRange {
    first: DiffLinePosition,
    last: DiffLinePosition,
}
impl DiffLineRange {
    pub fn new(path: impl Into<SharedString>, side: DiffSide, start: usize, end: usize) -> Self {
        let path = path.into();
        Self { first: DiffLinePosition::new(path.clone(), side, start), last: DiffLinePosition::new(path, side, end) }
    }
    pub fn with_end_side(mut self, side: DiffSide) -> Self {
        self.last.side = side;
        self
    }
    pub fn path(&self) -> &SharedString {
        self.first.path()
    }
    pub fn side(&self) -> DiffSide {
        self.first.side
    }
    pub fn end_side(&self) -> DiffSide {
        self.last.side
    }
    pub fn start(&self) -> usize {
        self.first.line
    }
    pub fn end(&self) -> usize {
        self.last.line
    }
}
#[derive(Clone, PartialEq)]
pub(crate) struct DiffAnnotation {
    pub id: SharedString,
    pub path: SharedString,
    pub line: Option<DiffLinePosition>,
}
impl DiffAnnotation {
    pub fn file(id: SharedString, path: impl Into<SharedString>) -> Self {
        Self { id, path: path.into(), line: None }
    }
    pub fn line(id: SharedString, at: DiffLinePosition) -> Self {
        Self { id, path: at.path.clone(), line: Some(at) }
    }
}
#[derive(Clone, Debug)]
pub(crate) struct Code {
    pub old: usize,
    pub new: usize,
    pub text: SharedString,
    pub unended: bool,
    pub emphasis: Option<std::ops::Range<usize>>,
}
impl Code {
    pub fn highlight(&self, el: El, tint: Color) -> El {
        if let Some(r) = &self.emphasis { el.text_highlight(rune::TextHighlight::new(r.clone(), tint)) } else { el }
    }
    pub fn position(&self, path: &SharedString) -> DiffLinePosition {
        if self.new == 0 {
            DiffLinePosition::new(path.clone(), DiffSide::Original, self.old)
        } else {
            DiffLinePosition::new(path.clone(), DiffSide::Modified, self.new)
        }
    }
    pub fn mark(&self) -> &'static str {
        if self.new == 0 {
            "-"
        } else if self.old == 0 {
            "+"
        } else {
            " "
        }
    }
}
#[derive(Clone, Debug, Default)]
pub(crate) struct DiffFile {
    pub path: SharedString,
    pub hunks: Vec<(String, Vec<Code>)>,
}
impl DiffFile {
    pub fn path(&self) -> &SharedString {
        &self.path
    }
    pub fn source_lines(&self) -> impl Iterator<Item = (DiffLinePosition, &SharedString)> {
        self.hunks.iter().flat_map(|(_, lines)| lines).map(|line| (line.position(&self.path), &line.text))
    }
}
/// Pair removed and inserted runs only within one edit.
pub(crate) fn pairs(lines: &[Code], split: bool) -> Vec<(Option<usize>, Option<usize>)> {
    let mut rows = Vec::new();
    let mut i = 0;
    while i < lines.len() {
        let start = i;
        if !split || (lines[i].new != 0 && lines[i].old != 0) {
            rows.push((Some(i), split.then_some(i)));
            i += 1;
            continue;
        }
        while i < lines.len() && lines[i].new == 0 {
            i += 1
        }
        let middle = i;
        while i < lines.len() && lines[i].old == 0 {
            i += 1
        }
        for j in 0..(middle - start).max(i - middle) {
            rows.push(((start + j < middle).then_some(start + j), (middle + j < i).then_some(middle + j)))
        }
    }
    rows
}

/// Emphasize the changed middle of paired lines. Rune uses byte offsets
/// into the displayed string, including the spaces substituted for tabs.
pub(crate) fn emphasize(lines: &mut [Code]) {
    for (a, b) in pairs(lines, true) {
        let (Some(a), Some(b)) = (a, b) else { continue };
        if a == b || lines[a].text.len().max(lines[b].text.len()) > 4096 {
            continue;
        }
        let [left, right] = [a, b].map(|i| lines[i].text.trim_end_matches('\r').replace('\t', "    "));
        let start = left.chars().zip(right.chars()).take_while(|(a, b)| a == b).map(|(c, _)| c.len_utf8()).sum::<usize>();
        let end = left[start..]
            .chars()
            .rev()
            .zip(right[start..].chars().rev())
            .take_while(|(a, b)| a == b)
            .map(|(c, _)| c.len_utf8())
            .sum::<usize>();
        if start + end == 0 {
            continue;
        }
        for (i, len) in [(a, left.len()), (b, right.len())] {
            if start < len - end {
                lines[i].emphasis = Some(start..len - end)
            }
        }
    }
}

use rune::{Color, El, Span, TextStyle};

/// The Mac's own scroller, as its `NSScroller` draws one over a page: 7 points wide, 2 from the edge, in half the ink, and 11 wide
/// under the pointer; up only while the page scrolls, and faded out once it rests (`overlay`).
pub(crate) fn scroller(ink: rune::Color) -> rune_kit::ScrollBarStyle {
    overlay(rune_kit::ScrollBarStyle::native(ink.alpha(0.5), ink.alpha(0.6)).webkit_parts(11., 2., 3.).hover_width(11.).min_thumb(32.).inside())
}

/// An overlay scroller as the Mac's: shown while the view scrolls and while the pointer holds or is over its thumb, kept up
/// three quarters of a second after, then faded (Rune's kit timings, which copy `NSScroller`'s). `native` alone shows it the
/// whole time the pointer is over the view.
pub(crate) fn overlay(style: rune_kit::ScrollBarStyle) -> rune_kit::ScrollBarStyle {
    use rune::{Anim, Curve, Spring};
    style
        .scroll_only()
        .hold(std::time::Duration::from_millis(750))
        .fade(Anim::new(Curve::Spring(Spring::new(0.14, 0.))), Anim::new(Curve::Spring(Spring::new(0.28, 0.))))
}
pub(crate) fn code(path: &str, src: &str, dark: bool, fg: Color, family: &str, size: f32, height: f32) -> El {
    use rune_kit::syntax::{Highlighter, Paint, Syntax::*, lang_for_path};
    let src = src.trim_end_matches('\r').replace('\t', "    ");
    let mut el = rune::text(if src.is_empty() { " " } else { &src })
        .font(TextStyle::new(size, 400.).mono().lh(height))
        .span_family(0..src.len(), family)
        .color(fg)
        .wrap_anywhere()
        .selectable(true)
        .min_w(0.)
        .shrink()
        .grow(1.)
        .flex_basis(0.);
    if src.len() < 4096
        && let Some(lang) = lang_for_path(path)
    {
        let tokens = Highlighter::builtin().highlight(Some(lang), &src);
        let spans = tokens
            .iter()
            .filter_map(|(range, paint)| {
                let color = match paint {
                    Paint::Color(c) => *c,
                    Paint::Kind(k) => {
                        let (d, l) = match k {
                            Keyword => (0xff7b72, 0xcf222e),
                            String | Link => (0xa5d6ff, 0x0a3069),
                            Number | Operator | Property | Attribute => (0x79c0ff, 0x0550ae),
                            Function | Type => (0xd2a8ff, 0x6639ba),
                            Comment => (0x9198a1, 0x59636e),
                            Regex => (0x7ee787, 0x116329),
                            _ => return None,
                        };
                        Color::srgb(if dark { d } else { l })
                    }
                };
                Some(Span::new(range.start, range.end).color(color))
            })
            .collect::<Vec<_>>();
        el = el.spans(spans)
    }
    el
}
