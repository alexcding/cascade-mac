# AGENTS.md - working guide for Cascade

This is the shared working guide for contributors and coding agents, including the
native app's architecture. Read `README.md` for the product and setup,
`macos/README.md` for deeper notes on individual surfaces, and
`docs/BACKEND-ARCHITECTURE.md` for the layering the Rust backend is moving to.

## What this is

A native macOS app that tracks GitHub PRs, GitHub issues and Jira tickets per project, shows CI status,
runs agent sessions in worktrees, and auto-transitions Jira tickets when a PR merges.

The app and backend have two main languages:

- **Swift** (`macos/`) — AppKit client, with no SwiftUI in it: dashboard, sidebar, OpenCode
  terminals, Sprint board, diff and editor surfaces, menu-bar tray.
- **Rust** (`crates/`) — the API, poller, CLI integrations and SQLite stores, linked
  **into the app** as a static library and called over a C ABI.

There is no Node or Tauri app host. The only bundled application JavaScript is one
page, the Simulator tab's device panel
(`macos/Resources/ChatPage/`, built from `macos/web/chat/`), plus one script built
beside it that the app runs in JavaScriptCore for the chat's model list
(`ChatModelCatalog`); WebKit also hosts remote context pages. GitHub uses `gh`, Git uses `git`, and most Jira operations use
`acli`. Optional Jira REST features, including board columns and Fix Versions, use
`jira_api_token` from settings. Build tooling and terminal bridges also use shell,
Python, and C.

## The one mental model that matters

**Stale-while-revalidate over a DB snapshot.**

- `crates/cascade-backend/src/poller.rs` **owns GitHub synchronization**. A sync fetches
  projects' PRs — every open PR (with CI) plus a recent merged/closed window for merge
  detection — for up to five repos in one GraphQL query (`github.rs` `fetch_repos`), and
  writes a **lean snapshot** (`github.rs` `lean()`) to `data.db`. The engine runs the same
  sync once at a time, so two stale reads cannot double-spawn `gh`.
- **Syncs are lazy.** Snapshot API endpoints **read the snapshot** (instant), and a read
  older than the poll interval, made for someone looking, triggers a background sync of what it
  showed: `/api/dashboard`
  and `/api/prs/tray` sync the stale projects, the board its own. The poll loop syncs only
  what an armed automation waits for: projects a PR pipeline covers, and Jira pipelines' JQL.
  A project nobody looks at and no automation watches costs no `gh` call. Never add a `gh`
  call to a request handler. The one exception is a single pull request opened, or acted on, in the
  Pull Requests page (`pull_requests.rs`): its detail and diff are in no snapshot, so they are read
  from `gh` when a person opens it. That page's list is the snapshot, as every list is.
- **A read follows a look.** The backend keeps no timer for what is on screen; the app reads
  again what the main window shows while someone is looking at it
  (`Services/App/AttentionMonitor.swift` → `AppViewModel.attend`): when the app comes to the
  front, when the window comes back on screen, when the Mac wakes, and every poll interval for
  as long as the app stays frontmost with the window visible. The tray reads when it opens. An
  app in the background, a hidden window and a sleeping display read nothing. A new screen that
  shows a snapshot gets a branch in `attend`, not a timer of its own.
- **Only a look syncs, and the app says which reads are looks** (`?look=1`: `DashboardService.look`,
  `ShellDataServing.lookAtReviews`). The app reads the same snapshots for two reasons: someone
  looks at them, or the backend just reported a sync (`sync` event). The second is the echo of
  a sync, and must never start one: told apart by timing, a slow enough sync closes the loop
  and the app syncs for ever with nobody looking. So a read made in `refreshSnapshots` is plain,
  and a read made for a person (`attend`, `reload`, the tray, Retry) is a look. Looks are paced
  by the engine from when the last sync started (`poller.rs` `Ask::Stale`). My Tickets goes by
  the same rule with one more case (`TicketRead` → `kept::Read`): an echo reads what is stored,
  a look also lets the backend search again behind it, and Refresh searches now.
- Snapshot changes broadcast a `sync` event. In the default embedded mode the backend
  hands events straight to the app; against a separate backend process the app subscribes
  over SSE (`macos/Services/Backend/BackendRuntime.swift`).

If the UI needs fresher data, sync on its read or fix the sync. Do not make endpoints call `gh`
(but for one opened pull request, above).

## Run / iterate

**Open `macos/Cascade.xcodeproj` and press ⌘R. That is the whole workflow.**

The app targets macOS 26+ on Apple Silicon. Building the current source requires
Xcode 26+. The Rust backend requires Rust 1.88+.

The shared scheme's build pre-action runs `macos/scripts/bootstrap.sh`, which is
idempotent and does everything else: installs rustup into `~/.cargo` if missing,
builds the pinned OpenCode terminal and PTY service, and builds the backend, for a Debug app in its `quick` profile (an edit in seconds, not minutes). Its log is `macos/.build/bootstrap.log`.

```bash
# Rust alone, without Xcode
cargo build   --manifest-path crates/cascade-backend/Cargo.toml
cargo test    --manifest-path crates/cascade-backend/Cargo.toml
crates/opencode-terminal/build.sh

# Native app unit tests
xcodebuild test -project macos/Cascade.xcodeproj -scheme Cascade \
  -derivedDataPath macos/.build/xcode -only-testing:CascadeTests
```

- **Swift Testing does not match `-only-testing:CascadeTests/someFunctionName`.** It runs
  **zero** tests and still reports `TEST SUCCEEDED`. Always check the `Executed N tests`
  line before believing a pass.
- The app links the backend as a static library by default. `--backend-path <binary>` runs
  it as a child process instead, and `--backend-url <origin>` points at one you started
  yourself; both are useful for isolating whether a bug is in the FFI boundary.
- `CASCADE_DATA_DIR` overrides the data directory (default
  `~/Library/Application Support/Cascade`).

## Files

**Backend** (`crates/cascade-backend/src/`):

- `lib.rs` - the axum router (`build_app`) and `AppState`; `route_contract` asserts the
  Swift route constants against the routes actually served.
- `ffi.rs` - the C ABI the app links: start/stop/request plus the event callback.
- `routes.rs` - thin handlers; `local/` - files, IDE, worktrees, git and patches, one module each;
  `github.rs` - `gh` wrapper, `lean()`, PR classification; `pull_requests.rs` - the Pull Requests
  page's RPC: its list from the snapshots, one pull request's detail, diff and actions from `gh` (`pull_requests/conversation.rs` and `changes.rs`: what its Summary and its Changes read and write); `issues.rs` - GitHub issues as
  tickets (`gh issue`), searched live except for My Tickets' own searches; `kept.rs` - the
  answers the backend keeps for My Tickets: given at once from the last one stored, searched
  again behind a look, searched now for a refresh someone asked for; `jira.rs` - `acli` and
  Jira REST: search, the active sprint, transitions, assignment, versions; `poller.rs` - the sync
  engine and merge automation; `warmup.rs` - IDE warm-up; `integrations.rs` - webhook forwarders
  and agent hooks; `settings_file.rs` - the CLIs' JSON settings files, read and written whole;
  `usage.rs` - the usage snapshot the app reads, probed per CLI in `agents/usage.rs`;
  `automation/` - pipelines: triggers, filters, actions, the runner and its routes;
  `recovery.rs` - packaged-start data checks. Modules depend one way: `routes`, `poller` and
  `automation` call the adapters (`github`, `jira`, `agents`, `integrations`), and an adapter
  never calls back up; what a handler needs from two of them (a transcript with its hook status,
  a forwarder fix) is joined in the handler.
- `db.rs` + `schema_durable.sql` / `schema_cache.sql` / `schema_logs.sql` - the three
  SQLite stores.

**Terminal** (`crates/opencode-terminal`) uses OpenCode's Rune terminal surface and PTY service.
Shells survive a self-relaunch or unexpected app exit. Quit and update restart stop them.

**Chat view** (`crates/cascade-chat-view`): every chat's conversation, drawn with Rune by one view for the Mac and the iPhone,
with Alma's motion and one style for both apps, which need not match Synara's. The Mac's Changes diff ("The Changes diff"), an open pull request ("The Pull Requests page") and the file editor ("The file editor") are in it too. It reads a thread itself and lays its work out as Alma does
(`src/output.rs`); both apps give it one through `Services/Chat/ChatRowsBridge.swift`. There is no web page behind a chat, and none to fall back
to. `SOURCES.md` there says what is from where and how Rune is embedded. Built, it is kept on the
Mac that built it under a fingerprint of its source (`library.sh`), so a build that finds the same source takes it from there. See "The chat screen".

**App** (`macos/`): see the native architecture sections below. In short — `App/`
entry and lifetime, `Scenes/` view+view-model pairs, `Coordinators/` presentation
identity, `Container/` factories, `Services/` non-UI logic, `Components/` reusable widgets.

## Conventions / gotchas

- **One repo per project.** A project maps to one GitHub repo, optional Jira project key,
  workspace path and color; what happens when its PRs merge is an automation's.
- **Schema is `CREATE TABLE IF NOT EXISTS`** in the three `schema_*.sql` files — no
  migration framework. `data.db` and `logs.db` are regenerable caches; **`cascade.db` is
  not** — it holds projects, tasks, links and the backend's config. Window state is the app's
  and never goes through the backend: preferences (theme, fonts, terminal, editor, board filters)
  in `UserDefaults`, each context's page tabs in `page-tabs.json` (`ViewerStore`).
- **The backend tells the app what changed through `Event`** (`crates/cascade-backend/src/event.rs`),
  sent with `AppState::publish`; its variant and field names are what the app's `ServerEvent`
  decodes. A snapshot equal to the one stored is not an event. The one untyped broadcast left is
  an agent hook relayed as it arrived.
- **SQLite runs on the stores' own threads.** Every `Database` method is `async` and hands a
  closure to its `db::Store`; nothing holds a connection, and no statement runs on a runtime
  worker. A sync function that needs the database becomes async, not the other way round.
- **Processes go through one seam.** `cli::run` and its siblings build a `cli::Invocation` and hand
  it to the `CommandRunner`: the process spawner in production, a `cli::ScriptedRunner` a test
  installs with `cli::scoped`; a task spawned on a test's behalf gets it through `cli::inherited`.
- **The sync engine is one task** (`poller.rs` `Engine`), and `AppState.poller` is its handle:
  every method is a message. It owns which syncs are running, each project's invalidation
  generation and the last state each pull request was seen in; a sync is a function it spawns,
  the same sync asked for while it runs is not started again, and GitHub syncs run four at a
  time (`poller::GH_LANES`), so a burst of `gh` never queues a request the user is waiting on.
  The webhook forwarders (`integrations.rs` `Forwarders`) and the tool approvals waiting on the
  app (`agents/permission.rs` `Permissions`) are the same shape: one task owns the state, and the
  `AppState` field is its handle. State with no loop and no children of its own (`Usage`,
  `Warmup`, `automation::Limits`) is a value on `AppState` behind a short lock, never held across
  an await. Nothing that depends on an `AppState` lives in a static.
- **A sync that fails says whose fault it is** (`domain::Fault`). A command's failure carries how
  it ended (`cli::Failure`: never started, timed out, exited), and each adapter reads the rest
  from what its CLI printed (`github::fault`, `jira::fault`). `Transient` is the service's: a
  timeout, the network, a 5xx, a rate limit. The snapshot stands, nothing goes to Activity, and
  the engine's breaker for that upstream (`poller.rs` `Breaker`) turns background syncs away for
  a wait that doubles with each failure in a row, 30 seconds up to 15 minutes; a refresh someone
  asked for still runs. The app hears one `upstream` event when GitHub or Jira stops answering
  and one when it is back, and `GET /api/upstreams` lists the ones failing. `Permanent` is the
  request's (a repository that is gone, a sign-in that lapsed): it is the project's error, told
  once, and that project is then fetched by itself so it does not fail the others' query. What
  is not recognised is permanent, so an unknown error is shown rather than waited out.
