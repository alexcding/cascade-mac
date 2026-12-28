//! Local PTY resize. Rewrap normal scrollback without replaying terminal
//! escapes. Full-screen programs and scroll regions use fixed coordinates.
use super::{Grid, Pos, Size};
use crate::row::{HistoryRow, Row};
use std::collections::VecDeque;

struct Lines {
    width: u16,
    col: u16,
    complete: VecDeque<Row>,
    current: Row,
}

impl Lines {
    fn new(width: u16) -> Self {
        Self {
            width,
            col: 0,
            complete: VecDeque::new(),
            current: Row::new(width),
        }
    }
    fn finish(&mut self, soft: bool) {
        self.current.wrap(soft);
        self.complete
            .push_back(std::mem::replace(&mut self.current, Row::new(self.width)));
        self.col = 0;
    }

    // Track both the active and saved cursor. A full-screen app restores
    // the latter when returning to the shell after a resize.
    fn append(&mut self, row: &Row, cursors: [Option<u16>; 2]) -> [Option<(usize, u16)>; 2] {
        let mut mapped = [None; 2];
        let len = row
            .used_cols()
            .max(cursors.into_iter().flatten().max().unwrap_or_default());
        let mut x = 0;
        while x < len {
            let Some(cell) = row.get(x) else { break };
            let width = if cell.is_wide() { 2 } else { 1 };
            if self.width - self.col < width {
                self.finish(true);
            }
            for (index, cursor) in cursors.iter().enumerate() {
                if cursor.is_some_and(|col| col >= x && col < x + width) {
                    mapped[index] = Some((self.complete.len(), self.col));
                }
            }
            for i in 0..width {
                if let Some(c) = row.get(x + i) {
                    *self.current.get_mut(self.col + i).unwrap() = c.clone();
                }
            }
            self.col += width;
            x += width;
        }
        for (index, cursor) in cursors.iter().enumerate() {
            if *cursor == Some(len) {
                mapped[index] = Some((self.complete.len(), self.col));
            }
        }
        if !row.wrapped() {
            self.finish(false);
        }
        mapped
    }
}

impl Grid {
    pub(crate) fn resize_reflow(&mut self, size: Size) {
        if size == self.size {
            return;
        }
        if size.cols < 2 || self.scroll_region_active() || self.rows.is_empty() {
            self.set_size(size);
            return;
        }
        let height = usize::from(size.rows);
        let old_offset = self.scrollback_offset;
        self.set_scrollback(0);
        let mut lines = Lines::new(size.cols);
        // Growing can bring recent lines back onto the screen. Bound the
        // work during a drag to the viewport plus one screen of history.
        if size.rows > self.size.rows || size.cols > self.size.cols {
            let from = self.scrollback.len().saturating_sub(height);
            for old in self.scrollback.drain(from..) {
                lines.append(old.visible(), [None; 2]);
            }
        }
        self.reflow_pending |= size.cols != self.size.cols && !self.scrollback.is_empty();
        let cursor = usize::from(self.pos.row);
        let last = self
            .rows
            .iter()
            .rposition(|r| r.used_cols() > 0)
            .unwrap_or(0)
            .max(cursor);
        let mut at = (0, 0);
        let mut saved = (usize::from(self.saved_pos.row), self.saved_pos.col);
        for (i, row) in self.rows[..=last].iter().enumerate() {
            let [active, stored] = lines.append(
                row,
                [
                    (i == cursor).then_some(self.pos.col),
                    (i == usize::from(self.saved_pos.row)).then_some(self.saved_pos.col),
                ],
            );
            if let Some(pos) = active {
                at = pos;
            }
            if let Some(pos) = stored {
                saved = pos;
            }
        }
        if lines.col != 0 {
            lines.finish(false);
        }
        let overflow = lines.complete.len().saturating_sub(height).min(at.0);
        for row in lines.complete.drain(..overflow) {
            self.scrollback.push_back(HistoryRow::pack(&row));
        }
        let discard = self.scrollback.len().saturating_sub(self.scrollback_len);
        self.scrollback.drain(..discard);
        self.rows = lines.complete.into_iter().take(height).collect();
        self.rows.resize_with(height, || Row::new(size.cols));
        self.size = size;
        self.scroll_bottom = size.rows - 1;
        self.pos = Pos {
            row: (at.0 - overflow) as u16,
            col: at.1,
        };
        self.saved_pos = Pos {
            row: saved.0.saturating_sub(overflow).min(height - 1) as u16,
            col: saved.1.min(size.cols - 1),
        };
        self.set_scrollback(old_offset);
    }

    // History stays packed during a drag. Only rewrap it if the reader
    // actually scrolls back, decoding and releasing one old row at a time.
    pub(super) fn reflow_history(&mut self) {
        self.reflow_pending = false;
        let mut lines = Lines::new(self.size.cols);
        let mut history = VecDeque::with_capacity(self.scrollback.len());
        for old in self.scrollback.drain(..) {
            lines.append(old.visible(), [None; 2]);
            for row in lines.complete.drain(..) {
                history.push_back(HistoryRow::pack(&row));
                if history.len() > self.scrollback_len {
                    history.pop_front();
                }
            }
        }
        if lines.col != 0 {
            lines.current.wrap(true);
            history.push_back(HistoryRow::pack(&lines.current));
            if history.len() > self.scrollback_len {
                history.pop_front();
            }
        }
        self.scrollback = history;
    }
}
