# Native Mac and Rune feature audit

Rune supports ticket actions, project removal, image attachments and paired session management. The largest remaining risks are live CLI prompts, browser behavior and interaction between physical Macs.

The SwiftUI file and line references below are historical, through `6a222589`.
The current native client on main at `80938a13` uses AppKit. The comparison
viewer covers both versions with the same local project and session. The [visual comparison](COMPARISON.md) distinguishes live observations, source comparisons and Rune fixtures. The checks below describe how to verify each remaining gap. They are not claims that every workflow was run.

| # | Priority | Area | Finding |
|---|---|---|---|
| 1 | High | Sessions | Authenticated CLI workflows need verification |
| 2 | High | Sidebar | Paired handoff needs two-Mac testing |
| 3 | High | Workspace | Simulator streaming and Run need hardware checks |
| 4 | High | Settings | Eleven sections have different capabilities |
| 5 | Medium | Projects | Removal needs broader live coverage |
| 6 | Medium | Dashboard | Live review uploads and Jira writes need checks |
| 7 | Medium | Automation | Agent reuse and cleanup need live coverage |
| 8 | Medium | Documents | Find follows wrapped matches in Rune tests |
| 9 | Medium | Search | Long searches can be interrupted |
| 10 | Medium | App and menus | Updater requires a Rune release channel |
| 11 | High | Agents, links and languages | Agent tools need a signed-in check. Translations need fluent readers |

## 1. Sessions

On macOS, Rune uses the OpenCode PTY service unless local terminals are selected. An isolated live test recovered the same six dummy process IDs and their visible transcripts after a forced app exit. System counted all six processes and their detached helper. A clean app quit then stopped the shells. A separate test checked shell variable and screen recovery.

Visible session chats can handle hook approvals and questions. The local task composer checks the visible CLI prompt and retains a draft if it cannot confirm the prompt is empty. The chat reads visible Codex choices, advances one arrow at a time and rechecks the selection before sending Return. Branch and commit searches use an explicit Search button. Custom review instructions wait for the exact text in the same prompt before Return. Wrapped input, plans and unsupported menus use Terminal. Session-only approval is offered only where the agent provides that choice. Standalone chats and worktree chat tabs accept PNG, JPEG, GIF and WebP files. The composer accepts pasted images and shows thumbnails on macOS. Tests checked a real PNG through the isolated backend, thumbnail decoding and temporary file removal. Mocked dispatch tests cover retries, draft isolation and edits during sends.

The session composer now exposes Fork Session, file and image pickers, paste and drag and drop. The slash command list and file suggestions load per workspace. Tests exercise both window sizes, paths containing spaces, a delayed response after navigation and failed delivery. The PTY service checks that the same agent still owns the terminal for the paste and Return.

New Task remembers a model and effort per CLI. It checks a saved selection against the catalog before launch and ignores unsupported levels. The picker shares its list and search controls with New Chat. A test sent Codex and Claude launch options through the macOS PTY service to a recording shell. It verified the model alias, effort and literal multiline prompt. Authenticated first turns still need a live check.

The local model picker uses the agent catalog. Tests cover Codex numbered rows, Claude aliases, modifier release, stale prompts and PTY replacement. The picker depends on recognizable English prompt text. Authenticated CLI versions and advanced reasoning screens still need live validation.

Continue in Claude or Codex keeps the same task and worktree, refuses known busy agents, waits for terminal exit and checks the source agent on the server. Reattach checks for a pending handoff. A real PTY test exercises shutdown, and backend tests exercise transcript transfer. A live handoff between authenticated CLIs still needs verification.

**Fix** Verify search, custom text and paste against authenticated CLIs and the system clipboard. Keep the fallback to the CLI.

**Verify** Start two different agents in disposable worktrees, interrupt the app and reconnect. Check pending prompts in both modes. Confirm that a busy agent refuses handoff.

`macos/Scenes/Workspace/AgentMenuPanel.swift:1-143`  
`macos/Scenes/Projects/ProjectComposerModel.swift:262-305`
`crates/cascade-rune/src/session/start.rs:63-220`
`crates/cascade-rune/src/session/daemon.rs:166-535`  
`crates/cascade-rune/src/session/prompt.rs:1-206`  
`crates/cascade-rune/src/lifecycle.rs:79-219`

