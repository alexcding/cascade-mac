# GPUI and Rune chat benchmark

## Embedded Mac conversation

Run `crates/cascade-chat-view/rune/native/compare.sh` from the repository root on an
unlocked Mac. Keep both windows visible. The script builds the pre-migration
library at `309c49d4` and the current checkout, then runs three alternating pairs.
An optional argument chooses another GPUI revision with the same Swift interface.

Each process hosts that revision's release library and Swift bridge in a separate
AppKit window. It loads the same 60 turns through `ChatRows`, with lists, links,
tables and highlighted code. It sends 600 pixel scroll events of 40 points each,
reversing every 150 ticks. The viewport is 920 × 738 points with 120 points
reserved for the composer. The benchmark process includes the chat and its
host, excluding the rest of Cascade.

`Measure.m` observes Metal drawables only inside the benchmark. Frame gaps use
nonzero presentation timestamps during the scroll. CPU time includes all
process threads. Memory is the process's physical footprint in MiB sampled
on every scroll tick and again four seconds after scrolling stops, with the
same chat still open. Scroll max is the highest sample during that phase.

### First embedded measurement, 27 December 2026

M4 Max, 2× display, 60 Hz. One complete pair before the final change to
cross-message text selection. Subsequent runs without a visible display
were discarded. These figures are provisional.

| Metric | GPUI | Rune |
|---|---:|---:|
| Presented frames in 10 s | 596 | 596 |
| p95 presentation gap (ms) | 16.67 | 16.67 |
| Gaps over 25 ms | 0 | 0 |
| Process CPU time (ms) | 1,576 | 744 |
| Median scrolling footprint (MiB) | 293.1 | 310.6 |
| Highest scrolling sample (MiB) | 293.3 | 310.9 |
| Idle footprint (MiB) | 67.1 | 60.7 |

## iPhone simulator, 27 December 2026

### After mapping iOS system fonts

The [font loader patch](../ios/rune-fonts.patch) keeps the same font files and
glyphs. It lets Rune map read-only system fonts inside the simulator runtime
and the CorePrivate fonts in the iOS system's FontServices directory. In the
cold font test, the footprint after English → Chinese → one emoji went from
62.0 → 120.9 → 253.9 MiB before the patch to 62.0 → 62.5 → 62.7 MiB after it.
The tests below measure the simulator. A physical phone may differ.

Three fresh launches with patched library `edfbc8b098a2`, using the same mixed
scroll workload described below. Earlier runs supply the GPUI and unpatched
Rune columns. The timing runs overlapped other build activity.

| Metric | GPUI median | Rune before | Patched Rune runs | Patched median |
|---|---:|---:|---|---:|
| Steps in 12 s | 703 | 671 | 714, 706, 685 | 706 |
| Median step (ms) | 2.3 | 2.6 | 2.5, 2.6, 2.6 | 2.6 |
| p90 step (ms) | 5.2 | 3.4 | 3.1, 3.1, 3.2 | 3.1 |
| p99 step (ms) | 9.8 | 12.3 | 4.5, 4.4, 8.5 | 4.5 |
| Worst step (ms) | 175.4 | 19.3 | 11.6, 14.3, 18.7 | 14.3 |
| Scrolling median (MiB) | 106.1 | 273.5 | 80.9, 82.3, 81.1 | 81.1 |
| Scrolling max (MiB) | 106.4 | 275.5 | 83.3, 84.2, 83.0 | 83.3 |
| Idle (MiB) | 106.3 | 273.4 | 80.8, 82.3, 81.1 | 81.1 |

Run each case in its own process from the repository root. Set `DEVICE_ID`
to the simulator UDID. Check the Swift Testing count and the `FONT` and
`SCROLL mix` lines in the output.

```sh
for test in fallbackFontsKeepTheChatFootprintSmall aPageOfEveryKindTogetherScrollsInTime; do
  xcodebuild test -project ios/Cascade.xcodeproj -scheme Cascade \
    -destination "platform=iOS Simulator,id=$DEVICE_ID" -parallel-testing-enabled NO \
    "-only-testing:CascadeTests/ChatScrollTests/$test()"
done
```

### Before the font patch

iPhone 18 Pro simulator, iOS 27.2. Each run launches a fresh Debug test host with
a release chat library. These runs used cached simulator libraries (GPUI
`66ddca49`, Rune `b6dedbbb`, build fingerprint prefixes) and each renderer's own
Swift bridge in separate checkouts. The exact source revision of the cached
GPUI binary was not verified. Run order was GPUI/Rune, Rune/GPUI, GPUI/Rune.
Other builds on the Mac can affect timings.

The isolated test uses the mixed conversation from
`ChatScrollTests.aPageOfEveryKindTogetherScrollsInTime`. After two seconds it
scrolls 120 points per display callback for 12 seconds. The timed portion is
the synchronous offset change and layout. Sample the whole app's physical
footprint after every step and again after four seconds at rest. The simulator
has its own GPU and memory accounting. Measure on hardware before using these
numbers for a device budget.

