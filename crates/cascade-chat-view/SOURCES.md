# Where this comes from

`cascade-chat-view` draws a chat's conversation with GPUI, on the Mac and the iPhone alike. **How a message looks is Synara's.
How it moves is Alma's.** This file says which part is from what, so either can be followed when it changes.

| | From | Version | Licence |
|---|---|---|---|
| Markdown: look, spacing, colours, icons, rules | [Synara](https://github.com/Emanuele-web04/synara) | 2.6.0, commit `5f6ef87843675327a740eafb743483983a1e2671` | MIT |
| Message rail: look, animation, card | Synara's trail; worked by a finger as Alma's | as above | MIT |
| Motion: letters coming out, the page gliding after them, when it follows | Alma (`src/ios-native/Alma`) | 0.4.3078 | MIT |
| Drawing and layout | GPUI 0.3.0, GPUI Kit 1.1.0 (patched, below) | | Apache-2.0 |
| Maths | [RaTeX](https://github.com/erweixin/RaTeX), a Rust port of KaTeX, which Synara uses | 0.1.16 | MIT |
| Diagrams | [merman](https://github.com/Latias94/merman), which redoes Mermaid 12.4.1, the release Synara uses | 0.14.0 | MIT or Apache-2.0; its ELK layout EPL-2.0 |
| Code colours | tree-sitter, with the GitHub light and dark palettes Synara's highlighter (Shiki) uses | | MIT |

Synara's and Alma's licences are in `licenses/`, GPUI's and the Kit's beside their code in `vendor/`.

The folders: `src/` is the view, `mac/` a window for it on a Mac (`chat-page`, `chat-bench`), `ios/` the library an
iPhone app loads (`ios/build.sh` by itself, `ios/scripts/build-chat-view.sh` in the app's build). **Cascade's iPhone app
uses it; the Mac app does not yet.** It needs the Rust that `rust-toolchain.toml` names, newer than the rest of Cascade does;
rustup installs that one beside the others and leaves the default as it is.

What to draw is a list of items (`item.rs`): each a kind, its words and the room under it. For a chat of Cascade's it is
made by Synara's own code, so what a chat shows and how its work folds is decided in one place: `macos/web/chat/src/transcriptRows.ts`,
built beside the chat page as `TranscriptRows.js` and run by the app in JavaScriptCore.

## File by file

Synara paths are under `apps/web/src`, vendored in this repository at `macos/web/chat/vendor/synara`.

| Here | From |
|---|---|
| `markdown.rs` `style`, `Palette`, `view` | `index.css`: `.chat-markdown` and its theme variables, as WebKit resolves them |
| `markdown.rs` `view_user` | `index.css`: `.chat-markdown--user` |
| `markdown.rs` `fence`, `code_header` | `lib/codeFence.ts`, and the code block in `components/ChatMarkdown.tsx` |
| `markdown.rs` `alert` | GitHub alerts in `components/ChatMarkdown.tsx` |
| `markdown.rs` `Marks`, `file_icon` | the icons of links and files, `lib/linkChips.ts` |
| `diagram.rs` | `components/MermaidDiagram.tsx`, `MermaidDiagramViewer.tsx`; drawn by merman |
| `icons.rs`, `icons/` | Synara's central icons (generated list) |
| `icons/tool-*` | the icons of Synara's work rows, by the names `transcriptRows.ts` gives |
| `item.rs`, the rows in `chat.rs` | `components/chat/MessagesTimeline.tsx`, `TimelineWorkEntryRow.tsx`: work rows, details, changed files, dividers |
| `bar.rs` | macOS's own overlay scroll bar: 7 points, 11 with a track under the pointer, gone at rest; or always there where System Settings says so |
| `math.rs` | `.katex` in `index.css`; laid out by RaTeX |
| `chat.rs` `row` | `components/chat/MessagesTimeline.tsx`: bubble, column width, space between rows |
| `chat.rs` `grew`, `keep_up`, `watch_wheel` | Alma `Chat/ChatCollectionView.swift` |
| `motion.rs` | Alma; each constant names its file (`k`) |
| `rail.rs` | `components/chat/MessageTrail.tsx`, `messageTrail.logic.ts`: bars, swell, 90 ms turns, card, where a click lands |
| `rail.rs` `touch`, `HOLD`, `SLOP`, `SIDEWAYS`, `TOUCH` | Alma `Chat/TurnRail.swift`: a finger holds, slides and lets go |

### Motion (`motion.rs`)

| Constants | Alma |
|---|---|
| `GAP` `GAP_SHARE` `DUE` `LEAST` `EASE` `CATCH_UP` | `ProsePace`, `Markdown/ProseFlow.swift` |
| `IDLE` `REVEAL_HZ` | `ProseFlow`, same file |
| `TAIL` `SETTLE` | `ProseInk`, `Markdown/ProseLayout.swift` |
| `GLIDE` `GLIDE_SHARE` `GLIDE_STEP` `NEAR_END` `AT_END` `HELD_TOP` `HELD_FOOT` | `Chat/ChatCollectionView.swift` |
| `RELEASE` | same file: UIKit's 0.28 s spring there, a rate measured from the screen here |

Two of its tests hold it to curves logged from Alma's own list.

## The kit's patches

GPUI Kit draws Markdown, but not as Synara does, so the copy in `vendor/gpui-kit` is changed. It is 1.1.0 at commit
`f168e6f`, only the two crates changed here, without their
tests and examples; the others come from crates.io. What was changed in it, and in GPUI's Apple and
iPhone platform crates (0.3.0), is in `vendor/patches`; run `vendor/patches.sh` after another change to write them again.

- `text/node.rs`: margins that collapse as CSS's do, heading sizes, list markers, check boxes, links, code headers.
- `text/utils.rs`, `node.rs`: table columns, from Synara's `lib/markdownTableLayout.ts`.
- `text/format/dollars.rs`: which dollars are maths, from `protectLiteralMarkdownDollars` in `ChatMarkdown.tsx`.
- `text/format/synara.rs`: table repair, `[[notes]]`, `<br>` and pictures on lines of their own, from
  `lib/markdownTableRepair.ts`, `remarkWikiLinks.ts`, `remarkHtmlBreaks.ts` and `remarkImageRows.ts`; and the person's
  line breaks (`remark-breaks`). The repair keeps the text's length, so a selection still finds its place in the source.
- `text/{state,inline,stream_fade}.rs`: a reveal the host drives (`set_reveal`), which `motion.rs` moves.
- `text/{node,text_view,state}.rs`: `code_block_body`, which puts a diagram where a block's code would be.
- `component/input/search.rs`: one icon the released `gpui-kit-assets` does not have yet; nothing here shows it.
- `gpui_platform_apple/text_system.rs`: letter spacing (a made-up font feature, `TRAK`), and the medium weight, which
  the font matcher missed.
- `gpui_platform_ios`: `embed.rs`, a GPUI view inside another app's own view, drawn when that app says.

## What differs between the Mac and the iPhone

Only `Metrics` (sizes, and `touch`) and `Scroll`. On the Mac the view scrolls itself. On the iPhone the app's own scroll
view does, for a finger's fling and bounce, and tells the view where it stands; so its scroll bar is iOS's own, and the Mac's is
`bar.rs`, which counts a row not laid out yet as an average one. Copying goes through GPUI's clipboard on
both; text is selected with the pointer on the Mac only.

## The rail

A bar for each message the person sent. At the left, where Synara has it, on both; Alma's phone app has its own
at the right. On the Mac the pointer works it as in Synara: over it the bars swell and the card shows, a click goes to the
message; pressed, it is dragged as Alma's is, off to the side too, and goes to the message it is let go on. On the iPhone it is the same under a finger: the host gives
it one that touches the bars at once, or one that has rested beside them, on `gpui_chat_rail`'s strip, for `HOLD` seconds
(`gpui_chat_rail_touch`), and scrolls where it says; and it tells what its own bars cover (`gpui_chat_cover`), for the rail to stand between them. Ours alone: a rail taller than its room keeps the message being read in
view, a finger reaches all of it, and beside a narrow column it stands in the text's margin where Synara hides it. Left out:
the bars moving with a microphone's level, and working it from the keyboard.

## Known differences from Synara

- GPUI puts lines on whole pixels, so a line of 21.125 points is 21: about 4 points over a full window.
- Tree-sitter reads code itself; some words take another of the palette's colours than Shiki gives them.
- A picture that cannot be read shows its description, not Synara's card with Retry and Download. One on the web is never
  fetched, as in the app's own chat page.
- The right edge always leaves the scroller its 10 points; Synara's page takes them back when it does not scroll.
- A dashed table row is repaired only where the new one fits in as many characters: a head of up to twice its cells.
- Diagrams: merman measures words a little differently, so boxes can be a few points off; there is no full-screen button, a
  zoomed one is dragged with the pointer only, and the rarest kinds (C4's and architecture's icons, Wardley, …) stay code.
- Not here yet: skill and mention chips, right-to-left text.

## Checking it

`tools/match.sh tools/one.md` (add `phone` for the iPhone's sizes) draws a message in Synara's own page and in this view,
light and dark, on the second display, and prints how far each line is apart; the pictures are left in `tools/out`.
`STREAM=1` has `chat-page` write the message as an agent does. `chat-bench` measures streaming, scrolling, switching, memory and idling.

## Size

The iPhone's library, as `ios/build.sh` makes it, is 72 MB, 19.5 MB zipped. About 39 MB of it is the grammars that colour
code (Kotlin, C#, Swift, Scala and C++ are half of that; each is a feature of `gpui-component`), and about 8 MB merman.