## 2. Sidebar

Hover Tasks for Sort and Filter and New Project. Hover a project for settings and New Task. The Chats folder offers New Chat. Grouping, session and project sorting, project multi-selection, agent and activity filters, empty folders, density, collapse and manual order persist. The selected row survives filters. Shortcuts include folded children. Active First retains an idle row's place for five minutes. Two-line mode reads active turns in a shared batch every four seconds while the app is active and its sidebar is visible. It shows the current turn’s message or a pending question. The task’s position under Active First survives a permission pause. A hidden local sidebar pauses preview reads even when another Mac is connected.

Pinning a project, session or chat moves it above Tasks. Paired pins stay under the Mac that owns the row. Unpairing removes the pins for that Mac. Tests exercise the context menu, dragging a project across a session under Active First, filtering, collapse, persistence, and local and remote projects with identical IDs.

Right-click a project for settings, creation, folder reveal and deletion. Session actions cover the configured Git client, reveal, stopped-session reattach, rename, removal, agent forks and handoff. Chat rename and confirmed deletion are connected. Hold Command to show the current session bindings. The account menu has keyboard navigation and usage rings with remaining allowances, warnings and cost details.

Online Macs have separate collapsible sections, project groups, task status, chat rows and rename. Session IDs are scoped to the paired Mac. The backend tests use temporary paired hosts. A separate two-client test covers the actual terminal service, including checkpoint, input, resizing and disconnect. A physical two-Mac setup remains unverified.

Remove previews shared tasks, pane chats and processes holding the folder. The backend checks the plan again before stopping terminals and before applying removal. A project checkout stays on disk. A confirmed linked checkout removal discards uncommitted files. The operations on disk and in the database are separate, so a failure halfway through may require a refresh.

**Fix** Test remote create, start, fork, interrupt and remove between two Macs. The PTY test for handoff checks that the agent owns the foreground, rejects an intervening keystroke and waits for exit. Verify preview freshness when only the paired Mac is watching.

**Verify** Use an isolated project with two sessions, an empty project and a paired Mac. Exercise context actions on an unselected row. Verify that removing a session preserves the project checkout and opens its neighbour.

`macos/Components/Sidebar/CocoaSidebar.swift:717-780`  
`macos/Components/Sidebar/SidebarListOptions.swift:71-120`  
`macos/Components/Sidebar/SidebarModel.swift:215-345`  
`macos/Components/Sidebar/SidebarAccount.swift:169-233`  
`crates/cascade-rune/src/ui/sidebar_list.rs:5-704`  
`crates/cascade-rune/src/ui/sheet/account.rs:1-156`  
`crates/cascade-rune/src/remote.rs:1-409`  
`crates/cascade-rune/src/tests.rs:1026-1461`

## 3. Workspace

Session titles support Pin, Rename and Auto Rename. The menu beside a wide chat opens the IDE, Xcode build controls, Changes and a linked pull request. The Rune menu uses a flat fill and opens the build controls before a run. The resize and stale-name tests use fixture data. They do not run an IDE or an authenticated agent.

A workspace has independent local chat, shell and browser tabs alongside the Changes, History and Files inspector. WebKit loads on demand and remembers signed-in sessions for sites that allow them. Automatic sleep is opt-in. It keeps three recent hidden tabs for up to 20 minutes. A live WebKit test preserved session storage and kept text fields, editable content, video and frames awake. Popup and remote sharing exclusions have model tests. Restoring web addresses at launch is optional. On another Mac, Terminal attaches at the host’s grid size and follows its resizes. Standalone chats on a paired Mac are read-only. The right pane can receive HEVC frames from a paired Mac. Rune hosts can opt in to sharing read-only WebKit tabs. The simulator uses an H.264 stream while visible with a snapshot fallback. Tests cover a real decoder with a synthetic keyframe, shared capture with a simulated device, coalesced frames and cancellation. Taps, swipes, typing and Home use the device manager. Product command tests cover scheme arguments, boot, installation, launch, cancellation and the boot limit. No device was booted or installed on during these tests.

An isolated backend test created an empty chat in a Git worktree, closed and reopened the tab, then checked its ID in the removal preview. Model discovery used a fixture. Separate tests checked delayed replies, restored tab ownership, multiple-choice and custom answers, permission retries and concurrent editing. A live first turn based on an authenticated CLI conversation remains unverified.

