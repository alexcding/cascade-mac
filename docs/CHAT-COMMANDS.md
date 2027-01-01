# `/` and `@` in a chat

**Status · 2026-12-31.** What each Claude Code and Codex command does in its terminal, what it did in a chat, and who runs it now.
Measured against claude 2.1.358 and codex-cli 0.180.0 (`crates/cascade-chat/tests/live_chat_commands.rs`).

## The chat and its endpoints

A chat (its view, message box and menus: `TerminalChat`) talks to one endpoint through `ChatAgent`
(`macos/Services/Chat/ChatAgent.swift`), in ACP's words: the conversation, a prompt, stop, the agent's questions and approvals, its
own `/` commands (`available_commands`), and what of the chat's own it can be asked for (`abilities`). The chat never asks which
endpoint it is. Two exist; an SDK or an API endpoint would be a third `ChatAgent`, with no change to the chat.

```text
Terminal CLI  ── terminal bridge ──┐
(claude / codex in a PTY)          ├── ChatAgent ── the chat
Headless CLI  ── ACP bridge ───────┘
(claude -p, codex app-server)
```

| | Terminal bridge (`TranscriptChatModel`; a session's chat, ⌘J) | ACP bridge (`LiveChat`; the Chat screen, a pane's Chat tab) |
| --- | --- | --- |
| The CLI | interactive, in the session's terminal | headless: `claude -p` on stream-json, `codex app-server` |
| A prompt | typed into the terminal | `thread.turn.start` → `crates/cascade-chat/src/provider/acp/native.rs` |
| Its `/` commands | the TUI's (`/api/agent/commands`, `agents/commands.rs`), typed into the terminal, which runs them | the bridge's (`provider.listCommands` → `provider::acp::commands`), sent as typed, which the bridge runs |
| `abilities` | the model panel alone | all the chat's own |
| The model picked in the box | typed into the terminal by the agent's driver (`AgentModelPanel.session`) | the next turn's model (`thread.meta.update`) |
| The model changed in the CLI | read back from the transcript and the status line, so the box shows it | cannot happen: no command it is offered changes it behind the box |

So a choice in the chat acts on the CLI, and what the CLI runs with shows in the chat, both ways, for both bridges.

## The chat's own commands (`ChatCommands`)

The same for every endpoint. Each is offered, ahead of the endpoint's own and in place of one of the same name, only where the
endpoint's `abilities` has what it needs; anything else is sent to the endpoint as typed. Two exceptions keep what was typed: a
command of the person's own, a project's or a plugin's (`personal` in the list) keeps its name over the chat's, and words after one
of the chat's that takes none (`/compact keep the API decisions`) send the whole line to the endpoint.

| Command | Needs | What the chat does |
| --- | --- | --- |
| `/model [name]` | `modelPanel` | Opens the box's model panel. With a name, and `modelByName`, picks the model whose name or slug that is or begins with; without `modelByName` the words go to the endpoint (a terminal CLI's own `/model sonnet`). |
| `/effort [level]` | `effort` | The model's effort; with none, the model panel. |
| `/fast [on\|off]` | `fast` | Fast mode on, off, or the other way. |
| `/permissions` | `permissions` | The box's access menu (Ask first, Full access). |
| `/plan [message]`, `/default` | `plan` | Plan mode on, the message sent in it; `/default` leaves it. |
| `/status` | `status` | The model and effort, access, mode, context and folder, under the model button. |
| `/compact` | `compact` | `provider.compactThread`. |
| `/fork` | `fork` | A new chat that knows this one, opened. |
| `/new`, `/clear` `[message]` | `newChat` | A chat with the same agent, model and folder, opened, the message its first. In a session pane's chat it points to the pane's "+", whose chat knows what the session's agent knows. |
| `/rename <name>` | `rename` | The chat's title. |
| `/diff` | `changes` | The folder's changes, untracked files with them, over the chat (`projects.workingDiff`). |
| `/mention` | nothing | `@` in the box, which offers the folder's files. |

## The ACP bridge's commands

`crates/cascade-chat/src/provider/acp/commands.rs` lists them (`available`) and decides what a sent one is (`turn`), by the upstream
adapters' rules, ported file for file in `acp/ports/` (`ACP-PORT.tsv`), with Cascade's own in `acp/extensions/commands.rs`.

### Claude (`ports/claude/slash_commands.rs`, `claude_code_commands.rs`)

Claude's `-p` reports its commands through `initialize` and runs most of them as its terminal does, printing what the terminal would
show as the turn's reply. The bridge offers what it reports, minus claude-agent-acp's `HIDDEN_BUILT_IN_COMMANDS` and those Claude names
in `terminal_slash_commands` (2.1.358: `doctor`, `color`, `focus`, `reload-plugins`), and refuses a typed `/clear`. Measured:

