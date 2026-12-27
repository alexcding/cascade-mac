# Moving chats to ACP

The plan for driving Cascade's own chats over the [Agent Client Protocol](https://agentclientprotocol.com)
(ACP) instead of each CLI's private protocol. Written 2026-12-26 to be read cold. "ADC" in older notes
means ACP. **Codex and Claude are built; Codex is on by default, Claude is off** (phases 1 to 5, see [Codex as built](#codex-as-built) and
[Claude as built](#claude-as-built)); the rest is a plan.
`docs/ACP-WORKERS.md` is a different feature that also uses ACP.

## Next time, start here

**Where it stands (2026-12-26).** Codex chats go over ACP by default, Claude's when a person turns it on. Terminal sessions are not touched.

**Open, in this order:**

1. The [checklist](#checklist-for-phases-2-and-3), by hand, on real accounts, the iPhone and a paired Mac. Claude over ACP has not had one message on a real account.
2. `codex-acp` 2.18.1 once it is no longer a preview, and `claude-agent-acp` 0.120.1, which was not tried.

Gemini was looked into and skipped by choice on 2026-12-26; [what was found](#gemini) is kept. Do not begin it unasked.

**After any change to a driver, and before moving a version:** `cargo test --manifest-path crates/cascade-chat/Cargo.toml`, then
`crates/cascade-chat/tests/fixtures/acp_live.sh`, which runs the real programs on a fake model in a minute, with no account. Its head says how to try
another version without installing it. It found what the recorded sessions could not: Codex starts tool servers after the session is open.
On a very busy Mac a run may time out; run it again before believing it.

**To see what is new:**

```bash
npm view @agentclientprotocol/codex-acp dist-tags          # "latest" is the one to take; "beta" is years behind
npm view @agentclientprotocol/claude-agent-acp dist-tags
for p in server-go/ai/acp server-go/internal/acpsession; do  # Alma's fixes since the last look
  gh api "repos/yetone/alma/commits?path=$p&since=2026-12-27T00:00:00Z" --jq '.[] | .sha[0:8] + " " + (.commit.message | split("\n")[0])'
done
```

**To move `codex-acp`:** build it with the new `CODEX_ACP` and checksum in `macos/scripts/build-codex-acp.sh`, run the live tests, then change the version
in `AcpAgent::install`, `ManagedCLI.installCommand` and `docs/ACP-WORKERS.md`, and the packages in `macos/licenses/codex-acp-NOTICES`. Claude's is only in
the first three of those.

**Known, and not ours:** Codex 0.180 loses a command when it is stopped within a tenth of a second of the command's start: it says the turn is stopped,
and the command runs on. Seen once, with a subagent's command. When an agent does not obey a Stop within 20 seconds it is
ended, and the commands of that turn with it (`end_commands`). One left running by an earlier turn, as a server is, stays.

## What changes, and what does not

```
Chat view (Rune) + message box (SwiftUI), Mac and iPhone      stays
Chat engine: threads, queue, history, checkpoints             stays   crates/cascade-chat/src/orchestration
Driver: turns what a CLI says into ProviderRuntimeEvents      CHANGES crates/cascade-chat/src/provider
Claude / Codex CLI                                            stays, with an adapter program in front
```

- **Terminal sessions do not move.** ACP starts its own agent; it cannot join one running in a terminal.
  Their hooks and transcript view stay.
- **The iPhone needs no work.** It talks to the same engine.
- **Why:** about 12,800 lines of Claude and Codex driver code go, and other agents (Cursor, Grok, Gemini)
  become small additions. It makes nothing faster.

## Decided

- Steering a turn from the message box, rewind and edit-in-place are not needed: the person never uses them.
- ACP **v1**, the stable version. v2 is a beta and only adds rewind, which is not wanted. Look again when it is stable.
- Codex first, then Claude. Today's drivers stay for now, see phase 5.
- The look of the chat is not part of this.

## Tested on 2026-12-26

Real adapters and CLIs against a fake model (`crates/cascade-chat/tests/fixtures/acp_probe.mjs`; its header
says how to run it): claude-agent-acp 0.119.2 with Claude Code 2.1.358, codex-acp 2.18.0 with Codex 0.180.0.

| | Codex | Claude |
| --- | --- | --- |
| Start, then new session | 0.16 s + 0.02 s | 0.20 s + 0.07 s |
| Approval asked, allowed, command run | yes | yes |
| Stop: turn ends as cancelled and the running command is gone | yes | yes |
| Message mid-turn reaches the model in that turn | yes | yes |
| Load in a new process, model has the history | yes | yes |
| **A conversation made without ACP opens and goes on** | yes | yes |
| Fork | yes | yes |
| Our MCP server is reached, with its token | yes | yes |
| Extra memory for the adapter, per running chat | 99 MB | 130 to 136 MB |

Questions, subagents, plan mode and compaction were tested the same way later that day for both, and reviews for Codex.
**Not tested:** more than one short turn on a real Codex account, any on a real Claude account, and a sign-in that expires.

## What is lost

| Loss | Agent | Plan |
| --- | --- | --- |
| Automatic retry after a 401 or 403 | Claude | Accept until it is seen. The turn fails and says so, and the next message tries again |
| Thinking on or off in the middle of a session | Claude | None: there is no option for it, so the session is started again, and goes on in its conversation |
| `/clear` typed in the box | Claude | Accept. The adapter refuses it. `/plugin` and `/remote-control` it runs itself |
| Changed files updating during a turn | Codex | Accept. The git checkpoint still gives them at the end |
| A review's own start and end marks | Codex | Accept. The adapter's `/review` and `/review-branch` give the result as a message, and no app shows the marks |
| One program per chat | both | Codex's comes with the app. Claude's needs Node 22+ and is the person's to install |

## Codex as built

Settings → Integrations → "Use ACP for Codex chats" (`chat_acp_codex`; with nothing stored, on where the
app brings `codex-acp`, and a stored choice is kept). `CodexDriver`
(`provider/codex_driver.rs`) is the one adapter for Codex and holds both drivers. A session picks one when it is
started and keeps it until it ends; both keep the same cursor, `{threadId}`, so a chat changes driver whenever a
session of it starts. Everything goes over ACP but the Ask mode (`ApprovalRequired`), which always takes today's
driver. A missing `codex-acp` is said in the chat, and nothing else is tried.

- **Subagents** (`Child` in `acp/adapter.rs`): each is a session of its own inside the chat's, `<chat>:subagent:<thread>`, and fills the
  engine's `subagent:<parent>:<thread>`. Its turns are told by its state, `running` to `idle` (or `unknown`, when Codex has lost it), and it may work on past the turn that
  started it. What it asks is asked in the chat, saying which subagent asks, as its own thread takes no answers. One is stopped
  by `session/cancel` on its session. Stop while the chat's turn runs stops them all, and so does the session's end.
- **Questions** (`acp/questions.rs`): a form whose fields are the questions. One Codex does not wait for (`delivery: "async"`) is already a
  message in the chat: the form is held unanswered, and the next message answers it. An MCP server's own form is declined, as today.
- **Plan mode**: the `collaboration_mode` option, set before each turn. The adapter then asks whether to build the plan. It is always
  told to revise, which ends the turn; building is a turn the chat starts. Without the option the turn is refused, never run.
- **Compacting**: `/compact` is sent as the adapter's command, and taken only from a chat that is driven over ACP, or will be. Today's driver has none, and says so.

What the adapter (codex-acp 2.18.0, Codex 0.180.0) taught us:

- **Ask has no equal.** Codex refuses `untrusted` from its config, and the adapter's `read-only` asked 0 times where
  today's driver asks 2. So Ask stays on today's driver; it is never the weaker mode.
- **In `Auto` Codex reviews its own commands** and seldom asks the person, exactly as with today's driver.
- **Never pick an option by its place or by `allow_always`.** `accept_execpolicy_amendment` and `allow_always` write a rule for
  every later conversation. "Always allow" on a command lifts the questions for that chat alone, as today.
- **Cascade's own tools ask when Codex asks**, as today; they are not allowed ahead of time.
- **A prompt whose first block starts with `/` runs a command of the adapter's** (`/logout`). An empty first block stops it.
- A wrong model or effort is -32602; a conversation that is gone is -32002, on resume and on fork. The adapter then refuses the message
  (`GONE`) and the engine begins another conversation, which is told what was said, as with Claude's; begun quietly it would know nothing.
- A read, list or search is told by its title alone, with no output.
- **A cancel reaches only a prompt's turn.** One Codex began by itself (a command it left running ended) goes on through it, so Stop
  ends the agent there, and the next message opens the conversation again.
- **A client that does not declare `subagents` hears nothing of them**, and is still asked to approve their tools with neither name nor
  arguments. What cannot be shown is never allowed.

Tests: `tests/acp_adapter.rs`, on recorded sessions. The `live_` tests there run the real programs
on a fake model (`fixtures/acp_live.sh`). One short turn on a real account, from the built app, ran
a command and answered (2026-12-26, 7.5 s).

## Claude as built

Settings → Integrations → "Use ACP for Claude chats" (`chat_acp_claude`, off), beside Codex's. `ClaudeDriver`
(`provider/claude_driver.rs`) holds both drivers as `CodexDriver` does. Every permission mode goes over ACP. The session, its turns and its
subagents are the same code as Codex's (`acp/adapter.rs`, `AcpAgent` tells them apart); what is only Claude's is in `acp/claude.rs`, made with
today's driver's own functions, so a tool, an approval and a subagent look the same whichever ran them. Both write today's cursor,
`{threadId, resume, turnCount}`, without `resumeSessionAt`, so a chat changes driver whenever a session of it starts.

- **How it is started** is in `_meta` of `session/new`, `session/resume` and `session/fork` (`claude::meta`): the system prompt's addition, the model, the effort, the
  context window and thinking. Model, mode, effort, ultracode and fast are set again before a turn, in that order, as the first decides what the others offer.
  What the chat never set is left as the person's own Claude settings have it.
- **A mode that is not taken** becomes `default`, which asks. The adapter would take `acceptEdits` for Auto on a model without it. Plan has no substitute: the turn is refused.
- **"Always allow" is kept by Cascade** and answered `allow_once` each time. The adapter's `allow_always` options write a rule to the person's settings.
- **A plan** comes with Claude's request to have it approved. It is kept for the person and the request refused, which ends the turn; building is the next turn.
- **Questions**: `question_N`, and `question_N_custom` for an answer of the person's own. A question asked alone is the form's message.
- **Subagents** name themselves by the session, and are known in the chat by the call that started them (`session_message`, its `messageId`), as with today's driver. Stop leaves them at work, as today.
- **A turn Claude begins by itself** (a command or a subagent it left running came back) has no start or end in the protocol. It begins with the first words or tool, and ends with the `usage_update`
  that has a `cost`, after a Stop too. A message of the person's takes its place. When the service would not answer there is no cost, so it also ends after a minute
  in which nothing is heard and nothing of it runs. Notices are asked for as such (`session.notices`), or they would come as Claude's words and begin one.

What the adapter (claude-agent-acp 0.119.2, Claude Code 2.1.358) taught us:

- `CLAUDE_CODE_EXECUTABLE` may be a bare name on the PATH.
- A model that is not in its list is tried with a request to the service before it is taken. Given at the start, it is not.
- `ExitPlanMode` is asked about only when the plan's file exists; Claude writes it itself.
- A subagent that needed no leave is not told as a tool call of the chat's, only as the subagent.
- An error is `Internal error: ` before what Claude Code said, which is all that is shown.

Tests: `tests/acp_claude/mod.rs`, on recorded turns (`fixtures/claude-acp-turns.jsonl`). `live_claude_through_both_drivers` runs the real programs on a fake
model: from today's driver to ACP and back, with everything above on the way. It refuses any address but this Mac's.

## An agent at rest is ended

Each chat over ACP is two or three processes. One that has done nothing for ten minutes is ended, and past four at rest the longest
goes after two (`engine.rs` `ask_idle_agents`; Alma's numbers). The chat shows nothing of it, and the next message resumes the
conversation. The agent is asked first (`SessionCommand::IsIdle`) and stays while it has a turn, a subagent, a question, something the person
allowed for this session alone, a wake-up of its own to come, or a command it left running. That last is read from the processes: every command either CLI runs
leads a process group of its own. What was started before the agent first said anything is the person's tool servers (Codex starts them after the session is open), and `codex-code-mode-host` is
Codex's own helper. `live_a_command_left_running_keeps_its_agent` holds the real programs to it. Today's drivers are not ended so.

## What comes from Alma

Alma (github.com/yetone/alma, MIT) drives the same two adapters from Go. Its code is not ported, as it is built round its own server; what its fixes
teach is made again here. Read up to `9e21af3a` (2026-12-27), in `server-go/ai/acp` and `server-go/internal/acpsession`; next time read only what is newer.
Taken: ending agents at rest, saying why a turn was cut short (`max_tokens`, `max_turn_requests`, `refusal`), a window the chat
asks for holding over the person's own `CLAUDE_CODE_AUTO_COMPACT_WINDOW`. Not needed: its check of Claude Code's version, as the adapter
refuses one too old by itself (what it says is put in plain words).

## How the adapters reach people

**Codex's comes with the app**, as `Contents/Helpers/codex-acp`: `macos/scripts/build-codex-acp.sh` takes the npm package
and Bun at the versions and checksums pinned in it, and compiles the two into one program of 64 MB (about 26 MB of a
download), so nobody needs Node. The build phase and `bundle-backend.sh` put it in the app, `package-direct.py` signs it
with `CodexACP.entitlements` (`allow-jit`, all it needs under the hardened runtime), and the licences of both go along.
Without the network a development build goes on without it, and a release is refused. `cli.rs` `locate` finds it for
chats, automations and Settings alike, before any installed one, since it is the one that was tested. It runs the
person's own `codex` (`CODEX_PATH`), never one of its own.

It starts in the chat's folder, and a program compiled with Bun obeys the `bunfig.toml` and `.env` it finds there, which
let any repository run code as a chat opened. The build turns both off and tries the result on such a folder; it is
refused if anything ran.

Checked against Codex 0.180, 0.175, 0.166, 0.165 and 0.155 on a fake model: the whole live run passes on each. The
adapter names 0.166 as its minimum but does not check it.

**Claude's is not brought along**, and stays the person's to install. Its script has Anthropic's Claude Agent SDK in it,
which is "All rights reserved" under Anthropic's own terms, and those do not say it may be passed on.

They release every few days. Move a pin on purpose, after the live runs: the version and checksum in
`build-codex-acp.sh`, `AcpAgent::install`, and `ManagedCLI.installCommand`.

## Why Claude stays a choice

Anthropic's [terms](https://code.claude.com/docs/en/legal-and-compliance), read 2026-12-26, allow a person to sign in to
the unmodified Claude Code with their own subscription, which is what today's driver runs. Of products built on the
Agent SDK, as Claude's adapter is, they say to use an API key, and that a third party may not offer claude.ai login
or its rate limits without approval. The adapter does run the person's own `claude`, but which of the two rules
that falls under is not said. So Cascade never turns it on by itself, and does not bring it along.

## How it fits the code

`ProviderAdapter` and `SessionCommand` (`provider/adapter.rs`) are already the right seam: one task per
session owns its process, takes commands and emits `ProviderRuntimeEvent`s. Copy that shape.

- **New folder** `crates/cascade-chat/src/provider/acp/`: `connection.rs` (process and JSON-RPC), `adapter.rs`
  (session task), `events.rs` (updates to runtime events), `permissions.rs`, `questions.rs`, `cursor.rs`.
- **Library:** `agent-client-protocol = "5.10.0"`, the version `cascade-backend` has, with
  `unstable_session_fork` and `unstable_token_usage`. Elicitation, subagents and cursors are in v1 without a feature.
  Start from `automation/acp/worker.rs`, which already connects, times out and drains stderr.
- **Spawn only through the given `Spawner`**, so the login PATH, process group and removed hook variables hold.
  Pass the person's own CLI: `CODEX_PATH`, `CLAUDE_CODE_EXECUTABLE`.
- **Keep `ProviderKind::Codex` and `ClaudeAgent`.** History, models and forks compare the provider's name
  (`reactor.rs` `fork_source_resume_cursor`), so a new kind would cut old chats off. The engine keeps one adapter
  per kind; give it one that holds both drivers and picks in `start_session`.
- **Cursor:** both drivers name the same stored conversation. Codex keeps `{threadId}`; Claude keeps
  `{resume, …}`. Write the same fields, but Claude's `resumeSessionAt`, or today's driver would resume before
  what was said over ACP.
- **Setting:** `chat_acp_codex` in the backend's settings, read when a session starts, and `chat_acp_claude` for Claude.

| ACP v1 | Runtime event or command |
| --- | --- |
| `session/new`, `session/load` | `session.started`, `thread.started`. Drop everything replayed by a load: the engine has it. Prefer `session/resume`, which replays nothing |
| `session/prompt` and its `stopReason` | `turn.started`, `turn.completed`; `cancelled` is `turn.aborted` |
| `agent_message_chunk`, `agent_thought_chunk` | `content.delta`, with an item opened before and closed after |
| `tool_call`, `tool_call_update` | `item.started`, `item.updated`, `item.completed` |
| `plan` | `turn.tasks.updated` |
| `session/request_permission` | `request.opened`; answer by the option's `kind`, never its position |
| `elicitation/create` | `user-input.requested` |
| `usage_update`, `token_usage` | `thread.token-usage.updated` |
| `subagent_update` and child sessions | the existing `subagent:<parent>:<id>` threads |
| `session/cancel` | `InterruptTurn`. Answer open permission requests as cancelled first |
| `_session/steering` with `idleBehavior: "promptRequired"` | `SteerTurn`. Without that option the adapter starts a turn the engine does not know of |

**Permission modes.** Set the mode after every new, load and fork. In the test Claude started in `auto` and
Codex in `agent`, whatever the chat was set to.

| Cascade | Claude | Codex |
| --- | --- | --- |
| Ask (`ApprovalRequired`) | `default` | `read-only` |
| `Auto` | `auto` | `agent` |
| `FullAccess` | `bypassPermissions` | `agent-full-access` |
| Plan | `plan` | `collaboration_mode` option |

`Auto` and `FullAccess` match today's Codex settings exactly. **Ask does not**, and there is no way to pass today's
`untrusted`, so a Codex chat that asks stays on today's driver.

An approval must still show everything it allows, or offer only decline (`MAX_APPROVAL_CHARS`,
`activity_projection.rs`).

**References.** Synara's ACP layer, MIT, is the model for the hard parts: `apps/server/src/provider/acp/`
`AcpSessionRuntime.ts`, `AcpCoreRuntimeEvents.ts`, `AcpLoadReplayGate.ts`, `AcpElicitationSupport.ts`, and
`Layers/DroidAdapter.ts` as the plainest adapter. Synara does not run Claude or Codex this way, so their
details come from the adapters' own docs. Both adapters are Apache 2.0; ship their notices.

## Phases

Each ends with its tests green, a review, and a local commit. Nothing is pushed without a yes.

**1. A Codex chat, text only. Built 2026-12-26; pictures, files, forks, tools and usage came with it.** Connection, session task, messages, tool calls, approvals, Stop, resume, the
setting. Record a wire log as a fixture and play it through a scripted `Spawner`, as `tests/codex_adapter.rs` does.
*Gate:* with the setting off nothing changes; with it on, a new and an old Codex chat both work, and an old
chat still works after switching back.

**2. The rest of Codex. Built 2026-12-26, the checklist still to be gone through by hand.** Questions, plan mode, compaction, subagents, `/review`.
*Gate:* the checklist below on the Mac and the iPhone.

**3. Claude. Built 2026-12-26, the checklist and the week of use still to come.** The same adapter with Claude's differences: `resumeSessionAt`, slash commands sent bare, the
plan tool (`synara_update_plan`), 401 and 403. *Gate:* the same checklist, and a week of daily use without going back.

**4. Installing the adapters. Built 2026-12-26** for Codex, see [How the adapters reach people](#how-the-adapters-reach-people).
Claude's stays the person's to install.

**5. On by default, then remove. The first half built 2026-12-26, for Codex**, before the week of daily use that was to come
first: it is a commit of its own, so it can be left out of a release. Claude stays off, see
[Why Claude stays a choice](#why-claude-stays-a-choice).
Nothing is deleted yet. `provider/claude` is what Claude's chats run on. `provider/codex` still drives the Ask mode, which
has no equal over ACP, and is what a person who turns the setting off goes back to. After a release with it on, what
can go is what only the other modes use; the rest waits until ACP can ask before everything.

**6. Other agents.** None is planned; Gemini was skipped. Each is a launch command and its quirks.

### Gemini

Skipped by choice on 2026-12-26: read up on, nothing built. Gemini CLI was replaced by Google's **Antigravity CLI** (`agy`) for personal accounts on 2026-06-18, so
that is the one to drive.

- **It speaks ACP itself**, `agy acp` over stdio, protocol v1 ([docs](https://antigravity.google/docs/ide/extensions/acp)): no adapter to bring along.
- **It is allowed.** Google's [terms](https://antigravity.google/terms) permit running the unmodified program "with a third-party user interface (e.g., via
  agent client protocol)", on the person's own sign-in. Taking its sign-in tokens out of it is not. So Cascade starts the person's own `agy`, as it is.
- **It has** models, a thinking level, the modes `default`, `accept-edits`, `auto` and `plan`, approvals, questions, slash commands, pictures and files, MCP
  servers, and load, resume, list, fork and close. A conversation that is gone is -32002, and not being signed in is -32000.
- **It differs:** a prompt during a turn steers that turn, so a follow-up has to wait here; and one process serves all sessions unless started with
  `--process-per-session`.

What it takes: `AcpAgent::Gemini` and a driver over it (`ProviderKind::Antigravity` is there already, from Synara); recordings of its real sessions first, as
for the others; its models and modes in `ChatModelCatalog` and the composers; its row in Settings → CLIs. Chats alone come first. Terminal sessions with
it are a second piece, with an `AgentProbe`, an `AgentDriver` and `SessionAgent`, as its hooks and transcripts are its own. `agy` has to be installed
and signed in by the person before any of it can be tried.

### Checklist for phases 2 and 3

New chat · old chat · reopen after quitting · Stop during a command · two messages in a row · approve, always
allow, decline · a very long command to approve · a question · plan mode · an image · a file · change model and effort
mid-chat · fork · compact · subagents · Simulator tool · a chat in a session's pane · from the iPhone · a chat on a
paired Mac · signed out · adapter missing · adapter killed mid-turn · ten chats running at once.

## When to stop

Stay on today's drivers for an agent if Stop ever leaves a command running, an old chat cannot be continued, an
approval is answered wrongly, or turns fail that do not fail today. Codex can move without Claude.

## Still to decide

1. **Whether Claude's adapter may be passed on**, or downloaded by the app for the person. Only Anthropic can say.
2. **Whether about 100 to 130 MB more per running chat is acceptable.** Agents at rest are ended, which softens it.
