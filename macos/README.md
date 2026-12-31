# Cascade for macOS

This guide covers the native app's development workflow and individual surfaces.
Start with the [project README](../README.md) for setup and
[AGENTS.md](../AGENTS.md) for architecture, ownership rules, and coding conventions.
All commands below run from the repository root unless stated otherwise.

## Build and run

The app targets macOS 26+ on Apple Silicon. Building the current source requires
Xcode 26+, on a Mac that supports that Xcode version. The Rust
backend requires Rust 1.88+.

```bash
open macos/Cascade.xcodeproj
```

Select **Cascade → My Mac** and press **⌘R**. The shared scheme runs
[`bootstrap.sh`](scripts/bootstrap.sh), which installs Rust through rustup if Cargo
is missing, builds the pinned OpenCode terminal, and builds the Rust backend
and PTY helper. It also bundles the PTY helper during the app build. The first run
needs network access; subsequent builds are incremental. A Debug app links the backend's `quick` profile and a
Release app its `release` one, which takes minutes to link. The chat view and the terminal are kept in
`~/Library/Caches/com.alexcding.cascade.build`, so another checkout of the same source does not build them again. Bootstrap logs are in
`macos/.build/bootstrap.log`.

For a command-line build:

```bash
xcodebuild build -project macos/Cascade.xcodeproj -scheme Cascade \
  -configuration Debug -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath macos/.build/xcode
```

To prepare just the Rust libraries and native runtime, run
`bash macos/scripts/bootstrap.sh`. No npm install or route-generation step is
required. API route constants are maintained in
[`Routes.swift`](Services/Backend/Routes.swift); the Rust `route_contract` test
checks them against the router.

## Xcode organization

Xcode uses synchronized folders, so source files added on disk appear in the
corresponding group and target automatically.

```text
macos/
  Cascade.xcodeproj
  App/                   App entry, lifetime, commands, and root state
  Scenes/                Projects home, projects, Jira, documents, settings, welcome, workspaces
  Coordinators/          Navigation, presentation, and model lifetime
  Components/            Shared sidebar, terminal, tray, and other UI
  Container/             Injected feature and platform factories
  Services/              Backend, terminal, workspace, and integration services
  Theme/                 Appearance, fonts, and design tokens
  Utilities/             Deep-link routing
  Resources/             Assets, build settings, status-line script, and the bundled pages
  Tests/                 CascadeTests and the two test plans
  UITests/               CascadeUITests
  Tools/TerminalStress/  Optional terminal benchmark
```

`Cascade`, `CascadeTests`, `CascadeUITests`, and `CascadeTerminalStress` are Xcode targets.
Unit tests compile the application source folders with the app entry point and
delegate excluded; they have no application test host. The stress target uses a
separate scheme.

The app's direct Swift package dependencies are Sparkle and WebRTC.
Their versions are pinned in the Xcode project and resolved package
file. Bootstrap builds the [OpenCode terminal](../crates/opencode-terminal/README.md).

