# One chat interface for Claude and Codex

**Implementation status · 2026-12-30.** Both standalone chat providers now default to
[ChatDriver](../crates/cascade-chat/src/provider/driver.rs) and a per-chat
[native session](../crates/cascade-chat/src/provider/acp/native.rs). Install and sign in to the
provider CLI. No external ACP adapter is required for built-in chats. Existing explicit external
preferences still apply at the next start. The switches are in Settings → Integrations.

The native interface uses the [ACP v1 schema](https://agentclientprotocol.com/protocol/v1/overview)
in process. Provider I/O and history still use the existing Rust transports. Coverage is limited to
the chat features described below. Full module parity and a general-purpose ACP server remain outside
this implementation.

![Before and after, with an example permission request](images/acp-native-design.png)

## Before

The two former provider drivers each selected between two implementations of
[ProviderAdapter](../crates/cascade-chat/src/provider/adapter.rs).

| Standalone chat | Direct path | ACP path | Previous default |
| --- | --- | --- | --- |
| Claude Code | Rust → Claude stream-json | Rust ACP client → claude-agent-acp → Claude Agent SDK → CLI | Direct by default, ACP optional |
| Codex | Rust → codex app-server | Rust ACP client → codex-acp → app-server | ACP by default with bundled helper, direct for Ask |

The adapters are third-party implementations of ACP. The protocol defines messages. It does not define
how to draw chat rows or which actions a CLI must ask about. See [current behavior and measured limits](ACP-CHAT.md).

## Current implementation

ChatEngine keeps its provider contract. One driver selects a transport at session start.

```text
ChatEngine ↔ ProviderSessionHandle ↔ ChatDriver ↔ native::Session
                                         │
                            one connection per live chat
                                         │
                           standard ACP v1 operations
                                         │
                       Cascade extensions
                        only for a demonstrated gap
                               ┌─────────┴─────────┐
                           Claude port         Codex port
                               ↕                   ↕
                         Claude stream-json   Codex app-server
```

The engine sends a typed ACP prompt and receives a stream of updates followed by a prompt result.
The native session also handles permission requests, form elicitation, mode changes, cancellation
and close. CLI startup, resume, fork, attachments, model options, steer and review keep the existing
local data types. There is no JSON-RPC handshake inside the app. The optional external path uses
the stdio client in `acp/adapter.rs` and requires the selected helper.

Keep **one adapter instance and CLI connection per running chat**. Reuse them for that chat's turns.
A new chat gets a new instance even for the same provider and login. No process pool. Each instance owns
its working directory, account environment, model, mode, child sessions, pending requests and temporary
grants. Closing it cancels pending requests and releases its resources. Resuming uses a saved conversation
cursor and a fresh instance. Ignore old replies after restart.

This keeps in-memory state separate. A shared working folder, repository or provider history can still
expose data across sessions. Switching login must never silently replay a conversation under the new
identity. Treat cross-account resume or fork as an explicit choice.

**Scope.** A terminal task's ⌘J view still sends input to the existing terminal and reads its
[JSONL transcript](../crates/cascade-backend/src/chat/transcript.rs). Its hooks handle approvals.
[Project Automation](ACP-WORKERS.md) retains its own worker and stop-on-permission policy. These workflows
do not become interactive standalone chats.

## What reaches the UI

For example, when the user asks to run tests, the provider may report a proposed shell command, pause
for permission, then stream output. A tool update describes progress. Only a real request can authorize
an action. A UI cannot enforce Ask by pausing the rendering of a command that has already started.

| Provider signal | Common ACP interface | Cascade result |
| --- | --- | --- |
| Assistant text delta | `session/update` → `agent_message_chunk` | Append text to one message |
| Tool starts or changes | `tool_call` / `tool_call_update` within `session/update` | Update one row by tool call ID |
| Command or edit awaits a decision | `session/request_permission` | Show the full action and return one offered option |
| Question for the user | `elicitation/create` when supported | Render choices and free text, return typed answers |
| Model, effort, mode or plan options | ACP modes and local provider options | Present only supported values |
| Stop | `session/cancel` | Withdraw pending dialogs and settle the turn |
| Final result | Response to `session/prompt` | Record the stop reason and finish the turn |

The transports parse CLI JSON once. [Native updates](../crates/cascade-chat/src/provider/acp/ports/updates.rs)
move text and tool data into ACP messages. `Frame::into_runtime` combines them with local correlation,
usage, checkpoint and history data. External sessions use [AcpEvents](../crates/cascade-chat/src/provider/acp/events.rs).
ChatEngine stores the result. [ChatRowsBridge](../macos/Services/Chat/ChatRowsBridge.swift)
passes snapshots to [Rust](../crates/cascade-chat-view/src/output.rs), which builds the rows for Rune. No CLI-specific JSON parsing in the UI.

## One-to-one source mapping

The [port map](../crates/cascade-chat/ACP-PORT.tsv) gives every handwritten adapter module a unique
Rust destination and its upstream SHA-256. A row tracks a source file independently of coverage. The pins come
from the published packages' `gitHead` values.

| Source pin | Source modules | Representative mapping under `src/provider/acp/ports/` |
| --- | ---: | --- |
| [claude-agent-acp 0.119.2](https://github.com/agentclientprotocol/claude-agent-acp/tree/d3294c4ab1f44374d95a769142dd6f1eea9cfa53/src) | 181 | `v1/acp-agent.ts` → `claude/v1/acp_agent.rs` |
| [codex-acp 2.18.0](https://github.com/agentclientprotocol/codex-acp/tree/17f365649b0fdda2a473268d67d3b62ad8539430/src) | 164 | `permissions/CodexApprovalHandler.ts` → `codex/permissions/codex_approval_handler.rs` |

Seven mapped modules have Rust counterparts for the subset used here. Under `provider/acp/ports/`,
Claude uses `session_mode.rs`, `sdk_to_acp.rs` and `permissions/options/shared.rs`. Codex uses
`agent_mode.rs`, `codex_event_handler.rs`, `permissions/option_ids.rs` and `permissions/options.rs`.
The other 338 destinations track upstream code, including v2. The existing native transports and
shared code cover some of the same responsibilities. The following table lists where to check
upstream when making changes.

| Responsibility | Claude source | Codex source |
| --- | --- | --- |
| Session lifecycle | `v1/acp-agent.ts` | `CodexAcpServer.ts` |
| Provider I/O | `prompt-to-claude.ts`, `sdk-to-acp.ts` | `CodexAcpClient.ts`, `CodexAppServerClient.ts` |
| Mode selection | `permissions/modes.ts`, `session-mode.ts` | `AgentMode.ts` |
| Permission options and replies | `permissions/options.ts`, `permissions/response.ts` | `permissions/options.ts`, `permissions/CodexApprovalHandler.ts` |
| Questions | `elicitation.ts`, `canUseTool` in the v1 agent | `CodexElicitationHandler.ts`, `CodexAsyncQuestions.ts` |
| Tool display data | `tool-calls/renderer.ts` | `tool-calls/AcpToolCallRenderer.ts` |

**Important difference for Claude.** Its upstream adapter calls the TypeScript Agent SDK. The Rust adapter uses
Claude Code’s stream-json CLI directly. Verify option defaults, event order, permission replies, resume,
fork and cancellation against the SDK. File correspondence alone cannot establish behavioral parity.

## Removable Cascade extensions

Keep extensions in a sibling `src/provider/acp/extensions/` directory. The mapped files stay free of
Cascade policy. Compose the extensions around provider options and request handling at session creation.
Prefer a standard option whenever it has the required semantics. Keep display choices such as the native
dialog in Cascade regardless of which provider sends the request.

| Gap | Cascade behavior | Remove when upstream passes this check |
| --- | --- | --- |
| Codex Ask | Apply `untrusted`, reviewer `user`, sandbox `read-only` at thread and turn start. Ordinary ACP `read-only` uses a different approval policy. | Native reference and upstream request the same approvals before execution on new, resumed and forked threads. Denied actions leave no changes. |
| Claude session grants | Offer only session-scoped allow rules for the requested tool. Shell rules must match the exact command. Hide session approval if none remain. | Upstream offers an equivalent session-only option, and a second session still asks. |
| Codex session grants | Show the full command, directory, network and permission scope. With extra permissions alone, default to accept or cancel. Preserve the next turn’s policy. | Upstream expresses the same scope without a persistent policy amendment. |
| Questions | Translate provider-specific form IDs, custom choices and asynchronous answers into the existing question model. | Both forms round-trip using the standard schema, including cancel and late answers. |
| Model and plan options | The existing local provider options carry effort, thinking and plan settings. | Standard config options produce the same effective values on start, change and resume. |

The built-in mode list advertises `com.alexcding.cascade/strictAsk` on Codex. The implementation uses
`session/set_mode` and the existing permission request. Optional text suggestions use namespaced field
metadata. Neither extension is required of external adapters. If a future extension crosses the wire,
negotiate it using [ACP extensibility](https://agentclientprotocol.com/protocol/v1/extensibility).
Never substitute a weaker mode for a required policy.

### Permission dialog example

```text
Codex CLI     → port          command needs approval before execution
Port          → ACP client    session/request_permission(sessionId, toolCall, options)
Cascade       → user          Run “cargo test” in /work/app?     [Deny] [Allow once]
User          → Cascade       Allow once
Cascade       → port          selected optionId from this request
Port          → CLI           scoped decision
CLI           → chat          tool_call_update → output and final status
```

Match the live session generation, ACP session ID and request ID. Identify any child agent in the dialog.
Show the full command, working folder and requested access. Match option semantics, never array position.
An unknown request, a withdrawn prompt, a duplicate response or a missing safe choice grants nothing.
Stop closes the pending dialog. A parent turn can finish while a background agent still awaits an answer. The CLI resolves its pending requests when the owning agent exits. A late click cannot approve another call. Questions and plan acceptance
remain separate from permission to run commands.

## Updating upstream and deleting extensions

1. Check out each pinned revision above. For an update, diff the old and candidate commits including
   upstream tests, dependencies and generated types. Preserve applicable license and notice files.
2. Run the map generator against the two source roots. Review added, removed, renamed and changed modules.
   The map excludes Claude's `src/tests/`, Codex's `src/__tests__/` and Codex's generated
   `src/app-server/`. Replay the tests and compare the schema separately.
3. Port each changed function to its mapped file. Keep provider-specific CLI compatibility work separate.
   Compare upstream and the port with the same fake model, normalizing only nondeterministic IDs and times.
4. Run each extension's regression cases with the extension off. Once the supported upstream versions
   pass, delete the extension, capability and wiring together. Keep the regression test. Move the pin
   and map with the reviewed changes.

```sh
python3 crates/cascade-chat/tools/acp_port_map.py "$CLAUDE_ACP_SRC" "$CODEX_ACP_SRC" > /tmp/acp-port.tsv
diff -u crates/cascade-chat/ACP-PORT.tsv /tmp/acp-port.tsv
cargo test --locked --manifest-path crates/cascade-chat/Cargo.toml
crates/cascade-chat/tests/fixtures/acp_live.sh
```

The live fixture starts the installed CLIs and pinned helpers in temporary homes against a local model.
The [native session tests](../crates/cascade-chat/src/provider/acp/native/tests.rs) cover streamed
messages and tools, overlapping approval IDs, cancellation, withheld permanent rules and form answers.
Real account isolation and paired-device behavior require separate validation.

## Process experiment

On 2026-12-30, with isolated homes and a local fake model, each pinned adapter handled two overlapping
sessions in separate folders through a single ACP connection. Each returned its own tagged reply.
Claude used two child CLIs. Codex used one app-server. This checks message routing only. It does not
establish cross-account isolation, safe cancellation, or memory savings. The native design keeps
per-session ownership even though the external adapters can multiplex.
