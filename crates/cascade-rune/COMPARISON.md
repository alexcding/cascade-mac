# AppKit, SwiftUI and Rune comparison

Rune and the two native clients have different rendering and some different layouts.
The overview regression checks the session row at both window widths. This check
does not establish pixel parity across the app.

## Comparing individual screens

Open the [offline viewer](target/native-comparison/Cascade-comparison.html)
for side-by-side, slider and difference views. Choose a reference, screen and size.
The 18 destinations include Overview, Tickets, Board, Pull Requests, Automation,
New Task, Project Settings and 11 Settings sections. The test inventory uses
one project and one task with no authenticated integrations. Full windows
use 1000 × 680 light and 760 × 480 dark. Settings uses 820 × 720 and 720 × 560.
The viewer crops the Rune sheet to those bounds. Native captures contain
the content view, so macOS titlebar controls and some materials are absent.
Hidden native windows can leave loading states and platform-hosted content blank.
Background, typography, control styles and the timing of status updates affect pixel differences.

Run the following from the repository root on macOS to regenerate the AppKit
reference and comparison. Confirm Swift Testing ran one test and exported 36 images.

```sh
TEST_RUNNER_CASCADE_NATIVE_REFERENCE=1 \
TEST_RUNNER_CASCADE_DATA_DIR="$PWD/macos/.build/native-sample-data" \
TEST_RUNNER_CASCADE_WORKTREES_DIR="$PWD/macos/.build/native-sample-trees" \
xcodebuild test -project macos/Cascade.xcodeproj -scheme Cascade \
  -configuration Debug -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath macos/.build/xcode -only-testing:CascadeTests/RuneReferenceTests
cd crates/cascade-rune
python3 compare_native.py --require-appkit --portable
```

The SwiftUI captures came from `6a222589` before the update to AppKit at
`80938a13`. They are optional local artifacts in `macos/.build/SWIFT-REFERENCE`.
A clean checkout generates AppKit and Rune only. The default test run skips
the opt-in capture. The test uses the local refresh transport, captures
each window’s content bounds and writes a view tree alongside the PNG.

Run `python3 snapshots.py` here to generate [the local gallery](target/comparison/README.md). It renders 116 macOS fixture states at 1000 × 680 in light mode at 2× and 760 × 480 in dark mode at 1×. Each PNG has a layout tree and input script beside it. The script checks horizontal bounds for buttons, dialogs and text boxes and minimum heights for selected scrollable panels. The sprint board has two horizontal scroll checks that bring the first and last columns fully into view.

## Terminal switching

Run `python3 terminal_switch.py` to compare six direct selections with six rapid sidebar sequences at each of 760 × 480, 1000 × 680 and 1360 × 780. Each sequence clicks six sessions 40 ms apart. The check requires one terminal, the correct final prompt and byte-identical PNGs for the direct and rapid paths. All 18 pairs matched. These comparisons use Rune fixtures on both sides.

The macOS test `switching_six_live_shells_only_draws_the_selected_output` uses six real shells in a temporary PTY service. It checks the Rune render tree across 18 sidebar switches, including background output and window resizing.

## Session menu

`cargo run --locked -- --scene session-quick --size 1520x760 --theme dark --scale 1 --at 0.3 --snap target/quick-current.png` renders a chat beside its 204-point action card. At a chat width of 1,270 points the card leaves 8 points between the chat and card, and 18 points at the trailing edge. The resize test also checks 1,269 points, a compact window and the terminal. The card has a flat fill.

## Matched six-session sample on December 28

Both apps ran the same six local mock transcripts in separate profiles.
Each had its own PTY service, six shells and six Python children. Each
window was 1000 × 680, visible and inactive, with no signed-in web pages.
These are medians of three physical footprint readings in MiB with
`vmmap -summary`. Totals use the unrounded measurements.

| Process group | Rune, optimized | AppKit, Xcode Debug |
| --- | ---: | ---: |
| Application with embedded backend | 68.9 | 47.1 |
| PTY helper | 35.3 | 25.3 |
| Shells and mock CLIs | 73.5 | 65.9 |
| **Total** | **177.7** | **138.3** |

The Rune total was 39.4 MiB higher, including 21.8 MiB in the app process.
A separate `vmmap` sample showed 21.0 MiB of dirty IOSurface pages in Rune
and 16 KiB in AppKit. IOSurface holds graphics buffers shared between
processes, so the charge to one process alone does not measure total system
graphics memory. Mapped files showed zero dirty bytes in both app processes.
The PTY services used 20.0 MiB and 10.9 MiB of dirty small allocations
respectively. Their terminal snapshots and child memory are included above.

