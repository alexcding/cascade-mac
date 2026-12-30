# Project automation

Choose **New Automation → Project Automation** to give an agent a task and verify
its changes with local tests. Each run gets a new worktree and a fresh conversation.
Cascade uses the Agent Client Protocol (ACP) automatically for these runs.

**Scheduled Automation** launches a terminal session and keeps the workspace and
session options of existing schedules. To use the other workflow, create a separate
automation. The schedule switch controls automatic starts. Turning it off also stops an active scheduled run.

## Set up an adapter

The adapter is a separate executable from the interactive CLI. The app brings Codex's own, and uses it before any other. For Claude Code install its adapter on the login PATH, then restart Cascade. These are the versions used for the ACP v1 handshake checks.

| Agent | Adapter command | Installation with npm |
| --- | --- | --- |
| Claude Code | `claude-agent-acp` | `npm install -g @agentclientprotocol/claude-agent-acp@0.119.2` |
| Codex | `codex-acp` | Comes with the app. For a backend that runs by itself: `npm install -g @agentclientprotocol/codex-acp@2.18.0` |

Sign in with your provider before starting a run. Cascade checks for the executable before creating the worktree. It never downloads an adapter or silently switches to the terminal.

## Try one run

1. Choose **New Automation → Project Automation**. Select a project and agent.
   Leave the schedule off for a manual trial.
2. Describe the task and how to verify it. For example, ask the agent to fix a
   duplicate-event bug, preserve the regression test and leave changes local.
3. Enter a **Test command** you trust. For Cascade’s backend, use
   `cargo test --locked --manifest-path crates/cascade-backend/Cargo.toml`.
   For a Swift package, use `swift test` with individual results visible.
   Quiet mode can hide skipped tests and prevent verification.
4. Click **Create**, then **Run Now**. Open **Runs** to inspect the branch,
   completed turns, tool counts, test totals and candidate fingerprints.
   Open the corresponding task to review the diff.
5. Use **Stop Run** to interrupt the current worker without changing the schedule.
   Enable the schedule when you’re ready for unattended runs. Cascade must stay
   open. Each run leaves its worktree available for review and cleanup.

## How Cascade checks a run

An optional precheck runs in the original project folder. Cascade then creates
a worktree, saves the task and waits for project setup to finish. If setup fails,
check Activity. Changes to the workspace, setup command or worktree include
patterns during preparation stop the run.

After each completed turn, Cascade runs the command in the worktree through zsh
with startup files disabled. A pass requires a zero exit code, at least one
verified test and the same code before and after the check.

- Cascade accepts Cargo, XCTest, Swift Testing, Python unittest, pytest,
  Node's built-in test runner and Ruby Minitest summaries. It counts each
  Swift target once and excludes skipped and disabled tests. Keep the
  runner's complete summary in the output.
- The candidate fingerprint covers HEAD, working changes and non-ignored
  untracked files. Keep generated output in ignored directories. Validation
  stops if a submodule has uncommitted edits or untracked files.
- A failed test with a recognized exit code sends counts and available Cargo
  test names back to the same conversation for up to two repairs. Missing or
  inconsistent results stop the run for inspection.
- The 45-minute limit covers setup, implementation and repairs. Each check has
  a ten-minute limit and an 8 MiB output limit. Exceeding either stops the run
  and discards partial results.

## Boundaries

- Use trusted repositories, adapters and test commands. A worktree isolates edits but shares the repository and user account. The adapter and test command can use their own tools and inherited environment. Cascade declines ACP permission requests and immediately stops the worker. It offers no ACP filesystem or terminal services. These limits do not sandbox the child.
- Only one project automation can run at a time in each project. Pausing automations, changing a schedule or deleting it stops the run, even during a precheck. Resuming automations cannot restart that run. Inspect any partial edits before running again.
- The latest worker checkpoint is in the durable store. A restart marks unfinished runs interrupted and preserves the task. There is no automatic replay or continuation. **Run Now** creates a new run.
- This mode ends at local validation. Cascade does not create issues, push commits, open PRs or merge as part of the loop. Those actions would need separate policies. Agent tools are subject to the adapter's own permissions.
