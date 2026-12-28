<p align="center">
  <img src="docs/images/cascade-icon.png" width="96" height="96" alt="">
</p>

<h1 align="center">Cascade ADE</h1>

<p align="center">
  <strong>A native, CLI-first agentic development environment for macOS and iOS</strong><br>
  Switch between native chat and an OpenCode terminal in the same Claude Code or Codex session.<br>
  Keep your CLI’s skills and plugins without installing them twice.<br>
  Stream live web previews and control your Mac’s iOS Simulator from your iPhone or iPad.
</p>

<p align="center">
  <strong><a href="https://github.com/alexcding/cascade-mac/releases/latest">Download for Mac</a></strong> ·
  <strong><a href="https://testflight.apple.com/join/439fh7Tj">iPhone &amp; iPad on TestFlight</a></strong> ·
  <a href="#try-your-first-task">Quick start</a> ·
  <a href="#work-remotely-from-iphone-or-ipad">Remote setup</a> ·
  <a href="#build-from-source">Build from source</a> ·
  <a href="#contribute">Contribute</a><br>
  macOS 26+ on Apple Silicon · iOS 26+ · <a href="LICENSE">Free and open source (MIT)</a>
</p>

| Native Chat | OpenCode Terminal |
| :---: | :---: |
| [![Cascade Chat showing a quiet-hours fix and a table of test cases beside the Swift diff](docs/images/cascade-workspace.png)](docs/images/cascade-workspace.png) | [![Cascade’s terminal showing the same task with CLI output and test results beside the Swift diff](docs/images/cascade-terminal.png)](docs/images/cascade-terminal.png) |

Press **⌘J** on Mac to switch views without restarting the agent. Click either
screenshot to enlarge it. Both show the same sample task with simulated CLI output.

## Features