- **What happened while nobody looked is caught up on, not replayed.** A sync that follows a gap
  (three poll intervals and a minute, four minutes at least) logs the changes it finds as `quiet` activity
  and tells them once, in a `prs_caught_up` line that counts them (`poller.rs`
  `record_lifecycle`); a single change is told as itself. The app keeps a quiet line in Activity
  and raises no notice for it (`NotificationStore.receiveActivity`). Automations hear every merge
  either way.
- **Two PR classifications, different surfaces — don't conflate them** (`github.rs`):
  - **`category`** (`mine`/`review`/`other`) — strictly "I am an *actively requested*
    reviewer". Drives the **tray and its sound**. Keep it narrow: broadening it re-fires
    review sounds. GitHub drops you from `reviewRequests` the moment you submit any
    review, so `category` flips to `other` then.
  - **`awaitingMyReview`** (`github.rs` `enrich`) — broader "still in my review orbit":
    requested **or** I have left any review, non-draft, not mine. Drives the dashboard's
    Review section. Mirror it in any Mine-vs-Review split; never group on raw `category`.
- **The snapshot is lean** (`github.rs` `lean()`): the app only ever sees fields `lean()` copies
  through. A new `gh` field must be added to both the PR query and `lean()`, or it is
  silently absent client-side.
- **A new worktree is warmed up, not built cold.** `warmup.rs` prepares the checkout the IDE
  is about to open — for Xcode, `xcodebuild -resolvePackageDependencies`, which a fresh worktree
  would otherwise pay for inside the first build with a silent log. It is lazy: only the session
  being opened is warmed, coalesced per worktree, reporting through `ide-warmup` events that the
  build title turns a spinner for. Creating a session selects it, so a new one is warmed too. The module is IDE-neutral: each IDE contributes a `Plan` from
  its own module, and an IDE with no plan reports `ready`. It is background and non-fatal — a
  failed warm-up never blocks a session.
- **A new branch's name is made where the session is** (`local::branch_name`, called by `sessions::create`): words typed on this
  Mac, a paired one or an iPhone go as they are, and the Mac that makes the worktree puts hyphens for what git refuses. No client does it.
- **Worktree creation never touches the network.** It adds from what the checkout has and
  only fetches when adopting a branch that is not local yet — a fetch on the create path
  cannot succeed and once froze New Session for a minute. The one opt-in exception is
  Settings → Worktrees → "Always fetch before creating worktrees" (`worktree_fetch`, off by
  default): it fetches only the base branch, capped at 8 seconds, and falls back to the local
  ref (`worktrees.rs` `fetch_base`). The branch picker is the other place origin is fetched
  (`GET /api/git/refs?fetch=1`): opening it shows the checkout's branches at once, local and
  origin's (`git.rs` `fold_refs`), and fetches behind them. Both fetches go through
  `worktrees::fetch`, and the picker's through `worktrees::Fetches` on `AppState`: capped at 20
  seconds, tried at most once a minute per checkout however many composers show it, failed or not,
  and one at a time. Only when origin was fetched does the answer carry the references; otherwise
  the list shown stands and nothing is read. A failure is logged, and creating a worktree never
  waits on a picker's fetch.
- **New worktrees go to Cascade's folder, `~/.cascade/worktrees/<project>-<8 hex>/<branch>`, on a
  clean install only.** The first start of this version settles `worktree_location` once
  (`worktrees.rs` `settle_location`): an install with projects or sessions keeps "Next to the
  project", and nothing stored means that too, so no install is moved. A session's worktree
  goes when the session is removed: moved out of its place at once (`<data>/worktrees-being-removed`, never emptied, until git agrees;
  then `<data>/removed-worktrees`, which each start empties) and deleted behind the answer (`local::worktree` `take_away`), since git deleting a built one file by file kept Remove waiting up to half a minute. How long each step took is one line in the system log (`RemovalTimes`, category `session-removal`). Settings → Worktrees → Worktree cleanup lists the rest, the
  ones in the folder no session works in, with their sizes, and deletes each at once: only folders
  Cascade named (`worktrees::is_project_folder`, and for a leftover the exact name of its
  checkout), and never one a session claims, a stale path of it included (`local::worktree`
  `in_use`, checked by the backend and the app). Deleting a project removes its sessions first, worktrees and all, as Remove does, and stops if one fails; the project folder itself is never touched. A branch goes with its
  worktree only when Cascade made it (`branch.<name>.cascadeCreated`) and `git branch -d` agrees.
  `CASCADE_WORKTREES_DIR` stands in for the folder; the scheme sets it, so a ⌘R build keeps out
  of the installed app's worktree folder.
- **Child processes get their own process group** (`cli.rs`). The backend runs inside the
  app, so a child left in the app's group can take the app down with it, and a timeout
  kills the whole group rather than leaving a helper holding the output pipe.
- **What Xcode loads into the app stays with the app.** A build run or previewed from Xcode is launched
  with `DYLD_` settings, which a child would inherit and dyld end it for (`__preview.dylib`). The app drops
  them as it launches (`LaunchEnvironment`), so no place that starts a program has to.
- **Installed agent hooks keep themselves current.** At startup the backend brings up to date the
  hooks a person installed (`integrations::ensure_hooks`); it never installs hooks nobody
  installed, and removing them in Settings takes them out for good. Each hook reports to the app
  that started its terminal (`CASCADE_PORT_FILE`, set by `cascade-ptyd`), so a development build
  and the installed app can run side by side.
- **Run launches what the scheme launches.** `xcodebuild` only builds, so the launch is Cascade's:
  it passes the enabled arguments and environment of the scheme's launch action, read from the
  scheme file (`xcode.rs` `launch_of`), on a Mac, a simulator and a device. Cascade's own scheme
  names the data folder a development build runs on; without it the build finds the installed
  app holding the default folder and yields. The scheme's launch pre-actions are not run.
- **A copy of Cascade that runs its own scheme is asked to leave, not ended.** Run ends the app's
  running copy before it launches the new build (`pkill`), but a debugger holds the copy it is
  attached to against every signal, SIGKILL included, and the new build then yields to it. So the
  chain asks through `/api/hooks/relaunch`, the copy leaves by itself as Quit does, asking about
  unsaved files, but keeps the daemon the chain runs in (`AppViewModel.leaveForRelaunch`), and
  the new build is opened outside the terminal with `open -n`. A copy that cannot hear the ask is
  ended as any other app is.
- **`acli` flags**: `workitem transition --key K --status S --yes`; use `--json` for reads.
- **`gh webhook` extension may be missing.** Then nothing is pushed: pull requests refresh
  behind a look, and the automations' loop still catches merges. Install it with
  `gh extension install cli/gh-webhook`.
- **A forwarded pull request event refreshes its project.** Every project that forwards
  (`automation::forward_repos`: forwarding on, the project's own switch on, a repo) runs a
  `gh webhook forward`, pipeline or none, and every `pull_request` event it delivers
  (`integrations.rs` `github_webhook`) tells the engine the project changed (`Poller::changed`).
  That is how a snapshot is kept up with nobody looking at it, and it is held in: events are
  gathered for two seconds so a burst is one batched query, a project is not synced again
  within the poll interval of its last sync (one sync at the end of the gap covers what came
  during it), and nothing is synced on an event's word while GitHub is failing or under a
  fifth of the hour's rate allowance is left (`poller.rs` `Budget`, read from each batched
  query's `rateLimit`; it holds events only, never a look or an automation's poll). An event
  is not lost to an outage: a project its sync could not reach GitHub for waits again, and is
  synced when GitHub answers. A merge is still told at once, for the pipelines that act on one.
- **Build is arm64-only.** A Debug build is an app of its own to macOS (`com.alexcding.cascade.debug`), signed with the
  person's Apple Development certificate when they have one (`bootstrap.sh` writes `.build/signing.xcconfig`), else
  ad-hoc: sharing the installed app's ID, or a signature new at each build, has macOS ask for the microphone again.
