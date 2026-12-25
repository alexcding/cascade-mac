# Voice control: where the work stands, and how to pick it up

Voice control lets a person ask questions, switch sessions and tabs, press visible controls,
type into fields and terminals, and give continuing instructions like “when the build fails,
tell the agent to fix it”. Programs can use a subset of these controls through `cascade-control`.
See [Control coverage](CONTROL-COVERAGE.md) for gaps and restrictions.

How it works is described in `AGENTS.md` under **Voice control**; this file is for resuming the
work: what is built, what was measured and decided, what is open, and how to run, test and
benchmark it. Read both.

Branch: `i-want-to-use-voice-control-to-reontrol`. **Nothing is committed yet** (as of 2026-12-15).

## ChatGPT Voice

Click the sidebar waveform or press ⌥⌘V for **Live Voice Control**, the default.
The microphone streams to Codex until muted or disconnected. Live calls never
start at launch. A one-off call cannot enable the phrase recorder at next launch.
The footer and Settings microphone switches are excluded from automation. Click the
red phone to end the call. Turn off **Live Voice Control**
in Settings → Voice to use the phrase recorder the next time you turn on listening.

During either kind of live call, click the **microphone** to mute or unmute.
Muted calls send silence and still play replies. macOS may still show the microphone
indicator. Click **Show transcript** to see both sides as each turn finishes.
The card keeps up to 40 turns in memory while visible, including any dictated words.
Closing the card, hiding the transcript or hanging up clears the display history.
Each new call starts unmuted with the transcript hidden.

If a permission blocks voice control, open the voice card with a right click
or press ⌘, and select **Voice**. Under **Open Privacy Settings**, each shortcut
opens its own macOS pane. Microphone appears after a denial, Accessibility when
**Control other apps** is enabled and needs access, and Screen Recording when
pictures are enabled and no source is selected. Screen Recording is optional.
You can still choose a window or display for just this call.

The live voice model handles conversation directly. Cascade only acts when a
`delegation.created` names a user turn and that turn's final transcript arrives. The two
events can arrive in either order. The app ignores the delegation's generated text.
When a delegation arrives first, the client acknowledges it once so the service can
finish the user turn. That acknowledgment never authorizes an action.
Exact navigation phrases such as “Open Settings” go straight to the app's command handler
without reading the window, web pages or terminal contents.
“Type that here” uses the prior spoken reply. Dictation remembers the field before
waiting for earlier requests and checks it again before insertion, including the
specific field in a web page. Other requests
use the existing action planner with the transcript and app context, without recording
or sending a second audio clip. Results travel back on the same data channel as
`delegation.context.append`. The backend interrupts the call's automatic agent turn
so it cannot independently attempt the same work. The ordinary token counter covers
planner usage only, so the live card hides it.

To check the live path, ask “How do I open Settings?” and then “Cascade, please open
Settings.” The first should explain and the second should act once. After hangup the
microphone should stay off. The voice tests use a fake peer and a fake action host.
An isolated audio test with a spoken Settings request also verified the delegated
turn ID, acknowledgment, final user transcript and spoken result over WebRTC.

### Controlling other Mac apps

Turn on **Settings → Voice → Control other apps** and grant Cascade Accessibility access
in **System Settings → Privacy & Security → Accessibility**. The Debug app needs its own
grant. The switch is off by default. Turning it off stops these actions without changing
the macOS permission. The switch and its permission button are excluded from app automation.

During Live Voice Control, give one action per turn. Wait for each result before
giving the next command. Mouse and keyboard commands run locally once Cascade
receives the completed transcript and the live call delegates the action.

