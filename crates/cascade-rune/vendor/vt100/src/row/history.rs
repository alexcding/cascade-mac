//! Immutable scrollback rows. Keep rendering and editing on vt100's normal
//! cell grid, packing only rows that have permanently left the live screen.
use super::Row;
use crate::{attrs::Attrs, Cell};
use std::sync::OnceLock;

#[derive(Clone, Debug)]
pub(crate) struct HistoryRow {
    glyphs: Box<[u8]>,
    // Exclusive end column of each run of identical rendition attributes.
    runs: Box<[(u16, Attrs)]>,
    wrapped: bool,
    decoded: OnceLock<Row>,
}

impl HistoryRow {
    pub(crate) fn pack(row: &Row) -> Self {
        let mut glyphs = Vec::with_capacity(2 * row.cells.len());
        let mut runs = Vec::<(u16, Attrs)>::new();
        for (col, cell) in row.cells.iter().enumerate() {
            cell.pack(&mut glyphs);
            let end = u16::try_from(col + 1).expect("terminal width fits in u16");
            match runs.last_mut() {
                Some((last, attrs)) if attrs == cell.attrs() => *last = end,
                _ => runs.push((end, *cell.attrs())),
            }
        }
        Self {
            glyphs: glyphs.into_boxed_slice(),
            runs: runs.into_boxed_slice(),
            wrapped: row.wrapped,
            decoded: OnceLock::new(),
        }
    }

    pub(crate) fn visible(&self) -> &Row {
        self.decoded.get_or_init(|| {
            let mut input = self.glyphs.as_ref();
            let width = self.runs.last().map_or(0, |r| usize::from(r.0));
            let mut cells = Vec::with_capacity(width);
            for &(end, attrs) in &self.runs {
                cells.resize_with(usize::from(end), || Cell::unpack(&mut input, attrs));
            }
            debug_assert!(input.is_empty());
            Row {
                cells,
                wrapped: self.wrapped,
            }
        })
    }

    #[cfg(test)]
    pub(crate) fn decoded(&self) -> bool {
        self.decoded.get().is_some()
    }

    pub(crate) fn retire(&mut self) {
        self.decoded.take();
    }
}
