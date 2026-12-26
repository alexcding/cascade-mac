# Where this comes from

`cascade-chat-view` draws a chat's conversation with GPUI, on the Mac and the iPhone alike. **How a message looks began as Synara's,
and need not match it any more: there is one style, for both apps. How it moves is Alma's.** This file says which part is from what.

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

The folders: `src/` is the view; `mac/` the library the Mac app loads (`lib.rs`; `macos/scripts/build-chat-view.sh` in the
app's build) and a window for it by itself (`chat-page`, `chat-bench`); `ios/` the library an
iPhone app loads (`ios/build.sh` by itself, `ios/scripts/build-chat-view.sh` in the app's build). **Cascade's iPhone app
uses it; the Mac app does with Settings → General → New chat view on, which it is not at first.** It needs the Rust that `rust-toolchain.toml` names, newer than the rest of Cascade does;
rustup installs that one beside the others and leaves the default as it is.

What to draw is a list of items (`item.rs`): each a kind, its words and the room under it. `output.rs` makes it from a
thread as Cascade's backend gives it, laid out as Alma lays out an agent's work (`Agents/AgentChatItems.swift`): a run of tool
calls and thinking is a line that says what it did, the one at work keeps its last steps in view, and a turn ends in how long it
took and what it changed. The iPhone app shows that, and so does a terminal session's Chat on the Mac: both apps call it through the
same C functions (`thread.rs`) and the same Swift (`macos/Services/Chat/ChatRows.swift`). **For the Mac's other chats the page still
makes the list**, with Synara's own code (`macos/web/chat/src/transcriptItems.ts`), until they have no page either.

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
| `icons/tool-*` | the icons of Synara's work rows, by the names `transcriptItems.ts` gives |
| `item.rs`, the rows in `chat.rs` | `components/chat/MessagesTimeline.tsx`, `TimelineWorkEntryRow.tsx`: work rows, details, changed files, dividers |
| `bar.rs` | macOS's own overlay scroll bar: 7 points, 11 with a track under the pointer, gone at rest; or always there where System Settings says so |
| `math.rs` | `.katex` in `index.css`; laid out by RaTeX |
| `chat.rs` `row` | `components/chat/MessagesTimeline.tsx`: bubble, column width, space between rows |
| `chat.rs` `grew`, `keep_up`, `watch_wheel` | Alma `Chat/ChatCollectionView.swift` |
| `motion.rs` | Alma; each constant names its file (`k`) |
| `rail.rs` | `components/chat/MessageTrail.tsx`, `messageTrail.logic.ts`: bars, swell, 90 ms turns, card, where a click lands |
| `rail.rs` `touch`, `HOLD`, `SIDEWAYS`, `TOUCH` | Alma `Chat/TurnRail.swift`: a finger holds, slides and lets go |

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

GPUI Kit draws Markdown, but not as Synara does, so the copy in `vendor/gpui-kit` is changed. It is 1.1.0 at commit
`f168e6f`, only the two crates changed here, without their
tests and examples; the others come from crates.io. What was changed in it, and in GPUI's Apple and
iPhone platform crates (0.3.0), is in `vendor/patches`; run `vendor/patches.sh` after another change to write them again.

- `text/state.rs`: text up to 32 KB is read as it is set, not 4 KB, so a chat that opens has its height from the first frame.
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
- `gpui_platform_macos`: `embed.rs`, the same on a Mac, where it draws by itself: GPUI's window is made and never shown, its
  view goes into the app's window, and what GPUI asks of its window (screen, scale, key, covered or not, where the pointer
  is) it asks of the one its view is in. It takes over no run loop, menu, delegate or tabbing of the app's.

## What differs between the Mac and the iPhone

Only `Metrics` (sizes, and `touch`) and `Scroll`. On the Mac the view scrolls itself. On the iPhone the app's own scroll
view does, for a finger's fling and bounce, and tells the view where it stands; so its scroll bar is iOS's own, and the Mac's is
`bar.rs`, which counts a row not laid out yet as an average one. Copying goes through GPUI's clipboard on
both; text is selected with the pointer on the Mac only.

## In the Mac app

A terminal session's Chat has no page: the view fills the pane (`macos/Scenes/Workspace/TerminalChat.swift`), what the page did for its message
box is the app's (`TerminalComposer.swift`), and an approval or the agent's questions stand in the box's place (`AgentPromptPanel.swift`).
A thread the view cannot read goes to the page. Not in it yet: ⌘F, Select All and what voice control reads of a page. VoiceOver is not asked for.

In every other chat the page stays and keeps all of a chat but the drawing of the conversation: under it, seen through the gap it leaves, is a
view of this library's (`macos/Scenes/Chat/ChatTranscriptView.swift`, `ChatPageSurfaceHost`; the page's side is
`nativeTranscript.tsx`). The page says what the conversation is, where, and what covers it; clicks there are this view's
unless something of the page's stands under the pointer. A chat this view cannot draw whole is drawn by the page (`nativeCanDraw`): one with a
picture, a visual or a subagent, a subagent's own thread, one forked from another, and one whose last turn failed, for the buttons that go on from there;
so is one being searched with ⌘F, and every chat with the setting off. A turn's changed files open the page's changes. Not in it yet: editing, reverting and forking from a message,
undoing a turn's files, a file card's own menu, the app's blur behind the message box (the conversation only goes faint there), Select All, and VoiceOver.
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

Read its processor use beside a run of an older build made at the same time: on a busy Mac both come out at up to twice as much. The memory
it prints holds about 225 MB of the graphics driver's own on an M4 Max: any program that draws with Metal has it while it draws, and it is
given back some two seconds after the last frame. In the Mac app a chat costs its page as well (WebKit's page and graphics processes), so
compare the three together.

## Size

The iPhone's library, as `ios/build.sh` makes it, is 72 MB, 19.5 MB zipped. About 39 MB of it is the grammars that colour
code (Kotlin, C#, Swift, Scala and C++ are half of that; each is a feature of `gpui-component`), and about 8 MB merman.
