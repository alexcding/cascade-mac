// Compare terminal behavior with the exact upstream parser used before packing.
// Only the production parser should be present in the shipped binary.
use super::*;

fn compare(p: &vt100::Parser, reference: &vt100_reference::Parser) {
    let (a, b) = (p.screen(), reference.screen());
    assert_eq!(a.size(), b.size());
    assert_eq!(a.scrollback(), b.scrollback());
    assert_eq!(a.cursor_position(), b.cursor_position());
    assert_eq!(a.alternate_screen(), b.alternate_screen());
    let (height, width) = a.size();
    assert!(a.rows(0, width).eq(b.rows(0, width)));
    assert!(a.rows_formatted(0, width).eq(b.rows_formatted(0, width)));
    for y in 0..height {
        assert_eq!(a.row_wrapped(y), b.row_wrapped(y));
        for x in 0..width {
            match (a.cell(y, x), b.cell(y, x)) {
                (Some(c), Some(r)) => {
                    assert_eq!(c.contents(), r.contents());
                    assert_eq!(c.is_wide(), r.is_wide());
                    assert_eq!(c.is_wide_continuation(), r.is_wide_continuation());
                }
                (None, None) => {}
                _ => panic!("cell presence differs at {x}, {y}"),
            }
        }
    }
}

#[test]
fn history_matches_upstream_through_resize_output_and_screen_changes() {
    let mut p = vt100::Parser::new(6, 22, 63);
    let mut reference = vt100_reference::Parser::new(6, 22, 63);
    let text =
        "\x1b[1;38;2;12;34;56m界e\u{301} 🤖\x1b[0m  \x1b[4;3;45mwrapped text and spaces\x1b[0m\r\n";
    for chunk in text.repeat(50).as_bytes().chunks(7) {
        p.process(chunk);
        reference.process(chunk);
    }
    for (rows, cols, at, bytes) in [
        (6, 22, 9, "new line\r\n"),
        (4, 22, 10, "\x1b[2;3r\x1b[3;1H\n\x1b[r"),
        (8, 22, usize::MAX, "one\r\ntwo\r\n"),
        (8, 28, 11, "\x1b[?1049hother screen\r\n"),
        (8, 28, 1, "\x1b[?1049l"),
        (6, 20, 15, "\x1b[2J"),
        (6, 20, 0, "normal\r\n"),
        (6, 20, 8, "\x1bc"),
    ] {
        p.screen_mut().set_size(rows, cols);
        reference.screen_mut().set_size(rows, cols);
        p.screen_mut().set_scrollback(at);
        reference.screen_mut().set_scrollback(at);
        compare(&p, &reference);
        p.process(bytes.as_bytes());
        reference.process(bytes.as_bytes());
        compare(&p, &reference);
    }
}

#[test]
fn all_five_thousand_rows_remain_accessible_in_both_directions() {
    let mut p = vt100::Parser::new(24, 48, HISTORY_ROWS);
    let mut reference = vt100_reference::Parser::new(24, 48, HISTORY_ROWS);
    for i in 0..5300 {
        let bytes = format!("{i}: \x1b[32mhello 世界\x1b[0m\r\n");
        p.process(bytes.as_bytes());
        reference.process(bytes.as_bytes());
    }
    let positions = (0..HISTORY_ROWS)
        .step_by(23)
        .chain([HISTORY_ROWS, usize::MAX]);
    for position in positions.clone().chain(positions.rev()) {
        p.screen_mut().set_scrollback(position);
        reference.screen_mut().set_scrollback(position);
        assert_eq!(p.screen().scrollback(), position.min(5000));
        compare(&p, &reference);
    }
}

#[test]
fn local_resize_keeps_wide_glyphs_colors_cursor_and_scrollback() {
    let mut p = vt100::Parser::new(12, 96, 5000);
    let line = "0123456789世界e\u{301} — section two, with a final marker";
    for i in 0..60 {
        p.process(format!("\x1b[32m{i:02} {line}\x1b[0m\r\n").as_bytes());
    }
    p.process(b"> ");
    for (rows, cols) in [(10, 14), (15, 42), (18, 51), (12, 83), (22, 125), (14, 16)] {
        p.screen_mut().resize_reflow(rows, cols);
        let screen = p.screen();
        assert!(
            screen.contents().contains(&format!("59 {line}")),
            "{:?}",
            screen.contents()
        );
        let (r, c) = screen.cursor_position();
        assert!(r < rows);
        assert_eq!(c, 2);
        assert_eq!(screen.cell(r, 0).unwrap().contents(), ">");
        assert_eq!(
            screen.cell(r - 1, 0).unwrap().fgcolor(),
            vt100::Color::Idx(2)
        );
        for y in 0..rows {
            assert!(!screen.cell(y, cols - 1).unwrap().is_wide());
            assert!(!screen.cell(y, 0).unwrap().is_wide_continuation());
        }
        p.screen_mut().set_scrollback(usize::MAX);
        assert!(
            p.screen().contents().contains(&format!("00 {line}")),
            "{:?}",
            p.screen().contents()
        );
        p.screen_mut().set_scrollback(0);
    }
    p.process(b"OK");
    assert!(p.screen().contents().ends_with("> OK"));
}

#[test]
fn local_resize_keeps_alternate_screen_independent() {
    let mut p = vt100::Parser::new(20, 80, 5000);
    p.process(b"before opening interactive editor\r\n> \x1b[?1049h\x1b[Heditor");
    p.screen_mut().resize_reflow(12, 17);
    assert!(p.screen().alternate_screen());
    assert_eq!(p.screen().contents(), "editor");
    p.process(b"\x1b[?1049l");
    assert_eq!(
        p.screen().contents(),
        "before opening interactive editor\n> "
    );
    p.process(b"returned");
    assert!(
        p.screen().contents().ends_with("> returned"),
        "{:?}",
        p.screen().contents()
    );
}