The [native architecture guide](../AGENTS.md#native-app-architecture) explains
coordinators, factories, view-model actions, and how to add a screen.

## Backend and local data

By default, `cascade-backend` is a Rust static library linked into the app. Requests
pass through `APIClient` and `EmbeddedBackend` to the axum router over a C ABI;
normal app requests do not use a separate server process. The embedded backend
also opens an ephemeral loopback port for agent hooks and webhook forwarders,
recorded in the data directory's `.server-port` file.

GitHub and Jira lists read SQLite snapshots, and a read of a stale snapshot syncs
it in the background. Embedded mode delivers events directly to the app; separate-backend modes
use server-sent events. Preserve this snapshot model when adding data to a screen.

For debugging, set launch arguments in the Xcode scheme:

| Argument | Behavior |
| --- | --- |
| `--backend-root /absolute/path/to/repo` | Marks a checkout launch as development; the backend remains embedded. |
| `--backend-path /absolute/path/to/cascade-backend` | Starts and owns a separate Rust backend process. Use `--backend-port` to choose its port. |
| `--backend-url http://127.0.0.1:43187` | Connects to an existing backend; Cascade never stops that external process. |
| `--data-dir /absolute/path/to/data` | Selects the app's data directory; `CASCADE_DATA_DIR` is the environment equivalent. |
| `--ptyd-path /absolute/path/to/cascade-ptyd` | Uses a particular terminal helper build. |
| `--pty-socket /absolute/path/to/socket` | Selects a terminal daemon socket. It has no environment equivalent: `CASCADE_PTYD_SOCK` is only how the app tells the daemon it starts where to listen. |

The default socket is `cascade-oc-ptyd.sock`. An explicit data directory gets
its own socket named with a hash of that directory. For manual tests use a
private data directory or a separate private socket, since explicit Quit
stops the connected daemon and its shells. Socket paths must be absolute and
shorter than 104 UTF-8 bytes. The helper writes its log under
`ptyd-native-spike` in the selected data directory.

The default data directory is `~/Library/Application Support/Cascade`. `cascade.db`
holds durable projects, sessions, tabs, and settings; `data.db` holds refreshable
snapshots and `logs.db` holds activity. Worktree files and agent conversations live
in their own locations. See [data recovery](../docs/DATA-RECOVERY.md) for backup
and restore semantics. The recovery CLI can be built from `crates/cascade-backend`;
the standard app bundle does not include a separate `cascade-backend` executable.

## Sidebar and session workspace

Click the name or avatar at the bottom left to open the account menu. It shows
Settings, **Get the mobile app** linking to TestFlight, and usage for each agent.
A settings gear replaces the avatar when the GitHub CLI is signed out. The mobile link
also appears in the Setup Assistant and Settings → Remote, where you can pair a phone.

The account uses the same cached GitHub identity as PR classification. Opening the
menu lets the poller refresh the profile in the background. The Mac keeps a copy of
the profile and avatar for up to a day. Usage comes from the tray's existing snapshot.

The sidebar is an AppKit `NSOutlineView`. Under **Tasks** come the projects, each a
folder of its sessions, then a **Chats** folder once there is a chat. It preserves
selection and ordering and provides context actions for opening, removing, and
revealing items. A click on a folder opens or closes it, and a project's icon shows an
open folder while it is open; under the pointer a folder or a section heading that opens
shows a chevron after its name, and a project a gear for its Settings
and New Task, which its context menu also offers. Nothing in the sidebar is selected
while a project's Settings page is open.

**Pin** in a project's, session's or chat's menu moves its row to **Pinned**, a section over Tasks that is there
while anything is pinned. It is in the order you drag it into, whatever Tasks is sorted or filtered by. A pinned project brings
its sessions along; a session pinned by itself says its project after its name. **Unpin** puts a row back. A paired
Mac's rows go to the same **Pinned**, among this Mac's, with that Mac's name after theirs. They are pinned on this Mac only, and
are there while that Mac is.

A session's or chat's row is its name, with its status dot at the end: an arc going
round in the agent's colour while it works, yellow while it waits on you, green when it
finished something you have not looked at. With none of these, how long ago it was last active stands
there. With Two Lines chosen the time is always beside the name and, under it with the dot, the last message
of its conversation, or what its agent asks: never the commands it runs.

Under the pointer, the Tasks heading shows New Project and a menu
(`SidebarListOptions`, kept with `SidebarOrder`) of how it is listed: without the project
or Chats folders, sorted manually, active first or by creation date, only some projects, one agent or
the last days, without empty projects, and in one line, the default, or two. Rows are
dragged only in Manual Order. Active First lists those whose dot is
lit, loading, yellow or green, by when they became so, and going from one of these to another moves none. One gone idle, as
a green one is once looked at, stays where it is for five minutes, and if it is not lit again by then goes right under the last of them, over those idle before it (`SidebarPlaces`). While a filter is on, the menu's button is in the accent colour; it shows under the pointer only, as without one.

A paired Mac's section, headed by its name, has the same rows and folders, built by the
same code; a project there has New Task under the pointer, which makes one on that Mac, and no gear. Its heading has the same menu, which is one for them all but for the
projects picked, each Mac's own (`SidebarOrder.remoteOnly`), and New Project, which makes one on that Mac: the
same sheet, with that Mac's folders to choose from (`RemoteProjectService`, `RemoteFolderPicker`).

**Pinned**, **Tasks** and each paired Mac’s section can be collapsed. Selecting a session
expands its section. Use **⌘1**–**⌘9** and **⌘0** for the first ten sessions in
sidebar order, even when the section is collapsed.

**New Task** is the compose button at the sidebar’s trailing edge in the toolbar.
Choose **Project** to start a session in a worktree. Enter a task, branch name,
GitHub PR or issue URL, or Jira ticket URL. Choose a base branch and whether to
branch from it or work on it, then pick Claude Code, Codex, or Shell only.
Cascade creates or reuses the worktree and saves a session record. A worktree
without a session does not appear automatically. **Chat** starts a conversation
in the project folder or a scratch folder without creating a worktree.

Press **⌘J** to switch between an agent’s terminal and its chat view. To switch
agents, use **Continue in Claude** or **Continue in Codex** on an idle local
session. The session keeps its worktree, and the backend prepares a recap from
the agents’ transcripts (`handoff.rs`). A returning agent resumes its own
conversation with the turns it missed.

In a Mac chat, click an image or a local image link to open a preview. Pinch or
use **−** and **+** to zoom, **Fit** to reset, and **Esc** to close. Claude Code
and Codex can both include screenshots in Markdown, for example
`![Usage](screenshots/usage.png)`. Relative paths start in the chat's folder.
The preview reads files inside that folder and images embedded in the message.
Chat never downloads images from web addresses. If a file isn't ready yet,
choose **Retry image load** after the agent finishes writing it.

A chat is drawn by the view shared with the iPhone app (`crates/cascade-chat-view`), with the app's own message box over its
foot; no web page is behind it. The view is a library of its own in `Contents/Frameworks`, built by
`scripts/build-chat-view.sh` with a newer Rust that rustup installs beside yours. That takes minutes, so each one built is kept in
`~/Library/Caches/com.alexcding.cascade.build` and used again, by any checkout, for exactly the same source; delete the folder to build anew. A build without it shows no conversations.

Each workspace retains its terminal and context panes as you switch tasks. Browser
pages use WebKit with shared website storage, tabs, bookmarks, history, find, and
navigation controls. To save memory, hidden pages sleep: the three seen last stay loaded for up to 20 minutes, and
the others, marked with a leaf, load again where you left them when you pick them. A page with sound, a call, a
download or text you have not sent stays awake. Files open in native editor tabs. The session toolbar can
open its worktree in the configured IDE or Git client. Xcode projects also support
scheme/destination selection and build, launch, and Stop controls.

The pane's **Simulator** tab is Synara's own device panel, in a bundled
page, over the backend's device layer (`/api/device/rpc`): its device picker, the attach phase
while a device comes up, a badge while an agent drives it, and a setup checklist when Xcode, its
licence or an iOS runtime is missing. The video is H.264 over Synara's own frame socket on the
backend's loopback port (admitted by a token made at launch), which the page decodes with
WebCodecs; clicks, drags and keys go back as Synara's panel sends them. A Run on a simulator, or an agent using one, opens the tab on that device. It
streams only while the tab is on screen.

Removing a session previews the affected work and requires separate confirmation
before discarding uncommitted or untracked changes. Restart stops that session's
shell after confirmation and resumes a saved agent conversation when an ID is
available. Removing a project removes its sessions and their worktrees first.
A failure stops removal. The original project folder stays on disk.

Closing the main window keeps Cascade and its sessions running. **⌘Q** and update
restart check unsaved documents, stop terminals and the owned
backend, and then exit. Cancelling a document close keeps the app open. An
unexpected app exit can leave the detached shells alive for reattachment.

## Projects and Jira

**Dashboard** (`ProjectsHome`) has three tabs. **Overview** shows pull request
and ticket counts, agent usage and spend, and sessions as a list or a board by
stage. **Tickets** combines Jira and GitHub issues. **Board** shows the selected
project’s Jira sprint when enabled in project settings. The project filter
applies across tabs.

**Pull Requests** (`Scenes/PullRequests`) lists PRs the user authored, is
assigned to, or was asked to review. The review group uses `awaitingMyReview`,
which includes PRs the user already reviewed. The tray uses active review
requests for alerts. Clicking the failing-checks count opens the user’s PRs
because the page has no separate failing-checks filter. The list and the title
bar are AppKit's (`PullRequestsController`). An open pull request has
two tabs, both drawn in the app (`PullRequestPage`) as GitHub draws them, and read and
written through `gh`, so there is no web page to sign in to: **Summary** is GitHub's
"Conversation" (the description, comments, reviews, checks, the merge, its stack), and
**Changes** its "Files changed".

The Tickets tab includes assigned and recently updated open issues in each project's
repository, unless the project turns issues off in Settings; the backend maps them onto
the Jira ticket shape (`issues.rs`), so both arrive as one `Ticket` with its `TicketSource`.

Tickets and Sprint Board are native surfaces. They read cached Jira data,
provide filters, and support ticket actions. The board has status drop targets
for moving tickets. Optional Jira REST features, including board-column discovery
and Fix Version assignment, require an API token in **Settings → Integrations**.

## Automation

[Project Automation](../docs/ACP-WORKERS.md) runs an agent through its ACP
adapter in a fresh worktree and verifies changes with the configured test command.
Scheduled Automation starts a terminal session on a schedule.

Event Automation can apply Fix Versions and status transitions to linked Jira
tickets after a PR merges. Version preview evaluates the draft without creating
a Jira version. Forwarded events refresh the project’s PRs. Without forwarding,
the app refreshes snapshots when viewed and the backend polls for active automations.

## Diff and editor

Working changes are drawn with Rune by the library the chats are drawn by (`crates/cascade-chat-view`,
`src/diff.rs`), with no web page. `DiffViewModel` loads the snapshot through an injected service and gives it to
the view (`DiffPage`). File-open and discard
intents return to Swift, which owns loading, confirmations, and mutations.

**Commit and Push** commits tracked changes, optionally includes untracked files,
and uses Git's configured signing and hooks. Save editor buffers first to include
them. A failed push preserves a successful local commit and can be retried without
committing again. **Discard** previews the selected change block; the backend
rechecks the diff revision before applying it. A stale preview requires a refresh.

The file editor is Rune's code editor, in the same library as the chats and diffs
(`crates/cascade-chat-view/src/editor.rs`). **⌘F** finds and replaces with the system's find bar, **⌘/** comments
lines, and **Tab** and **⇧Tab** indent them. **⌘O** opens a file, **⌘S** saves, and **⌘W** closes with Save/Discard/Cancel when needed.
Files must be UTF-8 text and at most 5 MiB; hard-linked or unwritable files are
read-only. Saves use the Rust file API's revision checks so a stale buffer does
not silently replace newer disk contents. Failed saves retain edits, including
edits made while a save is in progress. Unsaved buffers are not persisted for
crash recovery.

Diff file links and terminal file links open native editor tabs with line/column
locations. Diff paths remain inside the worktree; terminal relative paths resolve
from the terminal's working directory. Web links can open in the workspace or,
with Option-click, the external browser.

## Terminal stack

OpenCode's desktop terminal renders through Rune on an AppKit Metal layer.
The bundled helper uses OpenCode's PTY service for shells, terminal replies and
checkpoints. Its Unix socket carries local and paired Mac sessions. The helper
keeps shells alive through self-relaunch and unexpected app exits. Quit and update restart stop them.

A fresh surface loads a checkpoint and drains subsequent events before enabling
input. A transient disconnect can reconnect to the same shell when all input has
been acknowledged. Pending or failed input is never replayed. See the
[terminal integration guide](../crates/opencode-terminal/README.md) for details.

With the terminal focused, ⌘F searches the screen and scrollback. Return or
⌘G moves to an older match, Shift reverses direction and Escape closes search.
⌘K clears the screen. ⌘↑ and ⌘↓ jump to the top and bottom of the scrollback.
Use Option with ← or → to move by word and Command to move to a line boundary.

The default font is SF Mono, the Mac’s own, at 13 pt. The default themes are
Alabaster in light mode and Afterglow in dark mode. Settings → Terminal keeps
your existing font and theme choices. Debug has its own saved preferences.

## Settings, menu bar, and notifications

- **General** controls appearance, the default agent, notifications, the external
  Git client, and launch-at-login preferences.
- **Browser** manages browsing data.
- **Test Runners** lets you discover, pair and forget Macs running
  [Mac Build Tools (TestRelay)](https://github.com/alexcding/mac-test-relay/releases/latest).
  Install it in Applications on both Macs and enable Remote Access on the runner.
  Click **Find Runners**, pair with a private invitation, then select a default.
  In an Xcode session, open the build title menu and choose **Run Tests**.
  **This Mac** uses Xcode directly. Selecting another Mac sends it a worktree
  snapshot for each test run. Remote iOS tests require an iOS simulator template
  on the Tart runner. The Output tab shows the test log.
- **Worktrees** controls location, fetching the base branch, copying ignored
  files, and cleanup of unused worktrees in Cascade’s folder. **Xcode build cache**
  reuses resolved Swift packages from the main checkout by default. When a linked
  worktree opens, Cascade stages a private APFS clone for the same project or
  workspace with an identical shared `Package.resolved`. Edited packages, missing
  sources and unsupported layouts fall back to normal Xcode resolution. Existing
  worktree package folders are never replaced. No separate app is required.
  Cascade retains verified package snapshots by project, lockfile and Xcode
  version. The oldest snapshots are removed first above 5 GiB of logical file
  sizes. **Clear Build Cache** removes these snapshots only. Settings shows the
  last package lookup and compiler hit and miss counts from the last successful Run.
  Compilation caching is enabled by default for Cascade’s Run command.
  **Reuse compiled code across worktrees** is experimental and off by default.
  It maps checkout and Derived Data paths for compatible Debug builds on Xcode
  27.3 or newer. Paths containing spaces, custom layouts and projects with
  existing prefix mappings skip this optimization. Debugger paths can change.
  Xcode validates compiler tasks and still runs the build. Cascade never restores
  whole products or build databases. Removing a worktree cleans its Derived Data
  by default and leaves Xcode’s shared compiler cache alone.
- **Terminal** and **Text Editor** configure their own fonts and themes. Terminal
  settings come from Cascade.
- **Integrations** probes CLI installation and sign-in state, installs/removes
  agent hooks, and configures polling and Jira. Hook changes preserve unrelated
  configuration. The first-launch guide can be reopened here.
- **Agent Accounts** manages Claude Code and Codex logins for terminal
  sessions, per-task selection in the model picker, and usage by account.
- **Voice** configures live calls, phrase-by-phrase listening, screen sharing,
  and optional control of other apps. The sidebar waveform starts a call by
  default. For draft entry, see [Dictation](#dictation).
- **Shortcuts** lets you remap menu commands.
- **Remote** manages pairing and access for [other Macs, iPhones, and iPads](../docs/remote/README.md),
  and can keep this Mac from sleeping, and its screen on, while they may connect.
- **System** shows process resource usage and database/snapshot diagnostics.
- **Activity** provides event search, category/error filtering, copy, and log
  clearing with confirmation.

### Standalone chat adapters

Claude and Codex chats use Cascade’s built-in [ACP adapter](../docs/ACP-NATIVE.md)
by default. Install and sign in to the CLI for the provider you use. Each
running chat has its own CLI process, and later turns in that chat keep it.

For compatibility testing, open **Settings → Integrations** and enable
**Use external ACP for Claude chats** or **Use external ACP for Codex chats**.
Cascade remembers explicit choices and applies changes the next time the
agent starts. Codex Ask always uses the built-in adapter to keep its approval
policy and read-only sandbox. The switches leave terminal sessions and
project automation unchanged.

### What sessions share

An account determines which login the agent uses. Directory mapping chooses
that login from the session’s worktree folder or the nearest mapped parent.
Choosing an account directly takes precedence over the mapping.

New project tasks normally use separate Git worktrees. Their working files
are separate, but they share the repository. Two agents working in the same
folder can overwrite each other’s edits. Worktrees do not restrict access to
other files available to the same macOS user.

New conversations start separately. By default, Claude sessions launched
with cswap share local transcripts, settings and instructions. Cascade’s
managed Codex accounts share their own local history and configuration.
Resuming or forking a conversation under another login can send earlier
messages to that account.

Refresh accounts after changing aliases outside Cascade. At refresh, Cascade
checks saved choices against a locally stored fingerprint of the account.
If the account is missing, its owner changed or the old choice has no
fingerprint, choose the login again in Settings or the task’s model picker.
Scheduled runs use the default login. They stop with an error if a running
agent uses a managed login or Cascade cannot verify how it started.

### Use another Claude Code account

Under **Settings → Agent Accounts → Claude Code accounts**, choose the default
login for new and resumed Claude terminal sessions.
Its Chat view uses the same process. Running sessions, standalone chats, voice,
automations, and the menu bar’s usage probe keep their existing behavior.

1. Click **Install** beside [claude-swap](https://github.com/realiti4/claude-swap).
   Cascade uses `uv tool install claude-swap` or, if uv is unavailable,
   `pipx install claude-swap`. You need one of these tools on your PATH.
2. Click **Add Account…** and enter an alias such as `work`. Choose **Save Current Login**
   to save your existing Claude Code login or **Sign In** to use the Claude account
   in your default browser. Cascade refreshes the list after saving.
   This runs `cswap list --json`, which may request Keychain access and check
   usage. The picker shows the percentage left over five hours and seven days
   when available. Give accounts sharing an email distinct aliases with
   `cswap alias 2 work`, substituting the appropriate slot and name.
3. Pick an account or **Use directory mapping**. Mappings use the session’s
   worktree path, so map that folder or a parent with `cswap map`. An unmapped
   directory uses your default login. Choose **Default Claude login** to
   launch Claude directly again.
4. To run accounts side by side, turn on **Show accounts in the model picker and usage**.
   In New Task, open the model picker, select Claude, and choose **Account**.
   Repeat with another account for the second task. Each task remembers its
   own choice across restarts, and a fork inherits the choice.

In an existing session’s Chat view, **Account on restart** changes the next
launch. The current process keeps its login. Choose **Use Settings** to follow
the default again. **Refresh Accounts** updates the names offered in the picker.
Turning the picker off clears those names and all per-session choices.

With the picker enabled, **Overview → AI usage** and the Claude tab in the
menu bar show each saved account’s five-hour and seven-day quota remaining.
Use the refresh arrow in either place to update the list and the picker.
The Default label marks the login cswap reported at the last refresh. A dash
means that quota is unavailable or has expired. Quotas stay in memory until
you quit. After a restart, refresh once to load them again. Opening a view
doesn't run `cswap`.

The sidebar and menu bar percentage still follow the Mac’s default Claude
login, which may also be a saved account. Cost and token figures combine
the local history that `ccusage` can read across accounts.

Cascade stores the selection and enabled picker’s account names locally. Credentials
stay with claude-swap. Keep its default shared history enabled for Chat, resume,
and forks. A resumed conversation can include messages from the previous account.

### Use another Codex account

1. In **Settings → Agent Accounts → Codex accounts**, click **Install**.
   Cascade builds [maddada/codex-swap](https://github.com/maddada/codex-swap)
   0.3.9 with Cargo. The executable is `xswap`. If your terminal cannot find
   it, use `~/.cargo/bin/xswap` or add that directory to your PATH.
2. Click **Add Account…**, enter a distinct alias for each account and choose
   **Sign In** to complete the ChatGPT sign-in in your browser. To save the
   current file-based Codex login, close Codex sessions first and choose
   **Save Current Login**. Cascade never stops running sessions for you.
3. The list refreshes after saving. **Load Accounts** also lists previously
   saved logins and checks quotas online.
   Choose a session default or **Use directory mapping** to follow xswap’s
   worktree mappings and launch default. **Default Codex login** runs Codex
   directly. Standalone chats and automations keep their existing login.
4. Turn on **Show accounts in the model picker and usage**. Start two tasks
   with different Codex accounts to use them in parallel. **Account on restart**
   applies the next time that task starts. A fork inherits the task’s choice.
   The Claude and Codex settings and per-task choices are independent.

Managed launches use `xswap run … --share-history -- …`. Credentials stay
in xswap’s file-based account homes. The local Codex history is shared so
Cascade can read, resume and fork conversations. A resumed thread can send
earlier messages to a different account. Cascade never switches the Mac’s
global login or merges a private history.

Refresh saved quotas in Settings, Overview or the Codex menu-bar tab.
The Default label marks the main login at the last refresh. Unavailable or
expired windows show a dash. Cost and tokens cover local history across accounts.
If the live Codex quota check fails, **Session log** shows the latest reading
from shared history. It can belong to any account.

### Menu bar and shortcuts

The menu-bar popover shows pending review requests and available Claude/Codex usage.
Its icon is the menu bar's own black or white.
The first successful review snapshot seeds notifications silently; later review
requests can trigger alerts and the configured sound. Notification permission is
requested through the user's explicit action. Activity goes out as a notification while
the main window is not in front, and the full list is Settings → Activity.

Common shortcuts are **⌘R** / **⌘.** to run and stop, **⌘1**–**⌘9** and **⌘0** for the first ten sessions in sidebar order, **⌘[** / **⌘]** for the previous and next session, **⌘D** for the
next model preset, **⇧⌘H** for Overview, **⌃⌘T** for the terminal, **⇧⌘U** for Reviews &
Usage, and **⌘,** for Settings. Every command's key can be changed under Settings →
Shortcuts; a combination must include ⌘, so it never takes a key from the CLI in the
terminal. Standard editing commands follow the focused responder.

## Help and localization

**Help → Cascade Help** opens the native, searchable quick help. It works offline
and includes setup, sessions, reviews, commits, automation, data safety, and
troubleshooting. **Help → Detailed User Guide (English)** opens the existing
Help Book in macOS Help Viewer.

English is the source language, with 13 additional locales for the native UI and
quick help. See [coverage and authoring guidance](../docs/LOCALIZATION.md) for the
language list, scope, language selection, and validation commands.

## Verify

Run the first Xcode build or `bash macos/scripts/bootstrap.sh` to prepare native
dependencies, then run the checks appropriate to your change:

```bash
cargo test --manifest-path crates/cascade-backend/Cargo.toml
python3 crates/opencode-terminal/smoke.py macos/.build/opencode/cascade-ptyd

xcodebuild test -project macos/Cascade.xcodeproj -scheme Cascade \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath macos/.build/xcode \
  -only-testing:CascadeTests
```

Swift Testing does not select individual functions through
`-only-testing:CascadeTests/someFunctionName`: it can run zero tests and still report
success. Check the executed test count. The backend's `route_contract` test checks
the Swift API paths; terminal tests exercise isolated sockets and fixture shells.

The UI tests move the real pointer and bring the app to the front, so they are a test plan
of their own, `CascadeUI`, and not part of an everyday run:

```bash
xcodebuild test -project macos/Cascade.xcodeproj -scheme Cascade \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath macos/.build/ui-tests \
  -testPlan CascadeUI
```

[`CascadeUITests.swift`](UITests/CascadeUITests.swift) needs nothing set up. The
simulator-touch tests in [`SimulatorTouchUITests.swift`](UITests/SimulatorTouchUITests.swift)
need booted simulators and the `TEST_RUNNER_SIMTOUCH_*` variables its setup reads; without them they
skip, so a successful invocation is not proof of their coverage.

### Terminal stress benchmark

Run this only when intentionally measuring terminal behavior, with no concurrent
builds, UI tests, or other benchmark:

```bash
bash macos/scripts/bootstrap.sh
xcodebuild build -project macos/Cascade.xcodeproj -scheme CascadeTerminalStress \
  -configuration Release -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath macos/.build/terminal-stress
macos/.build/terminal-stress/Build/Products/Release/CascadeTerminalStress \
  --seconds 600 --root "$PWD" \
  --helper "$PWD/macos/.build/opencode/cascade-ptyd" \
  --report /tmp/cascade-terminal-stress.json
```

Run from Xcode, the scheme needs `bash macos/scripts/bootstrap.sh` first too: it links the release backend, which a
Debug build of Cascade does not make.

The harness exercises ten sessions and records machine/build metadata,
input-to-parsed-output latency, queues, and process resource measurements. Check
the report and process completion. These measurements do not establish physical
display latency or performance on another machine.

## Direct-distribution packaging

Cascade uses direct distribution with bundle identifier `com.alexcding.cascade`.
The app is not sandboxed because it orchestrates local CLIs, worktrees, and PTYs.
Debug builds are an app of their own to macOS, `com.alexcding.cascade.debug`, so their privacy
permissions and preferences are not the installed app's; `bootstrap.sh` has them signed with your Apple
Development certificate when you have one, so a permission given once lasts across builds, and ad-hoc
otherwise. Public distribution requires Developer ID signing
and notarization. Packaging tooling requires Python 3.11+.

Build Release and prepare its bundle:

```bash
xcodebuild build -project macos/Cascade.xcodeproj -scheme Cascade \
  -configuration Release -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath macos/.build/xcode
bash macos/scripts/bundle-backend.sh \
  "$PWD/macos/.build/xcode/Build/Products/Release/Cascade.app"
```

The bundle script checks framework resolution, builds the Rust crates, copies the
PTY helper, `codex-acp`, provider artwork, and dependency licenses, and ad-hoc signs the app.
`build-codex-acp.sh` downloads `codex-acp` from npm and Bun from GitHub the first time, at
pinned versions and checksums. The backend is linked into the app executable;
`Contents/Helpers` contains `cascade-ptyd` and `codex-acp`, not a separate backend executable. OpenCode licenses are copied by the terminal build.

For a local package, select an output directory that does not already exist:

```bash
python3 macos/scripts/package-direct.py --local \
  --app "$PWD/macos/.build/xcode/Build/Products/Release/Cascade.app" \
  --output "$PWD/macos/.build/local-package"
```

Packaging takes out the Intel copies of the frameworks and the private symbols. The binaries as they were
are in `symbols` in the output, to read a crash report with; keep them with the release.

For a signed release, use your Developer ID identity and existing notarytool
Keychain profile:

```bash
python3 macos/scripts/package-direct.py \
  --app "$PWD/macos/.build/xcode/Build/Products/Release/Cascade.app" \
  --output "$PWD/macos/.build/signed-package" \
  --identity 'Developer ID Application: YOUR NAME (TEAMID)' \
  --notary-profile CASCADE_NOTARY
```

Instead of a Keychain profile, `--notary-key AuthKey_ID.p8 --notary-key-id ID
--notary-issuer ISSUER` submits with an App Store Connect API key directly. It
never touches the Keychain, so it suits a runner with no one to answer a prompt.

The script stages the input bundle and produces `Cascade.app`, `Cascade.zip`,
`Cascade.dmg`, and `release.json` with checksums. Signed mode signs embedded code,
submits for notarization, and staples the app and disk image. It does not install
the app or publish an update feed. Use a fresh output directory for each run.

A local package is not evidence of notarization,
update installation, or clean-machine acceptance.

### Native updates and launch at login

Sparkle configuration uses `CASCADE_UPDATE_FEED_URL` and `CASCADE_UPDATE_PUBLIC_KEY`,
mapped to `SUFeedURL` and `SUPublicEDKey` in the app's Info.plist. The public key is
committed in `Release.xcconfig`; the release pipeline supplies the feed URL. The updater
requires a Release app, a valid HTTPS feed, and a base64-encoded 32-byte Ed25519
public key. Private signing keys stay outside the repository. Publishing an
appcast and signing update archives are separate release steps.

Updates and launch at login activate only in a packaged Release app, meaning a
`.app` whose `Contents/Helpers/cascade-ptyd` was installed by `bundle-backend.sh`
(`PackagedBundle`). Development builds keep both disabled.

An update restart follows the same document-save and terminal-cleanup transaction
as Quit. Cancelling a save cancels termination. See
[data recovery](../docs/DATA-RECOVERY.md) for checkpoints and restoring app data;
worktree files and unsaved editor buffers require separate preservation.

## Dictation

End any live call and turn off sidebar Voice Control before using the Mac microphone. Click the mic in a
message box to record: the words are written in the box at the caret a phrase at a time, a few seconds after each
pause, where they can be corrected, and the voice shows as a wave in the row under them. Nothing opens over the box. The check stops and
keeps the text, the arrow or Return stops and sends it, and the cross or Escape takes the words back. When the
recording ends only its last phrase is waited for, and what was corrected is kept (`ComposerDictation`). Only
a change among the words corrects them: text written beside them is the person's, and the cross leaves it. The words
stand still while text is selected. Return with nothing said sends what was typed. Switching chats, or a list of the agent's over the box, ends it. Codex
writes them all, in the languages they are said in, mixed ones too; no recogniser of Apple's is used. A noisy room
hides the pauses, and the live words then come in longer pieces. Phrases go to Codex as they are said, so the cross
takes back words that have been sent. When Codex gives no answer four times in a row, the recording ends and says so.

A terminal's mic is at its bottom trailing corner, with the wave beside it while it listens. The words are typed at
the prompt as they are said, and a word heard differently is taken back with Backspace and typed again
(`PromptDictation`). The check leaves them at the prompt; the arrow presses Return too, which sends them to the
agent or runs them in a shell. A key of the person's own ends the dictation and leaves the words as
they stand; the cross takes them back. The words go in pieces of 100 characters, since agents fold a long write into
one "[Pasted text]". The last letter reserves the prompt, so Return goes only to the program the words were typed
into. A paired phone dictating there ends the Mac's own dictation. Words that could not be typed are told in the banner with the reason.

`DictationCapture.swift` and `DictationAAC.swift` are shared with iOS. Each device
encodes 16 kHz mono audio as AAC-LC at 24 kbps. Stop and Send flush the encoder's
last packets with the finish request. The Mac decodes the packets only to hear
where the pauses are (`VoiceGate`); a voice that runs on is cut at a breath, after 20 seconds at most. At each pause it packages that phrase's original AAC into a temporary M4A file
without re-encoding, one phrase at a time, and at the end what no phrase has covered (`Recognition`).
It removes each file after the local `/api/voice/transcribe` call.
The backend gives GPT-6.3 Astra only that file
and transcription instructions in a fresh Codex thread. No screenshot or session
context is included. The existing Voice fast-tier setting applies.

The paired listener separates `/api/dictation` (ordered uploads and acknowledgements)
from `/api/session-input` (draft snapshots and conditional edits, and the files that go with a message). The iPhone app
writes to the chat alone; a terminal line is taken from its earlier versions, shared
only where the phone opted in. A shared terminal line expires after
ten seconds without a sharing request. Audio and draft changes stay off the event bus.

`/api/dictation/send` submits a terminal recording once for the same paired client,
task, run and surface. The Mac captures the foreground process at recording start,
rechecks it and the prompt before each write, and refuses a changed shared line.
The PTY daemon reserves the line through Return. The phone never retries a failed
submission as keyboard input.