| Say | What happens |
| --- | --- |
| “Desktop, switch to Safari” | Bring the running app forward. |
| “In Safari, click Downloads” | Click the control with that exact accessible label if Safari is already in front. |
| “Mouse, click Save” or “鼠标，点击保存” | Show the pointer over a matching control in the front window and press it. |
| “Mouse, click here” | Press the supported button or link under the pointer. Keep the pointer still while speaking. |
| “Mouse, scroll down” | Scroll the focused area. |
| “Desktop, focus Search” | Focus the field with that label. |
| “Keyboard, type hello” or “键盘，输入你好” | Insert one line at the selection. “Keyboard, type that here” inserts the last spoken reply. |
| “Keyboard, press Command L” | Send the shortcut to the front app. In a browser this usually focuses the address bar. |

Supported keys are Tab, Shift-Tab, Escape, the arrows, Command-A, Command-F,
Command-L and Enter. Typing alone never submits. “Keyboard, press Enter” can
submit a form and requires a writable field. “Desktop” and “桌面” still work for
mouse and keyboard actions.

Commands operate the front app, independently of which window is shared. A click,
keypress or scroll anywhere on the Mac since the utterance began cancels the
pending action. Commands work with pictures turned off. Check the front
window first. The app checks the foreground process at the beginning of the user
turn and again when acting. It excludes secure text fields, standard system dialogs
and Cascade itself. A missing or ambiguous label stops the action. Custom controls,
web content and editors without Accessibility support may not work.

The Accessibility tree stays local. Only the live user's matched transcript triggers
an action. The planner, background tasks, screenshots and `cascade-control` have no
route to this command handler. Hanging up ends voice control of other apps.

### Desktop questions

With **Send pictures when asked** enabled, connecting a live call selects the display
under the pointer if macOS already grants screen access. Otherwise the system picker
opens for one window or display. Cancel it to keep talking without screen access.
To change the source, stop sharing, right-click the red phone and choose **Share Screen…**.
Ask “Desktop, what does this chart show?” or
“桌面，帮我解释这个错误”. Starting the question with “Desktop” or “桌面” makes the
source explicit. Only an inspection request can capture a picture. Unsupported desktop
commands stop locally. Say “Desktop, stop sharing” or “Can you stop sharing my screen?”
or use the screen button next to the red phone. A matching final user transcript
stops sharing immediately, even without a delegation. Turning off
pictures or hanging up also clears the selection.

`VoiceDesktop` holds the selected ScreenCaptureKit filter in memory. It captures a
single still for an explicit question, without streaming video. The selected area
may contain sensitive information. The temporary JPEG is removed after the request.
`describe_desktop` uses a fresh ephemeral Codex thread and requests a single `answer`
string. The thread omits plugin and app tools. There are no action targets, background
tasks or early replies for this turn. The JPEG is encoded off the main thread and
the app rechecks sharing before sending it.
The spoken answer is part of the live conversation. Screen sharing grants no desktop
input access. No selection is saved across calls.

Leave Voice Control on for conversation with app control. Try “Draft a friendly review request”,
“Make it shorter”, then “Type that here”. Ask to send separately. Plain dictation still goes to
the focused editor. To dictate a question for someone else, start with “Dictate”. No language
selection is required. Codex receives the original audio and is asked to reply in the speaker's
language. Cascade leaves the voice choice to the service.

Right-click the sidebar waveform with voice control off and choose **Talk to Codex**.
Click the red phone to hang up. This opens a fresh conversation without the window snapshot
or the current coding thread. A call never resumes automatically.

Voice control uses **Speak replies with ChatGPT Voice** by default (Settings → Voice →
Pointer). It sends a reply or action name for playback only while the listener has echo
cancellation. Typed and dictated text and the names of on-screen elements stay out of
speech. The caption is authoritative because the voice model may rephrase it. Turning the
switch off closes the speaker immediately. It also closes after 45 seconds of inactivity.

The calls and pointer speaker use the native WebRTC package in `CodexCall.swift` and `POST /api/voice/call`
in `voice/intent/call.rs`. The backend starts an ephemeral `codex app-server` thread in a
scratch directory, checks for ChatGPT authentication, and negotiates the experimental
`thread/realtime/start` v3 WebRTC session. Tested with Codex CLI 0.180.0. No mode uses
API keys. The speaker keeps the outgoing track disabled to supply silence while the
audio clock runs. Codex receives its text through `thread/realtime/appendSpeech`.
Test a call by speaking, waiting for a spoken answer, interrupting and hanging up. Test the
speaker by switching on voice control, asking for the next tab, and then repeating with
speech disabled. Check that dictation is never spoken.