The new tab picker and plus menu offer Diff, Files, Web Page, Terminal, Chat and Simulator according to the current session. A headless test selected each tool at both window sizes. Files tabs share draft buffers and a file index while keeping separate filters, folders and selected paths. Restoring tabs after quitting recreates each Files tab at the root. Favorites fold after two rows and support removal by secondary click. The browser uses session-specific history, with optional storage across clean quits.

The browser supports drag reordering, group-close actions and muting background tabs without selecting them. The address field matches bookmarks and the current workspace’s safe recent URLs. It leaves out remote autocomplete requests. Audio detection uses an optional WebKit selector, as in the Mac client. The HTML media mute fallback cannot silence Web Audio. Tests used a silent page and simulated playback state.

The macOS WebKit harness uses a local login, a popup with an opener and an isolated cookie store. It verifies redirect and cookie reuse, a separate empty profile, alert, confirm, prompt, cancellation, two downloads without overwriting an existing file and cancellation of a slow transfer.

**Fix** Verify Run and live streaming on a configured Mac with a signed test project. Exercise tab sleep with real GitHub and Claude sign-ins and complex web editors.

**Verify** Open several tabs across two worktrees, switch worktrees, relaunch and check restoration and independent history. Test the pane at the 909 and 910 point breakpoint.

`macos/Scenes/Workspace/SessionWorkspaceToolbar.swift:11-75`  
`macos/Scenes/Workspace/PaneChatView.swift:3-111`  
`crates/cascade-rune/src/pane.rs:1-501`  
`crates/cascade-rune/src/chat_request.rs:1-225`  
`crates/cascade-rune/src/tests.rs:3277-3545`

## 4. Settings

Browser includes link handling, restoration and browsing data. The macOS adapter can load the installed uBlock Origin Lite Safari extension after opt-in. Testing covered failures in the settings model. Live extension loading remains unverified. Remote supports host controls, pairing, reconnecting offline Macs and revocation. Its QR fixture decoded at both sizes. Live pairing with another device remains unverified. Worktrees supports cleanup of unused owned and leftover checkouts. The service refused a newly claimed checkout in a temporary Git test. Terminal and Text Editor have independent installed monospaced font pickers. Text Editor includes the bundled file icons and Open VSX installs. A live registry test downloaded a theme and rendered its Rust icon in a temporary library. Terminal and Text Editor support independent light and dark themes. Keybinding tests check the bytes sent to the terminal and rejected edits. Integrations reopens setup, lists the four primary CLIs in native order and separates workflow hooks from the Claude status line. The CLI rows offer installation guides and copyable commands. Jira token visibility resets on exit. Hook route tests use a fake backend. Rune requires confirmation to opt into unrestricted Codex terminals. The Mac app defaults this option on. Webhook and ACP changes use the shared Save button. A fixture tested per-project forwarding and rejected stale Fix requests. No live webhook was changed. General uses Rune login items and rune-notify. The OS permission prompts, login registration and real banner delivery still need interactive testing. Notification clicks open the matching review or Activity. Shortcuts supports individual restores and model favorites for standalone chats and local CLI sessions. The same model can have separate effort presets. Tests cover changing an effort, transferring its shortcut, removing one preset without affecting another, and upgrading earlier preferences. Settings opens inside the Rune window.

Voice settings share the shortcut recorder with Shortcuts, control the sidebar
button and opt into Codex’s fast tier for one-shot commands and dictation.
The microphone beside Send uses one-shot transcription in the main draft,
New Task, New Chat and worktree chat tabs. Tests cover changing the caret,
replacing a Unicode selection, cancelling while busy and changing the target.
Live calls have explicit start, mute, caption and hang-up controls. The local
WebRTC test creates a data-only offer, rejects an invalid answer and closes
the peer. Rune tests cover switching focus, stale events and scoped navigation
and draft insertion. Settings has a resizable sidebar inside the main window.

The call bar offers captions, Share Screen and Stop Sharing. A system picker limits access to one selected window or display for one call. Only explicit screen questions can request a still. Tests use synthetic images and the native English and Chinese routing cases. They cover disposal of late images, rejection of action responses and revocation before a delegation arrives.

