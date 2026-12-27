<p align="center">
  <img src="docs/images/cascade-icon.png" width="96" height="96" alt="">
</p>

<h1 align="center">Cascade ADE</h1>

<p align="center">
  <strong>A native, CLI-first agentic development environment for macOS and iOS</strong><br>
  Run Claude Code and Codex in parallel on your Mac. Review diffs and guide either agent from your iPhone or iPad.
</p>

<p align="center">
  <strong><a href="https://github.com/alexcding/cascade-mac/releases/latest">Download for Mac</a></strong> ·
  <strong><a href="https://testflight.apple.com/join/439fh7Tj">iPhone &amp; iPad on TestFlight</a></strong> ·
  <a href="#try-your-first-task">Quick start</a> ·
  <a href="#build-from-source">Build from source</a> ·
  <a href="#contribute">Contribute</a><br>
  macOS 26+ on Apple Silicon · iOS 26+ · <a href="LICENSE">Free and open source (MIT)</a>
</p>

![Cascade showing a quiet-hours bug fix, the agent conversation, and the Swift diff with regression tests](docs/images/cascade-workspace.png)

## Features

- ⌘ **One live session, two views.** Cascade launches your installed `claude` or `codex` CLI in a Ghostty terminal. Press **⌘J** to switch between the native chat and the live terminal without restarting the agent.
- ⚡ **High-performance native rendering.** Both apps use [GPUI and Metal](crates/cascade-chat-view/SOURCES.md) to render chats. Long chats show the latest messages first. On Mac, Cascade draws only the visible lines of a diff.
- 📱 **[Control tasks from your iPhone or iPad](#mobile-remote-control).** Send a follow-up, stop an agent, or test an app in your Mac’s Simulator with a tap or swipe.
- 🌿 **Work on several branches at once.** Each project task gets its own Git worktree and terminal, so you can switch tasks without stashing changes.
- 🔄 **Switch agents mid-task.** Let Claude Code write a fix and Codex check it. The next agent gets a recap and the same files, including uncommitted edits.
- 🔍 **Review the diff beside the chat.** Edit files, run tests, and push commits. Leave inline comments, approve changes, or merge a GitHub pull request.
- 🔔 **See what needs your attention.** Jump between tasks with **⌘1–⌘9**, spot failing CI checks, and check review requests and agent usage from the Mac menu bar.
- ⚙️ **[Automate recurring work](#automation).** Run an agent against your test suite or move linked Jira tickets when a pull request merges.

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

## Mobile remote control

Your agents keep running on your Mac. With the
[iPhone and iPad app](https://testflight.apple.com/join/439fh7Tj), you can
work across several paired Macs from one sidebar.

1. On the Mac, open **Settings → Remote**, enable **Allow other Macs to connect**, and click **Show Code**.
2. On the same network, tap **Pair a Mac → Scan QR Code** on your phone or tablet. To pair another Mac, enter the six-digit code in its **Settings → Remote**.
3. Open a task to send a follow-up, dictate a message, or attach a photo or file. Your draft syncs with the Mac. Use the tabs button beside **•••** to see the task’s open tabs.

| From your phone or tablet | What you can do |
| --- | --- |
| Agent tasks | Start a task or stop an agent mid-reply. Long-press a task to fork it or switch agents. |
| Model picker | Check usage and context size. Change the model or reasoning effort when the agent is idle. |
| Web tabs | Tap, scroll, and pinch to zoom a page using the Mac’s sign-in. |
| Simulator | Tap and swipe with one finger to test an app running in the Mac’s iOS Simulator. |
| Files and diffs | View the Mac’s open tabs, including unsaved edits. |

Answer agent questions and approvals on the Mac. Standalone chats are read-only
on mobile. Pair only trusted devices and keep the host Mac awake. You can revoke
access for each device in **Settings → Remote**.

See the [mobile guide](ios/README.md#connect) for more controls. On iCloud-enabled
builds, [Connect from anywhere](docs/remote/08-anywhere.md) lets your devices
find each other across networks and connect directly. Turn on **Settings → Notifications** on mobile for alerts when an agent finishes or needs input.

## Explore the workspace

| Dashboard | Sprint board |
| :---: | :---: |
| [![Dashboard with pull requests, agent usage, and tasks by stage](docs/images/dashboard-sessions.png)](docs/images/dashboard-sessions.png) | [![Jira sprint board with tickets grouped by status and assignee](docs/images/sprint-board.png)](docs/images/sprint-board.png) |
| Spot failing checks and see what each agent is working on. | Filter by assignee and drag Jira tickets between statuses. |

*Screenshots use fictional projects and sample data. Click a preview to enlarge it.*

<details>
<summary><strong>Chat, terminals, and worktrees</strong></summary>

- Start a project task from a prompt, branch, GitHub issue, pull request, or Jira ticket. Choose **New Task → Chat** to work directly in a project or scratch folder without creating a branch.
- Mention files with `@`, use `/` for commands, attach images, and cycle through model presets with **⌘D**. Search past conversations by message, title, project, or branch.
- Sort **Tasks** by **Active First** to keep running tasks, questions, and unread replies at the top. Closing the window keeps terminals running. Quitting Cascade or restarting for an update stops them.
- In **Settings → Worktrees**, choose where worktrees live, whether to fetch first, and which ignored files to copy. Repositories can provide a `.worktreeinclude` file and projects can run a setup script.

</details>

<details>
<summary><strong>Editor, browser, and Xcode</strong></summary>

Open **+** beside a task to browse files, inspect commit history in **Diff**,
start another terminal, or preview a local site in **Web Page**. Each task
remembers its tabs. You can also open the worktree in your preferred IDE or Git client.
Customize fonts, file icons, and keyboard shortcuts in **Settings**.

For Xcode projects, choose a scheme and destination in the task title and
press **⌘R** to build and run. With an iOS runtime installed, you or your agent
can interact with the app in the **Simulator** tab.

</details>

<details>
<summary><strong>Pull requests, GitHub issues, and Jira</strong></summary>

**Pull Requests** brings together PRs you opened, were assigned, or were asked
to review. Inspect checks, comments, and changes, or hand review feedback to
an agent. Press **⇧⌘U** for review requests and usage in the menu bar.

**Dashboard → Tickets** combines GitHub issues and Jira tickets. Start a task
from a ticket or enable the sprint board in project settings to manage a sprint
in **Dashboard → Board**.

</details>

<details>
<summary><strong>Dictation and voice control</strong></summary>

Use the microphone to dictate a draft in one or more languages. As you pause,
your Mac sends each phrase to Codex for transcription using your ChatGPT plan.
Cancel removes the text, but the phrases have already been sent. In Terminal,
**Send** runs the command. To hear a reply aloud, click the speaker below it.

Click the sidebar waveform to talk to Codex and switch tasks by voice.
Live calls stream microphone audio until muted or disconnected. Review screen
sharing and control of other apps in **Settings → Voice**.
[Voice controls and permissions](docs/voice/CONTROL-COVERAGE.md)

</details>

### Automation

Choose **Automation → New Automation**. For a first run, leave the schedule off.

- **[Project Automation](docs/ACP-WORKERS.md)** runs an agent in a fresh worktree and checks its edits with your test command. The agent gets up to two chances to fix failing tests. Choose **Run Now**, then inspect the results in **Runs**.
- **Scheduled Automation** starts a terminal session on a schedule, such as a daily report.
- **Event Automation** reacts to GitHub or Jira events. For example, when a PR merges into a release branch, move its linked tickets and set a Fix Version. Dry-run the rule on a sample event before enabling it.

## Connect your tools

Interactive project tasks run directly through the
[Claude Code CLI](https://code.claude.com/docs/en/cli-reference) or
[Codex CLI](https://developers.openai.com/codex/cli/), with your existing sign-in
and no agent SDK required. The CLI manages the conversation, slash commands,
and session history. Project Automation uses [Agent Client Protocol (ACP) adapters](docs/ACP-WORKERS.md#set-up-an-adapter).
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

Both apps use SwiftUI and share a native chat view built with Rust and GPUI.
The Mac app also uses AppKit and runs the Rust backend in the app process.
See the [iOS build guide](ios/README.md) to build the companion app.

On an Apple Silicon Mac with macOS 26+ and Xcode 26+, run the following commands.

```bash
git clone https://github.com/alexcding/cascade-mac.git
cd cascade-mac
open macos/Cascade.xcodeproj
```

Select **Cascade → My Mac** and press **⌘R**. The first build needs network
access. It prepares Ghostty, the Rust backend, the terminal helper, and the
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
[Terminal snapshots](crates/cascade-ptyd/SNAPSHOTS.md) · [Packaging](macos/README.md#direct-distribution-packaging)

## License and acknowledgments

Cascade is [MIT licensed](LICENSE). You can use, modify, and share it, including commercially.

Thanks to [Ghostty](https://github.com/ghostty-org/ghostty),
[GhosttyTerminal](https://github.com/alexcding/ghostty-terminal-spm),
[CodeEditSourceEditor](https://github.com/CodeEditApp/CodeEditSourceEditor),
[Sparkle](https://github.com/sparkle-project/Sparkle),
[SFSymbolsPickerForSwiftUI](https://github.com/alessiorubicini/SFSymbolsPickerForSwiftUI),
[SFSafeSymbols](https://github.com/SFSafeSymbols/SFSafeSymbols), and the
[projects behind our shared chat view](crates/cascade-chat-view/SOURCES.md).
Third-party dependencies retain their own licenses.