## Rules this work keeps

- **Never add to the wait for the model.** Measure before adding anything to a turn (the
  benchmarks below), and gather context while the person is still speaking, not after.
- **Everything lives in its own folders**, so taking the parent app's upgrades merges cleanly
  (see "Files"). Shared files get one-line hooks only.
- **Requires Codex signed in with ChatGPT, offering GPT-6.3 Astra** (the one model there that
  hears audio). No API key. The Claude path in the code is no longer reachable from the UI:
  `VoiceControl.init` always picks Codex and the recording.
- **No picture goes with a phrase.** One is taken only when Astra asks to see (`look`), of the terminals
  and chats on screen alone, never of the window or another app.
- No faster service tier as a way to be quicker: the pipeline is what is made shorter.

## Files

Voice control's own (all new):

| Where | What |
| --- | --- |
| `crates/cascade-backend/src/voice/mod.rs` | Routes, and a test that `VoiceRoutes.swift` names only served routes |
| `crates/cascade-backend/src/voice/intent.rs` | The conversation with Codex: `INSTRUCTIONS`, `SCHEMA`, a turn's message (`turn`), what is kept of an answer (`checked`, `Known::tasks`), the early answer (`early`), warm-up, the spare and the tasks' conversation |
| `crates/cascade-backend/src/voice/control.rs` | `cascade-control`'s relay: `POST /api/control` → `control` event → app → `/api/control/result` |
| `macos/Services/Voice/VoiceControl.swift` | The state machine: listening, phrases, steps, the tally, tasks, wakes, the timer and Run watcher |
| `macos/Services/Voice/VoiceListener.swift` | Microphone, the loudness gate (`VoiceGate`), live speech check (`LiveSpeech`, SoundAnalysis), AAC recording |
| `macos/Services/Voice/VoiceCommand.swift` | Commands, targets, the intent, and the wire shapes (`VoiceWire`) |
| `macos/Services/Voice/VoiceTasks.swift` | Tasks: what they wait on, matching, wakes an hour, timers |
| `macos/Services/Voice/AppControl.swift` | The accessibility look and press/type; each element's place; a row's right-click menu read and chosen from (`choose`); `needsPerson`, `inDialog`, `isTerminal`; hides secret field values |
| `macos/Services/Voice/VoiceMacControl.swift` | Explicit live desktop commands, macOS trust checks and cross-process Accessibility operations |
| `macos/Services/Voice/VoiceGuard.swift` | Refuses a chat page's tool approval while voice acts on its own |
| `macos/Services/Voice/VoiceTerminals.swift` | Each terminal's view with its shell writer and the text it shows: typing into a terminal |
| `macos/Services/Voice/TerminalText.swift` | What can be clicked in a terminal's text: links, files, `[Image #1]`, a prompt's choices; words found near a place |
| `macos/Services/Voice/TerminalControl.swift` | The terminals on screen: their elements (`c1.3`), clicks, and choices picked with keys |
| `macos/Services/Voice/VoicePictures.swift` | A picture of a terminal or a chat, taken when Astra asks |
| `macos/Services/Voice/WebControl.swift` | The same inside web views, by a script in the app's own world |
| `macos/Services/Voice/FakeCursor.swift` | The AI pointer: real pointer warped, or an arrow of its own; captions; `say` |
| `macos/Services/Voice/UserInputWatch.swift` | Your clicks, keys and scrolls in the app, to take over |
| `macos/Services/Voice/VoiceRoutes.swift` | Route constants |
| `macos/App/Voice/AppViewModel+Voice.swift` | The app's side: targets, running a command (`run(_:on:unattended:)`), the screen summary |
| `macos/App/Voice/AppViewModel+VoiceTasks.swift` | App events → task wakes |
| `macos/App/Voice/AppViewModel+Control.swift` | `cascade-control`'s side; startup (sweeps old recordings) |
| `macos/Components/Voice/` | The sidebar button, its card, the Settings section |
| `macos/Resources/AppControl/cascade-control` | The CLI, installed into `~/.cascade/bin` |
| `macos/Tests/VoiceControlTests.swift`, `VoiceTerminalTests.swift` | All the app's voice tests; the second clicks in a real Ghostty terminal and a real page |
| `docs/voice/bench/` | The benchmarks below |

