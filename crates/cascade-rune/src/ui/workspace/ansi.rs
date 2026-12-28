//! Group adjacent terminal cells into byte-indexed text runs. A wide glyph
//! occupies two terminal cells but contributes its UTF-8 bytes just once.
use super::*;
use crate::themes::Terminal;
use vt100::Color as Ink;
impl Terminal {
    fn ansi(&self, color: Ink, default: Color) -> Color {
        let rgb =
            |r: u8, g: u8, b: u8| Color::srgb(((r as u32) << 16) | ((g as u32) << 8) | b as u32);
        match color {
            Ink::Default => default,
            Ink::Rgb(r, g, b) => rgb(r, g, b),
            Ink::Idx(i @ 0..=15) => self.slot(i),
            Ink::Idx(i @ 16..=231) => {
                let n = i - 16;
                let v = |x: u8| if x == 0 { 0 } else { x * 40 + 55 };
                rgb(v(n / 36), v(n / 6 % 6), v(n % 6))
            }
            Ink::Idx(i) => {
                let v = 8 + 10 * (i - 232);
                rgb(v, v, v)
            }
        }
    }
}
#[derive(Default, PartialEq, Clone, Copy)]
struct Style {
    fg: Ink,
    bg: Ink,
    bold: bool,
    dim: bool,
    italic: bool,
    underline: bool,
    inverse: bool,
    cursor: bool,
}
impl Style {
    fn push(self, t: &Terminal, start: usize, end: usize, runs: &mut Vec<rune::Span>) {
        if start >= end || self == Self::default() {
            return;
        }
        let mut fg = t.ansi(self.fg, t.ink());
        let mut bg = t.ansi(self.bg, t.background());
        if self.inverse {
            std::mem::swap(&mut fg, &mut bg)
        }
        if self.cursor {
            fg = t.background();
            bg = t.cursor();
        }
        if self.dim && !self.cursor {
            fg = fg.alpha(0.65)
        }
        let mut span = rune::Span::new(start, end).color(fg);
        if self.bold {
            span = span.bold()
        }
        if self.italic {
            span = span.italic()
        }
        if self.underline {
            span = span.underline(fg)
        }
        if self.bg != Ink::Default || self.inverse || self.cursor {
            span = span.bg(bg, 0.)
        }
        runs.push(span)
    }
}
pub(super) fn line(t: &Terminal, screen: &vt100::Screen, row: u16, cols: u16) -> El {
    let cursor =
        (screen.scrollback() == 0 && !screen.hide_cursor()).then(|| screen.cursor_position());
    let mut content = String::with_capacity(cols as usize);
    let mut spans = vec![];
    let mut start = 0;
    let mut style = Style::default();
    let mut end = 0;
    for col in 0..cols {
        let Some(c) = screen.cell(row, col) else {
            break;
        };
        if c.is_wide_continuation() {
            continue;
        }
        let next = Style {
            fg: c.fgcolor(),
            bg: c.bgcolor(),
            bold: c.bold(),
            dim: c.dim(),
            italic: c.italic(),
            underline: c.underline(),
            inverse: c.inverse(),
            cursor: cursor == Some((row, col)),
        };
        if next != style {
            style.push(t, start, end, &mut spans);
            start = content.len();
            style = next
        }
        if c.has_contents() {
            content.push_str(c.contents())
        } else {
            content.push(' ')
        }
        if c.has_contents() || style != Style::default() {
            end = content.len()
        }
    }
    style.push(t, start, end, &mut spans);
    content.truncate(end);
    if spans.is_empty() {
        text(content)
    } else {
        rune::rich(content, spans)
    }
}