- ⚡ **High-performance native chat.** Cascade mirrors the CLI’s conversation in a [Metal-accelerated chat view](crates/cascade-chat-view/SOURCES.md) with Liquid Glass controls. Follow tool calls, read formatted code and tables, and send replies straight to the running agent.
- ⌘ **Built-in OpenCode terminal.** Use the CLI’s own menus and commands, or open another terminal in the same worktree to run tests. Your shells keep running when you close the window.
- 📱 **[Stream live tabs to your phone](#work-remotely-from-iphone-or-ipad).** Open a signed-in web app or a `localhost` preview, then switch to Simulator to test the iOS build. One sidebar connects you to multiple Macs.
- 🔄 **Switch agents mid-task.** Hand Claude Code’s work to Codex with a recap and all uncommitted edits. Switch back and Claude resumes its own conversation with an update on what it missed.
- 🌿 **Fork the conversation and the code together.** Try a different fix in a new branch and worktree, starting from the saved conversation and your uncommitted changes. The original task stays intact.
- 🧪 **[Automate test-driven fixes](#automation).** Cascade runs your test command and gives the agent up to two attempts to repair failures. A run with zero tests can’t pass.

## Try your first task

Try a small edit in a separate checkout. You can skip the setup assistant
and connect GitHub, Jira, or an agent later.

1. [Download the latest Mac release](https://github.com/alexcding/cascade-mac/releases/latest), open the `.dmg`, and drag **Cascade** into **Applications**.
2. Launch Cascade and press **⌘P** for **New Project**. Choose **Existing Folder**, select a Git repository you trust, and click **Save**.
3. In **New Task → Project**, leave **New branch** on. Choose **Shell only**, enter `try-cascade` as the branch name, and start the task.
4. Open **+ → Files**, edit a line in a tracked file, and save with **⌘S**. Open **+ → Diff** to see your change. Your original checkout stays as it was.

Removing a task also removes its worktree. Back up any changes you want to keep first.

> [!WARNING]
> **Before using Codex**, check **Settings → Integrations → Codex permissions**.
> Cascade starts and resumes Codex terminal sessions with `--yolo` by default,
> skipping approval prompts and disabling the Codex sandbox. Turn off **Never ask
> for permission** to use your Codex settings. Standalone Codex chats still ask for approval.

**Ready to try an agent?** Start a new task with Claude Code or Codex and try this prompt.

> Add one test for a boundary case the current suite misses. Run it and explain the result.

When the agent is idle, right-click the task and choose **Continue in Claude**
or **Continue in Codex** to get a second opinion.

## Work remotely from iPhone or iPad

Your Mac runs the agents, development server, and Simulator. The
[iPhone and iPad app](https://testflight.apple.com/join/439fh7Tj) streams the
open tabs for the task you select and sends your gestures back to the Mac.

### Pair your devices

1. On your Mac, open **Settings → Remote**, enable **Allow other Macs to connect**, and click **Show Code**.
2. On the same network, tap **Pair a Mac → Scan QR Code** on your iPhone or iPad. Repeat for each Mac you want in the sidebar.
3. Leave Cascade open and keep the Mac awake. To work across networks, enable **[Connect from anywhere](docs/remote/08-anywhere.md)** in **Settings → Remote** on iCloud-enabled builds. iCloud helps the devices find each other, then they connect directly.

Pair only devices you trust. A streamed web page uses your Mac’s signed-in
account. Revoke a device’s access in **Settings → Remote** on the Mac.

### Test a change away from your desk

On your Mac, open a local preview in the task’s **Web Page** tab or run an
iOS app in **Simulator**. On your phone, open that task and tap the tabs
button beside **•••**.

| Open on mobile | What you can do |
| --- | --- |
| Web Page | Test a `localhost` preview without exposing the dev server. Tap, scroll, or pinch to zoom the page running on your Mac. |
| Simulator | Tap and swipe with one finger to reproduce a bug in the running iOS app. |
| Chat | Attach a screenshot or dictate what went wrong. Stop the agent mid-turn, or change models when it’s idle. |
| Files and Diff | Inspect the Mac’s open files and changes, including unsaved edits. These tabs are view-only. |

For example, if a checkout button disappears in landscape, switch back to
**Chat** and ask *“Keep the checkout button visible in landscape. Add a
regression test and tell me when I can try it again.”* Reopen the tab to
check the fix once the updated build is running.

[Live tab streaming](docs/remote/07-browser.md) supports up to 60 fps on Wi-Fi
and uses less data on cellular. Turn on **Settings → Notifications** on
supported mobile builds for alerts when an agent finishes or needs input.

Long-press a task to fork it or switch agents. You can create a new task on
mobile. Use the Mac to restart stopped tasks and answer questions or approval
prompts. Standalone chats are read-only on mobile. See the
[mobile guide](ios/README.md#connect) for details.

To connect from another Mac, enter the six-digit pairing code in its
**Settings → Remote**. Open the task’s side pane to see its remote tabs.

## Explore the workspace

| Dashboard | Sprint board |
| :---: | :---: |
| [![Dashboard with pull requests, agent usage, and tasks by stage](docs/images/dashboard-sessions.png)](docs/images/dashboard-sessions.png) | [![Jira sprint board with tickets grouped by status and assignee](docs/images/sprint-board.png)](docs/images/sprint-board.png) |
| Spot failing checks and see what each agent is working on. | Filter by assignee and drag Jira tickets between statuses. |

*Screenshots use fictional projects and sample data. Click a preview to enlarge it.*

<details>
<summary><strong>Chat, terminals, and worktrees</strong></summary>

- Start a project task from a prompt, branch, GitHub issue, pull request, or Jira ticket. Choose **New Task → Chat** to work directly in a project or scratch folder without creating a branch.
- Open **+ → Chat** beside an agent to get a second opinion. The new chat starts with context from the task and keeps a separate conversation in the same worktree.
- Mention files with `@`, use `/` for commands, attach images, and cycle through model presets with **⌘D**. Search past conversations by message, title, project, or branch.
- Sort **Tasks** by **Active First** to keep running tasks, questions, and unread replies at the top. Closing the window keeps terminals running. Terminals stop when Cascade exits, including after a crash or an update restart.
- In **Settings → Worktrees**, choose where worktrees live, whether to fetch first, and which ignored files to copy. Repositories can provide a `.worktreeinclude` file and projects can run a setup script.

</details>

<details>
<summary><strong>Editor, browser, and Xcode</strong></summary>

Open **+** beside a task to browse files, inspect commit history in **Diff**,
start another terminal, or preview a local site in **Web Page**. Each task
remembers its tabs. Press **⌘1–⌘9** to jump between tasks. You can also open the worktree in your preferred IDE or Git client.
Customize fonts, file icons, and keyboard shortcuts in **Settings**.

For Xcode projects, choose a scheme and destination in the task title and
press **⌘R** to build and run. With an iOS runtime installed, you or your agent
can interact with the app in the **Simulator** tab.

</details>

<details>
<summary><strong>Pull requests, GitHub issues, and Jira</strong></summary>

**Pull Requests** brings together PRs you opened, were assigned, or were asked
to review. Check CI, comment on individual lines, approve changes, or merge
from Cascade. Press **⇧⌘U** for review requests and usage in the menu bar.

**Dashboard → Tickets** combines GitHub issues and Jira tickets. Start a task
from a ticket or enable the sprint board in project settings to manage a sprint
in **Dashboard → Board**.

</details>

<details>
<summary><strong>Dictation and voice control</strong></summary>

Use the microphone to dictate a draft in one or more languages. As you pause,
your Mac sends each phrase to Codex for transcription using your ChatGPT plan.
Cancel removes the text, but the phrases have already been sent. In Terminal,
**Send** runs the command.

Click the sidebar waveform to talk to Codex and switch tasks by voice.
Live calls stream microphone audio until muted or disconnected. Review screen
sharing and control of other apps in **Settings → Voice**.
[Voice controls and permissions](docs/voice/CONTROL-COVERAGE.md)

</details>

### Automation

Choose **Automation → New Automation**. For a first run, leave the schedule off.

- **[Project Automation](docs/ACP-WORKERS.md)** runs an agent in a fresh worktree and checks its edits with your test command. The agent gets up to two chances to fix failing tests. Choose **Run Now**, then inspect the results in **Runs**.
- **Scheduled Automation** starts a terminal session on a schedule, such as a daily report.
- **Event Automation** can retry failed CI jobs once per commit, move a Jira ticket back to **In Progress** when a reviewer requests changes, or set its Fix Version and close it on merge. Dry-run a rule on a sample event before enabling it.

## Connect your tools

For interactive project tasks, Cascade launches the
[Claude Code CLI](https://code.claude.com/docs/en/cli-reference) or
[Codex CLI](https://developers.openai.com/codex/cli/) installed on your Mac.
Chat reads the CLI’s transcript and sends your messages back to that same
process. The CLI manages your sign-in, tools, and session history.

**Keep your CLI setup.** For example, if your team’s review skill is available
in the task’s worktree, ask the agent to use it from Chat. Your CLI decides
which skills and plugins are enabled for that project. See
[Claude Code plugin scopes](https://code.claude.com/docs/en/plugins/install)
and [Codex skill discovery](https://developers.openai.com/codex/skills/).

Interactive tasks need no agent SDK. Project Automation uses
[Agent Client Protocol (ACP) adapters](docs/ACP-WORKERS.md#set-up-an-adapter).
Standalone chats also support ACP.

Open **Settings → Integrations** to check sign-ins, rerun setup, or install
agent hooks for status updates and in-chat prompts.

| Tool | Setup |
| --- | --- |
| Claude Code or Codex | Install and sign in to either CLI. For project automation, Cascade bundles the Codex adapter. [Claude requires a separate adapter](docs/ACP-WORKERS.md#set-up-an-adapter). |
| [GitHub CLI](https://cli.github.com) | Run `gh auth login` for pull requests, issues, and CI status. |
| [Atlassian CLI](https://developer.atlassian.com/cloud/acli/guides/install-macos/) | Run `acli jira auth login` for Jira. Add a Jira API token for board columns and Fix Versions. |
| [GitHub webhooks](https://github.com/cli/gh-webhook) | Forward PR events for repositories you administer. Without forwarding, Cascade refreshes on demand and polls for active automations. |
| [ccusage](https://github.com/ryoppippi/ccusage) | Shows agent spending. Cascade can run it through `bunx` or `npx`. |

Cascade needs no separate account or hosted server. It stores its databases in
`~/Library/Application Support/Cascade`. Connected tools use their own services.
See [data recovery](docs/DATA-RECOVERY.md) for backups and restores.

## Build from source

An experimental [all-Rune Mac client](crates/cascade-rune/README.md) runs the workspace, chat,
diff, editor and pull request review in one Rust window. It has its own data directory and a smaller
feature set. The instructions below build the shipping apps.

The Mac app uses AppKit and the iPhone app SwiftUI. Both share a native chat view built with Rust and Rune, which also draws the Mac’s working changes, commit patches, open pull requests and file editor.
The Mac app runs the Rust backend in the app process.
See the [iOS build guide](ios/README.md) to build the companion app.

On an Apple Silicon Mac with macOS 26+ and Xcode 26+, run the following commands.

```bash
git clone https://github.com/alexcding/cascade-mac.git
cd cascade-mac
open macos/Cascade.xcodeproj
```

Select **Cascade → My Mac** and press **⌘R**. The first build needs network
access. It prepares OpenCode’s Rune terminal, the Rust backend, the terminal helper, and the
shared chat view. The build installs Rust through rustup if Cargo is missing.
The backend needs Rust 1.88+ and the chat view uses its own pinned toolchain.
Check `macos/.build/bootstrap.log` if setup fails.

## Contribute

New to Swift or Rust? Try a task and [tell us where you got stuck](https://github.com/alexcding/cascade-mac/issues/new).
A clearer setup step, a [translation](docs/LOCALIZATION.md), or a regression test
makes a useful first contribution.

- **Reporting a bug?** Include steps, expected and actual behavior, and your macOS and Cascade versions. Remove secrets and private project details from logs and screenshots.
- **Planning a larger change?** [Start a discussion in an issue](https://github.com/alexcding/cascade-mac/issues) so we can agree on the approach.
- **Sending a pull request?** Fork the repo, create a branch, and read the [contributor guide](AGENTS.md). Keep the change focused, describe how you tested it, and include screenshots for UI changes.

[Mac app guide](macos/README.md) · [Test commands](macos/README.md#verify) ·
[Rust backend](docs/BACKEND-ARCHITECTURE.md) · [Mobile app](ios/README.md) ·
[Terminal integration](crates/opencode-terminal/README.md) · [Packaging](macos/README.md#direct-distribution-packaging)

## License and acknowledgments

Cascade is [MIT licensed](LICENSE). You can use, modify, and share it, including commercially.

Thanks to [Ghostty](https://github.com/ghostty-org/ghostty),
[OpenCode](https://github.com/anomalyco/opencode), [Rune](https://github.com/anomalyco/rune),
[Sparkle](https://github.com/sparkle-project/Sparkle),
[WebRTC](https://github.com/stasel/WebRTC), and the
[projects behind our shared chat view](crates/cascade-chat-view/SOURCES.md).
Third-party dependencies retain their own licenses.
