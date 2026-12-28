# Cascade Rune for Mac

An experimental Rust client for Cascade. The shipping Mac and iPhone apps still build from Xcode.
On Apple Silicon with macOS 26+, Xcode 26 and rustup, run these commands from the repository root.

```sh
cd crates/cascade-rune
../opencode-terminal/build.sh --daemon-only
cargo run --locked
```

To build an ad-hoc signed application with Cascade’s Icon Composer asset, run
`./bundle.sh` in this directory. The result is `target/Cascade Rune.app`. This script builds and signs the PTY service too.
Set `CASCADE_RUNE_BUNDLE` to a different absolute .app path when rebuilding
alongside an open copy. The local six-session comparison uses `target/latest/Cascade Rune.app`.

### Optional Mac updater

Local builds omit Sparkle and disable Check for Updates. To package with the Mac
project’s Sparkle dependency, first resolve the Xcode packages in `macos/.build/xcode`
or set `CASCADE_SPARKLE_DIR` to the directory containing `Sparkle.framework`.
Give `./bundle.sh` all three release settings below. It builds
`target/sparkle/Cascade Rune.app` with the `sparkle` feature.

| Variable | Value |
| --- | --- |
| `CASCADE_RUNE_UPDATE_FEED_URL` | HTTPS appcast dedicated to Cascade Rune |
| `CASCADE_RUNE_UPDATE_PUBLIC_KEY` | Base64-encoded 32-byte Ed25519 public key |
| `CASCADE_RUNE_BUILD_NUMBER` | Increasing bundle version |

Keep the AppKit app’s feed separate. The script signs locally. Distribution
still requires release signing, notarization and publishing signed Rune updates.
Run `bash updater/tests/check.sh` to check validation and menu availability in
a temporary app with automatic checks disabled.

The default data folder is `~/Library/Application Support/Cascade Rune`. New profiles start with
a skippable setup for CLI tools and agent hooks. Help → Welcome to Cascade reopens it. Choose **New Project** and select an existing Git repository. An optional
GitHub repository and Jira key enable their respective views. The backend uses the same local
CLI tools as Cascade. Projects, worktrees, edits, Git operations and remote actions are real.
`CASCADE_DATA_DIR` overrides the folder. Only one process can own it at a time.

## One window

The app creates one Rune runtime. The sidebar, dialogs, terminal, file editor, conversation,
diff and review all render into its retained tree. Chat and review share an image cache.
Changing pages releases the review document, diff rows and conversation output. Unsent chat
drafts and running terminals survive navigation. Quit ends the running sessions. On macOS,
the OpenCode service keeps shells and screen checkpoints across an unexpected exit. Reopening
the same profile reconnects them. Settings → Terminal lets you use a lower-memory local PTY for
new sessions instead. Local PTYs end with the app.