| Command | In its terminal | Sent to `claude -p` | The chat |
| --- | --- | --- | --- |
| `/model [name]` | a picker, or sets the model | "Set model to Sonnet 5.6 for this session only", behind the box | the chat's own |
| `/effort <level>` | sets effort | "Set effort level to low (this session only)", behind the box | the chat's own |
| `/fast` | toggles fast mode | "Fast mode is not available in the Agent SDK" | hidden (upstream); the chat's own |
| `/clear` | new conversation | nothing shown; a conversation the chat does not know of | hidden and refused (upstream); the chat's own `/clear` |
| `/rename <name>` | renames the session | "Session renamed to: …" (Claude's name only) | the chat's own (its title) |
| `/compact [how]` | compacts | compacts | the chat's own |
| `/context`, `/cost`, `/usage` | tables | the same, as the reply | Claude's |
| `/mcp` | server list | one line, "Use /mcp in the terminal for details" | Claude's (upstream's own `/mcp` is not ported) |
| `/init`, `/code-review`, `/security-review`, `/simplify`, … | runs | runs | Claude's |
| skills, plugin and project commands | runs | runs | Claude's |
| `/color`, `/focus`, `/doctor`, `/heapdump`, … | change the terminal | nothing a chat can show | hidden (upstream) |
| `/permissions`, `/status`, `/help` | panels | "isn't available in this environment" | hidden (`CLAUDE_UNAVAILABLE_HEADLESS`); the chat's own `/permissions` and `/status` |

### Codex (`ports/codex/codex_commands.rs`)

Codex's app-server runs no `/` command: sent as a message, a command is words to the model (`/model` → "I'm Codex, based on GPT-6";
`/approvals` ran shell commands and reported the wrong policy). So the bridge runs its commands itself, as codex-acp does:

| Command | The bridge |
| --- | --- |
| `/review [instructions]` | Codex's own review (`review/start`) of the folder's changes, or with the instructions. Measured: `/review look only at math.py` found the planted bug as a `[P1]` comment. |
| `/review-branch <branch>`, `/review-commit <sha>` | a review against the branch, or of the commit; without one, "Command "/review-branch" requires branch name." |
| `/compact` | `thread/compact/start` (the app-server transport); words after it are dropped, as codex-acp does |
| `/init` | Codex's AGENTS.md prompt, taken from 0.180 (`extensions/codex_init_prompt.md`); a Cascade extension |

A turn that is one of these goes to Codex bare, never inside a recap of the chat's earlier messages or a session's knowledge
(`commands::runs_itself`, the reactor): the recap goes with the next message. Measured: a Codex chat forked from a Claude one ran
`/review` as its first message as a native review, and then still answered "PELICAN".

codex-acp's `/plan`, `/status` and `/rename` are the chat's own here. Its `/mcp`, `/skills`, `/goal`, `/logout` and `$skill` entries
are not ported yet; typed, they go to Codex as words.

## The terminal bridge's commands