The sample used the build immediately before the file breadcrumb and
filter changes. Two runs ended before all six transcripts finished and were
excluded. For the completed run the six mocks printed before Rune attached. AppKit
attached before its mocks printed. All twelve terminals reached their final
line and showed only their own session label. The two builds also differ in
optimization and idle duration. A previous run with both clients attached
before printing measured 175.1 MiB and 141.2 MiB. These measurements include
the entire process groups and cannot isolate the cost of the UI frameworks.

### Repeating the measurement

Use two isolated profiles with six mock sessions each. Match the content,
appearance, display scale, pane selection, window dimensions, build profiles
and idle time. Attach both apps before printing identical transcripts and
check the six session labels in each window. Keep the windows visible and
inactive while measuring. Supply the process IDs of each demo and its own
`cascade-ptyd` in the order below. Omit either pair to measure just one app.

```sh
python3 memory_compare.py --rune "$RUNE_PID" "$RUNE_PTY_PID" --native "$NATIVE_PID" "$NATIVE_PTY_PID"
```

The script reads process IDs and `vmmap` summaries on macOS. It requires six
shells with a single child each and rejects overlapping or changing process
trees. It cannot infer the contents of the terminals or the active tab. It
does not count out-of-process WindowServer or WebKit services. Compare
browsing separately.

## Historical six-session memory sample

After the pinning change, both clients had six Zsh processes running the same
Python demo program. Four used the Claude label and two used Codex. Each
printed 60 turns with 24 file edits per turn, ANSI colors and multilingual
text, then waited at a prompt. No real model calls were made. The Rune build
was an optimized, ad-hoc signed bundle using a separate temporary data folder.

Median physical footprint in MiB across three settled `vmmap -summary` readings
per process group on December 27, 2026. Totals use the underlying values before
rounding.

| Process group | Rune | Native comparison instance |
| --- | ---: | ---: |
| App, including backend | 79.9 | 150.5 |
| PTY helper | 31.6 | 34.7 |
| Six shells and six mock CLIs | 73.0 | 60.5 |
| **Total** | **184.5** | **245.7** |

Neither app was frontmost. Rune was onscreen at 1000 × 680, and the existing
native comparison window was offscreen at 1920 × 966. Their lifetimes,
window states and build configurations were not controlled together. This
sample describes the running processes. It cannot isolate the memory cost
of either UI framework or predict the cost of a signed-in web page.

### Follow-up after the font change

Two optimized Rune builds ran the same six mock CLIs with the same isolated
profile and no signed-in web pages. The first used a script fallback alone.
The second also included the public PingFang family in the initial UI and
monospace font lists. As above, these are median physical footprints in MiB
from three settled samples. The peak is a separate reading for the app alone.

| Process group | Before | After |
| --- | ---: | ---: |
| App, including backend | 121.3 | 70.2 |
| PTY helper | 31.7 | 31.7 |
| Six shells and six mock CLIs | 72.8 | 73.3 |
| **Total** | **225.8** | **175.3** |
| App peak during startup | 397.9 | 320.1 |

Later, with the same six mock CLIs still running, a second set of three
readings gave 71.1 MiB for the app, 30.4 MiB for the helper and 57.6 MiB for
the shells and CLIs, totaling 159.1 MiB. Most of the change since the first
settled sample came from the children. Both samples used the font-fixed
bundle from before the final Settings, menu and layout edits.

The first layout could make Rune read a private 58.6 MiB copy of
`PingFangUI.ttc`. The new build maps the public `PingFang.ttc` on this Mac.
Run `python3 terminal_font.py` on macOS with Chinese as the preferred Han
fallback to check both the mapping and the absence of a matching large heap
allocation. The check inspects a backend-free debug window. It does not
measure the optimized bundle or repeat the native comparison.

### Build with live voice and downloads

Three further settled samples of the optimized bundle with six mock CLI
sessions gave 81.0 MiB for the app, 31.5 MiB for the helper and 73.0 MiB
for the shells and CLIs. The combined median was 185.4 MiB before rounding
the components. App peak was 335.2 MiB. A memory map taken before any call
showed no loaded WebRTC framework or private PingFangUI mapping. This run
had no active web page or voice stream. The native instance above was
measured separately.

### Build with inline dictation and cancellable search