Command mode supports eight reminders. Agent, permission, Run, Activity and timer events can each trigger a notice. Stop All Voice Tasks clears them independently of a call. Opt-in Codex follow-ups can report progress, change a reminder’s wake conditions or complete it. A follow-up may reveal Files or Changes once in the same visible session when requested. It cannot type, send, approve, switch sessions or act outside Cascade. The task worker is released after a minute of inactivity.

Settings → Voice includes desktop control, pointer movement and spoken replies. A live desktop command requires explicit opt-in, Accessibility access, the completed user transcript and a matching delegation. AppKit supplies running-app information and activation. The pointer and call controls use Rune. The pointer overlay exists only during a named action. Command mode offers one recording or successive phrases. The latter runs a local volume gate and uses SoundAnalysis to accept speech before uploading a phrase. It pauses while awaiting an answer and stops on blur, modal presentation or manual session changes.

**Fix** Verify the system picker, microphone permissions, desktop Accessibility, pointer feedback, spoken replies during an authenticated call and remote controls on real devices.

**Verify** Change a setting in each section, reopen the window and restart. Check that credentials and unrelated configuration survive a save. Exercise revoked devices and protected worktrees with fixtures.

`macos/Scenes/Settings/SettingsView.swift:41-53`  
`macos/Scenes/Settings/RemoteSettingsView.swift:5-148`  
`crates/cascade-rune/src/ui/sheet/preferences.rs:138-502`  
`crates/cascade-rune/src/ui/sheet/preferences/integrations.rs:1-358`  
`crates/cascade-rune/src/ui/sheet/preferences/management.rs:1-262`  
`crates/cascade-rune/src/settings/management.rs:1-191`

## 5. Projects

Project Settings now edits the workspace, repository, icon, webhook and issue switches, Jira board, IDE target, setup script and ignored file patterns. Editing opens in the main column. Creation uses a sheet. The setup file picker checks the Git executable bit and quotes the relative path. Revert reloads saved values. Project deletion opens each session’s removal review and requires a separate final confirmation. An isolated Git test verified that a late session blocks the database transaction and that the original checkout survives. New Task lists local refs first and requests an origin refresh when the picker opens. Turn off New branch to select an existing branch. Branches claimed by another session are disabled.

**Fix** Check deletion of projects with live agents and shared pane chats against the native flow.

**Verify** Save an existing project without creating a task. Create from a base branch and adopt an existing branch. Test the failure path with a busy worktree.

`macos/Scenes/Projects/ProjectViews.swift:4-94`  
`macos/Scenes/Projects/ProjectViews.swift:517-588`  
`crates/cascade-rune/src/ui/sheet/project.rs:57-431`  
`crates/cascade-rune/src/ui/sheet.rs:486-631`

## 6. Dashboard, tickets and reviews

The Rune dashboard shows totals, remaining allowances, daily and monthly spend and sessions. Reviews & Usage includes model limits, reset estimates, token totals and a daily cost chart when the CLI reports history. The chart and quota rows reuse the backend snapshot. The usage panel shows a pace marker and quarter divisions. Tickets have selectable columns, sorting, Mine and Others, status filters, linked sessions and PRs. Board columns follow Jira configuration, scroll independently and expose individual status targets while dragging. Return saves project JQL. The resize test uses both card menus and drops a ticket into Done. Assignees come from the current board. Mocked writes cover rejection and refresh. Pull requests have filters and shared review views. The Mac adapter loads signed images and avatars in an ephemeral session. A simulated transport rejected non-images, oversized responses and unexpected hosts. The file picker routes back to the open review and its standard GitHub upload flow. No live upload was made.

**Fix** Check the board with a live Jira project and verify signed media and upload permissions in a disposable repository.

**Verify** Compare a ticket with a linked session and PR, a draft PR, a review already submitted and a failing check. Confirm the tray only counts active requests.

`macos/Scenes/ProjectsHome/DashboardTicketsView.swift:57-151`  
`macos/Scenes/ProjectsHome/DashboardUsageSection.swift:33-102`  
`crates/cascade-rune/src/ui/usage.rs:1-305`  
`crates/cascade-rune/src/ui/pages.rs:105-247`  
`crates/cascade-rune/src/ui/pages/ticket_table.rs:1-530`

## 7. Automation

