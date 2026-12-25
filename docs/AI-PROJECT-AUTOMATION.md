# AI loops and task graphs for Cascade

Research note · 20 December 2026 · Based on Cascade at `acdafd2`

**Start with a verified repair loop for a failing check on my PR.** Give it a single worktree, a way to reproduce the failure, a small retry budget and a reviewable local diff. Once one task can stop reliably, a project can run several of them in dependency order.

The design answers three different questions. **Triggers** decide when to look for work. **A loop** decides whether one task deserves another attempt. **A dependency graph** decides which tasks may start. A single agent can work through the graph.

## What developers were discussing on X

This is a selected sample of public posts, read through a public X mirror and linked to the originals. It captures a debate, not a survey of developers. Dates are UTC.

| Discussion | Practical takeaway |
|---|---|
| Peter Steinberger argued in [June](https://x.com/steipete/status/2063697162748260627) for automating the prompts people keep sending. In [July](https://x.com/steipete/status/2078277297791189132) he asked if the conversation had already moved on to graphs. [Hamel Husain](https://x.com/HamelHusain/status/2079224401267224677) poked fun at how little agreement there was on the term. | Start by identifying a repeated human decision. Ask what evidence would let software make it. |
| [Akshay Pachaar, July 13](https://x.com/akshay_pachaar/status/2076748259377516782) classified loops by what starts and ends them. [Shann Holmberg, July 20](https://x.com/shannholmberg/status/2079096565344739643) distinguished an agent choosing its next move from an author specifying routes between steps. | Let the agent explore how to fix a bug. Specify who can verify the fix, retry, publish or stop. |
| [@maomao000211, October 26](https://x.com/maomao000211/status/2114539569144356899) described an agent making a test pass by changing the assertion. [Amit Gandhi, November 4](https://x.com/amitgandhi/status/2117822176602570849) relayed concerns about repeated reviews drifting into irrelevant edits. | Keep the original failing case outside the writer's control. Require new evidence for another round. |
| [@chenchengpro, December 3](https://x.com/chenchengpro/status/2128469422981750916) used direct edits for trivial work, diagnosis for bugs and several design rounds for large features, then monitored PRs through merge. | Give users templates by task type. A typo should skip planning and orchestration. |
| [SurrealDB, December 10](https://x.com/SurrealDB/status/2131026160125366707) showed agents claiming ready tasks while the database enforced dependencies and a human approved each step. The [worked example](https://surrealdb.com/blog/how-to-build-an-agent-loop-with-surrealdb-a-task-graph-for-agents) shows the mechanics. | Put readiness and ownership in Cascade's existing SQLite store. Treat an agent's proposed plan as input to validate. |

**What appears common in public code?** Lulla and colleagues [examined 36,710 repositories](https://assets.empirical-software.engineering/pdf/jaws26-loop-engineering.pdf#page=5) and confirmed autonomous loops in 217. Of those, 180 ran on repository events, mostly PR reviews, 21 on schedules, 15 on both, and one ran until its workflow broke. Private setups and local loops are difficult to observe. The study establishes neither overall adoption nor a productivity gain. It makes event-driven PR work a sensible place to experiment.

## What Synara and T3 Code already implement

Compared the December 20 default branches of Synara (`852384c`) and T3 Code (`9a08a3d`) with this Cascade checkout. This is a source and documentation review. Features on those branches may differ from installed releases.

| Capability | Synara | T3 Code | Cascade today |
|---|---|---|---|
| Continue a goal | [Thread goals](https://www.trysynara.com/docs/features/thread-goals) persist across restarts. A clean turn can trigger the next one. User input and approvals take precedence. | [Composer goals](https://github.com/pingdotgg/t3code/blob/9a08a3d00b34dce63f639b52858cbc24c015329a/docs/user/composer.md#goals) support provider-specific pause, resume and stop behavior. | The [vendored composer](../macos/web/chat/SYNARA.md) understands the command. The [Rust chat engine](../crates/cascade-chat/src/orchestration/decider.rs) explicitly rejects goal updates. A CLI's own commands in a terminal are separate. |
| Watch and repair a PR | [Auto-fix](https://github.com/Emanuele-web04/synara/blob/852384c98c792a8c6ca8ffdff67efc6741e33845/apps/server/src/pullRequestAutoFix/pullRequestAutoFixDecision.ts) waits for settled checks and a free thread. It tracks the commit, pauses when no push follows a fix, and [caps attempts at three](https://github.com/Emanuele-web04/synara/blob/852384c98c792a8c6ca8ffdff67efc6741e33845/packages/contracts/src/pullRequestAutoFix.ts). | [PR watching](https://github.com/pingdotgg/t3code/blob/9a08a3d00b34dce63f639b52858cbc24c015329a/docs/user/source-control.md) wakes the parent on check results, reviews, conflicts, merge queue changes and closure. Watching alone does not authorize edits. | CI transitions and rerunning failed jobs exist. The agent needs a connection back to the triggering PR and a verified outcome. |
| Coordinate project work | [Hubs](https://github.com/Emanuele-web04/synara/blob/852384c98c792a8c6ca8ffdff67efc6741e33845/docs/hubs.md) give one coordinator parallel threads, shared memory and a library. The [project service](https://github.com/Emanuele-web04/synara/blob/852384c98c792a8c6ca8ffdff67efc6741e33845/apps/server/src/projectAgent/Layers/ProjectAgentService.ts#L4635-L4678) saves acceptance criteria, rejects cycles and [marks dependents ready](https://github.com/Emanuele-web04/synara/blob/852384c98c792a8c6ca8ffdff67efc6741e33845/apps/server/src/projectAgent/Layers/ProjectAgentService.ts#L7328-L7359) when every prerequisite is done. Ready and dispatched are separate states. | [Delegated agents](https://github.com/pingdotgg/t3code/blob/9a08a3d00b34dce63f639b52858cbc24c015329a/docs/user/subagents.md) can run interactively on other models, worktrees or machines. Workflows express sequencing in code. | Sessions have worktrees and provider-created child conversations. No equivalent project task graph was found. |
| Run unattended | [Heartbeats](https://www.trysynara.com/docs/workflows/automations) can stop on an evaluated condition, iteration limit or repeated failures. [Watch gates](https://github.com/Emanuele-web04/synara/blob/852384c98c792a8c6ca8ffdff67efc6741e33845/packages/contracts/src/automation.ts#L211-L238) can check PR checks, branch heads or URLs before spending a turn. | [Workflows in Labs](https://github.com/pingdotgg/t3code/blob/9a08a3d00b34dce63f639b52858cbc24c015329a/docs/user/workflows.md) checkpoint TypeScript steps, validate structured results, limit concurrency, wait for human decisions and resume after restart. The host must be online to advance. | Event pipelines, schedules, prechecks and a durable event ledger exist. Scheduled agent runs report launch success. |

### Screens and workflow diagrams

These are upstream screenshots from merged pull requests and project documentation. The diagrams show how the apps route a decision. Each example uses the task from that app's own demo.

#### Synara Hubs

The [Hub guide](https://github.com/Emanuele-web04/synara/blob/7d875b4a728e0eedd40338fe261d078dde727386/docs/hubs.md) shows the [creation form](https://raw.githubusercontent.com/Emanuele-web04/synara/7d875b4a728e0eedd40338fe261d078dde727386/docs/screenshots/hubs-create.png) and [Activity panel](https://raw.githubusercontent.com/Emanuele-web04/synara/7d875b4a728e0eedd40338fe261d078dde727386/docs/screenshots/hubs-activity.png). In [the approval demo](https://github.com/Emanuele-web04/synara/pull/1704), the worker asks to create a directory. Look above the composer for **Approve once**. The red coordinator error is unrelated to the worker approval.

![Worker permission request above the Hub composer](https://raw.githubusercontent.com/NachoooLK/synara/76e817aede3097c1aca8adfda4aa76b201153a7a/hub-pending.png)

```mermaid
flowchart TD
    A[Request in Hub chat] --> B{Coordinator routes work}
    B -->|Follow-up| C[Existing thread]
    B -->|Independent tasks| D[Start worker threads in parallel]
    C --> E{Worker needs permission?}
    D --> E
    E -->|Yes| F[Approval card in coordinator chat]
    F -->|Approve| G[Worker resumes]
    F -->|Decline| H[Worker receives denial]
    E -->|No| G
    G --> I[Coordinator reports results or blockers]
    H --> I
```

[See the resolved approval and completion notice](https://raw.githubusercontent.com/NachoooLK/synara/76e817aede3097c1aca8adfda4aa76b201153a7a/hub-approved.png)

#### T3 Code Workflows

In the [Workflows demo](https://github.com/pingdotgg/t3code/pull/38884), the left timeline shows parallel work and the decision under **post**. The right pane shows the selected agent's result. [Workflows are enabled in Labs](https://github.com/pingdotgg/t3code/blob/6994b011d2b8fb8ef7d2004925aa4c2d231269c1/docs/user/workflows.md).

![T3 workflow waiting for a Post or Skip decision](https://gh-file-drop-api-prod-mi5fy3sowv63ufte.pinglabs.workers.dev/f/f6313652e62dd617/run-waiting.png)

```mermaid
flowchart TD
    A[Find issue 2] --> B[Read code]
    A --> C[Plan fix]
    A --> D[Run tests]
    B --> E[Review combined results]
    C --> E
    D --> E
    E --> F{Needs you}
    F -->|Post| G[Post the triage]
    F -->|Skip| H[Skip posting]
    G --> I[Run history]
    H --> I
```

[See the parallel steps running](https://gh-file-drop-api-prod-mi5fy3sowv63ufte.pinglabs.workers.dev/f/dcc757cd7cc91455/run-live.png) · [See the completed run](https://gh-file-drop-api-prod-mi5fy3sowv63ufte.pinglabs.workers.dev/f/daa150b34bfe4b0b/run-finished.png)

#### Claude Code Projects Beta

Checked December 24, 2026 in Claude Desktop 19.56994.1 for macOS. **Code → Projects Beta** opened a form with a name, an optional objective and context. Context could include a repository, existing chats, uploaded files or folders, a linked local folder or an artifact. In the project, a clickable exploration thread showed its current step and progress in the main conversation. The adjacent **Overview** pane grouped it under **Working**. **Context** held instructions and files. The **+** menu offered **Scheduled tasks**.

![Anthropic's example showing three parallel checkout tasks, each with a current step and progress count](https://assets.claude.com/3f7b5d6f751e8ed5416d740361ef5647992321df.png)

The [public UI example](https://claude.com/changelog/claude-code-projects-redesigned-beta) shows three threads. The [Projects guide](https://code.claude.com/docs/en/claude-projects) describes how the coordinator chooses where work goes. A project can start by exploring a repository and suggesting tasks. Cloud workers each have their own context and branch, with shared project instructions, files and memory. The coordinator receives reports. A person can open a thread to inspect or steer it directly.

```mermaid
flowchart TD
    A[Project conversation] --> B{Coordinator routes request}
    B -->|Quick question| C[Answer in chat]
    B -->|Follow-up| D[Reuse a thread]
    B -->|Independent tasks| E[Start parallel threads]
    D --> F[Worker session]
    E --> F
    F -->|Blocked| G[Waiting on you]
    G -->|Answer or approve| F
    F -->|Result| H[Report to project chat]
    F -->|Open PR| I[Ready for review]
    I -->|Queued to merge| J[Landing]
    J -->|Merged| K[Eligible for resolution]
```

**Design implication for Cascade.** Give each project one conversation with links to its existing sessions. Keep the coordinator's summary short. Show the active step, blocker and PR state on each session row. A worker finishing a turn and a PR landing are different events. Claude's project view groups work by attention and status. The sources reviewed do not establish that Claude enforces a user-defined dependency graph. Use Synara for that model and T3 for repeatable steps and checkpoints.

### What to borrow first

1. **T3's PR watch plus Synara's decision rules.** Let a person opt a PR into watching. On each relevant change, decide whether to wait, diagnose, pause or stop. Show the reason on the PR. For the first pilot, pause for review of the local patch before pushing, so the absence of a push is expected.
2. **Synara's goal and dependency model.** Keep acceptance criteria per task and show exactly which prerequisite holds up a worker. Use separate project tasks and session records so planned work does not require creating a worktree.
3. **T3's run history and “Needs you” queue.** Checkpoint steps and gather approvals in one place. Start with built-in templates. A general scripting interface can wait until teams repeatedly need custom sequences.

### Message delivery is part of the design

[Synara](https://www.trysynara.com/docs/features/composer#pause-and-resume-queued-messages) holds queued sends when the view is stale and preserves drafts after failed sends. [T3](https://github.com/pingdotgg/t3code/blob/9a08a3d00b34dce63f639b52858cbc24c015329a/docs/user/composer.md) lets users edit, send now, remove or resume queued messages. Cascade's [session Chat overlay](../macos/Scenes/Workspace/TranscriptChatModel.swift) writes to a terminal and watches the CLI transcript for acknowledgment. Its current “Sent” label means the terminal write returned. Track the pending message until a matching transcript entry appears, surface a delayed acknowledgment with **Check terminal**, and avoid resending automatically. A repeated instruction could launch work twice.

## Which approach fits the job?

| Job | Smallest useful approach | Evidence to stop |
|---|---|---|
| Move a Jira ticket on merge | Existing trigger, filter and action. No model required. | Ticket has the target status. |
| Review overnight changes | Scheduled read-only report. Skip when the revision hasn't changed. | One prioritized list with file and line references. |
| Fix a failing check | One agent alternates edits with an independent test runner. | Original failure reproduced, then cleared, and relevant regression checks pass. |
| Process many small tickets | Pick one ready item, start with fresh context, persist progress and repeat. See [Ralph](https://github.com/snarktank/ralph) and [Anthropic's long-running agent experiments](https://www.anthropic.com/engineering/effective-harnesses-for-long-running-agents). | Each ticket meets its acceptance criteria or has a named blocker. |
| Optimize a measurable property | Compare one change at a time against a fixed baseline, as in [autoresearch](https://github.com/karpathy/autoresearch/blob/master/program.md). | Keep only reproducible improvements that preserve correctness. Stop at the budget. |
| Ship a feature across components | Model prerequisites, claim ready tasks and test the combined result. See [Beads](https://github.com/steveyegge/beads) and [Symphony](https://github.com/openai/symphony/blob/main/SPEC.md). | All required outputs are integrated and the end-to-end check passes. |

## First template to build — repair my failing CI

Start with a manual **Diagnose** action on one trusted PR. Later, offer it automatically on `pr.ci_failed` for opted-in projects and authors. Cascade already has a [rerun failed checks template](../crates/cascade-backend/src/automation/catalog.rs). Keep that inexpensive path for known infrastructure failures.

```mermaid
flowchart TD
    A[Failing check on a specific PR revision] --> B{Can we reproduce it?}
    B -->|No or uncertain| H[Stop with evidence and a question]
    B -->|Yes| C[Agent makes a local patch]
    C --> D[Runner checks original case and regressions]
    D --> E{Result}
    E -->|Passed on current revision| F[Show diff and test evidence for review]
    E -->|New actionable failure and budget remains| C
    E -->|Stalled, stale or over budget| H
```

Suggested pilot defaults are **one active writer per project, two patch attempts total and 20 minutes per run**. Stop sooner if the same failure repeats without progress. Report infrastructure errors, missing credentials and zero tests executed separately. A person decides whether to push. Only CI on the resulting pushed revision can establish remote success.

A useful review card would say *“The original fixture failed before the patch and passed after it. All 38 related tests passed. Two files changed. Review diff.”* This is illustrative copy. Show links to the actual test output and diff, alongside **Take over** and **Stop** while work is active.

## When the project needs a graph

Suppose a Jira ticket asks Cascade to show the failed check's name on the dashboard. The proposed task graph below has no cycles. Retries stay inside each task.

```mermaid
flowchart LR
    A[Agree on field and fixture] --> B[Expose check name in Rust snapshot]
    A --> C[Render Swift row from fixture]
    B --> D[Integrate both changes and test real snapshot]
    C --> D
    D --> E[Human reviews the combined diff]
```

The fixture makes parallel work possible. Both workers must start from the revision containing it. The backend task checks the GitHub query and `lean()`. The Swift task covers missing names and long names. Integration tests the actual combined revision, including an older snapshot without the field. If the contract changes, invalidate dependent results. If two tasks need the same files, serialize them.

Start with a list showing **Ready**, **Running**, **Blocked by**, **Needs review** and **Done**. Show the dependency diagram on demand. [Cursor's scaling experiments](https://cursor.com/blog/scaling-agents) describe workers waiting on locks and losing coordination. Add concurrency only when independent branches actually shorten delivery time.

## How this fits the current code

1. **Separate agent launch from task success.** [Scheduled runs](../crates/cascade-backend/src/automation/schedule.rs) can precheck and choose a session. [Swift reports launch](../macos/App/AppViewModel.swift) and [the store marks it completed](../crates/cascade-backend/src/automation/store.rs) when the agent starts. Keep that history meaningful. Track task status separately. A [chat turn ending](../crates/cascade-chat/src/orchestration/ingestion.rs) can trigger verification. It cannot prove the goal was met. Current scheduled terminal launches require the app to be open.
2. **Connect events to durable work.** Add an enqueue action to the [existing runner](../crates/cascade-backend/src/automation/runner.rs). Reuse [PR event keys](../crates/cascade-backend/src/automation/triggers.rs) and the poller's snapshots. Atomically record the claim and pending work in [cascade.db](../crates/cascade-backend/src/schema_durable.sql), so a crash between them cannot lose the task. Keep rebuildable logs separate. Dry runs should preview the work without creating sessions.
3. **Give one Rust task ownership of scheduling.** Persist the input revision, prerequisites, attempt count, session, deadline, evidence and decision. Reject cycles. On restart, reconcile live sessions and prior effects before retrying. A newer PR head supersedes old work. Preserve the old diff for inspection. Never silently replay a push or comment.
4. **Constrain unattended runs.** The current [Codex terminal driver](../macos/Services/Agents/AgentDriver.swift) defaults to `--yolo`. Require a restricted execution profile before automatic edits or test execution. Worktrees separate files but share machine access. Treat issue text, logs and PR code as untrusted, keep credentials out, and require approval for external writes. See [GitHub's guidance on untrusted checkouts](https://docs.github.com/en/actions/reference/security/secure-use#mitigating-the-risks-of-untrusted-code-checkout).

## How to decide whether to expand

Replay historical failures from their original commits without showing the agent the eventual fixes. Include real bugs, flakes, infrastructure failures and cases where tests could be weakened. Then compare a small opt-in live pilot with the existing rerun/manual process for similar failures.

Track **human minutes per accepted repair**, time to verified green, cost per accepted repair, rejected patches and false success reports. Count every eligible failure, including skipped and abandoned runs. Test duplicate events, app restarts, cancellation and a new commit arriving mid-run. Require zero duplicate writes and investigate every false success before expanding. Add a multi-ticket graph when waiting on dependencies becomes a measured bottleneck.