One-line hooks in shared files: `lib.rs` (`mod voice`, the `voice` field with `Voice::new`, `.merge(voice::routes())`),
`event.rs` (`Control`, `VoiceTasks`), `cascade-ptyd/src/lib.rs` (`~/.cascade/bin` on the terminals'
PATH), `AppDelegate` (`startVoiceControl()`), `AppViewModel` (`voice`, `receiveControl`),
`RootViewModel` (`voice`, for the button), `SidebarView` (the button), `SettingsView`
(`VoiceSettingsSection()`), `TerminalSession` (`VoiceTerminals.register`), `ChatPageModel.request`
(`VoiceGuard.check`). The waveform sits beside the GitHub account button.

The Xcode project needs nothing: its folders are synchronised, so new files are picked up. Opening
the project in Xcode can reorder its file (the same lines, sorted differently); if it shows as
changed, restore it with `git checkout macos/Cascade.xcodeproj/project.pbxproj` before committing.

## The path of a phrase

1. `VoiceListener` hears loudness above the room's level (`VoiceGate`); the phrase ends 0.3 s
   after the voice does. While it is said, `LiveSpeech` scores it as speech or not.
2. Speech is written as 16 kHz mono AAC `.m4a` in `$TMPDIR/CascadeVoice` (noise is dropped). No sound
   plays.
3. `VoiceControl.read` looks at the app (`voiceTargets`: sessions, tabs, tools, commands, up to
   300 elements, a screen summary, open tasks) and posts `/api/voice/intent` with the recording.
4. The backend sends one turn to the warm Codex conversation; it answers the app as soon as the
   `actions` array is closed in the stream (`early`), and the rest of the turn finishes behind.
5. The app does each action with the pointer gliding to it, waiting for your hands to be still,
   stopping if you take over or an action fails. `more` asks for another step (at most five), and so
   does `look`, whose next step brings the pictures (`localImage`), deleted once it is answered.

Tasks: an answer's `tasks` open/note/close them; `AppViewModel+VoiceTasks` turns agent hooks,
Activity and Run changes into `VoiceWake`s; matching ones are asked in the backend's second
conversation (`background`) and acted on unattended (see AGENTS.md for the guards).

## Measured (all through `codex app-server`, GPT-6.3 Astra, effort low; fast tier unless said)

### Live desktop questions, 2026-12-24

Four paired runs of `POST /api/voice/intent` with the same 880 × 230 test image and
spoken question as text, alternating the order. Each request started a fresh thread.
All eight replies correctly reported a paused deployment and seven waiting jobs.
These are medians for backend analysis alone. They exclude capture, speech recognition
and playback. Input counts include cached tokens.

| Measurement | Previous | Screen-only response |
| --- | ---: | ---: |
| Response time | 3.77 s | 3.07 s |
| Input tokens | 9,613 | 5,951 |
| Output tokens | 49 | 24.5 |

Accessibility lookups in a separate AppKit window with 140 extra labels took a median
of 12.8 ms before batching and 8.3 ms after, six focus commands per version. Only the
properties of each individual element are batched. The app still checks the label and
front window again before acting.

### Phrase recorder

Where a phrase's time goes, on the standard tier (`latency-bench.py`, 7–8 turns each, medians, until the
actions are closed and the app can act, 2026-12-22):

