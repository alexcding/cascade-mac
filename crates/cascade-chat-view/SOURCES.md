# Where this comes from

`cascade-chat-view` draws a chat's conversation with GPUI, on the Mac and the iPhone alike. **How a message looks began as Synara's,
its Markdown is now ChatGPT's, one style for both apps. How it moves is Alma's.** This file says which part is from what.

| | From | Version | Licence |
|---|---|---|---|
| Markdown: sizes, spacing, colours | ChatGPT's web page, read from its stylesheets (below) | 26 December 2026 | nothing of it is copied |
| Markdown: rules, file icons, alerts | [Synara](https://github.com/Emanuele-web04/synara) | 2.6.0, commit `5f6ef87843675327a740eafb743483983a1e2671` | MIT |
| Message rail: look, animation, card | Synara's trail; worked by a finger as Alma's | as above | MIT |
| Motion: letters coming out, the page gliding after them, when it follows | Alma (`src/ios-native/Alma`) | 0.4.3078 | MIT |
| Drawing and layout | GPUI 0.3.0, GPUI Kit 1.1.0 (patched, below) | | Apache-2.0 |
| Maths | [RaTeX](https://github.com/erweixin/RaTeX), a Rust port of KaTeX, which Synara uses | 0.1.16 | MIT |
| Diagrams | [merman](https://github.com/Latias94/merman), which redoes Mermaid 12.4.1, the release Synara uses | 0.14.0 | MIT or Apache-2.0; its ELK layout EPL-2.0 |
| Code colours | tree-sitter, in ChatGPT's light and dark code colours | | MIT |

Synara's and Alma's licences are in `licenses/`, GPUI's and the Kit's beside their code in `vendor/`.

The folders: `src/` is the view; `mac/` the library the Mac app loads (`lib.rs`; `macos/scripts/build-chat-view.sh` in the
app's build) and a window for it by itself (`chat-page`, `chat-bench`); `ios/` the library an
iPhone app loads (`ios/build.sh` by itself, `ios/scripts/build-chat-view.sh` in the app's build). **Both of Cascade's
apps draw every chat with it.** It needs the Rust that `rust-toolchain.toml` names, newer than the rest of Cascade does;
rustup installs that one beside the others and leaves the default as it is. Both apps get the library from `library.sh`, which keeps
each one it builds under a fingerprint of all that went into it and builds only what it has not kept; `library-test.sh` checks that.

What to draw is a list of items (`item.rs`): each a kind, its words and the room under it. `output.rs` makes it from a
thread as Cascade's backend gives it, laid out as Alma lays out an agent's work (`Agents/AgentChatItems.swift`): a run of tool
calls and thinking is a line that says what it did, the one at work keeps its last steps in view, and a turn ends in how long it
took and what it changed. A message sent while a turn is at work stands after that turn (`in_turns`), and a subagent's row names its
own chat, which the Mac app opens. Both apps call it through the same C functions (`thread.rs`) and the same Swift
(`macos/Services/Chat/ChatRows.swift`).

## File by file

Synara paths are under `apps/web/src`, vendored in this repository at `macos/web/chat/vendor/synara`.

| Here | From |
|---|---|
| `markdown.rs` `style`, `Palette`, `code_theme`, `view_user` | ChatGPT's page, see "The Markdown's look" |
| `markdown.rs` `fence`, `code_header` | `lib/codeFence.ts`; its look is ChatGPT's |
| `markdown.rs` `alert` | GitHub alerts in `components/ChatMarkdown.tsx` |
| `markdown.rs` `Marks`, `file_icon` | the icons of files, `lib/linkChips.ts` |
| `diagram.rs` | `components/MermaidDiagram.tsx`, `MermaidDiagramViewer.tsx`; drawn by merman |
| `icons.rs`, `icons/` | Synara's central icons (generated list) |
| `icons/tool-*` | the icons of Synara's work rows, by the names `output.rs` gives |
| `icons/reply-*` | our own drawings of the buttons under a reply, to the sizes of ChatGPT's iPhone app (`item.rs` `BUTTON`) |
| `item.rs`, the rows in `chat.rs` | `components/chat/MessagesTimeline.tsx`, `TimelineWorkEntryRow.tsx`: work rows, details, changed files, dividers |
| `bar.rs` | macOS's own overlay scroll bar: 7 points, 11 with a track under the pointer, gone at rest; or always there where System Settings says so |
| `math.rs` | KaTeX's 1.21 times the text; laid out by RaTeX |
| `chat.rs` `row` | `components/chat/MessagesTimeline.tsx`: bubble, column width, space between rows |
| `chat.rs` `grew`, `keep_up`, `watch_wheel` | Alma `Chat/ChatCollectionView.swift` |
| `motion.rs` | Alma; each constant names its file (`k`) |
| `rail.rs` | `components/chat/MessageTrail.tsx`, `messageTrail.logic.ts`: bars, swell, 90 ms turns, card, where a click lands |
| `rail.rs` `touch`, `HOLD`, `SIDEWAYS`, `TOUCH` | Alma `Chat/TurnRail.swift`: a finger holds, slides and lets go |

### The Markdown's look

All of it is in proportion to the text: 16 points on the Mac, 17 on the iPhone, and the size the person picks. At 16:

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
their own colour. Theirs underlines links with dots, which GPUI cannot draw, and has a button that runs Python.

### Motion (`motion.rs`)

| Constants | Alma |
|---|---|
| `GAP` `GAP_SHARE` `DUE` `LEAST` `EASE` `CATCH_UP` | `ProsePace`, `Markdown/ProseFlow.swift` |
| `IDLE` `REVEAL_HZ` | `ProseFlow`, same file |
| `TAIL` `SETTLE` | `ProseInk`, `Markdown/ProseLayout.swift` |
| `GLIDE` `GLIDE_SHARE` `GLIDE_STEP` `NEAR_END` `AT_END` | `Chat/ChatCollectionView.swift` |
| `RELEASE` | same file: UIKit's 0.28 s spring there, a rate measured from the screen here |

Two of its tests hold it to curves logged from Alma's own list.

## The kit's patches

GPUI Kit draws Markdown, but not as ChatGPT does or by Synara's rules, so the copy in `vendor/gpui-kit` is changed. It is 1.1.0 at commit
`f168e6f`, only the two crates changed here, without their
tests and examples; the others come from crates.io. What was changed in it, and in GPUI's Apple and
iPhone platform crates (0.3.0), is in `vendor/patches`; run `vendor/patches.sh` after another change to write them again.

- `text/state.rs`: text up to 32 KB is read as it is set, not 4 KB, so a chat that opens has its height from the first frame.
- `text/node.rs`, `document.rs`: margins that collapse as CSS's do (`flow_gap`), heading sizes, list markers, check boxes, quotes, links, code headers.
- `component/highlighter/languages/{diff,json,markdown}`: a line taken out, a key and a heading's marks take the colours they have there.
- `text/utils.rs`, `node.rs`: table columns' widths, from Synara's `lib/markdownTableLayout.ts`.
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
- `gpui_platform_macos`: `embed.rs`, the same on a Mac, where it draws by itself: GPUI's window is made and never shown, its
  view goes into the app's window, and what GPUI asks of its window (screen, scale, key, covered or not, where the pointer
  is) it asks of the one its view is in. It takes over no run loop, menu, delegate or tabbing of the app's.

## What differs between the Mac and the iPhone

Only `Metrics` (sizes, and `touch`) and `Scroll`. On the Mac the view scrolls itself. On the iPhone the app's own scroll
view does, for a finger's fling and bounce, and tells the view where it stands; so its scroll bar is iOS's own, and the Mac's is
`bar.rs`, which counts a row not laid out yet as an average one and moves its knob as far as the page moved (`Knob`), so it does not jump when
such a row turns out taller. Copying goes through GPUI's clipboard on
both; text is selected with the pointer on the Mac only.

## In the Mac app

Every chat is this view, filling its pane (`macos/Scenes/Chat/ChatTranscriptView.swift`, `ChatSurface`), under the app's message box; an
approval or the agent's questions stand in the box's place (`AgentPromptPanel.swift`). `TerminalChat` holds the two, for a terminal session's
chat and for one of our own (`LiveChat`). A turn's changed files open the app's diff. Not in it: ⌘F, Select All, editing, reverting and
forking from a message, undoing a turn's files, inline visuals (their tool is not offered), what voice control would read of it, and VoiceOver.
Text is selected with the pointer and copied with Edit → Copy (`cascade_chat_copy`; the app writes the clipboard). GPUI runs inside the app here, so the
vendored `gpui-platform-macos` (`embed.rs`) leaves what is the whole app's alone: its menus, delegate, appearance, notifications, activation and quitting.

## The rail

A bar for each message the person sent. At the left, where Synara has it, on both; Alma's phone app has its own
at the right. On the Mac the pointer works it as in Synara: over it the bars swell and the card shows, a click goes to the
message; pressed, it is dragged as Alma's is, off to the side too, and goes to the message it is let go on. On the iPhone it is the same under a finger: the host gives
it one that touches the bars at once, or one that has rested beside them, on `gpui_chat_rail`'s strip, for `HOLD` seconds
(`gpui_chat_rail_touch`), and scrolls where it says; and it tells what its own bars cover (`gpui_chat_cover`), for the rail to stand between them. Ours alone: a rail taller than its room keeps the message being read in
view, a finger reaches all of it, and beside a narrow column it stands in the text's margin where Synara hides it. Left out:
the bars moving with a microphone's level, and working it from the keyboard.

## Known differences from the two

- Tree-sitter reads code itself; some words take another of the palette's colours than their page gives them, or none (JavaScript's variables).
- A picture that cannot be read shows its description, not Synara's card with Retry and Download. One on the web is never
  fetched.
- The right edge always leaves the scroller its 10 points; Synara's page takes them back when it does not scroll.
- A dashed table row is repaired only where the new one fits in as many characters: a head of up to twice its cells.
- Diagrams: merman measures words a little differently, so boxes can be a few points off; there is no full-screen button, a
  zoomed one is dragged with the pointer only, and the rarest kinds (C4's and architecture's icons, Wardley, …) stay code.
- Not here yet: skill and mention chips, right-to-left text.

## Checking it

`MD=file.md OUT=out.png chat-page` (in `mac/`) draws a message by itself; `DARK=1`, `PHONE=1`, `W=` and `H=` say how.
`THREAD=thread.json UP=1` turns the wheel up through a whole chat and prints where the scroll bar goes. `STREAM=1` has `chat-page` write the message as an agent does. `chat-bench` measures streaming, scrolling, switching, memory and idling.

Read its processor use beside a run of an older build made at the same time: on a busy Mac both come out at up to twice as much. The memory
it prints holds about 225 MB of the graphics driver's own on an M4 Max: any program that draws with Metal has it while it draws, and it is
given back some two seconds after the last frame.

## Size

The iPhone's library, as `ios/build.sh` makes it, is 72 MB, 19.5 MB zipped. About 39 MB of it is the grammars that colour
code (Kotlin, C#, Swift, Scala and C++ are half of that; each is a feature of `gpui-component`), and about 8 MB merman.