Rune edits triggers, scope, filters, steps and schedules from the backend catalog. It can inspect run traces, load samples and request a dry run. A disposable database test created, edited and deleted a disabled pipeline. A separate test checked the dry-run request with a simulated reply. No live action was run.

Terminal schedules can start a new session, resume a stopped agent or submit to an idle terminal. A recording shell verified literal arguments. A real PTY with a dummy agent verified the two-part paste, terminal identity and rejection of stale input. Saved automations have a confirmed Run Now action. Event automations require a dry run with the same sample. Stop Run checks the worker key. A separate temporary Git test covered retention of recent runs, ignored files and shared sessions. Automatic cleanup only handles old, unclaimed runs after a successful launch report.

**Fix** Verify worker completion and reconnection against authenticated CLIs. A fresh start in an existing worktree requires a stopped terminal. The previous conversation ID stays until the new agent reports its own.

**Verify** Create a disabled pipeline, dry-run it with a sample, inspect its trace and discard an edit without running external actions.

`macos/Scenes/Automation/AutomationEditorView.swift:24-109`  
`crates/cascade-rune/src/ui/pages/automation.rs:1-367`  
`crates/cascade-rune/src/automation.rs:1-539`

## 8. Documents

Files uses a virtualized tree and searches collapsed folders. Return opens the first match. The editor path opens a Rune menu with ancestor folders and sibling files. It differs from the expandable folder card in AppKit. Tests verify folder selection, filtering, loading, failure, backend truncation and rejecting a menu selection after switching tabs. The editor checks revisions on save. Multiple documents retain unsaved edits and revisions in one workspace. Search wraps in both directions. A temporary Git checkout test verified that Save All stops on a revision conflict. The first file was saved, the externally changed file remained intact and the last file was untouched. Both unsaved edits survived. Window close and quit offer a grouped confirmation.

**Fix** Check the editor’s separate scroll viewport for each workspace and filename on the desktop. Find uses the rendered bounds of the selected text to bring it into view.

**Verify** The Rune test `repeated_find_keeps_distant_matches_visible_after_resize_and_session_change` searches forward and backward through wrapped Unicode lines, changes the window size and display scale, then checks the same filename in another session. It checks the selection and the visible caret after every jump. A live desktop check is still pending.

`macos/Scenes/Documents/EditorDocumentView.swift:1-88`  
`crates/cascade-rune/src/ui/workspace/tree.rs:1-135`  
`crates/cascade-rune/src/documents.rs:13-72`  
`crates/cascade-rune/src/ui/workspace.rs:788-885`

## 9. Search

Rune ranks title, project and branch matches immediately and requests conversation snippets after 150 ms. Opening a message match selects the transcript. Replacing the query or closing the sheet cancels the router request. The reader checks cancellation at 256 KiB boundaries, between transcript lines and between turns. Search jobs check for cancellation on the cache thread before starting and between inserts. A scoped SQLite progress handler interrupts long statements. The highlight follows the selected task or chat identifier across library changes.

Records of at least 256 KiB now check cancellation during JSON parsing in 64 KiB chunks. A non-UI test interrupted a single large Unicode message, confirmed the index received no partial piece and recovered all of its text on retry.

The synthetic 8 MiB cancellation test discarded the partial read or parse without advancing the index. With a busy database, the queued request skipped its work, the interrupted transaction rolled back and the next 1,000 inserts succeeded. The timed portion took under 1 ms locally from releasing the interrupted test statement through those inserts. That measurement excludes queue time and UI debounce.

**Verify** Search for a message-only phrase, replace it during the request and verify that stale results never steal the selection.

`macos/Scenes/Search/ThreadSearchViewModel.swift:140-177`  
`crates/cascade-rune/src/ui/sheet/search.rs:24-268`
`crates/cascade-backend/src/search.rs:113-215`
`crates/cascade-backend/src/db.rs:82-115`

## 10. App and menus