The ad-hoc signed Rune bundle used the same isolated profile and
reused the idle PTY helper with six fresh mock processes. The first three
readings gave medians of 65.8 MiB for the app and 170.3 MiB combined.
All three settled readings gave 65.3 MiB for the app, 33.7 MiB for the
helper and 70.8 MiB for the six shells and their CLIs, totaling 169.8 MiB.
Peak app footprint was 312.0 MiB. No web page or microphone stream was
active and WebRTC was absent from the memory map. The earlier native
measurements differ in window size, process lifetime and build configuration.
No change between these runs can be attributed to a specific feature.

### Build with on-demand screen questions and local reminders

On December 28 the signed release was launched in the background with the
same six mock CLIs and a new PTY service. The first three readings had a
median of 70.6 MiB for the app and 174.7 MiB combined. A later sample briefly
reached 334.7 MiB for the app. The next two readings were 84.4 and 63.2 MiB.
The cause of that peak is unknown. A subsequent 75-second idle check
recorded 60.0 MiB in all 50 samples.

After settling, all three grouped samples measured 60.0 MiB for the app,
31.8 MiB for the PTY service and 65.3 MiB for all six mock CLIs and their
shells, totaling 157.1 MiB. The memory map showed no loaded WebRTC library.
No microphone, display capture or authenticated web session was active.
The earlier native instance used different window and process conditions.

### December 28 build with session attachments and browser tab controls

The optimized bundle ran the same six mock CLIs in the isolated demo profile.
Each transcript reached the final file and contained only its own session
label. Three settled samples included exactly fourteen processes each.

| Process group | Median physical footprint |
| --- | ---: |
| Rune app with embedded backend | 70.9 MiB |
| PTY service | 31.4 MiB |
| Six shells and six mock CLIs | 72.9 MiB |
| **Combined** | **175.2 MiB** |

The initial three samples gave a lower combined median of 164.4 MiB.
A separate 66-second trace of the app alone recorded a median of 70.9 MiB
and a maximum sample of 344.0 MiB. The system reported a 345.0 MiB app peak.
In the 344.0 MiB sample, `vmmap -summary` charged 252.7 MiB to
`owned unmapped (graphics)`. An earlier 73.9 MiB sample charged 2.3 MiB
to the same category. Most of this difference was graphics memory.
The data does not identify the specific rendering operation. A later
sample fell back to 68.7 MiB. No live voice or web page was active.

The native 245.7 MiB figure above comes from a separate run. The two
configurations and window sizes differed. These samples do not predict
peak memory under identical interaction.

## Reference measurements

The live reference was an isolated copy of Cascade for Mac 0.5.8 with a local project. The Rune fixtures have different data. Coordinates below are in points from the top left, followed by width and height. The project sheet was measured separately, so its comparison covers size only. The test also checks that Rune centers it.

| Control | SwiftUI | Rune at 2× |
| --- | --- | --- |
| Dashboard totals | 278, 120, 694, 167 | 278, 120, 694, 167 |
| New Project | 440 × 604 | 440 × 603.75 |
| New Task composer | 302, 554, 646, 110 | 302, 554, 646, 110 |
| Project / Chat selector | 537.5, 291, 175, 40 | 537.45, 290.75, 175.11, 40 |

`reference_frames_at_default_size` checks each coordinate and dimension at 1× and 2×. These measurements do not establish image-level parity. The gallery excludes macOS window controls. Lucide shapes, glyph metrics, menu presentation and motion can differ from macOS.

## Corner shapes

The composer follows `macos/Components/Composer/ComposerControls.swift` with a
24-point continuous radius, 18-point tray corners and circular 32-point controls.
Search follows the 26-point radius in `macos/Scenes/Search/ThreadSearchPanel.swift`.
Dashboard tables use 10-point corners. Rune uses 20-point corners for sheets and
14-point corners for compact popovers as approximations of system chrome. The
fill and clipping mask use the same radius. The surfaces stay flat.

`rounded_controls_and_dialogs_keep_their_shapes_without_glass` checks the rendered
radii at both gallery sizes and verifies that controls do not load system materials
or effects.

## Page coverage

“Live” means the corresponding native surface was opened. “Source” means the comparison used the Swift layout or shared Rust implementation. “Fixture” means only the Rune state was exercised. None of these labels implies an exhaustive interaction test.