| Metric | GPUI runs | Rune runs | GPUI median | Rune median |
|---|---|---|---:|---:|
| Steps | 702, 703, 703 | 674, 671, 649 | 703 | 671 |
| Median step (ms) | 2.3, 3.0, 2.2 | 2.6, 2.6, 2.6 | 2.3 | 2.6 |
| p90 step (ms) | 5.2, 4.5, 5.3 | 3.3, 3.4, 3.6 | 5.2 | 3.4 |
| p99 step (ms) | 9.8, 9.7, 9.9 | 10.0, 12.3, 15.9 | 9.8 | 12.3 |
| Worst step (ms) | 175.4, 184.5, 167.0 | 17.1, 19.4, 19.3 | 175.4 | 19.3 |
| Steps over 8.3 ms | 14, 15, 18 | 14, 23, 25 | 15 | 23 |
| Content height (pt) | 96275, 96275, 96275 | 97649, 97649, 97649 | 96275 | 97649 |
| Scrolling median (MiB) | 106.1, 106.1, 106.2 | 272.9, 273.9, 273.5 | 106.1 | 273.5 |
| Scrolling max (MiB) | 106.4, 106.3, 106.4 | 275.0, 276.2, 275.5 | 106.4 | 275.5 |
| Idle (MiB) | 106.3, 106.3, 106.4 | 272.8, 273.8, 273.4 | 106.3 | 273.4 |

The mixed test now prints footprint alongside its timing in the `SCROLL mix`
line. Run this test alone when comparing with these numbers. Earlier tests
in a shared process warm caches and can change both time and footprint.

## Original standalone pilot

Run on a Mac with a visible desktop. From the repository root, use

```sh
python3 crates/cascade-chat-view/rune/compare.py
```

The script extracts the original GPUI library from commit `309c49d45e74be565f847ffa397dff35e9d0131e`
into a temporary directory, adds the shared workload and benchmark harness, then builds two
locked release binaries and runs three pairs in alternating order. The commit must be available locally.
Keep the windows visible and avoid other builds during the measurement. Check that both
viewport and display scale match in the logs. The standalone Rune workspace is only for
this comparison. Neither Cascade app links it.

Both processes use `mac/workload.rs` for the messages, scroll distances, and measurement
code. A 60-turn conversation includes prose, links, lists, tables and highlighted Go.
The benchmark appends 200 two-word chunks at 30 ms intervals, scrolls 600 steps of 40
points, opens 20 fresh 30-turn chats with a different last line, then idles for four
seconds after a one-second pause.

- CPU time counts user and system work across the process. A lower CPU time at the same
  display cadence can save work without changing how fast the page moves.
- Footprint and peak use macOS `proc_pid_rusage` physical footprint and lifetime high
  water mark in MiB. The logs also show resident memory, a different accounting measure.
- GPUI runs Cascade's chat with synthetic wheel events. Rune uses a virtual list,
  Rune Kit Markdown, word reveal and relative scroll requests. These paths differ in
  input handling, animations and auxiliary UI.
- GPUI samples the chat paint counter on frame callbacks and checks it every millisecond
  during switches. Rune records its frame-drawn callback. Gaps measure callback timing.
  Switch times include different amounts of scheduling work and neither measures when
  the frame reached the display. A scroll step clamped at the end can skip a paint.

For a visual check of the Rune fixture, run

```sh
cd crates/cascade-chat-view/rune
cargo run --release --locked --features snapshots -- --snap /tmp/chat.png --tree /tmp/chat.json --settle
```

### Pilot results, 27 December 2026

Apple M4 Max, 64 GiB, macOS 27.3.1, Rust 1.101.0, 920 × 738 points at 2×,
about 60 Hz. GPUI 0.3.0 with Cascade's patched GPUI Kit 1.1.0 and Rune
`591bc516`. Three complete processes per renderer. The runs below are grouped
by renderer. Some runs overlapped other builds or tests, so treat CPU and
timing differences as directional. The Rune window was moved away from the
center after an incomplete trial. The final three Rune runs all used that placement.

| Metric | GPUI runs | Rune runs | GPUI median | Rune median |
|---|---|---|---:|---:|
| stream CPU ms | 576, 623, 610 | 394, 447, 424 | 610 | 424 |
| stream paints | 359, 344, 359 | 360, 359, 357 | 359 | 359 |
| stream p95 paint gap ms | 16.7, 16.7, 16.8 | 17.3, 17.6, 17.3 | 16.7 | 17.3 |
| scroll CPU ms | 977, 916, 824 | 969, 502, 526 | 916 | 526 |
| scroll paints | 600, 600, 600 | 588, 588, 588 | 600 | 588 |
| scroll p95 paint gap ms | 16.7, 16.7, 16.8 | 17.5, 17, 17 | 16.7 | 17 |
| switch p50 ms | 11.3, 9.7, 7.8 | 1.7, 0.8, 0.9 | 9.7 | 0.9 |
| peak MiB | 306, 307, 306 | 317, 317, 317 | 306 | 317 |
| streamed MiB | 304, 305, 304 | 316, 316, 316 | 304 | 316 |
| scrolled MiB | 304, 304, 304 | 316, 316, 316 | 304 | 316 |
| idle MiB | 77, 78, 77 | 66, 66, 66 | 77 | 66 |

