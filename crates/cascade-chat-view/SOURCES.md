# Where this comes from

`cascade-chat-view` draws a chat's conversation with Rune, on the Mac and the iPhone alike. **How a message looks began as Synara's,
its Markdown is now ChatGPT's, one style for both apps. How it moves is Alma's.** This file says which part is from what.

| | From | Version | Licence |
|---|---|---|---|
| Markdown: sizes, spacing, colours | ChatGPT's web page, read from its stylesheets (below) | 26 December 2026 | nothing of it is copied |
| Markdown: rules, file icons, alerts | [Synara](https://github.com/Emanuele-web04/synara) | 2.6.0, commit `5f6ef87843675327a740eafb743483983a1e2671` | MIT |
| Message rail: look, animation, card | Synara's trail; worked by a finger as Alma's | as above | MIT |
| Motion: letters coming out, the page gliding after them, when it follows | Alma (`src/ios-native/Alma`) | 0.4.3078 | MIT |
| Chat, patch and review rendering | [Rune and Rune Kit](https://github.com/anomalyco/rune/tree/591bc516d500b169855c176a50eab40f38c11dec) | `591bc516` | MIT |

Licences and notices are kept in `licenses/`. The Mac library in `mac/lib.rs` hosts
chat, local diffs, pull requests and the file editor. The iPhone library in `ios/lib.rs` enables just
the conversation renderer. Each app packages its library with `scripts/build-chat-view.sh`.
A Mac Release app has this one inside the terminal's (`crates/opencode-terminal/README.md`).
Both use the compiler pinned by `rust-toolchain.toml`. The shared build script
`library.sh` fingerprints the sources and tools. Run `library-test.sh` to check cache invalidation.

What to draw is a list of items (`item.rs`): each a kind, its words and the room under it. `output.rs` makes it from a
thread as Cascade's backend gives it, laid out as Alma lays out an agent's work (`Agents/AgentChatItems.swift`): a run of tool
calls and thinking is a line that says what it did, the one at work keeps its last steps in view, and a turn ends in how long it
took and what it changed. A message sent while a turn is at work stands after that turn (`in_turns`), and a subagent's row names its
own chat, which the Mac app opens. Both apps call it through the same C functions (`thread.rs`) and the same Swift
(`macos/Services/Chat/ChatRowsBridge.swift`).

## Conversation renderer

`src/rune_chat.rs` builds the conversation and keeps rows keyed across streaming updates. `src/rune_chat/rows.rs`
draws the eleven row types with Rune Kit Markdown, syntax highlighting, math and Mermaid. The original
SVG assets, message grouping, zoom metrics, rail and thread reader are shared. `src/markup.rs` handles local
image paths, file icons, code labels and the Synara rules for note links and malformed table separators.
`src/rune_chat/host.rs` drives a Rune `LayerHost` on the native view's Metal layer. Neither app opens a Rune window.

### Mac text anti-aliasing

Chat, diffs, pull requests and their Mac snapshots use `MAC_FONT_SMOOTHING`.
Rune's `FontSmoothing::Off` keeps anti-aliased edges while disabling the additional
stroke dilation. To compare the two settings on a fixed fixture, run `rune-page` with `--font-smoothing on` and
`--font-smoothing off` at the same scale.

### System fonts

Use Xcode or `ios/build.sh` for iOS. A plain `cargo build` uses upstream Rune without the local patch.
`rune-fonts.py` finds the locked `rune-text-fonts` crate through Cargo metadata, copies it into
the build directory and applies `rune-fonts.patch` with a [Cargo path override](https://doc.rust-lang.org/cargo/reference/overriding-dependencies.html#paths-overrides).
The checkout in Cargo's cache stays untouched. Both apps' libraries and the Mac's terminal (`crates/opencode-terminal/build.sh`) are built with it.

Rune's [font loader](https://github.com/anomalyco/rune/blob/591bc516d500b169855c176a50eab40f38c11dec/crates/rune-text-fonts/src/fonts/system_fonts/mmap.rs)
copies files unless it recognizes their canonical paths as immutable. The patch recognizes the iOS system's
FontServices CorePrivate directory. For simulator paths prefixed by a runtime root, it requires both a system
font directory and a local read-only volume, checked on the open descriptor. Other paths retain Rune's original
policy. On the Mac it recognizes the FontServices framework on the sealed system volume: PingFang UI is there, and
copying it took 59 MB from the first Chinese character on. The glyphs still come from the same fonts. On a Rune upgrade, run `fallbackFontsKeepTheChatFootprintSmall` and
`aPageOfEveryKindTogetherScrollsInTime` in `ios/Tests/ChatScrollTests.swift` to check whether the override can be retired.

## File by file

Synara paths are under `apps/web/src`, vendored in this repository at `macos/web/chat/vendor/synara`.

| Here | From |
|---|---|
| `rune_chat/rows.rs` | ChatGPT typography, work rows and controls rendered with Rune Kit |
| `markup.rs`, `synara.rs`, `dollars.rs` | Synara link chips, tables, line breaks, image rows and math delimiter rules |
| `icons.rs`, `icons/` | Synara's central icons (generated list) |
| `icons/tool-*` | the icons of Synara's work rows, by the names `output.rs` gives |
| `icons/reply-*` | our own drawings of the buttons under a reply, to the sizes of ChatGPT's iPhone app (`item.rs` `BUTTON`) |
| `item.rs`, the rows in `rune_chat/rows.rs` | `components/chat/MessagesTimeline.tsx`, `TimelineWorkEntryRow.tsx`: work rows, details, changed files, dividers |
| `motion.rs` | Alma; each constant names its file (`k`) |
| `rail.rs` | `components/chat/MessageTrail.tsx`, `messageTrail.logic.ts`: bars, swell, 90 ms turns, card, where a click lands |
| `rail.rs` `touch`, `HOLD`, `SIDEWAYS`, `TOUCH` | Alma `Chat/TurnRail.swift`: a finger holds, slides and lets go |

### The Markdown's look

All of it is in proportion to the text: 14 points on the Mac, as ChatGPT's app there, 17 on the iPhone, and the size the person picks; a Mac's code stays at 12 beside text of 14. At 16:

| What | How |
|---|---|
| Text | on lines of 26; `#0d0d0d`, dark `#ededed`; bold is semibold |
| Headings | 24 on 32, 20 on 28, 18 on 28, then 16; semibold; 16 over them, 8 under the first, 4 under the second and third |
| Paragraphs | 16 between two, 4 before a list or a quote, 8 after anything else |
| Lists | words 32 in, a number's 37; nothing between items; semibold numbers at every depth |
| Check boxes | 16 square, corners of 2, words 22 in |
| Quotes | a bar of 4 with round ends, words 24 in, 8 over and under; the text's own colour |
| Rules | 28 over and under; black at 15%, dark white at 20% |
| Tables | text of 14; semibold head on 16 with 8 around it, cells on 26 with 10; 24 between columns; lines of 5% |
| Code among words | 0.92 of the text, corners of 6, 6 beside it; `#0b0b0b` at 9%, dark `#f7f7f7` at 12% |
| Code blocks | 12 on 20, corners of 24, a bar of 48 with the language, 20 beside the code; black at 5%, dark white at 10% |
| Links | the text's colour, underlined in grey |
| The person's bubble | corners of 22, 16 and 10 inside; `#e9e9e9` at 50%, dark `#333` at 85% |

Ours alone: the copy button under a table, the button that wraps code, a file link's icon, and GitHub's alerts, which stand as quotes in
their own colour. Theirs underlines links with dots, and has a button that runs Python.

### Motion (`motion.rs`)

| Constants | Alma |
|---|---|
| `GAP` `GAP_SHARE` `DUE` `LEAST` `EASE` `CATCH_UP` | `ProsePace`, `Markdown/ProseFlow.swift` |
| `IDLE` `REVEAL_HZ` | `ProseFlow`, same file |
| `TAIL` `SETTLE` | `ProseInk`, `Markdown/ProseLayout.swift` |
| `GLIDE` `GLIDE_SHARE` `GLIDE_STEP` `NEAR_END` `AT_END` | `Chat/ChatCollectionView.swift` |
| `RELEASE` | same file: UIKit's 0.28 s spring there, a rate measured from the screen here |

Two of its tests hold it to curves logged from Alma's own list.

## What differs between the Mac and the iPhone

On macOS, `RuneCanvas.swift` handles pointer events, scrolling and the display link for a virtual list.
It detaches the layer while the transcript is hidden. On iOS, `RuneChat.swift` owns one shared layer.
`ChatRowsView.swift` owns the native scroll view, gestures, selection menus and `UIUpdateLink`. Layout
pins the canvas. The update link draws the final scroll position before UIKit commits the transaction.
The Metal layer presents in that transaction so its contents move with the scroll view.

Both hosts use Rune's `virtual_rows`. The phone opens with the newest messages. As the reader
scrolls back, `step_headless` adds earlier batches before UIKit adjusts its offset. The first
visible message anchors the viewport while Rune replaces estimated heights with measurements.
UIKit derives `contentSize` from Rune's full scroll range minus the bars. The mounted list's
layout rectangle can shift as Rune moves its window through a long conversation. Until Rune
lays out a change to the bars, the previous layout's insets still apply to its coordinates.

Rune's `live_offset` handles the bounce beyond those insets and `LiveShape` paints the message
rail independently of text layout. A rail jump can mount an offscreen message by key to measure
its destination before UIKit animates there. At the end of the animation Rune resolves that key
again because measuring intervening rows can move the target. Standalone tables in completed phone messages use
Rune's windowed Markdown rows. Both hosts copy text to the native pasteboard.

## In the Mac app

Every chat is this view, filling its pane (`macos/Scenes/Chat/ChatTranscriptView.swift`, `ChatSurface`), under the app's message box; an
approval or the agent's questions stand in the box's place (`AgentPromptPanel.swift`). `TerminalChat` holds the two, for a terminal session's
chat and for one of our own (`LiveChat`). A turn's changed files open the app's diff. Not in it: ⌘F, Select All, editing, reverting and
forking from a message, undoing a turn's files, inline visuals (their tool is not offered), what voice control would read of it, and VoiceOver.
The app owns the menus, clipboard and windows. The display link drives the Metal surface.
On the Mac, `RuneCanvas` keeps triple buffering during interaction. After two idle seconds
it lets macOS reclaim unused buffers once Metal confirms the latest frame reached the screen. A virtual
display (Screen Sharing's) confirms none, so there it is enough that Metal is done with the frame (`DisplayTimes`).
Hidden views detach and call Rune's `trim_memory(true)` to release cached rendering resources.
`src/native.rs` hosts diff and review states, with `mac/lib.rs` dispatching calls by view ID.

## The Changes diff

`diff.rs` reads the working tree, commit or chat patch on a worker. `diff/page.rs` renders a virtual
list with foldable files, line links, discard controls, binary notices and untracked files.
A discard carries the snapshot revision and file, hunk and block indices from the same fixture
as the backend's `local/patch.rs`. `sheet.rs` supplies line numbers and syntax highlighting to
both diff views. Paired edits highlight the changed middle between the shared prefix and suffix.

## The file editor

`editor.rs`, on the Mac only, is Rune Kit's `CodeEditor` over one `TextEdit`: line numbers, highlighting, wrapping, undo and
folding of input into undo steps are Rune's. What is ours is the look (the app's font, size and editor theme), comments, the
marks of the find bar, going to a line, and what tells the app that the text differs from what was saved.

Rune's default features are off (`Cargo.toml`): its Inter faces, video, spelling, PDF, menus and developer tools are in neither app.

## GitHub's pull request

`review/`, on the Mac only, is an open pull request: GitHub's own "Conversation" (Summary) and "Files changed" (Changes) pages, looked at and measured in its newer form
(December 2026), with its words, sizes, colours (Primer's, light and dark, in `look.rs`) and icons (Octicons 19, MIT, `icons/octicons`). Nothing
of GitHub's code is in it. `data.rs` reads what the app gives, `mod.rs` is the page (toolbar, tree, files, hidden lines, keys), `threads.rs` the
comments, `files.rs` the pictures and videos dropped, pasted or picked for one (`gh` uploads them), `menus.rs` the menus; `told.rs` reads the conversation and words what happened, `talk.rs` draws and works it. The rows are the kit's diff through `diff/sheet.rs`. It asks the app for everything (`mac/lib.rs`, `review_`): JSON out
(`Told` 6: `call`, `picture`, `prefs`, `open`, `tab`, `pull`, `writing`), and `reply`, `picture`, `load`, `tab`, `go` and `key` back.

In Summary: the description and comments (written, edited, deleted, hidden, quoted, reacted to, with task boxes, folds and pictures), reviews with
their threads and the lines they are on, commits, what happened, the checks, the merge in each of its ways (at once, when it is ready, past the rules,
through a queue), its stack, updating and deleting the branch, drafts, closing, and the side: reviewers, assignees, labels, milestone, linked issues,
notifications (`gh` needs its `notifications` scope), locking. Not in it: restoring a branch (GitHub's API has no way), Projects, and videos, which are links.
GitHub Markdown passes through `told.rs` before Rune Kit renders it.
`card.rs` applies Primer typography and colours. `input.rs` connects Rune text editors to AppKit
keyboard commands, paste, input methods and file drops. `sheet_view.rs` lays out virtual rows.

In Changes: the commit range, the tree and its filters, unified and split, whitespace, Viewed, folding, hidden lines, pictures before and after,
comments on a line, lines or a file, at once or in a review, replies, edits, reactions, hiding, resolving, suggestions one by one or in a batch,
the review and its verdict, line links and GitHub's keys. What is being written holds the lines it was begun on: when they read otherwise
(new commits, other commits chosen) it is not sent until its lines are picked again, and one whose file or thread is no longer shown stands over the diff.
With only some commits shown, what GitHub would put on another line is not sent, and the box says why. Not in it: the "Only files owned by you" filter (it needs CODEOWNERS), a rendered
Markdown diff, and outdated threads, which are in Summary.

Run `cargo test --locked --lib` for Rune pointer and keyboard tests with mock replies.
The Mac's `OpenPullRequestTests` and `DiffPageTests` also exercise the Swift bridge.
To capture a tab from a local JSON response without connecting to GitHub, run
`REVIEW=/path/to/changes.json cargo run --locked --all-features --bin rune-page -- --size 1050x760 --settle --snap /tmp/files.png`.
For Summary use a conversation response and add `SUMMARY=1`. These captures omit the app's outer
header and any avatars or files that would require network access.

On a Mac where display links are paused, set `TEST_RUNNER_CASCADE_CHAT_CLOCK=1` for the test clock.

## The rail

A bar for each message the person sent. At the left, where Synara has it, on both; Alma's phone app has its own
at the right. On the Mac the pointer works it as in Synara: over it the bars swell and the card shows, a click goes to the
message; pressed, it is dragged as Alma's is, off to the side too, and goes to the message it is let go on. On the iPhone it is the same under a finger: the host gives
it one that touches the bars at once, or one that has rested beside them, on `cascade_chat_rail`'s strip, for `HOLD` seconds
(`cascade_chat_rail_touch`), and scrolls where it says; and it tells what its own bars cover (`cascade_chat_cover`), for the rail to stand between them. Ours alone: a rail taller than its room keeps the message being read in
view, a finger reaches all of it, and beside a narrow column it stands in the text's margin where Synara hides it. Left out:
the bars moving with a microphone's level, and working it from the keyboard.

## Checking the conversation

From `crates/cascade-chat-view`, capture the Rune conversation with the shared fixture.

```sh
cargo run --locked --release --no-default-features --features snapshots --bin rune-page -- \
  --size 780x780 --scale 2 --settle --snap /tmp/rune.png --tree /tmp/rune.json
```

Set `DARK=1` for the dark palette. For a phone use `PHONE=1` and `--size 393x852`.
`ITEMS` accepts another JSON list. The Mac's `ChatTranscriptTests` and the iOS `ChatScrollTests`
exercise the actual app hosts. Run the shared renderer tests with `cargo test --lib --all-features`.