| Gallery state | Evidence | Scope and remaining differences |
| --- | --- | --- |
| Welcome, tools, hooks and done | Source | Four setup steps share the Settings tool and hook controls. |
| Overview | Live | Dashboard totals measured. Session rows depend on fixture data. |
| Tasks hover, project hover and collapsed Tasks | Source | Hover-only actions, chevrons and disclosure. Menu choices and dragging are covered by headless tests. |
| Pinned | Source | A task, project with children and chat pinned over Tasks. Mixed drag order tested under Active First. |
| Previews | Source | Two-line sidebar during a turn, including a question, a current message and a completed turn. |
| Statuses and shortcuts held | Source | Agent-colored progress rings, waiting and done markers, configured session keys. |
| Remove task | Source | Confirmation for a linked checkout. Tests also cover shared and main checkouts. |
| Account and hover | Source | Two 18-point allowance rings with 2.5-point strokes, warning at 10% remaining and keyboard navigation. |
| Paired Mac and transcript | Fixture | Independent project rows, task activity and the shared transcript view. |
| Paired creation | Fixture | Project-scoped branch, prompt and CLI selection. A second dialog confirms agent handoff. |
| Simulator | Fixture | Device picker and compact layout. Real devices were not controlled. |
| Build and Run | Fixture | The sheet shows a selected scheme and Mac destination. Command tests cover Mac, simulator and device destinations. |
| Voice Control | Fixture | Mode selector, consent text and idle controls. |
| Inline dictation | Source and fixture | Microphone in each composer, recording strip, Cancel and Finish. Rune inserts a completed transcription for review. |
| Live call | Fixture | Start Call, caption toggle, mute, hang up and captions at compact width. |
| Screen sharing | Source and fixture | Per-call selected state, Stop Sharing and synthetic image checks. Live capture still needs permission. |
| Voice reminders | Source and fixture | Two pending reminders with separate stop buttons. Tests cover individual dismissal and stopping all tasks independently of a call. |
| Web prompts and downloads | Fixture and local WebKit | Text prompt, numbered files, progress, cancellation and a muted tab. |
| Documents and Find | Fixture | Grouped save prompt and UTF-8 editor search. A headless test checks that repeated searches keep distant matches visible across session and scale changes. |
| Task reply and Clear | Fixture | Local CLI composer, clear confirmation, Codex choices, branch search and custom review instructions. |
| Paired terminal | Fixture | A 96-column, 32-row host screen scales with the window. The last column and prompt remain visible. |
| Project removal | Fixture | Session review, return from a cancelled review and a separate final confirmation. |
| Project Settings | Source | Existing project fields, setup file selection and Revert in the main column. |
| Reviews & Usage | Source | In-window Rune panel with pending requests, remaining allowances, 30-day totals and a daily cost chart. The native status menu uses a separate surface. |
| Session board | Fixture | Waiting and working sessions take priority over linked pull requests. |
| Tickets | Fixture | Populated table, linked session and PR, Mine and Others, filters, search and optional columns. |
| Sprint | Fixture | 280-point columns, 12-point spacing, in-card assignment, hover controls, JQL and assignee filtering. The resize test drags a card to Done. |
| Pulls | Live | List and filter controls. |
| Assigned | Fixture | Local filter with fixture data. |
| Summary | Source | Shared Rune review panel, file picker, layout preferences and GitHub images. Transport tested with local responses. |
| Review changes | Source | Shared diff. Progress hides when the toolbar needs room for commands. |
| Automations | Live | List and search. The additional editor fixture shows a trigger, filter and notification. |
| Settings | Source | General includes appearance, login, microphone, default agent, review sounds, activity notifications and Git client. The eleven-section window is presented inside the main Rune window. |
| Git client | Source | Presets and custom command with Save and Revert. |
| Browser | Live | Local sign-in pop-up, cookie persistence on relaunch, sleep and resume. Remote account sign-in is unverified. |
| Voice | Fixture | Live mode, sending pictures on request, one-shot dictation, the sidebar button, shortcut and Fast answers. Fast answers is opt-in in Rune. |
| Worktrees | Source | Location, fetch, ignored file patterns and size-aware cleanup. |
| Terminal and Text Editor | Fixture | Separate light and dark palettes, previews, file icon installation, keybindings, terminal weight and crash recovery. |
| Integrations | Source | Setup, CLI status pills, per-project webhooks, separate hooks and Claude status line, Codex permissions, ACP, polling and Jira. Unrestricted Codex launches require opt-in. |
| New Task and New Chat models | Fixture | A 300-point picker shows agent tabs, pinned choices, search and a stepped effort control. Tests cover pointer and keyboard input. The real macOS PTY service passed launch arguments to a recording shell. |
| Terminal models | Fixture | The composer picker shows stars and effort menus. The keyboard switcher floats 24 points above the terminal edge. CLI prompt and shortcut tests use simulated input. |
| Shortcuts | Fixture | Two effort presets for one model, each with a separate recorder. Tests exercise shortcut retention on edit, conflicts, star selection, provider-specific cycling and individual resets. |
| Remote | Source | Host, device management, pairing and connecting to another Mac. The QR fixture decoded at both sizes. |
| System | Source | Resource usage and database details. The gallery uses simulated counters. |
| Activity | Fixture | Activity list within settings. |
| New task | Live | Selector and composer measured. |
| Branch picker and existing branch | Source | Searchable list, local and remote branches, and branch ownership. |
| New chat | Live | Inline start page. Hint wraps at minimum width. |
| New project | Live | Existing folder form with scrolling at small sizes. |
| New folder | Live | Alternate project form. |
| Icons | Live | Search and category layout. Smaller portable icon set. |
| Search and search results | Source | 500-point panel and 40-point field. Conversation snippets appear after local matches. |
| Chat | Source | Shared conversation with a Rune composer, file mentions and removable image rows. |
| Terminal | Fixture | VT100 view. A separate live test recovered six dummy CLIs across process termination and verified clean quit. |
| Models | Fixture | Anchored selection popover. |
| History | Fixture | Workspace inspector. |
| Files | Fixture | Independent Files tabs, shared drafts, folder menu and Return to open the first match. |
| Pane chat and thread | Source | A worktree picker and an open conversation alongside the task. Separate focus and draft tests at 760, 910 and 1360 points. |
| Pane approval and question | Source | Session permission, multiple selections and free text. Tested with provider-shaped data and simulated responses. |
| Terminal tab | Fixture | PTY isolation and paste tested with two local processes. |
| Task commands and task files | Source and fixture | Fork, attachment removal, command selection and file mentions at both sizes. |
| Web search | Source and fixture | Local bookmarks, workspace history, keyboard highlighting and Escape. Remote autocomplete is omitted. |
| Web tab and multiple tabs | Live | Rune controls and start page. Native content requires a live window. |
| Editor | Fixture | Multiple edited buffers with revision checks. |
| Commit | Source | 400-point popover. No live push performed for visual testing. |
| Discard | Source | 620-point confirmation with a scrollable preview. |