Both views followed the stream and moved from row 117 up to 95 and back.
Rune drew 588 frames for 600 scroll requests, including a gap of about 133 ms
in each run. GPUI drew 600, with one 273 ms gap in a single run. Both stopped
drawing at idle. The smaller idle footprint for Rune came with a larger peak.
The scroll CPU ranges overlap, and the tests do not establish a frame rate win.

## Check the app's conversation style

The benchmark uses its own small renderer. To compare the actual shared conversation
tree against the original GPUI renderer, run these from `crates/cascade-chat-view`
on a Mac with a visible desktop.

```sh
base="$(mktemp -d)"
git archive 309c49d45e74be565f847ffa397dff35e9d0131e . | tar -x -C "$base"
ITEMS="$PWD/rune/conversation.json" W=780 H=780 OUT=/tmp/gpui.png \
  cargo run --locked --release --manifest-path "$base/mac/Cargo.toml" --bin chat-page
cargo run --locked --release --no-default-features --features snapshots --bin rune-page -- \
  --snap /tmp/rune.png --size 780x780 --scale 2 --settle
```

Set `DARK=1` for both commands to compare the dark palette. Set `PHONE=1` and use
`--size 393x852` for the iPhone layout in Rune. The fixture covers a message bubble,
a tool summary, inline formatting, a list, a table, a code fence and copy controls.
The snapshots exclude the Swift message box and platform gestures. Exercise those
with the Mac app's `ChatTranscriptTests` and iPhone app's `ChatScrollTests`.

## Comparing Markdown pixels

Run these commands from `crates/cascade-chat-view` on an unlocked Retina Mac.
The reference comes from the last GPUI revision. Its desktop preview uses a
gray background even in phone mode, so give the preview the same black surface
as the iOS host before compiling it. The change is confined to the temporary
preview. Both renderers receive identical messages, dimensions and backgrounds.

```sh
base="$(mktemp -d)"
git archive 309c49d45e74be565f847ffa397dff35e9d0131e . | tar -x -C "$base"
sed -i '' 's/let p = Palette::new(dark);/let mut p = Palette::new(dark); if m.touch \&\& dark { p.surface = rgb(0).into(); }/' "$base/mac/page.rs"
cargo build --locked --release --manifest-path "$base/mac/Cargo.toml" --bin chat-page
cargo build --locked --all-features --bin rune-page
uv run --with numpy --with pillow rune/compare_markdown.py --gpui "$base/mac/target/release/chat-page"
open ../../macos/.build/markdown/index.html
```

The 44 cases in `markdown.json` run in both themes at 700 × 400 and 394 × 600
points, both at 2×. Phone is the iPhone layout rendered on macOS. These captures
do not measure device rasterization, UIKit, scrolling or PR comment layout.
The viewer embeds the original captures and can magnify the absolute RGB
difference threefold. The CSV retains the unamplified measurements. Each pixel
with a fully opaque GPUI reference is compared at its original coordinate.
This excludes macOS window corners. There is no alignment or resizing. The
CSV records the number of differing pixels, the number with at least one RGB
channel off by more than 12 out of 255, and the mean absolute channel error.

Use `--render rune` to update only the Rune captures, then `--render report`
to compare the saved frames. Add case names after the flags to select a subset.
A second saved Rune directory supplied as `--before /path/to/earlier/rune`
adds a previous result to the report. For example, save a copy of
`../../macos/.build/markdown/rune` before changing styles. The script rejects
mismatched inputs, dimensions and backgrounds.

### Migration comparison, December 27, 2026

The reference is GPUI at `309c49d4`. The earlier Rune capture is the local
migration build after the Mac font smoothing change and before Markdown styling
and media refresh fixes. Each column totals the same 44 cases per layout.
Counts include every pixel where at least one RGB channel differs by more
than 12. The aggregate gives more weight to large changes such as code fills.

| Layout | Earlier Rune | Updated Rune | Reduction |
| --- | ---: | ---: | ---: |
| Mac light | 1,467,255 | 379,898 | 74.1% |
| Mac dark | 1,400,975 | 420,246 | 70.0% |
| Phone light | 1,288,455 | 371,633 | 71.2% |
| Phone dark | 1,192,042 | 443,799 | 62.8% |
| Total | 5,348,727 | 1,615,576 | 69.8% |

With a threshold of zero, differing pixels fell from 7,849,796 to 2,166,888
across 181,567,232 opaque reference pixels, down 72.4%. Both counts improved in
every comparison. Mean absolute RGB error fell 69.4% overall, with a small
increase on Mac light emoji from 0.749 to 0.752 out of 255.

The engines still lay out Mermaid diagrams, short table columns, emoji,
footnotes and some wrapped lines differently. Rune displays footnote syntax
literally. The Mac preview uses Rune's phone metrics for the phone cases.
The local image case includes raster sampling differences even at matching
dimensions. These results cover settled chat messages, with a separate test
for list styling inside the runtime cache.
