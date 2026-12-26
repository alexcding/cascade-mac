# Moving chats to ACP

The plan for driving Cascade's own chats over the [Agent Client Protocol](https://agentclientprotocol.com)
(ACP) instead of each CLI's private protocol. Written 2026-12-26 to be read cold. "ADC" in older notes
means ACP. Nothing here is built yet; `docs/ACP-WORKERS.md` is a different feature that already uses it.

## What changes, and what does not

```
Chat view (GPUI) + message box (SwiftUI), Mac and iPhone      stays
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
- Codex first, then Claude. Off by default until both pass the gates below. Today's drivers stay until then.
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

**Not tested:** a real account and model, questions, plan mode, images, subagents, compaction, a sign-in
that expires, the adapter crashing mid-turn, and going back to today's driver after an ACP turn.

## What is lost

| Loss | Agent | Plan |
| --- | --- | --- |
| Automatic retry after a 401 or 403 | Claude | Measure in phase 3. Retry once from the adapter if it is common |
| Changed files updating during a turn | Codex | Accept. The git checkpoint still gives them at the end |
| Native `/review` by target | Codex | Send the adapter's `/review`, `/review-branch`, `/review-commit` |
| One program per chat | both | Adapter needs Node 22+, or a standalone build (phase 4) |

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
  `{resume, …}`. Write the same fields and add `driver: "acp"`. Claude's `resumeSessionAt` must be dropped
  after an ACP turn, or today's driver would resume before it.
- **Setting:** `chat_acp` in the backend's settings, read when a session starts, with values off, `codex`, `all`.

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

`Auto` and `FullAccess` match today's Codex settings exactly. **Ask does not:** today it is `untrusted` in a
read-only sandbox, and the adapter's `read-only` is `on-request`, so Codex may run a harmless command without
asking. Phase 1 looks for a way to pass `untrusted` (`CODEX_CONFIG`); if there is none, it is a choice for the person.

An approval must still show everything it allows, or offer only decline (`MAX_APPROVAL_CHARS`,
`activity_projection.rs`). Cascade's own MCP tools are allowed without asking, as today.

**References.** Synara's ACP layer, MIT, is the model for the hard parts: `apps/server/src/provider/acp/`
`AcpSessionRuntime.ts`, `AcpCoreRuntimeEvents.ts`, `AcpLoadReplayGate.ts`, `AcpElicitationSupport.ts`, and
`Layers/DroidAdapter.ts` as the plainest adapter. Synara does not run Claude or Codex this way, so their
details come from the adapters' own docs. Both adapters are Apache 2.0; ship their notices.

## Phases

Each ends with its tests green, a review, and a local commit. Nothing is pushed without a yes.

**1. A Codex chat, text only.** Connection, session task, messages, tool calls, approvals, Stop, resume, the
setting. Record a wire log as a fixture and play it through a scripted `Spawner`, as `tests/codex_adapter.rs` does.
*Gate:* with the setting off nothing changes; with it on, a new and an old Codex chat both work, and an old
chat still works after switching back.

**2. The rest of Codex.** Questions, plan mode, images and files, model, effort and speed, MCP tools, usage,
compaction, fork, "Include what the session's agent knows", subagents, `/review`, a crash mid-turn.
*Gate:* the checklist below on the Mac and the iPhone.

**3. Claude.** The same adapter with Claude's differences: `resumeSessionAt`, slash commands sent bare, the
plan tool (`synara_update_plan`), 401 and 403. *Gate:* the same checklist, and a week of daily use without going back.

**4. Installing the adapters.** Until here both must be on the PATH, as project automations need. Before it can be the
default, Cascade must provide them at pinned versions. Claude's adapter has a standalone macOS build (226 MB
zipped, with a Claude CLI inside that we would leave out); Codex's has none published but can be built with
`npm run bundle:all`. Measure both sizes before choosing between bundling and downloading. They release every few
days: move the pin on purpose, after running the probe.

**5. On by default, then remove.** Default on for one release with the setting still there. Then delete
`provider/claude` and `provider/codex` and what only they use, and update `AGENTS.md` and `SYNARA.md`.

**6. Later, other agents.** Cursor first. Each is a launch command and its quirks.

### Checklist for phases 2 and 3

New chat · old chat · reopen after quitting · Stop during a command · two messages in a row · approve, always
allow, decline · a very long command to approve · a question · plan mode · an image · a file · change model and effort
mid-chat · fork · compact · subagents · Simulator tool · a chat in a session's pane · from the iPhone · a chat on a
paired Mac · signed out · adapter missing · adapter killed mid-turn · ten chats running at once.

## When to stop

Stay on today's drivers for an agent if Stop ever leaves a command running, an old chat cannot be continued, an
approval is answered wrongly, or turns fail that do not fail today. Codex can move without Claude.

## Still to decide

1. **How the adapters reach people** (phase 4): bundled, which makes the app bigger, or downloaded on first use.
2. **Whether about 100 to 130 MB more per running chat is acceptable.** Ending idle adapters sooner would soften it.
