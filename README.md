# Cascade ADE for Mac

**Run Claude Code and Codex side by side, review their changes, and keep track of what needs your attention.**

Cascade is a free, [open-source](LICENSE) Mac app for working across Git
repositories. Start a fix from a GitHub issue or Jira ticket, hand it from
Claude Code to Codex without losing your edits, and review the diff beside the
conversation. Pick up the same session from another Mac, iPhone, or iPad.

[Download for Mac](https://github.com/alexcding/cascade-mac/releases/latest) ·
[Features](#features) · [Connect your tools](#connect-your-tools) · [iPhone and iPad](ios/README.md) ·
[Build from source](#build-from-source) · [Contribute](#contribute)

![Cascade showing an agent conversation about quiet hours beside the Swift diff and regression tests](docs/images/cascade-workspace.png)

*All screenshots show the Mac app with fictional projects and sample data.*

## Features

### Start a task or a chat

Add a Git repository with **New Project** (⌘P), or let Cascade create one in a
new folder. Click **New Task** in the toolbar and choose how to work.

- **Project** gives the task a Git worktree. Choose a base branch, create a branch
  or work on an existing one, and pick Claude Code, Codex, or **Shell only**.
  Describe the change, enter a branch name, or paste a GitHub pull request,
  GitHub issue, or Jira ticket link.
- **Chat** works directly in a project folder or in a scratch folder of its own.
  Use it to explore a codebase or ask a question without creating a branch.

In **Settings → Worktrees**, choose where checkouts live, whether to fetch the
base branch first, and which ignored files to copy. A repository can supply its
own `.worktreeinclude`, and each project can run a setup script after creation.
Removing a session also removes its worktree.

### Work with an agent

- Press **⌘J** to switch between a session’s **Chat** and **Terminal**. Both show
  the same agent. Mention files with `@`, use `/` for commands, attach images, or
  send a follow-up while the agent works. Supported questions and approval prompts
  appear in chat. Open Terminal for anything the CLI needs you to answer there.
- **Switch agents mid-task.** When the agent is idle, right-click the session and
  choose **Continue in Claude** or **Continue in Codex**. The next agent gets a
  recap and the same worktree, including uncommitted changes. Switch back to
  resume the original conversation with an update on what changed.
- **Change models** with **⌘D** to cycle through your presets. You can also
  adjust reasoning effort, compact the conversation, or clear it.
- **Find a conversation** by title, branch, project, or words from a message.
  Hover over **Tasks** to turn on **Two Lines** for message previews or sort by
  **Active First** to keep tasks that are running, waiting for you or just done
  on top, in the order they started. A task moves down only after
  five idle minutes.
- **Close the window and let work continue.** A separate process keeps the
  Ghostty terminals running, even if the app crashes. Quitting Cascade or
  restarting for an update stops them.

### Review and run the code

Open tabs alongside the conversation with **+**. Each session remembers its tabs.

- **Diff** shows working changes and commit history. Preview and discard a single
  change, open a file at the affected line, or commit and push from the session.
- **Files** lets you search the worktree and edit files with syntax highlighting.
  Open another **Terminal** to run tests or a **Chat** to ask about the code.
- **Web Page** keeps a ticket, documentation, or a local preview beside the task.
  Links opened by a background agent stay in that task’s panel.
- **Simulator** lets you interact with an iPhone or iPad simulator. With Xcode
  and an iOS runtime installed, pick a scheme and destination and press **⌘R**
  to build and run. Agents can also drive the simulator and read its logs.

Open the worktree in your preferred editor or Git client, including Xcode,
VS Code, Cursor, Zed, JetBrains IDEs, Fork, and Tower.

### See what needs attention

![Cascade Dashboard with pull request totals, agent usage, and sessions grouped by stage](docs/images/dashboard-sessions.png)

**Dashboard → Overview** shows your open pull requests, reviews and assignments,
failing checks, and assigned tickets. Check Claude Code and Codex usage and spend,
then switch **Sessions** between a list by project and a board grouped by stage.
The menu bar (⇧⌘U) shows active review requests, CI status, and agent usage.
Turn on notifications for new review requests and check **Settings → Activity**
for a history of pull request and Jira updates.

**Pull Requests** brings together PRs you opened, were assigned, or were asked
to review. Filter by **All**, **Created**, or **Assigned**. Open a PR to inspect
checks, commits, comments, and changes, and to comment, review, approve or merge, all through
`gh`. You can also hand review findings and conflicts to an agent.

**Dashboard → Tickets** combines Jira tickets and GitHub issues across projects.
Open a ticket or start a session from it. Enable the sprint board in a project’s
settings to use **Dashboard → Board**, where you can filter by assignee,
reassign tickets, and drag cards between statuses.

![A Jira sprint in Cascade with tickets grouped by status and assigned to team members](docs/images/sprint-board.png)

### Automate recurring work

Open **Automation → New Automation** and pick the kind of work you want to repeat.

- **[Project Automation](docs/ACP-WORKERS.md)** runs an agent in a fresh worktree,
  checks the changes with your test command, and gives the agent up to two tries
  to fix failing tests. Install the agent’s ACP adapter first, then try **Run Now**
  with the schedule off. Open **Runs** to inspect the test results and branch.
- **Scheduled Automation** starts a terminal session on a schedule, for example
  to prepare a daily report.
- **Event Automation** responds to pull request or Jira events. Filter by branch,
  label, CI result, or ticket status. For example, when a PR merges into a release
  branch, move its linked tickets and set a Fix Version. Dry-run the pipeline on
  a sample event before enabling it.

### Continue from another device

Click your account at the bottom of the sidebar to see agent usage, open
Settings, or choose **Get the mobile app**. If you're signed out, click the gear.

On the host Mac, open **Settings → Remote**, enable **Allow other Macs to connect**,
and choose **Show Code**. On the same network, enter the code in **Settings → Remote**
on another Mac or **Pair a Mac** in the [iPhone and iPad app](ios/README.md).
You can revoke each device’s access separately on the host. A sleeping Mac can’t be
reached, so turn on **Prevent this Mac from sleeping** there if you’ll be away.

Send a follow-up to a running agent or open its terminal to answer a prompt.
On mobile, long-press a task to switch agents, fork it, or rename it.
Standalone chats are read-only on mobile. Chat drafts in agent sessions sync
between devices. Terminal drafts stay private unless you choose to share a line.

Choose **Tabs** on Mac or **••• → Tabs** on mobile to see the task’s open panels.
You can interact with web pages using the host Mac’s sign-in, so pair only
devices you trust. Files, diffs, chats, terminals, and Simulator panels are
view-only when streamed through Tabs.

### Dictate a draft or talk to Codex

**Dictation.** End any live call and turn off sidebar Voice Control first.
Click the microphone in Chat, New Task, or Terminal and edit the live preview.
Choose **Stop** to review your draft or **Send** to submit it. In Terminal,
**Send** runs the command, so review it first. A paired iPhone or iPad can
also stream dictation to the Mac.

The Mac sends each phrase, as you pause, to GPT-6.3 Astra for transcription
through your Codex CLI, so you can mix languages. Cancel removes the text, but
phrases already spoken have been sent. This uses your ChatGPT plan. Dictation sends no screenshots or session context.

**Live Voice Control.** Click the sidebar waveform to start a call with Codex.
Ask a question, switch tasks, or discuss a draft and say “type that here”.
Replies are also shown as text under the pointer. Use the captions button to turn
that text on or off, the microphone to mute, and the red phone to hang up.
**View → Talk to Codex** starts a voice chat that does nothing in the app. All
modes use the Codex CLI’s ChatGPT sign-in.

- With pictures enabled, a screen question sends Codex a fresh still. Cascade
  selects the display under the pointer if it has permission. Otherwise macOS
  asks you to pick a window or display. Stop sharing with the screen button.
- To control other apps, enable **Settings → Voice → Control other apps** and
  grant Accessibility access. Commands like “Desktop, type hello” target the
  frontmost app, even when you’re sharing a different window.
- Turn off **Live Voice Control** in **Settings → Voice** for phrase-by-phrase
  listening. Astra receives each phrase with screen context. **Send pictures
  when asked** controls whether it can also receive images of terminals and chats.

### Customize your workspace

Choose light or dark mode, set your default agent, and remap commands in
**Settings → Shortcuts**. Terminal and editor fonts are independent. Install
file icon themes in **Settings → Text Editor → File Icons**, or enable uBlock
Origin Lite in **Settings → Browser**.

## Install

Download the latest `Cascade-X.Y.Z.dmg` from
[Releases](https://github.com/alexcding/cascade-mac/releases/latest), open it, and drag
Cascade to Applications. It needs an **Apple Silicon Mac** with **macOS 26 or later**.
The app is signed and notarized, and installs its own updates.

### Connect your tools

The setup assistant checks your tools on first launch. Run it again from
**Settings → Integrations** to connect more tools or install agent hooks for
turn status and in-chat prompts.

| Tool | What it adds |
| --- | --- |
| [GitHub CLI (`gh`)](https://cli.github.com) | Pull requests, review requests, and CI status. Sign in with `gh auth login`. |
| Claude Code or Codex | Agent sessions using your installed CLI and its existing account. Choose **Shell only** to work without an agent. |
| [Atlassian CLI (`acli`)](https://developer.atlassian.com/cloud/acli/guides/install-macos/) | Jira tickets and status transitions. Sign in with `acli jira auth login`. |
| Jira API token | Sprint board columns and Fix Version automation. Add it in **Settings → Integrations**. |
| [`gh-webhook`](https://github.com/cli/gh-webhook) | Forwards pull request events for repositories you administer. Without it, Cascade refreshes when you look and polls for active automations. |
| [`ccusage`](https://github.com/ryoppippi/ccusage) | The AI spend figures. Cascade runs it through `bunx` or `npx` if it isn't installed. |

**Codex permissions.** By default, Cascade starts and resumes Codex terminal
sessions with `--yolo`, which skips approval prompts and disables the Codex
sandbox. To use your Codex configuration, turn off **Never ask for permission**
in **Settings → Integrations → Codex permissions** before starting a session.
Standalone Codex chats still ask for approval.

Cascade runs on your Mac without a separate account or hosted server. It stores
its databases in `~/Library/Application Support/Cascade`. Connected tools use
their own accounts and services. See [data recovery](docs/DATA-RECOVERY.md)
for backups and restores.

## Build from source

1. Use an **Apple Silicon Mac**. Building the current source needs **Xcode 26 or
   later** for the macOS 26 SDK; the app itself runs on macOS 26 or later.
2. Clone the repository and open the Xcode project:

   ```bash
   git clone https://github.com/alexcding/cascade-mac.git
   cd cascade-mac
   open macos/Cascade.xcodeproj
   ```

3. Select **Cascade → My Mac** and press **⌘R**.

The build prepares the Rust backend and terminal helper, downloads the pinned
Ghostty runtime, and installs Rust through rustup if Cargo is missing. The first
build needs network access and takes longer; later builds are incremental. If you
already have Rust installed, the backend needs **Rust 1.88 or later**. Bootstrap
output is saved to `macos/.build/bootstrap.log`.

Cascade is a SwiftUI and AppKit app with a Rust backend linked into the same process.
The backend refreshes GitHub and Jira in the background into local SQLite, so screens
read a snapshot instantly. A separate Rust daemon owns the shells, and WebKit hosts
the browser, chat, diff, Simulator, and Pull Requests views. [AGENTS.md](AGENTS.md) walks through the architecture.

## Contribute

Cascade is built around real development work, and you don't need to know Swift or
Rust, or write code at all, to help.

- **Try one real task** and tell us where setup, navigation, or the agent workflow
  felt confusing.
- **Report a bug.** [Open an issue](https://github.com/alexcding/cascade-mac/issues/new)
  with steps to reproduce, expected and actual behavior, your macOS and Xcode
  versions, and relevant logs or screenshots. Remove credentials and private project
  details.
- **Improve a small piece.** Setup documentation, keyboard navigation, accessibility,
  error messages, and regression tests are good places to start.
- **Bring a workflow.** Show how you use agents, worktrees, or Jira, and the friction
  you'd like Cascade to remove. Open an issue before a large change so we can agree on
  the approach.
- **Help people find it.** Star the repository, share it with a teammate, or post a
  walkthrough of a task you finished with Cascade.

### Sending a pull request

Fork the repository, create a branch, and read [AGENTS.md](AGENTS.md) before making
changes. Keep the pull request focused, explain the problem and the resulting
behavior, and include screenshots for UI changes. Say how you verified it and which
checks you couldn't run.

After the first Xcode build has prepared the native dependencies, run the checks
that cover your change:

```bash
# Rust backend
cargo test --manifest-path crates/cascade-backend/Cargo.toml

# Terminal daemon and snapshots
cargo test --manifest-path crates/cascade-ptyd/Cargo.toml --features terminal-snapshots

# Native app unit tests
xcodebuild test -project macos/Cascade.xcodeproj -scheme Cascade \
  -derivedDataPath macos/.build/xcode -only-testing:CascadeTests
```

Swift Testing can report success after running zero tests when filtered by a single
function name. Use the target-level command above and check the executed test count.

For deeper work, see the [native app guide](macos/README.md),
[terminal snapshot protocol](crates/cascade-ptyd/SNAPSHOTS.md), and
[Ghostty patch guide](macos/patches/ghostty/README.md). Direct-distribution packaging
is documented in the [packaging guide](macos/README.md#direct-distribution-packaging).

## License and acknowledgments

Cascade is free and open source under the [MIT License](LICENSE): anyone can use,
modify, and share it, including commercially.

Cascade builds on [Ghostty](https://github.com/ghostty-org/ghostty),
[GhosttyTerminal](https://github.com/alexcding/ghostty-terminal-spm),
[CodeEditSourceEditor](https://github.com/CodeEditApp/CodeEditSourceEditor),
[Sparkle](https://github.com/sparkle-project/Sparkle),
[SFSymbolsPickerForSwiftUI](https://github.com/alessiorubicini/SFSymbolsPickerForSwiftUI), and
[SFSafeSymbols](https://github.com/SFSafeSymbols/SFSafeSymbols), alongside the CLI tools that
connect it to your work. Third-party dependencies retain their own licenses.
