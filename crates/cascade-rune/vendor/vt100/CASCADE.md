# Cascade terminal history

This is [vt100 0.16.2](https://crates.io/crates/vt100/0.16.2) under the
[MIT license](LICENSE). Cascade uses this local copy for production and pins
the unmodified crate as `vt100-reference` for tests. Keep the versions together
when updating. The bundle includes the license in Resources.

The live screen uses upstream cells. When a line scrolls into history,
`grid.rs` packs it and reuses its allocation for the new blank line.
`cell.rs` preserves the used glyph bytes and width flags. `row/history.rs`
stores consecutive runs of identical attributes and the wrap flag.
Reading a history row decodes it once. Scrolling and resizing release
decoded rows as they leave the viewport.

Local PTYs use `Screen::resize_reflow` when the visible pane changes size.
It joins soft wraps, keeps wide glyphs together, and remaps the cursor and
saved cursor. Older history is rewrapped on scroll. The alternate screen,
active scroll regions, remote screens and initial checkpoints keep the
fixed-coordinate resize path. The upstream comparison still tests `set_size`.

From `crates/cascade-rune`, run the comparison against upstream and the
decoded row retention test with

```sh
cargo test --locked scrollback_tests
cargo test --manifest-path vendor/vt100/Cargo.toml --lib --target-dir target/vt100
```