Every command the TUI has is typed into the terminal, where the CLI runs it as its own, and what it changes shows back in the chat.
Its list is `agents/commands.rs`: Claude's as it reports them, with the person's commands, skills and plugins; Codex's written down
(`CODEX_BUILTINS`, named as 0.180's `/` menu has them, but `/quit`, `/logout`, `/resume` and `/skills`) with its saved prompts. Only a bare `/model` is the chat's own (the box's panel,
which picks in the terminal), and `/mention`. A picker the TUI opens for any other is drawn in the terminal, which the chat does not
show, but for Codex's `/review` list (`AgentMenuPanel`).

## The model picked in a chat of our own

Measured live (`live_claude_model_switches`, `live_codex_model_switches`):

- Another model of the same agent between turns: the next turn runs on it (Claude haiku → sonnet → haiku in its own transcript;
  Codex gpt-6-luna → gpt-6-sol → gpt-6-luna in its rollout's `turn_context`).
- Picked while a turn runs: that turn ends on the model it started with, and the next runs on the new one.
- **Another agent's model, once the chat has started, used to break the chat.** The decider took it, the reactor refused every turn
  after ("bound to provider 'claudeAgent' and cannot switch to 'codex'"), and nothing in the box could undo it. Now the decider
  refuses it (`DecideError::ProviderBound`), and the box goes on with the other agent in a new chat that knows this one
  (`LiveChat.forkChat(as:)`, with what was being written in the box): the forked thread carries the messages, and its first turn tells the new agent what was said (the
  engine's recap). Measured (`live_another_agent_goes_on_in_a_fork`): a Claude chat told "remember PELICAN" refused Codex with "This
  chat is with Claude; to go on with Codex, continue it in a new chat.", and the Codex fork answered "PELICAN". Its timeline says the
  model was told the chat's earlier messages as a summary, not that history was lost. Until a turn has started (the engine's
  `bound_provider`, the app's `ChatThread.bound`) any agent may still be picked in place.

## `@`

The box's `@` lists the folder's files and folders (`projects.searchEntries`) and writes `@path`; an image dropped or pasted goes with
the message, any other file or folder is named the same way. Measured (`live_review_and_mentions`): Claude's `-p` reads `@notes.txt`
into the message itself, as its terminal does, with no tool call; Codex takes it as words and reads the file with its shell. Both
answered from the file. Codex's `mention` input item is for apps and plugins, not files, so nothing more is sent.

## A message sent while the agent works

Sent while the agent works, a message goes into the turn at work (steers), with Return, ⌘Return or the send button alike, as Return does in both CLIs. It waits for the turn to end instead, shown Queued, where the turn cannot take it (`steerable` in the reactor): a `/` command (a `/` and a name; a path is words), a message sent with another model, access or Plan mode than the turn was started with (a steer carries only words), and one the agent refuses mid-turn (Codex takes no steer into a review or a compaction). Several sent while the first turn is still starting wait in the order sent.

| | Chat of our own (ACP bridge) | Terminal session's chat (terminal bridge) |
|---|---|---|
| Return, ⌘Return, Send | `dispatchMode: steer`: into the turn at work (Claude: a user message on stdin, taken at its next step; Codex: `turn/steer`). A `/` command is not steered: the engine queues it, drawn **Queued**, and the bridge runs it as a turn of its own when the turn ends | Typed with Return: Codex takes it into the turn at once, Claude at its next step. A `/` command is typed with the CLI's queue key (Codex's Tab), which Codex needs mid-turn |
| Send on a message Not sent | `thread.turn.steer` (Cascade's command): left from a quit or a Stop, it is sent now, into the turn at work or as a turn of its own (a command waits for the turn) | None |
| × on a queued message | `thread.turn.unqueue` with its `messageId` (Cascade's): out of the queue and the conversation (`thread.messages-unqueued`), and its words back in the box, as Up gives one back in the CLIs. One whose turn started meanwhile stays | None |
| Stop, or Escape in an empty box | As the chat's CLI does on Escape (`AgentDriver.stopGivesBackQueued`). Codex: `thread.turn.unqueue` for all, then the interrupt, and what was queued comes back into the box. Claude: the interrupt alone, and the first queued message runs next | Escape typed in the terminal; the CLI does its own (the same two behaviours) |
| Shift-Tab | Plan mode on or off (`thread.interaction-mode.set`), as Codex's CLI has it. Claude's CLI also has accept-edits between them, a mode a chat has not | Typed as `ESC [ Z`: the CLI's own next mode. Never into a question or list on its screen |

The thread keeps which messages wait (`queuedMessageIds`, one sent while the first turn is still starting included), so the
conversation shows them from that, not from timing. One left waiting when the app quit, the agent was stopped or an earlier
message was edited moves to `strandedMessageIds`: drawn **Not sent** with **Send** (the same `thread.turn.steer`, which then
starts it as a turn of its own) and ×, and no turn's end, this one's or a later one's, starts it by itself. × and Stop give a
message back with its images, and a message asked back twice comes back once.

Measured with both CLIs (`live_*_steers_a_queued_message`): a message queued behind `sleep 25`, then steered, was answered in that same turn ("DONE ORCA"), and no second turn followed. `live_codex_stop_takes_the_queue_back` and `live_claude_stop_lets_the_queue_go_on` hold the Stop. The iPhone shows Queued (or Not sent) with no buttons. There is no Steer button: a message steers when sent.

## Checking that the chat maps onto each CLI

`macos/scripts/check-chat-mapping.sh` plays what the terminal chat types (Return, the queue key for a command, Escape,
Shift-Tab) into the real `claude` and `codex` in a pty, each in a throwaway home against a local mock API, so no account is
used, and prints what each CLI did as a table. `--live` also runs the ACP bridge's live tests (`live_chat_commands.rs`) with the
real CLIs headless, signed in as you are. Run it after a CLI update: a ✗ means the chat no longer maps onto it 1:1.
Measured 2026-12-31 with Claude Code 2.1.358 and Codex 0.180.0:

| CLI | Chat action | Keys typed | What the CLI did |
|---|---|---|---|
| Claude | Send at the prompt | text + Return | sent |
| Claude | Shift-Tab | `ESC [ Z` | manual → accept edits → plan → manual |
| Claude | Send mid-turn | text + Return | waited for the turn's end, then went |
| Claude | Stop with a message queued | Escape | stopped; the queued message ran next |
| Codex | Send at the prompt | text + Return | sent |
| Codex | Shift-Tab | `ESC [ Z` | default → Plan mode → default |
| Codex | Send mid-turn | text + Tab | waited for the turn's end, then went |
| Codex | Send mid-turn | text + Return | reached the model 2.4 s into a 20 s turn |
| Codex | Stop with a message queued | Escape | stopped; the queued text back in its box, not sent |

## Not done

- Codex's `/mcp`, `/skills`, `/goal`, `/logout` and `$skill` commands in the ACP bridge (codex-acp's `McpCommand.ts` and the skills
  list), and Codex's saved prompts there.
- Claude's own `/mcp` and `/plugin` (claude-agent-acp's `mcp-command.ts`, `plugin-command.ts`).
- The bridge publishes its list on request only, not as an `available_commands_update` when skills change.
- Claude's own pickers in a terminal session (`/permissions`, `/resume`, …) open in the terminal, which the chat does not draw.