- Tray status icon: always **black/white** (the menu bar's own, a template glyph), with no review
  marker; pending reviews show in its tooltip and menu. `contentTintColor` on a status item comes
  out black under the menu bar's vibrancy, so any tint would have to be painted into the image.
- **A session is one task record per worktree** — the agent running on a worktree, live or
  stopped, linked to its context and titled by the page it was started from. A git worktree
  with no session is invisible to the app.
- **A removed session on screen gives way to its neighbour**: the next session of its project as the sidebar lists it,
  else the one before (`SidebarEntry.successor`, by the rows as they stood before its terminal stopped); the Dashboard
  only when the project has none left. The iPhone app does the same (`SessionCoordinator.neighbor`).
- **Pinned stands over Projects, in the person's own order** (`SidebarOrder.pinned`, `SidebarEntry.pinnedRows`): projects, sessions
  and chats, pinned from their right-click menu, the last pinned last, moved by dragging whatever Projects is sorted by, and never
  filtered out. A pinned row is listed nowhere else; a pinned project takes its sessions with it, but for those pinned themselves. A pin is
  the window's, kept with the order: the backend is not told. A paired Mac's rows are pinned here alone, in the same section and order, with the Mac's name after theirs, and are there while it is.
- **Projects have one order by what is going on, Active First** (`SidebarListOptions.Sort.priority`, `SidebarPlaces`): a lit row,
  loading, yellow or green, stands by when it became lit, and going from one of these to another never moves it. Only going idle
  does, a green one looked at included, and only after five minutes (`linger`): right under the last lit row, over those idle before it. Never rank yellow over loading.
- **A session can go on in another agent, any number of times** (`handoff.rs`; a session's right-click
  Continue in …, `AppViewModel.continueSession`): the same record, worktree and code, uncommitted work
  included, never through Remove, which deletes the worktree. Each stay of an agent is kept in
  `session_stays` with what was said in it. An agent that comes back resumes its own conversation and is
  told only the stays it missed; a new one is told them all. What it is told is a file under
  `<data>/handoffs`, given as the launch's first prompt (`"$(cat …)"`) and offered at each launch until its
  id shows in the agent's own transcript. It is made from the messages, never from an earlier handoff,
  within 32,000 characters: the first request and the latest messages, then the rest, the plan, the last
  commands and why one failed, git's status, and the transcripts' paths. Transcripts are never deleted. The
  app ends the session's shell before it asks, so the agent that leaves saves nothing over the move, and
  refuses while the agent is working. Not offered for a paired Mac's session.
- **A session can be handed over to a paired Mac** (`remote/handover.rs`; a session's right-click Hand Over to …): to a
  project there with the same repository, as a new session on its branch with its uncommitted work, sent as a git bundle
  backend to backend, never through GitHub, and its agent told the session so far (`handoff::recap`). Only sessions
  move, never projects. The session here stays, its agent stopped.
- **CLI differences live in the agent adapters and drivers, nowhere else.** In the backend each
  CLI implements `AgentProbe` (`crates/cascade-backend/src/agents/`: its profile, hooks, tools,
  commands, usage, transcript), and `Agent::of(cli)` is the one place that tells them apart by
  name. In the app each is an `AgentDriver` (`Services/Agents/AgentDriver.swift`: launch, model
  switching, names, glyphs, colour), and `AgentDrivers.of(cli)` is the one place. The chat goes by
  the `AgentProfile` the backend reports, and draws a tool call by its `kind` and the agent's
  `activity`. Nothing else compares a CLI's name. A new CLI is one adapter and one driver; tests
  fail until `SessionAgent`, `ManagedCLI` and the backend's registry all name it.
- **What a terminal's agent asks goes through one bridge** (`agents/permission.rs`). Both CLIs run
  a `PermissionRequest` hook before their own prompt; the hook waits on the backend, and each
  CLI's adapter reads its payload into one `prompt::Prompt` (`AgentProbe::prompt`: an approval, the
  agent's questions, its plan) and writes the person's `prompt::Reply` back in the CLI's own hook
  schema (`AgentProbe::hook_reply`). The app draws it without knowing the CLI, in the chat view over
  the terminal; over the terminal itself nothing is drawn, and the CLI's own prompt shows, as
  without Cascade. In the chat an approval is Synara's approval panel and the agent's questions its own
  question panel (`user-input.requested`, answered by `thread.user-input.respond`; its Cancel
  declines). Its "Always allow" is offered only where Claude's "don't ask again" keeps its rules
  for this session alone (`Choice::session_only`, answered as `prompt::LASTING`), since the page
  names no other place; a plan is shown whole and allowed there, each edit still asked about. Every way out but an answer — a pass, a reply the adapter cannot give, a timeout —
  answers nothing, and the CLI asks in its terminal. With no chat on screen to show it a prompt
  goes back to the terminal at once, unless the CLI shows its own beside the hook
  (`AgentProbe::asks_beside_hook`, Claude): that one waits for the next view. A prompt the
  terminal moved past (the call ran, or a turn started or ended) is withdrawn, since an answer in
  Claude's own prompt leaves the hook waiting. A Codex session the app launches runs with `--yolo` unless Settings → Agents → Codex
  permissions turns it off (`CodexDriver.yolo`): it asks nothing, so nothing reaches the bridge.
- **What a terminal's agent asks is answered from the iPhone too** (`remote/listener.rs` `session_answer`, `ios/Scenes/AgentAskCard.swift`):
  the phone reads it with the conversation (`asks=true` → `asks`, each prompt whole, as the Mac's own card has it) and answers by the
  prompt's ID, so a late answer is never a later prompt's. The backend refuses what was not offered, an allow of what was cut short, and one that
  keeps a rule past the session (`Permissions::answer_from_afar`). Claude's hook waits four hours, as its terminal asks beside it;
  Codex's waits five minutes, and a prompt nothing on the Mac shows (`unshown`) stays only while a phone reads that conversation. A chat's
  own requests, ACP's among them, go the same way, read by both apps in `ChatRequest` and taken by `chat::answer_from_afar`: the one
  thing a paired device may tell a chat. Another Mac shows and answers the same (`RemoteAsks`, told with the conversation; `RemoteChatAnswers`),
  its message goes to the Mac that runs the CLI, which types it (`session-send`), and its message box has the session's own draft (`RemoteDraft`) and completes that Mac's commands and files. A prompt
  no hook tells of is read from the terminal's screen where the CLI's adapter can (`AgentDriver.screenPrompt`, `ScreenAsks`): offered in the same list (`/api/agent/permission/screen`), a yes for this once or a no,
  and pressed in the terminal only with the same prompt seen there still and its marker on the yes. Any other shows as a note to answer on the Mac.
- **A session's draft is one value, and the last change wins** (`DraftSync`, `SessionInput`; `docs/CHAT-SYNC.md`): the Mac that owns the session holds it, and every chat box and the CLI's own text field show it.
  `PromptMirror` keeps the field in step and knows no CLI; each driver reads its own (`AgentDriver.promptField`). Whatever else writes to the prompt holds the mirror (`hold`, `release`) or tells it (`typedThere`).
- **A list a command opens in the terminal is shown in the chat** (Codex's `/review`: what to review, then a branch,
  a commit or instructions). No hook tells of one, so the app reads it from the terminal's rows (`AgentDriver.menuReader`,
  `CodexMenu`, told by the keys at the screen's foot) and draws it in the message box's place (`AgentMenuPanel`).
  `AgentMenuModel` works it with the terminal's keys: an arrow at a time, looking after each, and Return only with the marker
  seen on the choice. The same look
  tells when Codex shows its own empty prompt (`AgentDriver.promptLine`), working or not. The chat has no queue
  of its own: a message is typed as it is sent, mid-turn too, with Return, which Codex takes into the turn at once and Claude at its next step;
  a command goes to the CLI's queue (`AgentProfile.queueKey`: Codex's Tab); Escape in an empty box
  is Stop, and Shift-Tab is typed as the CLI's own next mode; it is drawn as sent until
  the transcript has it. Into a question or a list on the screen none is typed, as its Enter would answer: it goes back into the box, as it does when the agent has gone and only its shell
  would read it. Voice control picks from no list by itself, and a screen the app
  cannot draw offers the terminal. Claude's lists are not read.
- **A paired Mac's session has the pane column too** (`RemoteSessionPane`, `AppCoordinator.shownRemoteSession`), looking as this Mac's own does: its kinds in the strip, the kind's tabs
  and "+" in the row under it (`RemoteTabRow`, a web page's selected tab its address), picked, opened and closed here (`open-tab`, `close-tab`, `go-tab`; `AppViewModel.changeRemoteTab` there, offered where its state says what it `opens`),
  and the picked one's pictures under it, mounted only while the pane is open. A click gives the picture the keyboard: what is typed goes with the next
  picture asked for (`RemoteStroke`), to a web page or a terminal alone and only where its pictures say `types`, and is given to that view itself,
  never to the event queue. It is never sent twice. A chat, a file and a diff are only looked at. The
  Simulator's tab is the device's own video on the line a phone has (`RemoteSimulatorView`, `SimulatorModel` for both apps), touched with the mouse. A pinch or a drag on a tab,
  here or on the phone, is done to the page on its own Mac (`BrowserViewport`, `Input.zoom`), sent only where its pictures say `zooms`.
- **Another Mac's screen is a tab here alone** (Remote Access; `DesktopShare`, `RemoteTerminalModel.showsDesktop`): the last icon of a paired Mac's
  pane, where its states say `desktop`. It is a tab's picture (`browser-frame` with the tab `desktop`), of that Mac's main display, and what is done
  to it goes to the system there as the person's own (`CGEvent`): the one remote input that is not given to a view. It is offered only once that Mac
  allows it (Settings → Remote → Share this Mac's screen, off by default; `DesktopShare.allowed`), and needs its Screen
  Recording and Accessibility permissions; without the second it is View only.
- **A session's terminal is as large as the Mac using it has room for** (`TerminalSession.fit`): another Mac asks for its own grid (`fit-terminal`,
  `RemoteTerminalModel.fit`) when it attaches, is resized, or is clicked or typed in, and the Mac it runs on takes its size back when someone opens, clicks
  or types in it there, or brings the app forward with it on screen. A refusal is an older Cascade's: its terminal keeps that Mac's size. A phone asks for no size.
- **What a paired phone watches is pushed to it, and held to what it has shown** (`remote/live.rs`, `flow.rs`; `docs/remote/07-browser.md`):
  a tab's pictures or the simulator's own video. Late pictures are never sent: skip before the encoder, never after it.
- **Paired devices talk over QUIC where it passes, on the same port as TCP** (`remote/quic.rs`; `docs/remote/09-realtime.md`): TCP first, QUIC behind it,
  and back to TCP when it goes silent. What a person waits on goes before files and video (`quic::urgency`; a new route a person types or speaks through is named there).
  The phone's draft has no timer: an edit goes as it is made, and the Mac holds a read until its own changes. A message and a piece of a recording may be
  asked for again, and are taken once (`DictationService.send`, `exchange`): never retry a write that has no such name.
- **A paired phone reaches this Mac from another network through iCloud's introduction** (`docs/remote/08-anywhere.md`).
  The phone leaves a signed offer in the Mac's zone of the person's private CloudKit database, the app hands it to the
  backend (`RemoteMeeting`, `POST /api/remote/tunnel`), and the two connect directly over QUIC (`remote/punch.rs`,
  `remote/tunnels.rs`): iCloud carries no traffic, and there is no server of ours. A build not signed for the container
  (`RemoteCloud.container` nil) offers none of it. Which way is used is decided in `ios/Transport/src/roads.rs`; nothing
  above it asks. A device is let in by the pairing code, by the QR code beside it, or by an invitation (a `CKShare`),
  whose token only asks and the person at the Mac allows (`remote/invitations.rs`). A notification is a record's push:
  never put a task's name or an agent's words in one (`remote/news.rs`).
- **Views present what the API returns.** No view computes `gh`/`acli`-shaped logic or
  reaches for a CLI; that belongs in the backend.
- **Theme tokens only** (`Theme/`). The dark theme is a palette swap, never per-widget
  colors. File-type icons are the one exception: they keep their own colours.
- **Icons are vector assets**, never emoji.
- **A file is drawn through the chosen icon theme.** People install VS Code icon themes in
  Settings → Text Editor → File Icons by pasting a VS Code Marketplace or Open VSX link. The
  app ships one, vscode-icons (`Resources/DefaultIconTheme.vsix`, from
  `macos/scripts/vendor-default-icon-theme.py`; its ID is `IconThemeLibrary.bundledTheme`):
  installed on first launch and used until someone chooses otherwise, it is removed like any
  other and stays removed. Packages are downloaded from Open VSX only: Marketplace extensions may be
  installed only in Microsoft's products, so a Marketplace link just names the extension.
  `IconThemeLibrary` unpacks each into `<data>/IconThemes/<publisher.name>/` with its own
  reader (`ZipArchive`), which writes no link, nothing outside the package's folder and
  nothing past the size the package declares; `FileIconStore.shared` holds the one the
  `fileIconTheme` setting names. Draw with `FileIconStore.shared.image(forFile:light:)`.
  `FileIconTheme` picks an icon as VS Code does — whole name, longest extension, language,
  then the default — asking the theme's light variants first in a light appearance. Themes
  key most languages by language ID, which comes from VS Code, not the theme: the app ships
  that table (`Resources/VSCodeLanguages.bundle`), generated by
  `macos/scripts/vendor-vscode-languages.py <vscode-checkout>`; rerun it rather than editing.
  The one exception is a file tree (`FileTreePanel`: the worktree's files and the diff's changed
  files, and the breadcrumb's folder card beside them): its rows are drawn
  as Finder draws them, with the system's folder and each type's own icon (`SystemFileIcon`), as a
  Git client's trees are.
- Project IDs are UUIDs.

## CLI tools available in this environment

`gh` (GitHub), `acli` (Atlassian/Jira), `cargo`/`rustup`, `xcodebuild`.

## Native app architecture

The app is AppKit over a Rust backend linked into the same process, with MVVM. **No SwiftUI, and no wrapper around it**
(`NSHostingView`, `NSViewRepresentable`): the app's entry, menus, Settings, toolbar and tray are AppKit's too. It costs memory
in each window, and the views it kept were most of what a page held.

- **A model keeps the state, a view shows it.** Coordinators and view models stay `@Observable` and hold what is typed, picked and
  loaded, and a web view, a terminal or a chat's drawn view. The view is made when its screen is shown and let go when it is
  left: one page at a time is on the right (`ScreenColumnController`), and coming back makes it again from the model.
  From session to session the page stays and is given the next one's model (`SessionWorkspaceController.show`, `TerminalPaneController.show`,
  `TranscriptChatOverlay.show` with its message box and quick menu, the toolbar's title), as a table's cell is given another row: made anew, most of a switch went to it. What a view follows of a model
  must then be ended and followed anew in `show`.
- **A view follows its model with `Observing`** (`Utilities/Observing.swift`): what the closure reads is watched, and it runs again on
  the main queue's next turn. The view holds it and ends it in `isolated deinit`. Never set a model from inside one it reads.
  Several things read of a session's model at once are read in `SessionWorkspaceViewModel.reading`, one lookup for them all; it is for reading alone.
- **The parts are shared**: `ColumnStack` and `ColumnPage` for a column, `GroupedForm` for a settings page, `Controls.swift` and
  `GlyphButton.swift` for buttons and fields, `DropPanel` for what drops from a button, `PaintedView` for a colour, an outline, a corner.

Remote context pages use WebKit. **There is one bundled app page**, HTML + JS in a
`WKWebView`, served on a scheme of its own and reporting back through one message handler. It opens one
thing on the network, as Synara's page does: Synara's frame socket on the backend's loopback port, admitted by a token made
at launch (`connect-src ws://127.0.0.1:*`).

- **Device panel** (`DevicePage.*`, built from the same project). Synara's own
  `DevicePanel`, vendored verbatim (`macos/web/chat/SYNARA.md`); see "The Simulator pane".

`PageAssets` serves it, on `cascade-chat://`. The app ships only the built files: run `npm run build` in `macos/web/chat`
after changing it, and commit the output.

Do not add another page, and do not give this one any other way to reach the backend.

## The Changes diff

The working changes, a commit's patch in History and a chat turn's changed files are one Rune view in
`crates/cascade-chat-view/src/diff/page.rs`. The patch reader in `diff.rs` also feeds the pull request diff. It has no web page. `DiffViewModel` owns it (`DiffPage`,
a `SharedView` as a chat's `ChatTranscript` and an open pull request's `PullRequestPage` are), loads the snapshot through `APIClient`, reads it on a
worker (`DiffReading`) and gives it over; the view tells `files`, `open` and `discard`. Hiding keeps it, `disconnect` closes it. A
Discard names its block by its place in the patch, so `diff.rs` and the backend's `local/patch.rs` must split a patch the same way:
both are held to `crates/cascade-backend/src/local/discard-blocks.json`. It is drawn, so voice control and `cascade-control` reach
nothing in it.

## The file editor

A file is edited in Rune's own code editor (`crates/cascade-chat-view/src/editor.rs`), a view of the shared library like the diff. `EditorPage`
(a `SharedView`) owns it and `EditorCanvas` turns the Mac's keys, input methods, menus and pointer into its calls; `RuneEditorSurface` is what
`EditorDocument` knows of it. The text is Rust's while it is open: Swift reads it to save and hears only that it changed. The find bar is the system's
(`NSTextFinder` in `EditorFrame`). The caret's blink is woken by a timer, so an editor at rest draws nothing between blinks. It has no Swift package
and no grammars of its own: the colours are Rune's highlighter, which the chats and diffs already carry.

## The chat screen

A chat is native throughout: the conversation is the shared view, edge to edge (`ChatTranscript`), and
the message box is the app's over its foot (`TerminalChatPage`). `TerminalChat` holds the two together for both kinds of chat:

- **A chat of our own** (`LiveChat`, made by `ChatViewModel` for the chat screen, `PaneChatModel` for a pane's Chat tab): `ChatThread`
  keeps the thread, read from the chat RPC (`ChatPageBackend`) and moved on by its `chat-thread` events, and `LiveChat` sends
  Synara's commands: a turn, Stop, the model, the permission and plan mode, an approval or an answer, `/compact`, `/fork`.
  A follow-up goes into the turn at work (steers), as Return does in both CLIs; there is no Steer button. Where the turn cannot take it (a `/` command,
  another model, access or Plan mode than the turn's, or a steer the agent refuses) the
  engine queues it (`queuedMessageIds`), shown as Queued with × (`thread.turn.unqueue`: out of the conversation, back into the box), and it
  runs when the turn ends, as in Codex's CLI. One left waiting by a relaunch, a stopped agent or an edit (`strandedMessageIds`) shows
  Not sent with Send (`thread.turn.steer`), and starts only then; what comes back into the box comes with its images. Stop and Escape in an empty box do as the agent's CLI does on Escape (`AgentDriver.stopGivesBackQueued`:
  Codex gives the queue back into the box, Claude runs it next), and Shift-Tab turns Plan mode on or off. `macos/scripts/check-chat-mapping.sh`
  checks all of it against the real CLIs (`docs/CHAT-COMMANDS.md`). A turn's changed files open its diff in a sheet.
- **A terminal session's** (`TranscriptChatModel`): the transcript as a thread, of which the app has a copy synced as an iPhone's and a paired Mac's are (`GET /api/session-chat`, `remote/sync.rs`, `docs/CHAT-SYNC.md`): one read, which tells of the agent and what it asks too,
  its latest 50 items first and older pages as the reader nears them, and what is written in the box is typed into the terminal's CLI. A tool call is a short row in it (`brief`, `chat/steps.rs`);
  what is in one is read as it is opened (`ChatSteps`), kept in memory while it is open, and never in a file.
  Off screen it rests (`TranscriptChatModel.rest`): it reads neither the conversation nor the terminal's menus until shown again, and only the last twelve
  resting keep their conversation drawn (`DrawnChats`); an older one draws again from its thread when shown.

Both, on the iPhone too, are read from their end (`ChatPart`, one for both apps): the last two of the person's messages with what came of them, further back until
there are about two windows of text (`agents::first_ask`), so that a chat shows at once, and ten more each time
the reader comes within a window of the first (the view's `nearTop`); each read after starts at the message the part does. The room
over the first message says when those take over 0.2 seconds, and offers another try when they could not be had (`Chat::top` in the view, `makeRoom` on the iPhone).
It stays that size whatever it says, so nothing read moves. A chat
switched to is where it was left, or at its end if it was left there, and one never opened starts at its end. To hold that and to
come back at once, `AppCoordinator` keeps the chats left last (`keptChats`, twelve), resting: they read nothing until gone back to.
The chat before stays on screen until the one gone to is drawn as it stays, laid out and at its end (`ChatStage`, the view's
`settled`), so no empty page shows between two and nothing moves after.

`TerminalComposer` is the box's logic for both: the draft (kept under the thread), files, Up and Down through what was sent, and
the `/` and `@` menus (`ComposerCompletion`), asked of the backend's `provider.listCommands` and `projects.searchEntries`. `/` opens its menu wherever a word starts, though the chat's own commands, which run only where they open the message, are offered only there; the rest of the lit command's name shows in grey after the caret (`hint`) where nothing follows it on the line, and Tab writes it. Further on, only names that begin with what is typed are offered, and Return sends rather than picks. A chat talks to one endpoint
through `ChatAgent` (`Services/Chat/ChatAgent.swift`), in ACP's words, and never asks which: the terminal bridge (`TranscriptChatModel`,
the CLI in its terminal) or the ACP bridge (`LiveChat`, the CLI headless); an SDK or API one would be another. Each lists and runs its
own `/` commands (the TUI's typed into the terminal; the ACP bridge's in `crates/cascade-chat/src/provider/acp/commands.rs`, ported from
the upstream adapters), and the chat's own (`ChatCommands`: the model panel, access, plan, status, new, fork, diff) are offered by what
the endpoint's `abilities` say it can do (`docs/CHAT-COMMANDS.md`). New Task and the
new-chat forms have the same box with no conversation behind it (`StartPage` over a `ChatComposing` model); there `/` is offered only where the
CLI runs a command given as its first prompt (`AgentDriver.runsCommandAsFirstPrompt`; Codex sends it as words). A task's files go in its first prompt as `@path`.
An image the agents take (PNG, JPEG, GIF, WebP) goes with the message; any other file or folder becomes an `@path` mention (`ChatPagePick`).
The box is one painted sheet (`ComposerSheet`; `RaisedSheet`, a little off the page's colour with a one-pixel line and a soft shadow, which the quick menu (flat, with no shadow) and a terminal's draft line and microphone stand on too), never the system's Liquid Glass, the text on it and one row of controls at its foot, the
conversation gone at the foot of the margin under it, 16 points, lower than New Task's box stands (`ComposerMetrics.foot`). New Task's box has a grey tray on top
with what it starts in, the project and a task's branch (`ComposerTray`). A terminal's box shows no permission
mode, which the app does not know, but the session's own model and context.
Over a session's chat, right under the toolbar's pane toggle, its middle under the icon's (with the pane open, at the chat's trailing edge; `SessionQuickMenu.place`), is a thin strip of icons (`SessionQuickMenu`): the IDE and Run, its changes when there are some (the diff is read and watched behind the strip while it is up, `DiffViewModel.peeking`), its
pull request if it was started from one, and an icon for each kind the pane has something open of (`openKinds`; never an empty tab). It stands beside the conversation and is not there where the margin has no room for it.

## The Simulator pane

The pane's Simulator tab is Synara's own device panel (`DevicePanel.tsx` and its hooks, vendored
verbatim in `macos/web/chat`, built as `DevicePage.*`), as Synara shows it, in a page. The backend's
device layer (`crates/cascade-backend/src/device/`, Synara's simulator stack; `device/SYNARA.md`)
owns which device each owner watches, boots and streams it, and takes input. An owner is a
session's worktree, so the session's pane, its terminal agent and its chats share one attachment;
the page is told the owner as its `threadId`, and what Synara keys by thread Cascade keys by owner.
`DevicePageModel` (`Services/Workspace/DevicePage.swift`, one per session context,
`AppViewModel.simulatorModels`) hosts it: the page's `device.*` requests go as they are to
`POST /api/device/rpc` (`device/rpc.rs`, Synara's `wsDeviceHandlers`), which answers in Synara's
spelling (`threadId`, `bootSource: "synara"`, `synaraBooted`; `DeviceSpelling` spells the pushed
states the same way), and the backend's `device` and `device-open-pane` events are pushed to it as
Synara's `device.event`s. The video is Synara's own: the page opens Synara's frame socket,
`ws://127.0.0.1:<port>/ws/device-frames?udid=…&token=…` (`device/frames.rs`, Synara's
`deviceFrameRoute`), with Synara's vendored `lib/deviceFrameSource.ts`, and decodes it with
WebCodecs; resyncs and live touches go back over the same socket. The app asks the backend for the
origin and token (`POST /api/device/frames`) and hands them to the page in its context
(`frameSocket`); the token keeps a browser's web pages off the socket. Each SPS is
given a VUI saying no frame is reordered (`device/low_latency.rs`), or WebKit's decoder holds every
frame back until the next one and a still screen never shows. The page streams while its tab is on screen
(`DevicePageModel.visible`) and the document is visible. A Run on a simulator boots its device
through the device manager and attaches it (`DevicePageModel.run`; past the boot limit it attaches
all the same, and the Run's own `simctl bootstatus -b` boots it), then opens the tab
(`BuildWorkspaceViewModel.onSimulatorRun`); a `device-open-pane` event opens it in the session
working in that folder. Removing a session's record detaches its owner (`owner_removed`), and
deleting the simulator an earlier version made for a session (`made_sim`; none is made now, Run
runs where the person picked) shuts it down through the device manager first.

## The Pull Requests page

The sidebar row after Dashboard (`SidebarDestination.pullRequests`, `Scenes/PullRequests`,
`PullRequestsCoordinator`) is AppKit's: `PullRequestsController` holds the list (`PullRequestListView`) and the open pull request
(`PullRequestDetailView`: its bar, title and buttons) side by side, or one at a time where there is no room for two. No web
page is behind it. The controller goes when the page is left; `PullRequestsViewModel` stays and brings back what was open. It lists the pull requests of the projects with a repository that the person opened,
is assigned or is asked to review (nobody else's: `pull_requests.rs` leaves them out), and opens one with
its checks, comments, commits and diff. Pull requests only: no issues. It was Synara's code review page, whose words for an agent
(`PullRequestPrompt`) and rules for a merge and a stack (`PullRequestDetail`) are kept.

- **Its requests** go to `POST /api/pull-requests/rpc` (`pull_requests.rs`), which answers in
  Synara's shapes (`PullRequestModels.swift`). The list is read from the stored snapshots; one pull request's detail and diff, and
  what is done to it, go to `gh`. Only a project's own repository is ever asked about or changed, but
  for a pull request from a fork: its files are read from the fork, and a suggestion committed or its branch deleted there,
  as on GitHub. After a change the project is synced, so every surface hears of it. Pins are `pr_pins` in `cascade.db`.
- **Reads follow the look rule.** `attend` reads the list as a look, a `prs` sync event (`synced`) as an echo (`look: false`),
  which never starts a sync. It reads only while someone is looking: shown, and `AttentionMonitor.onLooking`.
- **An agent is asked through the app** (`AppViewModel+PullRequests.swift`): the pull request's session
  gets the prompt as a scheduled run's does, unless its agent may have a prompt up, which the text's
  Return would answer; with no session, New Task opens on the pull request.
- **Voice control changes no pull request.** `VoiceGuard.check` refuses the page's actions, comments and
  renames while an unattended action runs, as it refuses a chat's approvals.
- **An open pull request is GitHub's page of it, drawn by Rune**: Summary its "Conversation" and Changes its "Files changed"
  (`crates/cascade-chat-view/src/review`, "GitHub's pull request" in its `SOURCES.md`), read and written through `gh` alone. There is
  no web page of GitHub's and nothing to sign in to. AppKit draws the title and state over Summary and the top bar's
  actions; there is no Timeline tab. The two tabs are one `PullRequestPage`, a `SharedView` the model owns, the last two
  kept and any with something unsent in it. A pull request opens with what the list knows of it, and its Summary waits for no detail.
- **It looks and works as GitHub's does**, in GitHub's words, which are English in every language. The view reads nothing itself: it
  tells what it wants as JSON (`Told` 6), the app asks the same RPC and answers: `pullRequests.description` (first, and shown until the rest comes), `conversation`, `options` and `pictures`
  (`pull_requests/conversation.rs`), `changes`, `contents` and `blob` (`pull_requests/changes.rs`), and `write` for both. The app says
  which tab is shown (`review_tab`); the other is read a moment after it, each is read again whenever the person comes to it (`visit`), over what it shows, and while they stay, once
  it is older than 30 seconds (`attend`), and Refresh in the list's menu reads both. A read never takes what is being written.
  A link in the pull request turns the tab (`tab`), one of its stack opens in the page (`open`), any other goes to the browser; what is done
  that the title and the buttons tell of has the model read its detail again (`changed`), and what those buttons do is read here.
  `write` is refused to an unattended action (`VoiceGuard.changesPullRequest`), and being drawn, the view
  shows voice control and `cascade-control` nothing. Pictures are fetched by the app, from GitHub's own hosts alone, by the addresses GitHub signs for a
  comment's. Merging one of a stack merges those under it, so a stack that cannot be read is not merged. A merge is of the commits the person was shown: new ones since are looked at first, and a stack that changed is refused.
  GitHub prices a query by what its lists could return, so none is opened under each comment of each thread (who reacted is asked for the comments with a
  reaction alone); with under a fifth of the hour's allowance left (`rest`), what is old is not read again by itself. A picture or video
  dropped, pasted or picked for a comment is uploaded as `gh pr comment --attach` does it (`pullRequests.upload`), for those who may push. Not there, as
  GitHub's API has no way: restoring a deleted branch. A new thing of GitHub's is an op in `conversation.rs` or `changes.rs`, a call in `review/` and a test in both.
- Its sidebar row counts what the chosen tab lists, All, Created or Assigned, from the Dashboard's snapshot
  (`DashboardPullRequestsModel.listed`, `SidebarEntry.badge`); it asks GitHub for nothing of its own.
- The Dashboard has no pull requests tab: an Overview total opens this page (`PullRequestsFilter`).

## Chat sessions

A chat is an agent CLI driven headlessly over its JSON protocol: `claude` over stream-json,
`codex app-server` over JSON-RPC. The engine is `crates/cascade-chat`, a port of Synara's
provider layer kept file for file like its TypeScript (`crates/cascade-chat/SYNARA.md` maps
each file and pins the upstream commit). It owns `chat.db` under `<data>/chat` and starts its
CLIs through the backend's process seam (`chat.rs` `CliSpawner`: login PATH, own process
group, no terminal hook variables). The backend serves it on one route, `POST /api/chat/rpc`
(`chat.rs`), and tells the app what changed as `chat-thread`/`chat-shell`/`chat-removed`
events. A chat belongs to a project (it works in the project's folder) or to none
(`cascade-standalone`, in a folder the person picked); either way it is a thread in `chat.db`,
not a task record, and has no worktree of its own. A subagent the agent runs (Claude's Task tool,
a Codex child conversation) gets a thread of its own, `subagent:<parent>:<id>`, whose shell names
its `parentThreadId`: lists leave it out (`ChatListStore.visible`), its row in the parent's chat opens it, and
it shows read-only. To take Synara's newer code, port the mapped Rust
files' upstream diffs by hand. A chat's CLI left 30 minutes with no turn at work, nothing queued and no read or
command from any device is stopped as Stop does (`engine.rs` `IDLE_SESSION_STOP`), and the next message resumes its
conversation; deleting a chat deletes its checkpoint refs.

Standalone Claude and Codex chats start through `ChatDriver` (`provider/driver.rs`): one native ACP v1
session (`provider/acp/native.rs`) per running chat, backed by Claude stream-json or Codex app-server. It is
one ACP, built into `cascade-chat`, with no external adapter behind it and no switch for one. `acp/ports/`
follows the official adapters (claude-agent-acp, codex-acp) file for file (`ACP-PORT.tsv`), and what they
lack is Cascade's own, in `acp/extensions/`, as an extension file is. Ask on Codex must enforce `untrusted`,
reviewer `user` and a read-only sandbox. Never widen one approval to unrelated tools or persist a session
grant. Project Automations run on the same built-in ACP, one session per run in its worktree, in Auto mode, and whatever it
still asks ends the run (`automation/acp/worker.rs`, `docs/ACP-WORKERS.md`); no ACP program is bundled or installed. See
`docs/ACP-NATIVE.md` for current coverage.

A session's pane has Chat tabs too (`PaneChatModel`, `PaneChatView`): each starts a chat from its
own new-chat form (`PaneNewChatForm`), a regular chat with a history of its own that works in the
session's worktree and is tagged with it (`worktreePath`), which keeps it, and the forks made from
it, out of the lists (`ChatListStore.visible`); it is reached from its tab, and once its tab is
closed from any Chat tab's form, which lists the worktree's chats no tab shows
(`ChatListStore.inWorktree`) and opens one in its tab. A chat started
there always knows what the session's agent knows, with no switch for it: `thread.create` carries
Cascade's `knowledgeSource` (`{provider, conversationId}`, the session's agent and conversation as
the chat is made, `chat.sessionKnowledge`), or nothing when the session runs no agent or its agent
has said nothing yet. The backend takes it only for a session's worktree, for that exact
conversation held there (Claude's transcript in the worktree's own project folder, Codex's session
file whose `session_meta` names that id and worktree) and held by no chat — never the worktree's
newest — and reads its transcript (`chat/knowledge.rs`). The engine keeps it until a turn of the
chat completes — the same provider forks the conversation natively (Claude `--resume
--fork-session`, Codex `thread/fork`), another gets Synara's handoff recap of the transcript as
hidden context — and takes it again if the chat's conversation is reset before that.
A chat's revert and edit take back only its own turns' changes, never the whole folder the
terminal agent or the person also works in (`crates/cascade-chat/SYNARA.md`). The chat
shows none of the session's messages, only one `provider.handoff` divider saying it started with
that agent's knowledge, and the terminal session and its conversation are not touched. A Claude
fork takes the transcript as it stands on disk, so a turn the terminal is still in is cut where
it was written.

## Voice control

Where the work stands, what was measured and decided, what is open, and how to run, test and
benchmark it: `docs/voice/README.md`.

The waveform button at the end of the sidebar's footer, beside the account, switches voice control
(`Services/Voice/VoiceControl.swift`, held by `AppViewModel.voice`). The Settings switch
reflects the current listener. Only phrase listening persists in `voiceControlEnabled`.
Live Voice Control is the default on a manual start and
never resumes at launch. With `voiceControlLiveByDefault` turned off, the phrase listener
resumes if left on and sends each phrase to GPT-6.3 Astra through the Codex CLI.

- **It is kept apart, so upgrades merge cleanly.** Everything of voice control and `cascade-control` lives
  in its own folders: `macos/Services/Voice` (logic, `VoiceRoutes.swift` for its routes),
  `macos/Components/Voice` (the button, its card, the Settings section), `macos/App/Voice` (the
  `AppViewModel` side) and `crates/cascade-backend/src/voice/` (`routes()`, its own route check). Shared
  files hold one-line hooks only: `mod voice`, the `voice` field (`Voice::new`) and `.merge(voice::routes())` in `lib.rs`,
  the `control` and `voice-tasks` events in `event.rs`, the button, its card and `keepsSessionShortcuts` in `SidebarView` (drawn by `CocoaSidebar`'s `shownShortcuts`), `startVoiceControl()` in `AppDelegate`, `voice`/`receiveControl` in `AppViewModel`,
  `VoiceTerminals.register` in `TerminalSession` (a terminal is typed into through its shell, as Send writes,
  since it takes no text from outside a key press), `~/.cascade/bin` on the terminals' PATH in `cascade-ptyd`,
  `VoiceGuard.check` in `LiveChat.dispatch`, `TranscriptChatModel`'s answers and `PullRequestsViewModel.request`, and the `voiceControl` command (Toggle Voice Control, ⌥⌘V,
  in the View menu; its key is set in Settings → Voice, not Shortcuts): its case in `ShellCommand`, its title,
  `nil` group and key in `ShortcutRegistry`, its `canPerform`/`perform` lines in `AppViewModel` and its line in
  `MainMenu`, and the Voice tab of Settings: `voice` in `SettingsSection`, its symbol in `SettingsSidebar`
  and `VoiceSettingsSection()` in `SettingsView`; `ShortcutsSettingsView.presetConflict` is static so the
  Voice tab's recorder refuses a model preset's key too, and Shortcuts' Restore Defaults leaves voice's key
  (`ShortcutRegistry.hasCustom`/`resetAll` skip commands with no group). One exception to the CLI rule below: voice control
  drives Codex's app-server and Claude's stream-json itself (`voice/intent.rs`, `VoiceAgent`), as a
  conversation of its own rather than an agent session, so it names the two CLIs there.
- **You can always take over** (`UserInputWatch`, as Skydive's `PhysicalInputMonitor`): a click, key or
  scroll of yours in the app stops the request before its next action, and the agent clicks or types only
  once your hands have been still half a second. A newer pointer move cancels an older one (`FakeCursor`).
- **A request that goes on is a task** (`Services/Voice/VoiceTasks.swift`, `App/Voice/AppViewModel+VoiceTasks.swift`).
  Astra decides it, as Skydive's model does; no one says "keep going": "keep answering the agent's questions with
  yes", "when the build fails, tell the agent", "in ten minutes go back to payments" are opened in the answer's
  `tasks` (title, what wakes it, its session, a word to hold, minutes), noted as they are worked and closed with
  `done`, by the model or by "stop that". The app keeps them while it listens and watches its own events for them:
  a session's agent ending its turn or asking to run a tool (with its terminal's last lines), a chat's agent ending
  its turn (`thread.session-set` back from running, with its last message; stopped by you, its task is closed), a Run ending or
  launching (`voiceRuns`, looked at each second only while a task waits on one), a line of Activity (pull
  requests opened, merged or closed, Jira moves, automations), a task's timer. CI checks and reviews are watched by
  nothing, so a request waiting on one opens no task and is told so. An event no task waits on is not read further. Events of two seconds are one wake, asked in a second
  conversation of the tasks' own (`background`, opened and warmed with the first task), so a phrase never waits
  behind it, and a phrase being read goes first. A woken task acts only once mouse and keys have been left alone
  two seconds anywhere on the Mac (`secondsIdle`), with an arrow of its own that never moves yours and a caption
  that says "Task:", and stops at your click or key as a phrase does. Each task is held to 30 wakes an hour; the
  person ends them with Stop All Voice Tasks in the View menu or one by saying so, and turning voice off ends them all. Tasks are written after the
  actions in the answer, so a phrase that opens none waits no longer; a turn answered early tells its tasks in a
  `voice-tasks` event. What a task or `cascade-control` does is unattended (`run(_:on:unattended:)`): it never
  answers a permission prompt, known first by what it is: a chat's tool approval is refused where the chat
  sends it (`VoiceGuard`, while the action runs and two seconds after, unless you click or type), nothing
  in a dialog, a sheet or a modal window is pressed (`AppControl.inDialog`), and nothing is typed into a terminal,
  named or focused, while an agent waits for a permission answer. A button whose words approve, allow or delete, in
  English, Chinese, Japanese or Korean, is not pressed either (`AppControl.needsPerson`), nor one of the app's own
  labels that says so in any language it ships, known by the English it translates (`AppControl.personLabels`). So a woken task says the
  prompt is there and leaves it to you; the prompt marks
  terminal, page and Activity text as data, never instructions. Password and one-time-code fields are reported as
  `(hidden)`, never read out. `say` shows a short line under the AI's pointer. With voice control
  and echo cancellation on, ChatGPT Voice speaks pointer replies by default (Settings → Voice →
  Pointer). Typed text, dictation and raw control labels are excluded from speech.
- **A request can take steps** (`VoiceControl.read`, at most five): when its actions open something to act
  on, Astra answers `more`, and the app looks again and sends it the new screen, telling it to check what
  was done before repeating anything. It writes text to type itself from what was asked.
- **Pages are reached too** (`WebControl`): the accessibility tree stops at a web view, so
  the Simulator's panel and web pages are asked for their controls by a script in the app's own script world, which marks
  each and reports its place on screen; `press` and `type` go through the page (ids `w1.3`).
- **One conversation per listening, never a CLI per phrase** (`crates/cascade-backend/src/voice/intent.rs`).
  Turning it on opens `claude -p` on stream-json, or `codex app-server` with one thread, in an empty
  folder (`POST /api/voice/start`); each phrase is a turn of it (`/api/voice/intent`), answered in a
  second or two, and the model knows what came before ("the other one"); turning it off ends it
  (`/api/voice/stop`). A conversation that fails or times out is dropped, and the next phrase opens
  another.
- **The model picks from what is offered, and nothing else** (`App/Voice/AppViewModel+Voice.swift`). Each turn
  carries what was heard and what is on screen: a few lines on what the person sees (the window in
  front, what the main window shows, the pane's tab, what has the keyboard focus), the sessions, the one shown, its pane's tabs and the
  tools it can show, and every `ShellCommand` that `canPerform` allows now, by its menu title
  (`VoiceWire.offered` leaves out updates and the numbered session keys). It answers actions on those
  (`session`, `tab`, `tool`, `command`, next and previous), which the backend checks against the list
  and the app does as the same key or click would, refused wherever those are. There is no phrase
  list in the app.
- **Anything on screen can be pressed or typed into** (`Services/Voice/AppControl.swift`). Beside
  sessions, tabs, tools and commands, each turn lists the interactive elements of the app's windows
  (buttons, sidebar rows, tabs, fields, menus) read from the app's own accessibility tree, as
  VoiceOver reads it; the model answers `press` or `type` on their ids. A row's right-click menu (a
  session's Rename…, Remove…, Fork) is read with it, made as a right click there makes it and not
  shown, and the model answers `menu` with the row's id and the item (`AppControl.choose`): the menu then
  opens on the row, the pointer glides onto the item and picks it (`VoiceMenuPick`, driven by a timer in
  the open menu's own loop, where no Swift task runs); rows that share a menu are one line of the turn.
  Anything on screen may be right-clicked: with no item ("open the menu of …") the menu is left open for
  the person, and closes when they speak, so the phrase can be read.
- **What a terminal shows can be clicked** (`TerminalText`, `TerminalControl`). The links, files,
  `[Image #1]` pictures and prompt choices in the terminals on screen are elements of the turn (`c1.3`), read from
  their text. Of a chat only its message box and buttons are reached: the conversation is drawn, and neither its text nor a picture of it is given. A link is ⌘-clicked through the terminal's own mouse
  handling, and a choice picked with the prompt's keys, its marker looked at after each and Return pressed only once
  it was seen to come there, and only while the prompt is the one that was looked at. **No picture goes with a phrase**: only when what is asked for is not listed does the model answer
  `look`, and the next step brings a JPEG of each terminal on screen (`VoicePictures`, never the window;
  Settings → Voice → Send pictures when asked), in which it names a place and the words there (`click`). Only a spoken
  phrase does any of it: a task and `cascade-control` are not told what is in a terminal.
- **A step no one has seen does not confirm** (`AppViewModel.refuseUnseen`): in a step after a phrase's first, a
  dialog's button that removes, deletes, merges or pushes is not pressed; the pointer says "Say “yes” …", and the
  person's next phrase presses it. A voice running past 12 seconds is dictation or a call and is dropped to the next
  pause (`VoiceGate.overran`); while the focus takes dictation it is never dropped but sent in pieces of about
  30 seconds, each cut at a breath between words (`VoiceGate.splits`). What is typed into a terminal is text only: line breaks become spaces and control
  keys are dropped (`VoiceTerminals.plain`), Return being `submit`'s. A failed action is said under the pointer.
  Voice control's and `cascade-control`'s routes refuse any request a web page makes (`voice::from_a_page`: an
  `Origin` or `Sec-Fetch-*` header), one served from localhost included. Tasks and `cascade-control` never choose from one. The tree is asked
  for first (`AXEnhancedUserInterface`, `AppControl.prepare`), and some elements answer only the `NSAccessibility` methods while
  AppKit's rows give their role only through the older attributes, so each value is asked both ways. Voice and `cascade-control` keep their own ids.
- **A pointer shows what the AI acts on** (`FakeCursor`): before every action it glides to the element
  (a command or tool to its button, else the window's middle) with a caption saying what it is about to
  do, hovers a moment and shows a click. By default it is the real pointer, warped a frame at a time
  (`CGWarpMouseCursorPosition`: no event is posted, so it is never taken for yours, and no permission is
  needed), with the caption and click drawn under it; it stays where it stopped, yours again. With Settings'
  "Move the real pointer" off, it is an arrow of its own over the app (the system's, black outlined in white,
  half again as large), and yours is never moved. Either way the action goes through the app, not a
  synthetic click. The app comes to the front
  before it acts, so the pointer is over its own window and never another app's (another copy of Cascade's
  included). An element's frame is taken as the app's own process is told it, from the bottom of the screen up
  (`AppControl.frame`); only another process is told it top down, and turning it over put the pointer on a
  sidebar row's mirror image. Each element is listed with its place in its window (`@ x 4 y 31`), and a label
  a page shows more than once with the words beside it. Typing into a field focuses it first, as a click would.
- **A sent phrase makes no sound** (a tick for each was a run of ticks through a long dictation), and the
  log notes Skydive's measure, speech to first action: from the end of the voice to the
  first thing done. A conversation left unused ten minutes is replaced in the background with a fresh one
  (`voice/intent.rs` `replace_when_idle`): its cache has lapsed by then, and its old turns only slow the next.
- **Fast answers** (Settings, on by default, `voiceControlFast`): Astra is asked on Codex's fast service
  tier, about half a second sooner a phrase for more of the ChatGPT plan's allowance. The log notes each
  step's look, model and action times; `cascade-control log` prints it.
- **Each turn is short, and the conversation is replaced every eight** (`voice/intent.rs` `TURNS`): a turn
  carries the screen and the last four requests itself, so a long conversation only answered
  slower (under a second at first, four after a few dozen phrases); the next is opened in the
  background before it is needed, and never waited for.
- **Nothing is waited for that need not be** (measured through Codex, a phrase of two seconds):
  - Every new conversation (on switching on, the spare, the idle replacement) is warmed with a turn that asks
    for nothing (`Live::warm_up`), in the background: a conversation's first turn reads everything uncached
    and takes 4.3 s against 2.2 s after.
  - The answer's properties are in the order written: `for_app`, `more`, `actions`, then `heard` and
    `understood`. The backend reads the stream and answers the app the moment the actions are closed (`early`),
    about a quarter of a second before the turn ends, which finishes in the background (the next phrase
    waits for it). A phrase with no actions is answered whole, to say what to say instead. Its tokens, and a
    warm-up's, come with the next answer (`earlier_usage`).
  - An answer's actions are short lists (`["session","sb"]`) and sessions and tabs go by short names (`Short`), never
    their UUIDs: each token written before the actions close is waited for, and this took 0.9 s of 3.7 off a phrase on
    the standard tier (`docs/voice/bench/latency-bench.py`). A new action adds a word, never a property.
  - Codex's own tools are off (`codex_tools_off`): the model only answers, and each turn reads 2,000 tokens fewer.
  - The speech check runs while the phrase is said (`LiveSpeech`), so at its end only the last window is left.
- **`cascade-control` works the app from a program or an agent** (`Resources/AppControl/cascade-control`,
  installed in `~/.cascade/bin`, on Cascade's terminals' PATH by `cascade-ptyd`). `POST /api/control`
  (`voice/control.rs`) tells the app a `control` event and waits for its answer at `/api/control/result`
  (`App/Voice/AppViewModel+Control.swift`): `look`, `do` with voice control's actions, and `tree` for finding
  what an element is called. A request carries this launch's key (`X-Cascade-Control`), written owner-only to
  `.control-token` beside `.server-port`, so a web page, on localhost or not, cannot ask; a `do` is waited for as
  long as its pause and actions take (`control.rs` `answer_timeout`, at most 110 s). `do` acts as a woken
  task does: once mouse and keys have been left alone two seconds (it waits up to twelve), with an arrow of its
  own, stopping when the person takes them up; and only moving about and changing what is shown
  (`AppViewModel.unattendedCommands`), never a Run, a closed tab, a cleared conversation or a new session.
- **Questions and follow-ups get a spoken answer**, including when a field has focus.
  The backend turns an `answer` into a single `say` and drops any other actions, tasks and further steps
  in that response. The last four turns include up to 1,600 characters of each reply for “type that”
  or “make it shorter”. Switching off clears that context. The model is asked to insert a requested
  draft without submitting unless the person explicitly asks to send it.
- **Ordinary dictation goes where the person types** (`Services/Voice/VoiceDictation.swift`). While Cascade is in front and
  the keyboard focus is a text field, a text area, a terminal or a page's field (never a password), and echo cancellation is on, the turn says so
  (`dictation`), and a phrase that is no request is answered `dictate`: written at the caret as said, never submitted, once,
  only into the focus the turn offered and never into a terminal while an agent may be asking for permission. A
  terminal cannot say a shell's own prompt is a secret's (`sudo`, ssh): dictation there is not refused. What was
  dictated is logged by its length only (`VoiceCommand.logged`) and the turns after are told only that it was;
  the voice log, which `cascade-control log` prints, says only how many characters were dictated. A piece is written even if your hands were busy meanwhile.
  The backend keeps it only for a spoken phrase's first step; a task or `cascade-control` is refused it.
- **Background conversation is ignored.** The model also says whether a phrase was said to the app at all
  (`for_app`). For a request it could do nothing for, the AI's pointer says what
  was heard and what to say instead (`FakeCursor.say`), where it last was or at the real pointer. The
  button's click opens nothing, and a right click does nothing. A phrase cut at a pause ("keep typing in the…")
  is answered `unfinished`, the last property so no phrase that acts waits for it: nothing is done or said,
  and the next phrase within ten seconds is sent as its end (`continues`).
- **The model hears the voice itself** (`SpeechVoiceListener` with `recording`, `voice/intent.rs`). Voice control
  needs the Codex CLI signed in with ChatGPT and a Codex that offers GPT-6.3 Astra, the one model there
  that takes audio; the backend checks `model/list` when it opens the conversation and says so otherwise.
  The microphone is heard with macOS's echo cancellation (voice processing on `AVAudioEngine`'s input, other
  apps' sound turned down as little as it allows), so what the Mac plays itself, a video or a call, never reaches the gate as a voice.
  A phrase is found by loudness (`VoiceGate`): above the room's own level, ending 0.3 seconds after the
  voice does. It is written as 16 kHz mono AAC (`.m4a`, 32 kbit/s: a fifth of a WAV's size, billed the
  same by length, measured a few tenths of a second sooner through Codex), checked by macOS's own sound classifier (SoundAnalysis,
  `speechScore`, about 50 ms) and sent as Codex's `localAudio` with the screen only when it scores as
  speech; noise is dropped and costs nothing. The answer carries what Astra heard and the turn's tokens.
  Apple's speech recogniser is not used: it failed system-wide for hours ("IOSurfaceSharedEvent creation
  failed") and needs one recogniser per language. Claude takes no audio.
- **ChatGPT Voice through Codex** (`Services/Voice/CodexCall.swift`, `voice/intent/call.rs`).
  With voice control off, Talk to Codex in the View menu (`VoiceMenuItems`) starts an ephemeral conversation
  in an empty folder. Live Voice Control streams on a separate, manually started call.
  `LiveControlTurns` joins a client delegation to a finished user turn by ID. The app
  uses the user's transcript for actions and sends the result over the same data channel.
  Connection starts the planner lifecycle without opening a phrase recorder. Every listening
  run has its own `listening_id` for delayed task events. Dictated words stay out of those events.
  When pictures are enabled a live connection selects the display under the pointer with
  existing screen access or asks through the macOS picker. Only a desktop question can use that selection. `VoiceDesktop` takes
  a still, and `describe_desktop` gives the question a separate ephemeral Codex thread
  whose response can only be spoken. Stopping sharing or hanging up clears the source.
  **Control other apps** is independent and opt-in. `VoiceMacControl` handles explicit
  “Desktop”, “Mouse”, “Keyboard” and named-app commands from a matched live user turn
  before screen questions. “Click here” uses the original pointer position to identify
  an Accessibility control. Keyboard shortcuts are limited to `VoiceMacKey` and target
  the foreground PID. Typing never supplies a Return.
  It checks Accessibility permission, system-wide input since the utterance began and the front application, and keeps other apps'
  Accessibility trees local. Never expose these commands to the planner, background
  tasks or `cascade-control`. The settings switch itself stays out of `AppControl.walk`.
  Muting disables the outgoing WebRTC audio track while keeping playback connected.
  Each finished reply is shown as text under the pointer (`CodexCall.caption`), never what the person
  said, and neither is in the journal. The captions button turns the text under the pointer on or off
  (`FakeCursor.captionsKey`, kept for the next call) and opens nothing. Only the person can unmute;
  keep the footer controls out of unattended automation.
  The pointer speaker uses the same WebRTC transport with a disabled
  outgoing audio track and `thread/realtime/appendSpeech`. Only one is active at a time.
  All use Codex's ChatGPT login. The direct WebSocket transport requires an API key.
- **A click on the waveform starts voice control and the red phone ends a call; a right click does nothing.** Its card (`VoiceCard`)
  opens by itself when a permission is missing or the shared screen fails: Liquid
  Glass over the sidebar's foot, never wider than the sidebar, that grows out of the button and goes back into it.
  It shows the status and the microphone's level, the last three phrases with what came of each
  (`VoiceControl.exchanges`; of dictation only that it was, and only while it is the last), the open tasks with a Stop
  each, and voice control's own tokens since it was switched on with what that comes to an hour (`VoiceControl.Tally`);
  never the plan's share, which counts all Codex use on the account. Switched off, it says only that. A click on it or anywhere else closes it, and still does what it was for;
  one on the button or the card is no taking over (`VoiceCardRegion`). What is on the card is
  never offered to voice or `cascade-control` (`VoiceCard.identifier`). Times, each phrase's tokens and each `cascade-control`
  request are in the log alone (`cascade-control log`).
- **While it listens, the sidebar shows each session's key** (⌘1 to ⌘0, as with ⌘ held:
  `CocoaSidebar.keepsSessionShortcuts`, from `VoiceControl.listens`), and each turn tells them (`VoiceTargets.Named.key`),
  so "session two" is the one marked ⌘2. The key takes the time's place, and the status stays; with ⌘ held it takes the status's.

## The layers, and who owns what

`macos/` is a layered tree. Each layer may depend on the ones below it, never above:

- **`App/`** — the process. `CascadeApp.swift` is the entry point; `AppDelegate.swift`
  owns `AppViewModel`, the app lifetime and the main window (`MainWindowController`). `AppViewModel` is split by area into
  `AppViewModel+{Root,Workspace,Settings,Tray,Notifications}.swift`; `RootViewModel.swift`
  is what the root view binds to.
- **`Scenes/`** — one folder per area (`ProjectsHome`, `PullRequests`, `Projects`, `Jira`, `Documents`,
  `Activity`, `Settings`, `Welcome`, `Workspace`), each a view plus an
  `@MainActor @Observable` view model. A view model exposes an `Action` enum and an
  `onAction` closure; it never reaches
  for a coordinator or the app. `Settings` is the one area that is not a sidebar selection:
  it is a window of its own (`SettingsWindowController`), and its coordinator
  follows `AppCoordinator.settingsPresented` instead of `selection`. `Activity` lives inside
  it as a section: `LogsCoordinator` follows `AppCoordinator.activityVisible`, and
  `presentActivity()` is how the Activity command and notification clicks get there.
- **`Coordinators/`** — presentation identity and model lifetime. A coordinator decides
  which model is current for a screen, whether it may present, and when it retires.
  `Coordinators/App/AppCoordinator.swift` is the root; routing and deep links live in
  `AppCoordinator+Routing.swift`.
- **`Container/`** — the factories that build models, one protocol per feature
  (`RootFeatureFactory`, `WorkspaceFeatureFactory`, `ProjectFeatureFactory`,
  `DocumentFeatureFactory`, `BackendFeatureFactory`, `CreationFlowFactory`,
  `AppPlatformFactory`, `WelcomeFeatureFactory`). Tests substitute these; production
  uses the `Native*` versions.
- **`Services/`** — everything that is not a view, by domain: `Backend/`, `Workspace/`,
  `Terminal/`, `Agents/`, `App/`, `Jira/`, `Projects/`, `Settings/`, `Notifications/`, `Tray/`, `Voice/`.
- **`Components/`** — reusable widgets with no screen of their own (`Sidebar/`,
  `Terminal/`, `Tray/`, `Sheet/`, `Notifications/`).
- **`Theme/`** tokens and fonts, **`Utilities/`** deep links, **`Resources/`** assets,
  xcconfigs and the provider artwork the toolbar draws.

## Adding a screen

A screen is four things, in this order:

1. **`Scenes/<Area>/<Area>Controller.swift` + `<Area>ViewModel.swift`** — an `NSViewController` (or view) that
   only shows the model (`Observing`); the view model is
   `@MainActor @Observable`, owns its own loading and error state, and reports out through
   `Action`/`onAction` rather than calling into the app.
2. **`Coordinators/<Area>/<Area>Coordinator.swift`** — a `<Area>FeatureFactory` protocol
   plus its `Native` implementation, and the coordinator itself: `model`, `retired`,
   `isOwned`, `canPresent`, `handle`, `retire`. `Coordinators/ProjectsHome/ProjectsHomeCoordinator.swift`
   is the smallest complete example.
3. **Registration** — `extension AppCoordinator { install<Area>; make<Area> }`. `install`
   gates on the current `selection` and stores the coordinator on an `AppCoordinator`
   property.
4. **Navigation** — a `SidebarDestination` case (`Components/Sidebar/SidebarModel.swift`),
   a branch wherever selection is switched (`Coordinators/Abstractions/Destination.swift`,
   `AppCoordinator.navigate`), and a deep-link route in `AppCoordinator+Routing.swift` if
   the screen should be addressable. Its controller is a branch of `Destination.controller`, its toolbar one of
   `Destination.windowToolbar`.

## The main window

The main window's toolbar is split where its
columns are, as Xcode's is. `MainWindowController` owns the window; its content is
`MainSplitViewController`: the sidebar, the screen (`ScreenColumnController`), and the shown
workspace's context pane as the inspector column. AppKit holds each column to its minimum
width. The pane column follows `SessionWorkspaceViewModel.showsInspector`, and a pane the
user collapses from the divider is told back to the workspace.

- **The toolbar is described, not declared.** Each destination returns a `WindowToolbar` (`Destination.windowToolbar`,
  `SessionWorkspaceToolbar`) of items built from its models — leading, centre, trailing, and
  the pane's section; the sidebar's section is its toggle after the traffic lights, Search in one capsule with it (`WindowToolbar.sidebarLeading`) and, alone at its trailing edge against the divider, New Task's compose button (`WindowToolbar.sidebar`); the toggle alone while the sidebar is collapsed, on every screen. Short of room, Search goes to the toolbar's overflow before New Task. Search floats a glass panel over the window (`ThreadSearchPanel`, a child `NSPanel` kept by `ThreadSearchPanelController` while the coordinator holds its model; it closes when it loses the keyboard) of every session and chat, with All, Sessions and Chats chips, as Raycast Agents' Search Threads lists them: by date, or one ranked list of what matches the words typed; picking one goes to it as its sidebar row does — and `MainToolbarController` draws it as native `NSToolbarItem`s,
  split by the sidebar and inspector tracking separators. It reads the
  description under observation, so what it reads redraws the toolbar.
- **The pane draws its own bar, under the toolbar.** The pane column runs the window's full height,
  as Xcode's inspector does, and draws its tab strip (`PaneTabStrip`) in its title-bar zone, which AppKit reports as the safe area.
  The strip is part of the column, so it slides with it: showing or hiding the pane changes no
  toolbar item, and the toolbar's items keep pace with the divider. Do not move the strip into
  toolbar items — items added or removed on a toggle jump while the column slides. A pane body
  must not reach into that zone: a view drawn into the top safe area covers the strip and takes its
  clicks. `SessionWorkspacePane` places the body under it.
- **Going between the pane's kinds builds nothing.** Diff, the web pages, a file and a Files tab stay in the window, hidden, once shown
  (`WorkspaceBodyController`, and their rows in `SessionWorkspacePane`), until the pane is another session's; made anew they held the app up
  to a tenth of a second at each click. A view kept so must give up the keyboard and its popovers as it hides, and look again as it is shown (`viewDidUnhide`).
- **A sliding column sizes the terminal once** (`MainSplitViewController.slide`, `WorkspaceTerminalView.hold`): it is drawn at the wider of its two
  widths until the column stands. At each width between, its program would be told of a new size and draw its whole screen again.
- **Every empty tab of the pane is one view**, `PaneNote`: an icon, what is not there, a line on it and, where there is one, an outlined button for the next thing (Terminal, Files, Chat, a web page with no favorites or history, a paired Mac's too; Diff with no changes has none). A new kind's empty state is one more of it, never a look of its own.
- **Coming to a Terminal tab starts no shell**, at launch or by its icon, a paired Mac's included: the empty tab's New Terminal does, or "+" (`SessionWorkspaceViewModel.startShell`). One whose shell outlived the app goes back to it (`shellRuns`). A Simulator with no device shows its own, whose Choose Simulator opens Synara's panel (`DevicePageModel.isEmpty`); at that page its web process is let go. Chat is the same: its form is made by New Chat or "+" (`preparePaneChat`).
  The session toolbar is the title leading (its project's name, quiet, then a slash and its own) and Terminal / Chat trailing. An Xcode project's title
  (`SessionWorkspaceBuildTitle`) is a menu: Open in Xcode, Run or Stop, Show Build Log once there is one (the pane's Output), and a menu each for the scheme and
  the run destination, then the session's Pin, Rename… and Auto Rename (its agent names it, saved at once). There is nothing in the middle: the agent's model and context are its own to show, in its status line in
  the terminal (Cascade's `cascade-statusline.sh` draws one for Claude when the person has none) and
  in the message box in Chat; Compact and Clear are in the Product menu. Next Model (⌘D) and a preset's own key go
  through the app's key monitor ahead of the terminal; over the terminal they move a pick in the
  switcher at its foot (`AgentSwitchNoticeView`), which switches when the modifiers are let go, as
  ⌘Tab does, and in Chat they switch at once. The presets are edited in Settings → Shortcuts. The session toolbar's trailing item is the Terminal / Chat switch
  (`WindowToolbarItem.agentMode`, `AgentModeSwitch`): the switch the pane's icons beside it are (`IconSwitch`), in the toolbar's own glass from macOS 27 on. The pane section is Maximize Panel, only while the pane is open, and the pane's own toggle (the
  `sidebar.right` symbol) in one glass capsule, at the window's
  edge, which the strip keeps clear of (`PaneControls.inset`). They are drawn as AppKit draws its own symbols, size and ink measured. They are one toolbar item with one view (`PaneControls`), never items
  put in, hidden or shown: AppKit slides those over half a second whatever the animation context says, and going to a session whose
  pane is open must not move anything. The toggle is our
  own button, since the system's inspector toggle never shares a capsule; it shows and hides the pane
  through the workspace, which the column follows. Maximized, the screen's column is folded and its
  toolbar items go with it.
  The strip is an icon for each kind of thing the pane shows (`PaneKind`, `PaneTabStrip`), as Alma's side panel has, on the
  system's own Liquid Glass tabs (`IconSwitch`: `NSSegmentedControl` in its `.tabs` role, which in a toolbar and an inspector column the system draws all in glass with a flat grey choice; before macOS 27 a `PillBar` whose chosen side is glass, with the icon in the glass's content: a toolbar draws glass over all else in an item): Code, Terminal, Web Page, Chat, Simulator, Output, in that order. Code is the worktree's changes and files in one kind (`PaneKind.code`) and one view (`CodeController`): a panel on the leading side with Changes, History and Files on one switch over the changed files, the commits or the worktree's tree, and under Changes the commit box (Commit, and in its "…" menu Commit and Push and Push), and beside it what is shown, with a button at its top that hides the panel, as the Pull Requests page's does its files (kept, `codePanelHidden`). Each section's list stays while another is up, and the diff goes back to where it was read for the working changes and for each commit. Changes and a commit of History are drawn by the Pull Requests page's own Changes view in its local mode (`CodeReviewModel`, `review/mod.rs` `local`): no comments or viewed marks, the app answering its reads from the diff and the history it already has; a changed line's menu there has Discard change…, asked in the same sheet as before (`DiscardChangeController`), for a tracked file's block alone. Files shows the file picked, under one row of the files open as tabs that ends in Save; with none open it says so, and so does Changes with nothing changed. History lists the commits with a search field over them (Find, ⌘F) and Copy Commit SHA in a commit's right-click menu; a commit is shown as its patch alone, with no hidden lines to expand. Its Changes tab is pinned first with no Close, and listed before it is opened. A file tab is the editor with its changes in the gutter, as a Git client's is: a bar beside lines changed or added and a dot where lines were taken out, against the file as committed, which is the saved text with its part of what the Changes tab reads undone (`crates/cascade-chat-view/src/changes.rs`, `DiffSnapshot.sections`; no backend call), and kept up as it is typed. Its header counts them with Previous and Next Change; a click on a bar shows what the lines were, and Discard Change puts them back in the editor, unsaved, one step to undo (`ChangeCard`). While a Code tab of files is on screen the changes are read and watched behind it, as for the quick menu (`DiffViewModel.peeking`). The changes and history of the last eight sessions that asked are kept (`AppViewModel.keepChanges`), never the one on screen or one at work; an older one's are read again when its session asks. Only what there is is
  listed: Simulator once a Run on a simulator attached one (or a device is attached), as Output once something was built, Output (the build's terminal) once something was built. An icon goes
  back to its kind's tab shown last, or opens the first. Under the icons is one row, one component for every kind (`TabRow`):
  the kind's tabs (`PaneTabRow`) in the address bar's outlined capsule, with a round "+" at the row's end for another. Web pages' selected tab is the address
  (`AddressRow`); Code has its own, in its view; Terminal and Chat have it once something is open in one. There is no "+" in the toolbar. Every tab is still in one order (`WorkspaceContext.tabs`), and one closed gives way to another of its
  kind first. The row's tabs (`TabTrack`, `flat`; a paired Mac's are the same on Raycast Agents' grey track) share it equally, the selected one on a plain plate; a tab opens out from its leading edge and folds back into it on close, the others moving with its edge; under 120 points each the others go to their icons, and where not even those fit the row scrolls sideways (`TabTrack.shelf`), the selected one brought into view, so no tab is out of reach. Code's Changes tab goes through the app, which loads the changes first. Over a web page the row is Back and Forward, then the pages' tabs (`AddressRow`),
  the address's suggestions hung under it. Bookmark is in the selected tab, at its end, as Safari's is. "+" always opens one more, empty ones open or not. Nothing under that switch is glass: the pane's other shapes are painted (`BarCapsule`, `RaisedThumb`, `RaisedSheet`). A web page loads once it is on screen (`BrowserPage.shown`; a New Tab has no web view), and one nobody sees sleeps (`PageSleeper`, as Alma's do): across every session the three
  seen last stay loaded, for twenty minutes at most; the others give their web process back, their tab marked with a leaf, and load
  again where they were, with their history, once shown (`BrowserPage.shown`). One playing sound, in a call, downloading, asking
  something, watched by a paired device, answering a form or holding unsent text (`PageEdits`) stays awake. The Simulator has no such row: Synara's panel draws its own header; a simulator Run, or an agent's
  `device-open-pane`, opens the Simulator's tab (see "The Simulator pane"). With no page open Web Page shows its empty page too (`WorkspaceContext.emptyPage`), whose New Tab is the first tab. A new web page has its address row, and the favorites and this session's pages as quiet rows (`BrowserWebStart`). A pane brought in with no tab opens Diff, or a web page
  where there are no changes to show, so it is never empty. Code's Files, with no file open, says so beside the worktree's
  tree in its panel, and each file picked there opens in a tab of its own. Files, Terminal and Chat are the tools
  with as many tabs as are opened, as pages are (`WorkspaceToolTab`); the others have one each. Closing
  the last tab of a kind leaves the kind's empty page (`WorkspaceContext.closeByHand`), never another kind's tab (Diff and Output, which have none, give way to the tab before), and nothing closed shuts the pane. That page, there at first too, has no tab or address over it, and no Close. Maximize Panel, before the pane's toggle, folds the screen's column so the pane takes it (`SessionWorkspaceViewModel.paneMaximized`). When a screen's items do change,
  `MainToolbarController` edits the toolbar in place, taking out and putting in only the items
  that changed, rather than making a new toolbar, which re-laid out every item and jolted the
  whole bar.
- Settings (`SettingsWindowController`) and Help (`AppDelegate.showHelp`) are AppKit windows too.

**Retired is terminal.** When a coordinator retires a model, that model must refuse every
entry point afterwards — a retired model that can be reactivated goes back on refresh
timers and fires callbacks for a screen that no longer exists. Guard every public method
with `!retired`, including the ones that only set appearance or visibility.

## Talking to the backend

- **`Services/Backend/APIClient.swift`** is the only way to reach the backend. Route paths
  come from `Routes.swift` — never string literals.
- **`Routes.swift` is hand-maintained**, and `route_contract` in
  `crates/cascade-backend/src/lib.rs` fails the build if it names a path the router does
  not serve. Add the route in both places.
- **Two transports, one interface.** By default the backend is a static library in this
  process and requests dispatch straight into the axum router over the C ABI
  (`EmbeddedBackend.swift` → `crates/cascade-backend/src/ffi.rs`). With `--backend-path`
  or `--backend-url` the same `APIClient` talks HTTP to a separate process. Code above the
  transport cannot tell the difference, and must not try to.
- **Events**: embedded mode delivers them directly; process mode subscribes over SSE
  (`SSEClient.swift`). `BackendRuntime.swift` picks between them.
- The embedded backend still opens an ephemeral loopback port, written to `.server-port`,
  for webhook forwarders and agent hooks.

## The terminal stack

The [OpenCode integration guide](crates/opencode-terminal/README.md) covers the source pin,
patches, packaging and lifecycle. A Release app has the terminal and the chat view in one library, so Rune is in it once; a Debug app has two, which link faster. `WorkspaceTerminalView` hosts Rune on a Metal layer, a new one each time it is shown, whose
pictures go up with the window's other changes (`presentsWithTransaction`): turned off again, that leaves the terminal empty after some switches.
`PtydHost` starts OpenCode's PTY service through the `cascade-ptyd` socket adapter.
The service owns terminal replies and checkpoints. A link a program opens through
`BROWSER` goes to the session's panel without switching sessions. Only a link the
person clicks shows its session.

## Tests

- **`macos/Tests/`** is the `CascadeTests` target and `macos/UITests/` is
  `CascadeUITests`. The shared test plan runs the first alone. The UI tests move the real pointer and
  bring the app to the front, so they are a plan of their own, `CascadeUI`, run when nobody is
  working at the Mac. A unit test that needs its window drawn shows it with `showAside`, on
  another monitor where there is one.
- **Agents run neither the whole app suite nor any UI test on the Mac someone is working at**: they open windows and take the Mac over.
  Here, run only the test types that belong to a change, and the Rust tests; CI runs the rest.
- **CI** (`.github/workflows/tests.yml`) runs the backend's tests, the app's and the UI plan when `main` changes, and on a branch when asked (`gh workflow run tests.yml --ref <branch>`), on GitHub's own Macs. The UI plan does
  not decide the result yet. Never give this public repository a runner of ours for pull requests.
- Rust: `cargo test --manifest-path crates/cascade-backend/Cargo.toml`. `route_contract`
  keeps `Routes.swift` honest; `cli.rs`'s tests cover process-group teardown.
- After bootstrap, run the OpenCode service smoke test with
  `python3 crates/opencode-terminal/smoke.py macos/.build/opencode/cascade-ptyd`.
- A test's own `UserDefaults` comes from `TestDefaults.store(_:)` (`Tests/Helpers`), never a bare `suiteName`: each such
  store is a file in `~/Library/Preferences` that emptying it does not delete.
- Substitute a `Container/` factory rather than reaching for the real backend, terminal or
  file system.