A fresh Rune profile opens skippable setup with a tools check and optional agent hooks. Help → Welcome to Cascade reopens it. Run, Stop, voice, Compact and Clear are wired. Browser commands follow the selected tab. Delete and Paste and Match Style use focused Rune fields or the active WebKit responder. The Rune path has an isolated clipboard test. Check for Updates follows Sparkle availability in a [configured release](README.md#optional-mac-updater). Local bundles omit Sparkle. A temporary test bundle verified rejection of invalid feed URLs and public keys and observed the real framework reporting availability with automatic checks disabled.

**Fix** Publish a separate signed Rune feed and test an upgrade with dirty documents and active terminals.

**Verify** Launch with a clean profile, skip setup, reopen setup and check every command in an empty window, a session, a browser tab and an active build.

`macos/Scenes/Welcome/WelcomeView.swift:9-47`  
`macos/App/CascadeCommands.swift:11-81`  
`crates/cascade-rune/src/menu.rs:109-278`  
`crates/cascade-rune/src/ui/pages.rs:79-105`

## 11. Agents, links and languages

A session's agent gets what the Mac app gives it (`src/session/equip.rs`): Cascade's tools through the MCP proxy, and a status line for Claude or a footer for Codex when the person chose none. No configuration file is written. A saved conversation is checked before it is resumed or forked. A new Claude session is given its conversation ID by the app.

The Dashboard says when GitHub is not answering. Opening a session prepares its IDE and says so beside the title. A simulator an agent drove opens in that agent's session (`src/readiness.rs`). A Mac Run ends the running copy of the same executable first.

`cascade-rune://app/…` links open a page, and `cascade://` links are understood when handed over. The bundle claims only its own scheme, so the installed app keeps `cascade://`. `cascade-control` can look, move about, press and type (`src/outside.rs`). It reads the window through its accessibility tree. It is not offered anything that approves, deletes, merges, pushes, runs or sends, nor dialogs, terminals or secret fields.

Opening a session starts its terminal, or attaches to the one still running. A terminal that ended keeps its last lines until Start Terminal is pressed. Closing the window hides it and leaves the agents running, as in the Mac app. Quit ends them. A tab shown to a paired device has End Remote View under its address. A link a program opens in a session that is not on screen waits in that session's panel.

New worktrees go to `~/.cascade/rune-worktrees`, apart from the Mac app's folder, so neither app lists the other's live worktrees for cleanup. The same custom folder should not be chosen in both.

Rune uses the Mac app's translations in 12 languages (`src/locale.rs`, `localize.py`). Phrases only Rune has are in `translations.json`. They were translated by machine. Text from Git, GitHub, Jira, the CLIs and the backend stays as it comes, except the names of automation parts. The shared chat and pull request view is in English in both apps. `localize.py OUTPUT --missing` lists the marked text without a translation.

**Not ported** Inviting a device and connecting through iCloud, which need a signature with the iCloud entitlement.

**Verify** Start signed-in Claude and Codex sessions, use a Cascade tool from each and check their status lines. Let an agent open a simulator. Have fluent readers check the languages.

## Verification

The latest build passed 380 default Rune tests (three opt-in tests were not run),
188 shared view tests, 1,006 backend library tests (four skipped), 29 backend
integration tests and the PTY smoke and regression suites. The 133 gallery states
passed their layout checks in English at both sizes and in all 12 languages at
760 × 480. One test starts both agents through the real PTY service with their
tools attached, using stand-in programs.

A review of the riskier paths found seven problems, all fixed. The rest of this crate
has not been reviewed line by line. Old scheduled runs whose worktrees hold ignored files,
such as build output or local credentials, are kept on purpose and are removed by hand.
The Xcode tests were not run.

Closing the window was not tried in a running app. The memory comparison
was not repeated for this build, and opening six sessions one after another
in the bundle was not completed.

An earlier December 28 build passed the three opt-in tests. The 500-switch review
and workspace test passed. The 116 gallery
states rendered at both sizes. Rapid terminal selection matched all 18 direct
selection images at three sizes. The PTY regression suite passed with isolated
shells. A separate run of the optimized bundle attached six mock CLIs and
verified that each terminal showed its own session label.

The isolated WebKit tests covered login, downloads, protected pages and
session storage. Synthetic media, accessibility, screen capture and local
WebRTC checks passed. The ad-hoc signed app passed strict signature and
property list checks. Two macOS 27.3 Accessibility symbols are weak imports
so macOS 26 can use the older permission API.

The gallery tests Rune. Separate captures cover seven primary destinations and
eleven Settings sections at two sizes in SwiftUI, AppKit and Rune. Transient
states and platform controls differ. Full visual parity,
authenticated agent and website workflows, microphone and desktop permissions,
device streaming, paired Macs and a signed upgrade remain unverified.