- `model.rs` holds plain feature state. Actions enter a pure reducer that returns
  [Rune machine effects](https://github.com/anomalyco/rune/blob/591bc516d500b169855c176a50eab40f38c11dec/crates/rune-core/src/machine.rs).
  The data flow follows [Redux’s reducer guidance](https://redux.js.org/style-guide/).
  Rune owns text editing and the shared panels manage their local interactions.
- `update.rs` runs effects and applies backend responses. `api.rs` owns the embedded router
  worker. Attempts identify obsolete reads. A separate visit ID isolates review callbacks,
  including a reply for a previous visit to the same pull request.
- `main.rs` owns focus, visibility and wake deadlines. A visible look can refresh a stale
  snapshot. A sync event only reads stored data. `tickets.rs` distinguishes a look, an
  explicit refresh and an echo.
- `ui.rs` holds theme tokens and window composition. Controls have flat fills and thin
  borders. Headless screenshots omit the system window controls.
- `ui/controls.rs` styles [Rune Kit](https://github.com/anomalyco/rune/blob/591bc516d500b169855c176a50eab40f38c11dec/crates/rune-kit/README.md)
  buttons, icon buttons and segmented controls. The composer uses a 24-point continuous corner
  radius, a 10-point inset and 32-point circular buttons. Toolbar groups, segmented
  controls and action buttons use flat capsule fills. Portable SVG icons come from
  [Lucide](https://lucide.dev/) 0.468.0, with [license](icons/LICENSE).
  The client caches each icon in two stroke weights for small and large sizes.
- `menu.rs` sends native menu commands through the same actions as clicks. Use ⌘N for a
  session, ⌘O for files, ⌘J for Terminal / Chat, ⇧⌘R to refresh and
  ⌃⌘S to toggle the sidebar. ⌘1 through ⌘0 follow the filtered session order, including collapsed folders.
- `session.rs` hosts a PTY per started session. `session/daemon.rs` connects the macOS service.
  Installed hooks report activity, conversation IDs and permission requests. A visible task
  chat can answer approvals and multiple-choice or free-text questions. Plans, hidden chats
  and unsupported requests go to the CLI. A truncated request cannot be approved in chat.

## Sidebar

Hover **Tasks** for grouping, sorting, project and agent filters, activity windows and row height.
Hover a project for settings or a new task. Drag projects or sessions in manual order.
Right-click a project, session or chat to **Pin** it above Tasks. Drag pinned items
to rearrange them, including when Active First is selected. Pinned projects keep
their sessions except those pinned individually. Paired Mac pins stay at the top
of their own Mac’s section and are saved locally. Use **Unpin** to return a row.
In two-line mode, the visible sidebar checks active conversations in one batch
every four seconds. Questions replace the current turn’s last message while waiting.
Hold Command to see session shortcuts. Settings → General selects the Git client for a session’s context menu.
Right-click a session to rename, reveal, reattach, fork or continue it in another agent.
Remove lists affected tasks and chats before confirmation. Removing a linked worktree deletes its uncommitted changes.
For the main checkout, Forget keeps the folder. Click the account
for remaining usage and settings. The [feature audit](UI-AUDIT.md) lists gaps against the Mac app.

## Current scope

New Task supports a new branch from a selected base or an existing branch. Search combines title matches with conversation snippets.

Click the agent name in **New Task** to choose Codex, Claude or a shell. Search by
model or alias, then adjust effort with the slider. Tab and Shift-Tab switch tabs,
the arrow keys move through results and Return picks a row. Pick the same model
again or press Escape to close the picker. The star saves a model with its effort.
Remove an individual preset from Starred or clear a model’s stars from its agent tab.

Rune remembers one launch choice per CLI. **Default** clears it for that agent.
A new task waits for the catalog to validate a saved choice. If the model is
unavailable, the CLI starts on its own default. Resuming or forking a session
keeps the agent’s settings. New Chat uses its provider’s model list and keeps its
choice separate from CLI launches.

The client supports projects and branch tasks, standalone agent chats with model selection, plan mode, file mentions and tool approvals,
search, terminal sessions, transcripts, working changes, commit history, file editing with
revision checks, commit and discard, pull requests with Summary and Changes, ticket snapshots,
sprint boards, activity, and an in-window Settings view.

In a session or standalone chat, type `/` at the start of a draft to see
commands or `@` to match worktree files. Use the arrow keys and Return or
Tab to insert a choice. Escape dismisses the list. The command and file
lists load on demand and belong to this workspace.

The session composer offers **Fork Session**, image attachments, paste
and drag and drop. The terminal receives each image path as a separate
bracketed paste. A slash command goes first, followed by its arguments.
The macOS PTY service checks the foreground agent before writing and
acknowledges delivery before the app clears the matching draft. Pasted
session images remain available until the terminal is released.

In a standalone chat, choose **+ → Attach Images** to add PNG, JPEG, GIF or WebP files.
Use **+ → Paste Image** to attach a clipboard image. The app keeps a private
temporary PNG for that draft and removes it when you remove or send the attachment.
On macOS the composer decodes small previews in the background.
Choose **Mention Files or Folders** for paths. Attachments stay with their own draft.
Send saves images one at a time, up to 20 per message and 10 MiB each. After a failed
send, retry reuses the saved images. Remove and add an image again to pick up file changes.
The terminal uses VT100 with styled runs, indexed and true colors and selection. Local task
chats, Compact and Clear check for an idle, empty CLI prompt first. Clear asks for confirmation.
The chat shows visible Codex menu choices. Selecting a row sends one arrow at a time
and waits for the selection marker before pressing Return. Search filters Codex branch
and commit lists on request. Custom review instructions wait for the CLI to echo
the line in the same prompt before submission. Use Terminal for wrapped input
and unsupported menus. An unrecognized prompt keeps your draft and offers Terminal. Standalone chats support model
cycling, compaction and provider question forms. See the [feature audit](UI-AUDIT.md)
for terminal and preference differences.

The pull request review panel retains its layout settings across visits. On macOS,
avatars and signed review images load from HTTPS subdomains of githubusercontent.com
without browser cookies, credentials or redirects. The session is cancelled when
you leave the review. **Choosing a file in a review comment uploads it to GitHub
immediately**, before the comment is posted. This differs from a standalone
chat draft. The shared review editor and backend enforce repository permissions.
Tickets supports Mine and Others, search, status filters, sorting and optional columns.
Click a ticket to open its linked session or start a session with its original link.
Right-click for copy, browser and pull request actions. The sprint board saves a JQL
clause for the selected project on Return. The assignee filter works locally. Scroll
horizontally between columns and vertically within each one. Click a card’s avatar
to assign it. Drag to a status lane or use the move button on hover. Moving and
assigning a ticket changes Jira.

To remove a project, right-click its name and choose **Delete Project**. Review each
session first. Removing a linked worktree discards its uncommitted files. The final
confirmation deletes project chats and links and leaves the original checkout on disk.
The backend refuses the deletion if a session appeared after the last review.

**Files** supports Find in File, next and previous matches, Save All and Review Unsaved Changes.
Each save checks its own revision. A conflict leaves the remaining edits open. Quitting with
pending edits offers Save All, Discard All and Cancel. Closing the window only hides it: agents,
terminals and unsaved edits stay until you quit.

**Product → Run** (⌘R) loads the checkout’s schemes and destinations. Build runs the Debug
configuration and shows recent output. Run builds and launches the Mac executable or installs
and launches on an iOS simulator or connected device. The scheme supplies launch arguments
and environment variables. Stop cancels the remaining steps and stops the active process
group. A simulator must pass the shared boot limit before installation.

**Simulator** opens a right-hand viewer, full-width in a compact workspace. Pick a simulator
to view or boot it. While visible, the macOS viewer shares the backend’s H.264 capture and
uses VideoToolbox to decode it. If streaming fails, a banner offers a retry via Refresh and the viewer
falls back to snapshots. Click to tap, scroll to swipe, enter text or use Home. Closing
the viewer ends the subscription and leaves the simulator running.

**Voice Control** (⌥⌘V) needs the bundled macOS app and an authenticated Codex CLI.
For Command or Dictate, choose Record. Finish or the 60-second limit sends the
audio to Codex. Commands include session names and open reminders. Dictate inserts
text for review. Cancel or loss of focus during recording discards the clip.
Cancel after transmission discards late results but cannot recall an upload.
Settings → Voice lets you hide the sidebar button, change the shared shortcut
and opt in to Fast answers for these one-shot requests. Fast answers can
consume more of the plan’s allowance.

**Listen** in Command mode handles successive spoken requests until you press
Stop. The bar says when it is listening and when it is waiting for Codex.
The Mac detects pauses and checks for speech on device. Short commands
that pass the check go to Codex with session names and open reminders.
Nearby voices can also trigger commands. Long speech is discarded at
12 seconds. Capture pauses while a phrase is being processed. Leaving
Cascade, opening a modal or manually changing sessions stops listening
and discards pending results. Live calls have their own controls below.

**Reminders** are available from Command mode. Ask for a one-time reminder
when an agent finishes or needs permission, when a Run ends, on matching
Activity, or after a time interval. Up to eight reminders can be open.
By default, reminders use events the app already receives and show a local notice.
Stop individual reminders in Voice Control or use View → Stop All Voice Tasks.
Ending a call is separate. Reminders expire when you quit the app.

**Follow up on voice tasks** in Settings → Voice applies to newly created
reminders. At each wake, Codex receives the reminder title, note, trigger
types and timer interval. Matching event text stays local. Follow-ups use your
plan’s allowance. A reply can update the reminder, reschedule it or mark it
done. A task that explicitly asks to show Files or Changes may reveal that
panel once in the same visible session. Switching away or interacting with
the app cancels that navigation. A follow-up cannot type, submit a prompt,
control another app or answer a permission request. Each task has a rolling
limit of 30 wakes an hour. A failed or timed-out request leaves
the reminder ready for local dismissal. Turning the option off returns open
tasks to local reminders and discards pending replies. It cannot recall a
request already sent.

The microphone beside Send records into the current draft in New Task,
New Chat, session chats and chat tabs. Finish transcribes up to 60 seconds
and inserts the result at the caret or replaces the selection. You review
the text before sending it. Changing the target, editing the draft or
moving the caret discards a pending result. Cancel discards the recording.

**View → Talk to Codex** opens Live mode. Choose Start Call to stream microphone
audio to Codex. After granting access for the first time, choose Start Call again.
The call bar shows the latest assistant caption, Mute and Hang Up. By default,
leaving the app or opening a modal mutes the mic until you unmute it. Hiding
the window ends the call. Say “open Files”, “open Changes”, “open Dashboard”,
“open Terminal”, “open Chat” or “open” followed by an exact session name.
“Dictate” followed by text adds to a local draft without submitting it.
The captions button toggles the assistant text. Settings → Voice → Live Voice
Control opens Live mode by default. Starting the call still requires a click.
Turn off Speak replies with ChatGPT Voice to use captions only.

**Control other apps** is off by default. Enabling it requests macOS
Accessibility permission. When enabled, the microphone stays live while you
switch apps during a connected call. Mute, open a sheet or hang up to stop
listening. Say “Switch to Safari” to activate a running app. Say “Mouse,
click here”, “In Safari, click Downloads”, “Keyboard, press Command L” or
“Desktop, type hello” for one action in the foreground app. English and
Chinese commands are supported. “Type that here” after “Keyboard” inserts the
last reply as text. A spoken Return requires a writable field. A click requires
an identifiable control in a regular window. The Accessibility tree stays local.
Move the real pointer is off by default. When off, a temporary Rune pointer
shows where a named action is directed.

**Share Screen…** opens the macOS picker during a call. Select a window or
display, then ask “What’s on my screen?” Each explicit question sends one
still of that source and the question to Codex. Everything visible in the
chosen source may be included. Use Stop Sharing or say “stop sharing”
to revoke access. Turning off Settings → Voice → Send pictures when asked
or ending the call also clears the selection. An image already sent cannot be
recalled. The selection never carries over to another call. Screen answers can
only be read aloud or displayed. They cannot trigger app actions.

The bundle script reuses the Mac project's WebRTC artifact when available.
Alternatively, set `CASCADE_WEBRTC_DIR` to the directory containing the Mac
`WebRTC.framework` and `CASCADE_WEBRTC_LICENSE` to its license file. Without
the framework Live is unavailable. The library loads only when starting a call.

## Automations

Open an existing automation, choose a template or create an event pipeline. Triggers, filters
and actions come from the backend catalog. Use **Load Samples** and **Dry Run With…** to
preview a draft against a PR or Jira issue. Selecting a recent run shows its trace.
**Save Disabled** turns the automation off. **Save and Enable Live Actions** can perform
real operations. A saved event automation offers **Run Now** after its dry run.
Confirming runs the saved steps against that sample, even for a disabled automation.
A running worker offers **Stop Run**. A schedule can create a worktree or use one on
a chosen branch. Reuse resumes a stopped conversation or submits a bracketed paste
to a verified, idle agent in the macOS PTY service. A busy, unsupported or changed
terminal, a draft or an unrecognized prompt prevents submission. Fresh runs can start a new conversation in a stopped worktree. The previous ID
stays on file until a session hook from that launch supplies its replacement.
Project checks require a new worktree and a fresh session.

After a successful scheduled launch the backend keeps the latest five runs and can
retire older clean runs. Rune skips sessions with a terminal, a pin, a draft, a visible
workspace or a pane tab. The backend checks the run history, process holders, linked
worktree, shared tasks, chats, ignored files, untracked files and unique commits.
Automatic cleanup uses Git without force. Closing the app discards unsaved automation drafts.

## Workspace tabs

Click a session title to pin it, rename it or ask its agent for an automatic name.
Generate in the Rename dialog fills the draft. Auto Rename saves the result when
the same session and name are still current. When the chat is wide enough, a card
in its right margin offers Changes, the configured editor, Xcode build controls and
the linked pull request. Run opens the build controls for the selected worktree.


In a local session, choose **File → New Chat Tab** or **Chat** on a blank
tab. Pick a model and type a first message, or start an empty conversation.
The chat uses the session’s worktree. When the backend verifies the current
agent conversation, the new chat can use that context. Close the tab to hide
the chat. To reopen it, choose its title in a new Chat tab for the same worktree.

The main conversation and selected tab have independent scroll positions,
keyboard focus and drafts. The visible conversations share an image cache.
Switching away from a chat tab releases its rendered transcript. Closing an
existing chat tab keeps its draft in memory until quit. Clear or start an
unsent new chat before closing its tab.

In a standalone chat or a chat tab, drop an image or choose **+ → Paste Image**.
Dropping other files inserts path mentions. The composer grows to ten lines.
Approvals and questions replace the composer until answered. Approve once,
allow for the session when offered, or decline. A truncated approval can only
be declined.

Choose **File → New Terminal Tab** or **Terminal** on a blank tab to open
a shell in the current worktree. Each tab has its own process, scrollback and
keyboard focus. A shell keeps running when you switch tabs. Closing a running
shell asks for confirmation. These local shells stop on quit and are excluded
from browser restoration and sharing.

Press ⌘T for the new tab picker or use the plus in the right pane for its menu.
A worktree offers Diff, Files, Web Page and Terminal. Tasks can open Chat,
and Xcode projects or sessions with an attached simulator also offer Simulator.
Selecting a tool uses the current blank tab when possible. Each Files tab keeps
its own filter, expanded folders and file selection. They share the file index
and unsaved edits. Returning to a file shows the same draft.

Web Page shows Favorites, History for this session and quick links to GitHub,
Claude and Claude Artifacts. Use Show More to expand the first two rows of
favorites. Right-click a favorite to remove it. Enter an address or search term
in the address field. Search terms go to Google on Return. ⌘L selects the address, ⌘F
finds text and ⌘W closes a tab. Page zoom, Back, Forward and tab cycling are
in View and Go. Bookmarks are local to the Cascade profile.

Drag tabs to reorder them. Right-click a tab to close the others or the tabs to
its left or right. Stopping shells requires confirmation. A speaker appears when
a web tab is playing audio or muted. Use the speaker or tab menu to toggle mute.
WebKit's optional page mute selector is checked at runtime. The fallback covers
HTML audio and video elements in the current document.

Address suggestions match page titles and URLs for up to three bookmarks
and four recent pages in this workspace. Use the arrows to select, Return
to visit and Escape to cancel an edit. Partial searches stay local.

History stays in memory by default. To keep up to 100 recent pages per local
session, enable Settings → Browser → Keep history after quitting. On a clean
quit the app saves page titles and URLs in `rune-history.json` in the profile.
It skips popups, URLs with queries or fragments and common sign-in routes.
Ordinary paths and titles can still contain sensitive information. Turning
off this setting removes the saved file and leaves in-memory history available.

Settings → Browser → Clear History removes visits and suggestions across
workspaces. It preserves bookmarks and signed-in sessions. Close web pages
before choosing Clear Cookies, which clears website data and can sign you out.
Bookmarks have their own confirmation.

On macOS, Settings → Browser can enable the installed uBlock Origin Lite Safari extension.
This opt-in grants the extension its requested access to web pages. All tabs in the
window share one extension controller. The app does not install or bundle the extension.

On macOS the tab strip and start page are Rune views. The first web request
creates a WKWebView in a Rune native view slot. The Rust adapter in `webkit/`
owns the platform objects and accepts only web navigation, plus blank pages
for pop-ups and restricted subframe content. It registers no bridge to the
backend. Other platforms send web links to the system browser.

The app's WebKit data store keeps persistent cookies independently of the
system browser. Changing `CASCADE_DATA_DIR` alone does not isolate cookies.
Use separate bundle identifiers for test profiles. Sites may reject embedded
sign-in. Open in Default Browser uses the external browser's own session.

Rune shows the requesting site for alerts, confirmations, text prompts and
file requests. Leaving the tab cancels the outstanding dialog. Sign-in popups
and their opener stay awake while linked. Attachments and download links
save to Downloads, numbering duplicate names. Use the download list to
check progress, cancel or show a completed file in Finder. Files never open
automatically. A tab with a transfer in progress stays awake. Closing that
tab cancels its unfinished transfers.

Choose View → Sleep Tab to release a web view. Resume restores WebKit's
navigation history when available. Save any unfinished form first.
Settings → Browser → Sleep inactive web tabs is off by default. When enabled,
the app keeps the three most recently hidden tabs for up to 20 minutes and
checks older tabs after a five-second delay. The checks skip login popups,
pages with queries or fragments, media, frames and common editable controls.
An isolated WebKit check returns a boolean. Session storage and history stay
in memory for automatic wake. Website scripts may hold other unsaved state
that a reload would lose. Sharing browser tabs disables automatic sleep.
Settings → Browser offers external conversation links, clearing site data
and optional tab restoration after a clean quit. Restored web pages start asleep.
Restored Files tabs reopen at the root without saving filters or file paths.
For chat tabs, restoration saves the session ID, conversation ID and selection.
Drafts, chat titles and message contents stay out of the tab file.
URLs with queries or fragments and login pop-ups are excluded from restoration.
Explicitly saved bookmarks contain the full URL.

Expand a folder in Files or search across all folders, including collapsed ones.
Return opens the first filtered file. Select the path above the editor to open
a sibling or reveal an enclosing folder. The menu lists up to 80 siblings.
The filtered list shows the first 500 matches. A footer distinguishes this
limit from a checkout where the backend returned only part of the file list.
The editor keeps modified documents and their original revision while moving between
tabs. A clean document is read again when reopened. Save or revert edited files
before switching workspaces or quitting.

## Reviews & Usage

The account menu shows remaining allowances for Claude and Codex. Hover over a ring for
additional windows and today’s reported cost. Use the arrow keys and Return to choose an action.

Use ⇧⌘U or click the status item to see pending review requests, remaining session and
weekly limits, model-specific quotas, reset times and usage pace when available. The panel
shows today's tokens and cost, 30-day totals, a daily cost chart and the highest-cost model
when the CLI reports history. It remembers the selected agent.
The status item shows the remaining session percentage, falling back to the weekly percentage.
Opening the panel requests a fresh look. Only open PRs with a pending review request appear.
Opening one acknowledges the request. This is a Rune panel in the same window. The shipping
client uses a separate menu with avatars.

## Preferences

Use the account menu at the bottom of the sidebar or ⌘, to open Settings.
View → Zoom In, Zoom Out and Actual Size follow the current surface. Chat zoom
is shared between both columns. Terminal and editor sizes have separate
9–20 point sliders. Each browser tab has its own page zoom.

Drag the divider to set the Settings sidebar between 170 and 240 points.
The default is 200. Hiding it and showing it again preserves its width for
the current app session. The workspace sidebar has its own divider.

General shows login registration and microphone access where the system supports them.
Enable Notifications requests authorization. The first pending-review snapshot is silent.
Later requests can play the selected sound once per batch. Activity notifications skip
quiet events, duplicates and activity while the app is in front.

Shortcuts lets you restore one command or reset the keyboard bindings. On macOS,
shortcuts must include Command. Option-Command-S focuses the sidebar and
Shift-Command-S saves all edited files.

In a standalone chat or local Claude or Codex session, open Product → Choose Model
or use the chat composer. Choose an effort and click the star to save that combination.
Click the model name to apply it. A model can have several saved efforts, each with
its own shortcut. Default leaves the effort to the provider.

Settings → Shortcuts lets you add, edit and reorder presets. Editing a model or effort
keeps its shortcut. Next Model and Previous Model use this order for the active provider.
When the current effort has no saved match, cycling starts from that model’s Default
preset if it exists. Over the terminal, hold Command and press D to cycle
through favorites. Release the modifiers to apply the choice or press Escape to cancel.
Leaving the window or changing sessions cancels the preview.

The session must have an idle, empty CLI prompt. Rune checks the visible picker before
each digit in Codex and waits for Claude to confirm a model before setting effort.
If a CLI changes its layout, check both settings in Terminal. The model may already
have changed when the effort step stops.


Integrations shows saved webhook status for each repository. Fix asks before
removing an existing forwarding hook, which may interrupt a teammate.
Install opens the tool’s guide. Copy Install Command and Copy Login Command
put the command on the clipboard for you to review and run yourself.

Use ⌘, to open Settings. Appearance, default session agent, editor and terminal fonts and sizes,
terminal weight, shortcut bindings, file icons and per-appearance themes are stored in
`preferences.json` in the client data folder. Terminal and Text Editor each have a preview
switch independent of the app appearance. Run `python3 import_themes.py` after updating
the reference app’s terminal or editor palette catalog.

Text Editor installs vscode-icons on first launch. Removing the theme keeps it removed.
Paste an Open VSX or Marketplace link to install another image-based icon theme. The
client uses the extension ID to download from Open VSX and never runs extension code.
Previews, editor tabs and attachments share a bounded cache of decoded icons.

Terminal → Keybindings accepts text actions such as `shift+enter=text:\x1b\r`.
Press Return to save the bindings. The last matching binding wins. Removing every
binding keeps the list empty until you reset it.

Integrations and Worktrees share a draft. Save sends changed keys to the backend. Revert
restores the last saved values. Activity can be filtered by text.

Integrations can reopen setup, check installed tools and manage workflow hooks and the
Claude status line separately. Leaving Integrations masks the Jira token. Save applies
webhook forwarding and ACP changes. Missing adapters are flagged. ACP changes take
effect when the next chat agent starts.

Codex permissions default to the CLI configuration. Confirming **Never ask for permission**
adds `--yolo` to subsequent local Codex terminal launches, including resumes and forks.
This disables both approval prompts and sandboxing. Chats, automation launches and
paired clients keep their own permission settings.

On macOS the terminal and editor font pickers use installed
monospaced family names. The selected font loads on demand. Worktrees measures unused checkouts in Cascade’s
folder. Removing one deletes uncommitted changes. The backend rechecks ownership and session
use. In Project Settings choose a setup script inside the checkout. Revert restores saved
project values.

Remote controls the listener, pairing by QR code or address and code, device revocation and
forgetting paired Macs. Keep the code private. Leaving Remote closes the pairing window.
Online Macs appear in the sidebar with their projects, sessions, status and standalone chats.
Choose a task for its transcript or right-click it to rename it on its Mac. Standalone chats
are read-only. In Terminal mode, keystrokes go to the running session on the other Mac.
Switching away disconnects the viewer and leaves the shell and its dimensions unchanged.
Use Connect in Remote to retry an offline Mac.

A Rune host shares session terminals through the macOS OpenCode service when hosting is enabled.
Local PTYs, standalone chats and older Rune shells with legacy task keys cannot be attached
remotely. Older shells still recover locally. Paired project and task menus support creating,
starting, forking, interrupting, switching agents and removing sessions.
A Rune host can switch a stopped session or an idle agent. For a live terminal it checks
foreground ownership through the macOS PTY service, rechecks the empty prompt and input
revision, then waits for exit. Switching keeps the host’s selection and the worktree. Removal requires a preview and
confirmation. The Rune host rechecks the exact plan before stopping the terminal.

The globe in a paired task opens its Mac’s shared tabs. Hosts can allow taps, scroll and zoom.
Rune hosts offer read-only WebKit pages through Settings → Remote → Share browser tabs.
This switch starts off. Enabling it lets paired viewers see the contents of signed-in task
pages. It excludes sleeping tabs, local files, the rest of the window and other applications.

Settings → System measures process memory and CPU while the section is active. It samples
every three seconds. Memory uses physical footprint when available on macOS and resident
size otherwise. App totals include the embedded backend. Terminal totals include each live
PTY child, the service and their descendants, including recovered sessions. Other detached
processes such as WebKit content processes can be missed. The Database section reads
saved snapshots and excludes the configuration dictionary from the displayed data.

The new client draws its controls without direct UIKit, AppKit or SwiftUI calls.
Rune supplies the platform window, menus and file pickers. The shared backend and host
crates still have platform-specific code. Only macOS has been built and tested.

## Performance

- On macOS, prefer a public PingFang face for Han text so Rune can map the
  system font. Japanese and Korean keep the system fallback. The bundle
  build applies the shared Rune font mapping patch through a Cargo path
  override inside the build directory. The upstream checkout stays unchanged.
- Each running terminal keeps up to 5,000 history rows. The [local vt100
  changes](vendor/vt100/CASCADE.md) pack offscreen rows and decode them on demand.
- Use [Rune virtual rows](https://github.com/anomalyco/rune/blob/591bc516d500b169855c176a50eab40f38c11dec/crates/rune-el/src/el/virtual_rows/builders.rs)
  for files, Git history and activity. The file list memo depends on its snapshot,
  tab, query and appearance. Typing in chat keeps the current file index.
- Read decoded conversation snapshots directly. An unchanged CLI transcript retires
  its request without a frame. Opening a sheet pauses the page's recurring reads.
- Allow Rune to release the GPU after ten seconds minimized. The System panel
  samples process details only while visible and focused. On macOS it limits the
  detailed sample to this app, its terminal processes and their descendants. Manual refresh
  takes one sample even when the window is in the background.
- Debug builds optimize the dependency used by the backend's startup recovery check.
  The signed app bundle strips symbols from the distribution copy only.

To reproduce the two local timing diagnostics, use

```sh
cargo test --locked frame_cost -- --ignored --nocapture --test-threads=1
```

Each reports the median of 31 headless debug updates after the first frame. Activity
alternates an empty filter and one matching all 200 rows. Files keeps a 20,000-path
filter open while updating the chat draft. These measure update and layout cost.
For live memory comparisons, match build profile, visible window size, display scale,
session workloads and time since the last interaction. Let the renderer settle and
report the app's physical footprint separately from CLI descendants.

## Verification

The [native comparison](COMPARISON.md) describes the opt-in AppKit fixture,
the offline image viewer and a six-session memory measurement.


Run in this directory so rustup selects the pinned toolchain. The scene and
script flags require the debug binary. The optimized bundle starts the normal
app when passed those flags. These scenes use local fixtures.

```sh
../opencode-terminal/build.sh --daemon-only
cargo test --locked
cargo test --locked --manifest-path ../cascade-chat-view/Cargo.toml --lib
# macOS login, popup, dialog, download and local WebRTC checks
cargo run --locked --features login-test --example web-login
bash media/tests/voice.sh
xcrun clang -mmacosx-version-min=26.0 -fobjc-arc -fblocks -framework AppKit -framework ApplicationServices -framework Carbon -framework CoreMedia -framework AVFoundation -framework SoundAnalysis media/tests/commands.m -o target/test-voice-commands
target/test-voice-commands
xcrun clang -fobjc-arc -fblocks -framework Foundation -framework ScreenCaptureKit -framework ImageIO -framework CoreGraphics media/tests/display.m -o target/test-display
target/test-display
# macOS media tests use a private WebKit data store and simulated image responses.
xcrun clang -fobjc-arc -fblocks -framework Cocoa -framework WebKit webkit/{tests,src}/sleep.m -o target/test-sleep
target/test-sleep
xcrun clang -fobjc-arc -fblocks -framework Foundation media/{tests,src}/pictures.m -o target/test-pictures
target/test-pictures
python3 ../opencode-terminal/regression.py "$PWD/../../macos/.build/opencode/cascade-ptyd"
python3 snapshots.py
# Compare direct and rapid selection for all six terminal fixtures at three sizes
python3 terminal_switch.py
# macOS with Chinese Han fallback. Briefly opens a debug window and inspects its font allocations.
python3 terminal_font.py
# Open the resource monitor using the local backend
CASCADE_RUNE_SETTINGS=system cargo run --locked
# Preview local fixtures without a backend
CASCADE_RUNE_PREVIEW=workspace cargo run --locked
# Six terminal fixtures, no backend or agent processes
CASCADE_RUNE_PREVIEW=terminal-switch cargo run --locked
cargo run --locked -- --scene workspace --theme dark --size 1420x879 --scale 1 --settle --snap target/workspace.png --tree target/workspace.json
cargo run --locked -- --scene review --theme light --size 1260x800 --scale 1 --settle --snap target/review.png
cargo run --locked -- --scene dashboard --theme light --size 1080x700 --scale 1 --settle --snap target/dashboard.png
CASCADE_TEST_SWITCHES=500 cargo test --locked review_and_workspace
```

The navigation stress test exercises a single headless runtime with fixture replies. It does
not measure production GPU usage or compare against the Xcode client.