The native Welcome screen was also inspected. The gallery starts with existing projects. Later changes to paired sessions, pane mirroring, simulator, voice and the editor are tracked in [the source audit](UI-AUDIT.md). The gallery includes voice privacy controls and the bottom of the Voice settings page.

## Resizing

`settings_divider_is_independent_and_keeps_sections_reachable` drags the Settings
divider to 170, 240 and 205 points. It visits all eleven sections after each
drag, checks horizontal control bounds and hides and reopens the sidebar at
760 × 480 and 1000 × 680. The workspace divider stays in place.

The initial and minimum sizes follow `macos/App/MainWindowController.swift`. The sidebar and inspector use the split constraints from `macos/Coordinators/App/MainSplitViewController.swift`. Below 910 points the sidebar, content and inspector cannot all fit at their minimum widths of 230, 360 and 320 points.

`resizing_open_panels_keeps_controls_reachable` changes one Rune viewport through 1000 × 680, 910 × 540, 909 × 540, 760 × 480, 820 × 540, 1280 × 770, 1420 × 879, 1920 × 1080 and back to the initial size at both scales. It checks selected controls on the workspace and eight panels. `review_toolbar_fits_beside_the_file_tree` separately exercises the commit selector, submit button and settings button across six widths.

`peer_terminal_keeps_its_screen_during_window_and_sidebar_resizes` keeps a 96-column host screen open across window, display scale and sidebar width changes. The terminal measures the current monospace face for the cursor and the last column.

These are headless resizing tests. Live resizing on Linux and Windows, full native screenshot comparisons, GPU timing and memory savings remain unverified.


## Motion checks

The sidebar uses the 250 ms ease-in-out timing from `CocoaSidebar.swift`. Rune translates and fades rows, while AppKit clips a snapshot of the folding group. A busy agent has the 12-point ring, 1.5-point line and 1.6-second rotation from `SidebarStatusStyle.swift`. The Project and Chat selector uses a 220 ms Rune spring. Settings switches follow [Rune’s Settings example](https://github.com/anomalyco/rune/tree/591bc516d500b169855c176a50eab40f38c11dec/examples/settings) with flat fills.

`sidebar_and_segment_motion_respect_the_system_setting` samples the ring phase, row position and selected thumb during motion, at rest and with system Reduce Motion on. These checks do not establish identical spring curves or frame-by-frame parity with AppKit.