| What | Result |
| --- | --- |
| 0.4.5's answer: an object an action, UUID session ids | 3.66 s, 99 tokens written |
| **An action as a short list, session and tab ids of a letter or two** (now) | **2.71 s, 64 tokens written** |
| The first word written | about 2.1–2.3 s: the service's own, nothing of ours shortens it |
| A shorter screen; a third of the instructions; the recording after the screen | no gain (3.70, 4.26, 4.11 against 3.66 s) |
| Words sent instead of the recording | 3.49 s: hearing costs about 0.2 s |

So what costs time is each token written before the actions close: a new action is a word or two,
never a new property, and no long id is ever given to the model (`Short` in `intent.rs`).

| What | Result |
| --- | --- |
| A phrase, end to end before the speed work | 1.9–2.7 s, 15–18K input tokens, mostly cached |
| Audio format | AAC 32 kbit/s a little faster than WAV 16 kHz (1.58 vs 1.81 s, noisy); ~140 tokens per 2 s either way |
| First turn of a new conversation | 3.9–4.5 s, against ~2 s warm: hence the warm-up and the spare |
| Prompt cache after idling | still 99% cached after 300 s (2.02 s) |
| Codex's own tools off | 10.1K → 8.0K tokens; actions 2.34 → 2.15 s |
| Actions read early from the stream | ~0.25–0.3 s before the turn ends |
| Codex hooks | ~0.01 s a turn: not worth touching |
| A window picture pushed with the phrase | +0.0–0.15 s, within noise (8 alternating runs); ~500–700 tokens |
| A picture pulled by the model (tool) | +1.5 s or more each: only when a phrase cannot be done without |
| Picture size that reads reliably | 0.5 px per window point (768 px for a ~1,500 pt window); JPEG |
| A picture from an earlier turn | not reliably read (answered #442 for #642): send the current one |
| Tasks in the prompt | +0.07 s median on an ordinary phrase, within noise |

Astra decides tasks correctly without "keep going" (checked with `tasks-bench.py`): opens the
right wake for "keep answering…", "when the build fails…", "in ten minutes…", "when my PR gets
merged"; opens none for "go to billing" or talk; says CI cannot be watched; closes on "stop that";
on a permission wake says it instead of answering.

Speed floor: about 2 s from the end of the voice to the first action is what Astra through Codex
can do. Skydive's ~0.5–0.8 s comes from OpenAI's realtime API (streaming while you speak), which
needs an API key.

## Decided, and why

- **What is in a terminal is named, not seen** (`TerminalText`). Its links, files, `[Image #1]`s and the
  choices of the prompt it shows are elements like any other (`c1.3`), read from its text in the look,
  so "open that link" or "pick the third" is one quick step. A chat's links, buttons and pictures come
  from its page the same way. Only what is not among them costs a `look`: a second step, with a JPEG
  at a pixel a point (1,280 at most) of each terminal and chat on screen. Astra then names a place and
  the words there, and the app clicks those words where they are nearest to it, since a place read off a
  picture is a little off. Settings → Voice → Send pictures when asked turns pictures off.
- **A terminal is clicked as a person clicks it.** A link or picture is ⌘-clicked (⇧⌘ where the program
  takes the mouse), handed to the view, no event posted. A program that takes the mouse is clicked;
  a numbered prompt is answered with its keys: the marker is moved an arrow at a time, looked at after
  each, and Return is pressed only once it was seen to come to the choice. A list the person is writing
  looks the same, but its marker never moves. No other row is sent a key: an arrow at a shell's prompt
  brings back an old command.
- **What was seen is what is clicked.** A choice is picked only of the prompt that was looked at (the same
  choices under the same lines, `TerminalText.Menu`), since the next one's first is "Yes" too. A place in a
  picture is clicked only at the words read there; if they are gone, nothing is.
- **Only a person clicks in a terminal.** Tasks and `cascade-control` are never told what is in one and
  may not `look` or `click`; a phrase's later step, the one after a `look` included, picks nothing in a
  terminal whose agent may be asking for a permission (`refuseUnseen`); `look` is dropped by the backend
  for a woken task.
- **Astra hears the recording itself.** Apple's speech recogniser failed system-wide for hours,
  needs one recogniser per language, and mixes English and Chinese badly.
- **One conversation while listening, a spare after 8 turns, replaced after 10 idle minutes.**
  A CLI per phrase costs its start; a long conversation answers slower.
- **Tasks after actions in the schema**, told by a `voice-tasks` event when answered early, so a
  phrase that opens no task never waits for them.
- **Woken tasks run in their own conversation**, act only after 2 s of no mouse or key input
  anywhere on the Mac, with their own arrow, and never answer permission prompts or press
  approve/allow/delete (the review's prompt-injection finding).
- **No CI or review wakes**: nothing in the app watches them (syncs are lazy, by design).
- **Right-click menus are read unopened, and chosen in the open menu** (`AppControl.contextMenu`): for each row in a look, the
  view under its middle is asked `menu(for:)` with a right click made for it and not posted, as AppKit
  asks on a real one; the rows that share a menu are one prompt line (`VoiceWire.menus`), so a sidebar
  of sessions costs a line or two. The `menu` action is seen as a person's right click
  (`VoiceMenuPick`): the pointer clicks the row, the real menu opens there, and 0.3 s later the
  pointer glides onto the item, clicks, and the item is picked (`AXPick`: highlighted, the menu closes,
  its action sent). An open menu runs its own loop in which no Swift task runs (measured), so this is
  driven by a timer in that loop's mode; the items' frames are asked of the open menu, and a warp over
  an item highlights nothing, since it posts no event. Gone after 4 s, or closed by the person, nothing
  is chosen. A submenu's item is sent without opening the menu. Any element may be right-clicked:
  `menu` with no item ("open the menu of …", "right-click …") opens it and leaves it to the person,
  for a minute at most; a phrase begun closes it (`VoiceOnsets`, counted on the microphone's queue,
  since nothing of the main actor runs while a menu is open), so "rename it to …" then opens it again
  and picks the item. Astra answered all nine bench phrases right, the two open-only ones included. Look time unchanged (0.01 s for 31 elements); an ordinary phrase unchanged
  (`menu-bench.py`, 6 rounds, order turned: 2.38 s without the menu line or menus, 2.39 s with both; a
  first run that never turned the order showed +2.1 s, which was the service, not the prompt). Astra
  chose right on all seven test phrases, "rename this session to …" as `menu` Rename… then `type` into
  "" with submit. Tasks and `cascade-control` may not choose menu items.
- **Review fixes of 2026-12-16:** a follow-up step never presses a dialog's remove/delete/merge/push
  button (`refuseUnseen`; the next phrase's "yes" does); a voice past 12 s is dropped to the next pause
  (`VoiceGate.overran`), not cut into phrases; a terminal gets text only (`VoiceTerminals.plain`); the
  own-arrow flag is counted (`holdOwnArrow`), so overlapping actors never move the real pointer; a `do`
  is waited for as long as it takes (`answer_timeout`, curl `-m 120`); a failed action is said, never
  shown as done; voice and control routes refuse any page (`from_a_page`); `cascade-control` is made
  runnable at every launch; a terminal's PATH is joined as OS strings.
- **Settings → Voice, a tab of its own:** the on/off switch, the shortcut's recorder, the voice
  button's visibility, Fast answers and the pointer (microphone access stays in General). Toggle Voice Control (⌥⌘V, View
  menu) has no row under Shortcuts (`group` nil); its key is recorded in the Voice tab. `VoiceControl`
  supplies the switch state directly. Only the phrase recorder stores `voiceControlEnabled`. "Show the voice button" controls
  visibility while voice control is off. Right-click the waveform to open the card.
  Changes to the phrase listening default are followed only once `restore` has run (the app's
  launch), so a `VoiceControl` a test makes never starts listening because another wrote the default. Voice never offers the
  command, as turned off by voice it could not be turned on again.
- **Real pointer by default** (`CGWarpMouseCursorPosition`: no event, no permission), switchable
  in Settings.

## Open

Proposed, not built (each needs the person's go-ahead):

- **Screen text with each phrase**, gathered while speaking: what the mouse is over, the
  selection, the visible lines of the focused terminal, chat, page or file. Costs no wait.
- **A realtime mode** with an OpenAI API key (gpt-realtime, ~0.5 s), as Skydive does.
- **Local speech-to-text** (SenseVoice through sherpa-onnx: 30–50 ms a phrase, good English and
  Chinese apart, weak on mixed phrases) plus a text model: not measured end to end.

Plan allowance: a day of voice testing and benchmarks used about a third of a weekly ChatGPT plan
allowance. A phrase reads
15–21K tokens, mostly cached; Fast answers spends more allowance; a timer task spends a turn every wake.
The microphone's card shows the tokens used since voice control was switched on, and the rate an hour.

Known gaps:

- Clicking in a terminal and a chat is tested against real views and Astra's answers were checked with
  `click-bench.py`, but it was not yet tried by voice in front of a running Claude or Codex.
- A path or address wrapped onto a second row is listed with its first row's part only; clicking it
  opens the whole, as Ghostty reads it.
- Not yet tried end to end with a real voice since: early answers, warm-up, AAC, the live speech
  check, replies under the pointer, the real pointer, tasks, `say`, and the review fixes.
- The prompt-injection guard is in code and unit-tested (`VoiceGuard`, `inDialog`, `isTerminal`,
  `needsPerson`, `mayBeAsking`, `unattendedCommands`) but was not tried against Astra with a hostile
  terminal message.
- A woken task brings Cascade to the front and may switch sessions to act.
- `cascade-control` needs this launch's key (`.control-token`, owner-only), which shuts out web
  pages but not an agent in a Cascade terminal: it is there for agents. The guard keeps it from
  approving, deleting, merging or pushing, and from commands that change or end work, not from
  other clicks. `/api/control/result` and the voice routes take no key (any program of the
  person's can read the key anyway), only no page: `from_a_page`.
- A phrase of the person's own, at its first step, may still press what a woken task may not (a
  dialog's Remove after "yes"): misheard room speech needs two phrases that fit, the request and the yes.
- Typing into a terminal now writes to its shell (`VoiceTerminals`); unit-tested, not yet tried
  live.
- Right-click menus: read live from the real sidebar (chat rows in the debug data); the open menu
  and the pick are unit-tested on a real table, not yet tried by voice. Only rows are asked for a menu.
  While the menu is open (about a second) the app's other main-thread work waits, as for any menu.

## Run, test, debug

Build and launch a debug copy beside the installed app (from `macos/`; never touch
`/Applications/Cascade.app`):

```bash
xcodebuild build -project Cascade.xcodeproj -scheme Cascade -derivedDataPath .build/xcode
P=$PWD; open -n --env CASCADE_WORKTREES_DIR=$P/.build/dev-worktrees \
  .build/xcode/Build/Products/Debug/Cascade.app --args --backend-root "$P/.." \
  --ptyd-path "$P/../crates/cascade-ptyd/target/release/cascade-ptyd" --data-dir "$P/.build/dev-data"
```

Then click the waveform at the foot of the sidebar. Right-click it to see the status,
the last phrases and what came of each, and the open tasks. Times and tokens are in the log, below.

Work the debug copy from a shell:

```bash
export CASCADE_PORT_FILE=$PWD/.build/dev-data/.server-port   # from macos/
~/.cascade/bin/cascade-control look                          # what voice sees
~/.cascade/bin/cascade-control do '[{"action":"press","target":"e2"}]'
~/.cascade/bin/cascade-control log                           # what was heard and done, with timings
```

Tests:

```bash
cargo test --manifest-path crates/cascade-backend/Cargo.toml voice::      # backend voice tests
xcodebuild test -project macos/Cascade.xcodeproj -scheme Cascade -derivedDataPath macos/.build/xcode \
  -only-testing:CascadeTests/VoiceControlTests -only-testing:CascadeTests/VoiceTasksTests \
  -only-testing:CascadeTests/VoiceControlTaskTests -only-testing:CascadeTests/VoiceWireTests \
  -only-testing:CascadeTests/VoiceGateTests -only-testing:CascadeTests/VoiceRecordingTests \
  -only-testing:CascadeTests/FakeCursorCaptionTests -only-testing:CascadeTests/VoiceMenuTests \
  -only-testing:CascadeTests/VoiceTerminalTests
```

Last run (2026-12-22): all 854 backend tests (plus its integration suites) and 1,006 app tests passed, 3 live
ones skipped. `testNativeWindowShowsBackendFailure` failed there: with another app in full screen on the main
display the window it clicks is in a Space behind, so leave full screen before running it. Check the `Executed`/`Test run with N tests` line: a wrong `-only-testing`
name runs nothing and still says it succeeded.

## Benchmarks (`docs/voice/bench/`)

Each talks to `codex app-server` directly, signed in as you, and spends plan allowance. The first four
run on the standard tier. Arguments:
a folder of audio clips (`aac32k.m4a` and WAVs of one spoken phrase, made with `say -o` and
`afconvert`), an empty folder for Codex to run in, and rounds. Run with `python3 -I`.

| Script | Question it answers |
| --- | --- |
| `latency-bench.py INTENT.RS RECORDING CWD [rounds] [variants…]` | Where a phrase's time goes; with `OLD=<another intent.rs>`, that version against this one ("older source") |
| `click-bench.py INTENT.RS PICTURE WIDTHxHEIGHT CWD` | What Astra does with a terminal's elements, when it asks for a picture, and where it clicks in one |
| `tasks-bench.py INTENT.RS CWD` | What Astra opens, notes and closes for tasks; a phrase cut at a pause |
| `menu-bench.py INTENT.RS CWD [rounds]` | Prompt cost of the menu line and the right-click menus' section (`0` rounds skips it); what Astra chooses for rename, pin, remove, fork |
| `audiofmt-bench.py AUDIO CWD [rounds]` | Which audio format is fastest |
| `idle-bench.py AUDIO CWD` | Does the cache survive idle gaps |
| `tools-bench.py AUDIO CWD` | Codex's tools on against off; when actions close in the stream |
| `ctx-bench.py AUDIO CWD` | What screen text and pictures cost (pictures beside the audio folder) |
| `img-bench.py AUDIO IMAGES CWD` | Picture size and format against read time and correctness |
| `img-bench-small.py`, `img-bench-history.py`, `img-bench-tool.py` | Small windows; timestamped history; pull against push |
| `push-bench.py AUDIO HISTORY CWD [rounds]` | Push cost, precisely, alternating in one conversation |
| `pull-trace.py AUDIO PICTURE CWD` | Event-by-event trace of a pulled picture |
| `frames.swift` | Makes the history frames (one with an error banner) |
| `sensevoice-test.py MODEL CLIPS`, `sensevoice-mic.py [seconds] [MODEL]` | Local SenseVoice through sherpa-onnx |

Those four read `INSTRUCTIONS` and `SCHEMA` from `intent.rs` itself (`INTENT.RS` is
`crates/cascade-backend/src/voice/intent.rs`), so rerun them after any prompt change: they are the
check that a change neither slows a phrase nor changes what Astra does.

## Reference

- Skydive (`~/.codex/skydive/Skydive.app`) was studied from its binary for technique only: a task
  list with notes the model edits, waking on screen change ("continue the unfinished tasks
  silently… verify before repeating"), thumbnails plus a view that follows the mouse, its own
  windows left out of what it sends, a selection hint. It uses a private realtime endpoint;
  do not use that endpoint.
- Astra's system card publishes no latency or word-error benchmarks; ~1,200 tokens an audio
  minute; formats wav, mp3, m4a, webm, ogg, up to 20 minutes.
